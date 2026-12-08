/**
 * McpConfirm —— MCP 敏感操作设备确认中心（通知 + WantAgent 拉起前台确认）
 *
 * 背景：危险工具（卸载类）早先是二段式参数确认（confirm="true" 即执行）——
 * 全靠调用方（AI agent）自觉先问用户，恶意/鲁莽调用直接带 confirm 即绕过，
 * 且托盘进程（MCP 宿主）无窗口、无法弹任何对话框。confirm 参数已废除，改为服务端强制确认。
 *
 * 流程（鸿蒙后台敏感操作确认的标准形态）：
 * 1. call() 拦截 requiresConfirmation 工具的调用 → 本中心登记 pending（同一操作重复提交只登记一条）
 * 2. 发系统通知（SOCIAL_COMMUNICATION 类别，绑定 WantAgent：点击拉起 ConfirmAbility 确认小窗）
 *    首次调用立即返回操作预览；请求-响应不等用户，结果经 get_task_progress 查询
 * 4. 用户点通知 → 应用前台弹 DevConfirm → 经 AdminServer(:18766) 回传
 *    confirm.approve:<opId> / confirm.reject:<opId>
 * 5. TrayAbility 执行/丢弃 pending，撤通知；30 分钟未确认自动过期（清扫每分钟一次；过期之后才被
 *    同意的操作同样不执行）
 *
 * 通知授权：publish 前不单独授权检查（publish 失败即回文本引导）——
 * requestEnableNotification 需前台上下文，后台进程调不可靠；用户在系统
 * 设置开启"DevBox 通知"后自然生效。
 */
import { notificationManager } from '@kit.NotificationKit';
// ⚠️ NotificationRequest 的 contentType/slotType 字段类型来自 @ohos.notification
// （与 notificationManager 的同名枚举是两个模块——直接用 manager 枚举会跨模块
// 类型冲突，即 SDK 双模块坑；request 字段用本模块枚举）
import notification from '@ohos.notification';
import { wantAgent, WantAgent, common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import Logger from '../utils/Logger';
import { McpToolRegistry } from './McpToolRegistry';

const TAG = 'McpConfirm';
const BUNDLE = 'com.develop.opensource.devbox';
const EXPIRE_MS = 30 * 60 * 1000;   // 用户看完对话再回设备可能要几分钟——5 分钟不够
const NOTIF_ID_BASE = 21000;

interface PendingOp {
  opId: string;
  title: string;
  body: string;
  detail: string;
  notifId: number;
  createdAt: number;
  expiresAt: number;
  executor: () => string;   // 返回执行结果文本（异常安全由调用方保证）
  key: string;              // 去重键（工具名 + 执行参数；空串 = 不参与去重）
}

export class McpConfirm {

  /** 工具名 → 用户可读操作名（确认弹窗文案） */
  private static friendlyName(name: string): string {
    const map: Record<string, string> = {
      'uninstall_tool': '卸载通用工具',
      'uninstall_runtime': '卸载语言运行时',
      'switch_runtime': '切换活跃版本',
      'brew_uninstall': '卸载 HarmonyBrew',
      'conan_uninstall': '卸载 Conan',
      'brew_uninstall_package': '卸载 brew 包',
      'conan_uninstall_package': '卸载 Conan 包',
      'pip_uninstall': '卸载 pip 包',
      'npm_uninstall': '卸载 npm 包',
    };
    return map[name] ?? name;
  }

  private static ctx: common.Context | null = null;
  private static pending: Map<string, PendingOp> = new Map<string, PendingOp>();
  /** 去重键 → 还在等待确认的那个操作 ID */
  private static byKey: Map<string, string> = new Map<string, string>();
  private static serial: number = 0;
  private static sweeper: number = -1;

  /** TrayAbility onCreate 注入（发通知前调用；启动过期清扫） */
  static init(ctx: common.Context): void {
    McpConfirm.ctx = ctx;
    if (McpConfirm.sweeper === -1) {
      McpConfirm.sweeper = setInterval(() => { McpConfirm.sweep(); }, 60 * 1000);
    }
  }

  /** pending 数量（诊断用） */
  static count(): number {
    return McpConfirm.pending.size;
  }

  /** 新操作的确认通知 id：在应用的保留段（21000–21999）里挑一个没有待确认操作正在用的。
   *  不能按登记序号取模：第 1001 次操作起绕回段首，与仍在等待的操作撞号——后一条通知覆盖前一条，
   *  处理任一条时撤回的又是同一条 */
  private static freeNotifId(): number {
    const used: number[] = [];
    McpConfirm.pending.forEach((p: PendingOp) => {
      used.push(p.notifId);
    });
    for (let i: number = 0; i < 1000; i++) {
      if (used.indexOf(NOTIF_ID_BASE + i) < 0) {
        return NOTIF_ID_BASE + i;
      }
    }
    return NOTIF_ID_BASE + (McpConfirm.serial % 1000);
  }

  /**
   * 登记待确认操作并发通知。返回 MCP 响应文本（不阻塞等用户）。
   * executor 为真正的执行闭包（绕过确认门直接 dispatch）。
   * key（工具名 + 执行参数）不为空且同一操作已在等待确认时不再登记第二条，回执仍是那个操作的
   * 操作 ID：不合并的话，同一卸载提交两次会弹两个通知，两条都同意时第二条执行才发现目标已被第一条
   * 卸掉，回"未执行"并把刚成功的进度改写成 failed。
   */
  static request(name: string, desc: string, detail: string, executor: () => string, key: string = ''): string {
    // 被这一次提交作废的过期操作（已过期、只是清扫还没轮到）：回执里注明，调用方能对上进度里那条"超时取消"
    let superseded: string = '';
    if (key !== '') {
      const existing: string | undefined = McpConfirm.byKey.get(key);
      if (existing !== undefined) {
        const found: PendingOp | undefined = McpConfirm.pending.get(existing);
        if (found !== undefined && found.expiresAt <= Date.now()) {
          // 那一条已经过期、只是清扫（每分钟一次）还没轮到：不能并进去——并了就等于没有新的通知，
          // 下一次清扫还会把它当过期的撤掉。按"不在等待"处理：作废它（与清扫相同），下面重新登记
          McpConfirm.dropExpired(existing, found, '（同一操作重新提交时作废）');
          superseded = existing;
        } else if (found !== undefined) {
          Logger.info(TAG, `pending confirm ${name} opId=${existing} 已在等待确认（同一操作合并）`);
          return McpConfirm.receipt(found.detail, existing, true);
        }
      }
      McpConfirm.byKey.delete(key);
    }
    const opId = `${Date.now()}_${McpConfirm.serial}`;
    McpConfirm.serial += 1;
    // 主行 desc（调用方构造的标准中文句）/副行 detail（预览原文或预检详情）
    const title = 'DevBox 需要您的确认';
    const body = desc;
    const op: PendingOp = {
      opId: opId,
      title: title,
      body: body,
      detail: detail,
      notifId: McpConfirm.freeNotifId(),
      createdAt: Date.now(),
      expiresAt: Date.now() + EXPIRE_MS,
      executor: executor,
      key: key,
    };
    McpConfirm.pending.set(opId, op);
    if (key !== '') { McpConfirm.byKey.set(key, opId); }
    McpConfirm.publish(op);
    Logger.info(TAG, `pending confirm ${name} opId=${opId}（等待设备确认）`);
    return McpConfirm.receipt(detail, opId, false, superseded);
  }

  /** 登记待确认操作时给调用方的回执（merged：同一操作此前已提交、仍在等待确认，沿用那个操作 ID；
   *  superseded：这次提交作废了一条过期的旧提交，写明它的操作 ID）。
   *  合并的回执按那一条通知的实际剩余时间说——它可能已经等了一会儿，再写"30 分钟内有效"会误导；
   *  分钟数向下取整：剩 10 分 20 秒说"10 分钟内有效"是保守且准确的，向上取整成 11 分钟则高报，
   *  只剩几秒也会说成 1 分钟——调用方掐着这个时间再去处理就晚了。
   *  留 1 秒容差：刚登记就合并进来的回执与首次回执同写 30 分钟（否则差几毫秒就成了 29） */
  private static receipt(detail: string, opId: string, merged: boolean = false, superseded: string = ''): string {
    let minutes: number = EXPIRE_MS / 60000;
    if (merged) {
      const op: PendingOp | undefined = McpConfirm.pending.get(opId);
      if (op !== undefined) {
        minutes = Math.floor((op.expiresAt - Date.now() + 1000) / 60000);
      }
    }
    const validity: string = minutes >= 1
      ? `通知 ${minutes} 分钟内有效，超时未确认自动取消。\n`
      : '通知即将超时（不足 1 分钟），超时后请重新提交。\n';
    return `${detail}\n\n` +
      (superseded !== '' ? `此前同一操作的提交（操作 ID ${superseded}）已超时作废。\n` : '') +
      (merged ? `同一操作此前已提交设备确认，仍在等待用户处理（操作 ID ${opId}），不另行通知。\n` : '') +
      `该操作已提交设备确认（操作 ID ${opId}）：用户在 DevBox 内同意后才会执行。\n` +
      validity +
      `请提醒用户查看设备通知，并用 get_task_progress 查询执行结果`;
  }

  /** 操作说明的纯文本形态：通知与进度文字都是纯文本——「」标记剥除并补空格（页面侧才按标记渲染加粗） */
  private static plain(body: string): string {
    return body.replace(/「/g, ' ').replace(/」/g, '').replace(/\s+/g, ' ').trim();
  }

  /** 过期的待确认操作作废：移出等待队列、撤键、撤通知、进度记"超时取消"（清扫、过期后重新提交、
   *  过期之后才被同意 / 拒绝三条路径共用同一套收尾） */
  private static dropExpired(opId: string, op: PendingOp, why: string): void {
    McpConfirm.pending.delete(opId);
    McpConfirm.forget(op);
    McpConfirm.cancelNotif(op.notifId);
    McpToolRegistry.confirmDropped(`确认超时自动取消（${McpConfirm.plain(op.body)}，opId=${opId}）`);
    Logger.info(TAG, `confirm expired opId=${opId}${why}`);
  }

  /** 操作离开等待队列（已同意 / 已拒绝 / 已过期）：去重键一并撤掉 */
  private static forget(op: PendingOp): void {
    if (op.key !== '' && McpConfirm.byKey.get(op.key) === op.opId) {
      McpConfirm.byKey.delete(op.key);
    }
  }

  /** 用户确认（admin 通道 confirm.approve:<opId>）→ 执行并撤通知。
   *  已过期、只是清扫还没轮到（最多一分钟）的操作不执行：通知写的是"超时未确认自动取消" */
  static approve(opId: string): string {
    const op: PendingOp | undefined = McpConfirm.pending.get(opId);
    if (op !== undefined && op.expiresAt <= Date.now()) {
      McpConfirm.dropExpired(opId, op, '（过期后才被同意，未执行）');
      return `操作 ${opId} 不存在或已过期`;
    }
    if (op === undefined) {
      return `操作 ${opId} 不存在或已过期`;
    }
    McpConfirm.pending.delete(opId);
    McpConfirm.forget(op);
    McpConfirm.cancelNotif(op.notifId);
    Logger.info(TAG, `confirm approved opId=${opId}，执行`);
    try {
      return op.executor();
    } catch (e) {
      Logger.error(TAG, `executor failed opId=${opId}: ${JSON.stringify(e)}`);
      return `执行异常：${JSON.stringify(e)}`.slice(0, 200);
    }
  }

  /** 用户拒绝（admin 通道 confirm.reject:<opId>）——写入终态文案供
   *  get_task_progress 查询（不写的话，取消 / 超时就成了盲区——轮询方只见 Idle）。
   *  此刻有任务在跑时进度文字属于它：只记附注，不改写进度（见 McpToolRegistry.confirmDropped） */
  static reject(opId: string): string {
    const op: PendingOp | undefined = McpConfirm.pending.get(opId);
    if (op !== undefined && op.expiresAt <= Date.now()) {
      // 过期之后才被拒绝：同样是离开等待队列，按过期作废（进度记"超时取消"，与用户取消可区分）
      McpConfirm.dropExpired(opId, op, '（过期后才被拒绝）');
      return `操作 ${opId} 不存在或已过期`;
    }
    if (op === undefined) {
      return `操作 ${opId} 不存在或已过期`;
    }
    McpConfirm.pending.delete(opId);
    McpConfirm.forget(op);
    McpConfirm.cancelNotif(op.notifId);
    McpToolRegistry.confirmDropped(`确认被用户取消（${McpConfirm.plain(op.body)}，opId=${opId}）`);
    Logger.info(TAG, `confirm rejected opId=${opId}`);
    return `用户已取消该操作（${opId}）`;
  }

  /** 过期清扫：作废过期操作（撤通知 + 进度写明超时，与用户取消可区分；进行中的任务不受影响） */
  private static sweep(): void {
    const now: number = Date.now();
    const dead: string[] = [];
    McpConfirm.pending.forEach((op: PendingOp, k: string) => {
      if (now > op.expiresAt) { dead.push(k); }
    });
    for (let i = 0; i < dead.length; i++) {
      const op: PendingOp | undefined = McpConfirm.pending.get(dead[i]);
      if (op !== undefined) {
        McpConfirm.dropExpired(dead[i], op, '');
      }
    }
  }

  private static publish(op: PendingOp): void {
    if (McpConfirm.ctx === null) {
      Logger.error(TAG, 'ctx 未注入（init 未调用）');
      return;
    }
    try {
      // WantAgent：点击通知 → 拉起确认专用小窗（独立 entry——不唤醒主应用）
      const wantObj: Want = {
        bundleName: BUNDLE,
        abilityName: 'ConfirmAbility',
        parameters: {
          'mcp_confirm_op': op.opId,
          'mcp_confirm_title': op.title,
          'mcp_confirm_body': op.body,
          'mcp_confirm_detail': op.detail,
        },
      };
      const agentInfo: wantAgent.WantAgentInfo = {
        wants: [wantObj],
        operationType: wantAgent.OperationType.START_ABILITY,
        // 请求码按操作区分：系统按"请求码 + 目标"识别是否同一个 WantAgent——所有操作都用 0 的话，
        // 后登记的操作（带 UPDATE_PRESENT_FLAG）会改写前一个的参数，点较早的那条通知打开的是
        // 最新那个操作的确认卡（卡上显示的是实际会执行的操作，不会误执行）
        requestCode: op.notifId,
        wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      };
      wantAgent.getWantAgent(agentInfo).then((agent: WantAgent) => {
        // 取 WantAgent 是异步的：这期间用户可能已经从已开着的确认窗口处理了这条操作（撤通知的
        // cancel 先于这里的 publish 执行）——它已不在等待队列，不再发这条迟到的通知
        if (McpConfirm.pending.get(op.opId) !== op) {
          Logger.info(TAG, `确认通知不再发布（操作已处理）notifId=${op.notifId}`);
          return;
        }
        const req: notificationManager.NotificationRequest = {
          id: op.notifId,
          // 类别用 SOCIAL_COMMUNICATION：API 26 的 addSlot 仅枚举形态，自定义 level 不可编程，而系统里
          // 只有这一个类别对应高级别（横幅 + 提示音；其余类别在 PC 上不横幅不出声，确认通知会被埋没）。
          // 类别名只是系统通知设置里的分组名，不影响应用定位——通知标题即我们的文案。横幅 / 响铃
          // 由用户在 设置→通知管理→DevBox 中按类别开启，MCP 开启时 requestEnableNotification 引导
          slotType: notification.SlotType.SOCIAL_COMMUNICATION,
          content: {
            contentType: notification.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
            normal: {
              title: op.title,
              text: McpConfirm.plain(op.body),
              additionalText: `点击处理 · ${EXPIRE_MS / 60000} 分钟内有效`,
            },
          },
          wantAgent: agent,
        };
        notificationManager.publish(req).then(() => {
          Logger.info(TAG, `确认通知已发布 notifId=${op.notifId}`);
        }).catch((e: BusinessError) => {
          // 常见：通知未授权（用户未开启 DevBox 通知）——pending 保留，
          // 用户开启通知后下次操作可触达；MCP 响应已提示查看设备
          Logger.error(TAG, `通知发布失败（检查 DevBox 通知授权）: ${e.code} ${e.message}`);
        });
      }).catch((e: BusinessError) => {
        Logger.error(TAG, `getWantAgent failed: ${e.code} ${e.message}`);
      });
    } catch (e) {
      Logger.error(TAG, `publish 异常: ${JSON.stringify(e)}`);
    }
  }

  private static cancelNotif(notifId: number): void {
    try {
      notificationManager.cancel(notifId).catch((_e: BusinessError) => {});
    } catch (_) {
    }
  }
}
