/**
 * MCP Tool 注册表 — 场景驱动的工具定义，带完整的参数 Schema，由托盘进程直接执行
 *
 * 约定：
 * 1. tools/list 返回每个工具真实的 inputSchema：参数名、说明和是否必填，
 *    AI 客户端据此传参；必填参数缺失时回执写明缺了什么
 * 2. 危险操作由服务端强制确认：按 requiresConfirmation 分类（运行时卸载 / 切换、包卸载，共 9 个），
 *    一调用即在设备上发出确认通知（McpConfirm：通知 → 使用者点击 → DevConfirm → admin 通道回传 →
 *    执行；30 分钟内未处理即过期）。没有 confirm 参数，调用方不能代替使用者确认
 * 3. install / uninstall / switch 由托盘进程直接执行 RuntimeMgr 编排器，
 *    任务不经过应用界面进程
 * 4. 执行命令前注入工具链 PATH 前缀（execSync 起的是不加载 ~/.zshrc 的 shell，
 *    否则 git / brew 等命令一律找不到）
 * 5. 制品目录缓存，供 get_available_versions 与卸载时的 provides 并集使用
 * 6. 任务执行期间各派发入口先做忙碌预检，直接回忙碌拒绝，不打断正在运行的任务
 */
import { RuntimeMgr } from '../utils/RuntimeMgr';
import { RepoVersion } from '../utils/ArtifactsRepo';
import { DiscoveryService } from '../utils/DiscoveryService';
import { DevEnvHeal } from '../utils/DevEnvHeal';
import { EnvStore } from '../utils/EnvStore';
import { PyCatalogService, PyCatalogEntry } from '../utils/PyCatalogService';
import { BrewCatalogService, BrewFormulaInfo } from '../utils/BrewCatalogService';
import { ConanCatalogService } from '../utils/ConanCatalogService';
import { PkgRepository } from '../service/PkgRepository';
import { BrewPathPrefs } from '../utils/McpPrefs';
import { EnvFileModel } from '../utils/EnvFileModel';
import { DevGateService } from '../utils/DevGateService';
import { common } from '@kit.AbilityKit';
import fs from '@ohos.file.fs';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { McpConfirm } from './McpConfirm';
import { execSync } from 'libdevbox_native.so';
import { DevTask } from '../utils/DevTask';
import { BrewEnv } from '../utils/BrewEnv';
import { DevEnvPaths } from '../utils/DevEnvPaths';
import { DevEnvUninstall } from '../utils/DevEnvInstall';
import { BrewTapService } from '../utils/BrewTapService';







export interface McpToolParam {
  name: string;
  desc: string;
  required: boolean;
}

export interface McpToolDef {
  name: string;
  description: string;
  requiresConfirmation: boolean;
  params: McpToolParam[];
}

export interface McpToolResult {
  content: string;
  isError: boolean;
  /** 仅预检阶段使用：随确认绑定到执行参数上的内部参数（如 uninstall_tool 预览时的版本清单
   *  vers）。call() 把它并进确认后的执行参数，外部调用方传的同名参数会被它覆盖 */
  bindArgs?: Record<string, string>;
}

const HOME: string = '/storage/Users/currentUser';

export class McpToolRegistry {

  // ── 任务进度（托盘进程内 install/uninstall/switch 回调更新） ──
  static progressText: string = '';
  /** 最近一次 dispatchTask 因"本进程有任务在跑"而没有派发（确认后的执行闭包据此回"未执行"） */
  private static lastDispatchBusy: boolean = false;
  /** 后台长命令进行中（pip/brew/conan install 等分钟级命令——异步防冻结托盘事件循环） */
  private static asyncRunning: boolean = false;

  /**
   * 异步执行分钟级命令（execSync 同步跑 pip 期间托盘进程冻结——MCP 全服务
   * 无响应 + busy.lock 心跳停摆 90s 过期 → 跨进程互斥被击穿双写 ~/usr/local）。
   * 立即回 Task dispatched；结果（含输出尾部）落 progressText，get_task_progress 终态可见。
   * after：任务收尾后的附加动作（成败都会调——动作自行判定是否成立，如按实际
   * 装没装上决定要不要注册环境）。
   */
  /** 后台命令通道此刻被谁占着（空串 = 空闲）。后台命令（pip / brew / conan / 按目录卸载工具）与
   *  运行时任务派发共用同一份进度文字（progressText）：运行时任务在跑，或者派发后还在启动
   *  （编排器还没 claim、busyTask 为空）时放进来的后台命令会把进度文字改成自己的，
   *  get_task_progress 把它当成运行时任务的进度，后台命令结束时的终态还会顶掉运行时任务的结果
   *  各后台命令入口统一走这里判忙 */
  private static asyncBusy(): string {
    if (RuntimeMgr.busyTask !== '') { return `runtime task: ${RuntimeMgr.busyTask}`; }
    if (McpToolRegistry.asyncRunning) { return 'another background command'; }
    if (McpToolRegistry.dispatchStarting()) { return `runtime task: ${McpToolRegistry.dispatchLabel} (starting)`; }
    return '';
  }

  /** "此刻有任务在跑、本次没有派发"的回执。各入口直接回 isError 的忙碌拒绝（安装 / 卸载 / 切换的
   *  跨进程忙预检、工具卸载的忙碌预检、后台命令的 Busy）同样要留下标志：确认后的执行闭包靠
   *  lastDispatchBusy 识别"没派发出去"——只在 dispatchTask 里置位的话，这些入口在确认通过后执行
   *  不了时，闭包把正在跑的那个任务的进度文字改写成
   *  failed: … */
  private static busyErr(content: string): McpToolResult {
    McpToolRegistry.lastDispatchBusy = true;
    return { content: content, isError: true };
  }

  /** 本进程的进度通道此刻被谁占着（空串 = 没被占）：运行时任务、后台命令、启动中的派发（已派发、
   *  编排器还没 claim，busyTask 为空）。各入口的忙碌预检共用——只看 busyTask 会漏掉后两种：
   *  后台命令在跑时派发运行时任务，漏掉的话回的是 isError=false 的"Another task is running: a background
   *  command"。
   *  sameLabel 不为空且正在启动的就是这个标签的任务时不算占用：同任务在启动空窗里重复派发，
   *  由 dispatchTask 如实回"Task already starting"。"同一个任务"要求动作也相同
   *  （sameKind）：卸载链的启动空窗里标签同样是"<名> <版本>"，此刻装同名同版本的工具不是"已经在
   *  启动"——放行的话回的是 isError=false 的"Task already starting"，安装其实没有派发，查进度看到的
   *  却是卸载的 done */
  private static localBusy(sameLabel: string = '', sameKind: string = ''): string {
    if (RuntimeMgr.busyTask !== '') { return `runtime task: ${RuntimeMgr.busyTask}`; }
    if (McpToolRegistry.asyncRunning) { return 'a background command'; }
    if (McpToolRegistry.dispatchStarting()
      && (McpToolRegistry.dispatchLabel !== sameLabel || McpToolRegistry.dispatchKind !== sameKind)) {
      return `runtime task: ${McpToolRegistry.dispatchLabel} (starting)`;
    }
    return '';
  }

  /** 入口忙碌预检的回执（null = 没被占，照常往下走）。与 dispatchTask 的兜底回执说的是同一件事，
   *  但这里是 isError：只看 isError 的调用方不会把"没派发"当成"已派发" */
  private static entryBusy(sameLabel: string, sameKind: string = ''): McpToolResult | null {
    const local: string = McpToolRegistry.localBusy(sameLabel, sameKind);
    if (local === '') { return null; }
    return McpToolRegistry.busyErr(`Another task is running: ${local}. Retry after it finishes (get_task_progress).`);
  }

  /** 包卸载工具（pip / npm / conan / brew，执行不经 dispatchTask）入口的忙碌预检，预览和执行两处
   *  都调用。本进程的进度通道被占、或别的进程里有运行时任务在跑时直接回绝——预览阶段不登记待确认
   *  操作（登记了也是等到用户确认之后执行那一刻才发现忙，回"未执行：Busy"，等于白白消耗一次
   *  确认；与 brew_uninstall 的预检一致）；执行阶段同样回绝（只查本进程的话，
   *  预览登记之后 UI 进程开始任务，用户同意后的包卸载会与它并发执行） */
  private static previewBusy(): McpToolResult | null {
    const occupied: McpToolResult | null = McpToolRegistry.entryBusy('');
    if (occupied !== null) { return occupied; }
    const uiBusy: string = RuntimeMgr.crossProcessBusy();
    if (uiBusy !== '') {
      return McpToolRegistry.busyErr(`UI 正在执行任务（${uiBusy}），请稍后再试`);
    }
    return null;
  }

  /** 确认没有通过（用户取消 / 超时）的操作：操作没有执行。进度通道空闲（没有运行时任务在跑或
   *  在启动、没有后台命令）时，把"没执行"记成进度终态——轮询方查 get_task_progress 能看到，
   *  不至于一直等；此刻有任务在跑时进度文字属于它，不能改写：
   *  · 运行时任务进行中被写成 failed，轮询方把正在跑的任务当成失败；
   *  · 启动标记（starting…）被清掉后 get_task_progress 报 Idle，调用方以为上一条派发没生效而
   *    重复派发。这时只记一条附注，随进度一并返回。
   *  空闲时记终态是有意的取舍：确认后的执行结果只经进度通道回给调用方（工具回执是预览），
   *  不记终态，调用方会把上一个任务的 done 当成这次操作成功了。代价是它会覆盖上一个任务的终态
   *  （确认 30 分钟内有效，超时清扫可能盖掉刚完成的任务结果）——轮询方应按整句文字判断，不要只匹配
   *  failed: 前缀 */
  static confirmDropped(text: string): void {
    const idle: boolean = RuntimeMgr.busyTask === '' && !McpToolRegistry.asyncRunning
      && !McpToolRegistry.dispatchStarting();
    if (idle) {
      McpToolRegistry.progressText = `failed: ${text}`;
      McpToolRegistry.confirmNote = '';
      return;
    }
    // 通道被占用期间可以有多个确认先后被取消 / 超时：逐条留痕，
    // 只留最后一条会丢掉前面的
    McpToolRegistry.confirmNote = McpToolRegistry.confirmNote === ''
      ? text : `${McpToolRegistry.confirmNote}；${text}`;
  }

  /** 进度通道被占用期间被取消 / 超时的确认操作（空串 = 没有）。随 get_task_progress 一并返回；
   *  下一次派发新任务时清掉——它说的是上一个操作，不跟着新任务走 */
  private static confirmNote: string = '';

  private static runAsync(label: string, cmd: string, after?: () => void): McpToolResult {
    // 双互斥联动（终审 B1 P1）：与 RuntimeMgr 的运行时任务互查——npm/pip 安装
    // 与 install_runtime 可并发写同一环境（asyncRunning 与 busyTask 是两套锁）
    const busy: string = McpToolRegistry.asyncBusy();
    if (busy !== '') {
      return McpToolRegistry.busyErr(`Busy (${busy}). Use get_task_progress to track it, retry later.`);
    }
    McpToolRegistry.asyncRunning = true;
    McpToolRegistry.confirmNote = '';
    McpToolRegistry.progressText = `${label} running…`;
    const tag: string = `mcp_async_${label.replace(/[^a-zA-Z0-9]/g, '_')}`;
    const tail: string[] = [];
    let done: boolean = false;
    // 超时看门狗（终审 A3 P1）：网络挂起类命令无超时会永久占互斥槽，全部
    // L3 后台工具从此只回 Busy——cancel(tag) 杀进程后 onDone 正常收尾
    const watchdog: number = setTimeout(() => {
      if (!done) {
        DevTask.cancelTag(tag);
      }
    }, 10 * 60 * 1000);
    DevTask.shellCancellable(tag, cmd,
      (l: string, _e: boolean) => {
        if (l.trim() !== '') {
          // P2：统一剥 ANSI 色码（brew/pip 部分输出不受 NO_COLOR 约束；跨行
          // 切断的裸 [NNm 残段同剥——判据与 node_manager.cleanNpmLine 一致）
          const clean: string = l
            .replace(/\u001b\[[0-9;?]*[a-zA-Z]/g, '')
            .replace(/\[[0-9;]{1,5}m/g, '')
            .replace(/\s+/g, ' ')
            .trim();
          if (clean !== '') {
            tail.push(clean);
            if (tail.length > 3) { tail.shift(); }
          }
        }
      },
      (ok: boolean, detail: string) => {
        done = true;
        clearTimeout(watchdog);
        McpToolRegistry.asyncRunning = false;
        const out: string = tail.join(' | ').substring(0, 300);
        McpToolRegistry.progressText = ok
          ? `done: ${label} 完成 (${detail}${out !== '' ? `; ${out}` : ''})`
          : `failed: ${label} 失败 (${detail}${out !== '' ? `; ${out}` : ''})`;
        if (after) {
          try {
            after();
          } catch (e) {
            console.error(`[McpToolRegistry] runAsync after(${label}): ${e}`);
          }
        }
      });
    return { content: `Task dispatched: ${label}. Call get_task_progress to track progress (terminal state included).`, isError: false };
  }

  // ── 环境设置前缀：DevBox 运行命令前先执行托管块里的环境设置（PATH、LD_LIBRARY_PATH、brew 的 eval 行），
  // 和新开的终端一致；环境变量页、总览、C / C++ 页执行命令用的也是这一段（DevEnvPaths.managedEnvPrefix） ──
  private static pathPrefix: string = '';

  static tools(): McpToolDef[] {
    const list: McpToolDef[] = [];
    const P = (name: string, desc: string, required: boolean): McpToolParam =>
      ({ name: name, desc: desc, required: required });

    // ═══ L0 环境感知 ═══
    list.push({
      name: 'get_context',
      description: '[L0 指导] ⚠️ 必须首先调用此工具！返回当前环境：HarmonyOS PC（鸿蒙）、zsh shell、工具链根目录 ~/usr/local/、包管理器 HarmonyBrew，以及已安装的语言运行时清单。在此环境下禁止使用 apt/yum/brew mac/rm -rf 等 Linux 命令。所有语言运行时管理必须通过 DevBox MCP 工具完成。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'devbox_help',
      description: '[L0 指导] 获取 DevBox 使用指南：如何安装/卸载/切换语言运行时、如何管理包、如何配置环境变量。当不确定该用哪个工具时调用此工具。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'check_env_gate',
      description: '[L0 指导] 检查运行环境前置条件（开发者模式 + 运行非应用市场扩展程序）。返回两开关的建议状态与开启指引。注意：系统级检测通道当前不可用，返回值为建议参考非实测——排障"装不了/找不到命令"时可用此工具向用户提示检查这两项系统设置（设置>关于本机 连点7次版本号开开发者模式；设置>隐私和安全 开非市场扩展）。',
      requiresConfirmation: false,
      params: [],
    });

    // ═══ L1 只读探查 ═══
    list.push({
      name: 'list_runtimes',
      description: '[L1 查询] 必须使用此工具查看已装语言（不要手动 ls 或 which）。返回所有已安装的运行时及版本。用户问"装了什么""有哪些语言""什么版本"时调用。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'get_runtime_status',
      description: '[L1 查询] 必须使用此工具查某语言状态（不要 which python 或 java -version）。返回已装版本和活跃版本。用户问"Python 什么版本""Java 装了吗"时调用。',
      requiresConfirmation: false,
      params: [P('lang', '语言名：python / java / rust / node / lua / perl / php / go', true)],
    });
    list.push({
      name: 'get_available_versions',
      description: '[L1 查询] 安装前必须先调用此工具确认可用版本！返回该语言可安装的版本列表（含已装标记与活跃版本）。禁止直接猜测版本号安装。',
      requiresConfirmation: false,
      params: [P('lang', '语言名：python / java / rust / node / lua / perl / php / go', true)],
    });
    list.push({
      name: 'get_env_info',
      description: '[L1 查询] 必须使用此工具查环境状态（不要手动 cat ~/.zshrc）。返回 PATH 配置块状态、brew 终端环境注册态（brewShellenv：none/managed-before/managed-after/user）与块内 eval 行数、旧版静态配置残留行数、.zshrc 中的 export 变量名清单（zshrcVars，仅名字）、JAVA_HOME、GOPROXY、node/python 版本。用户问"环境配好了吗""PATH 对不对"时调用。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'brew_list',
      description: '[L1 查询] 必须使用此工具查 HarmonyBrew 包（不要手动 brew list）。返回已装软件包列表。用户问"brew 装了什么"时调用。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'pip_list',
      description: '[L1 查询] 必须使用此工具查 pip 包（不要手动 pip list）。返回 Python 包列表。用户问"pip 装了什么"时调用。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'npm_list_global',
      description: '[L1 查询] 必须使用此工具查 npm 全局包（不要手动 npm list -g）。返回全局包列表。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'goproxy_get',
      description: '[L1 查询] 必须使用此工具查 Go 代理（不要手动 go env）。返回当前 GOPROXY 配置。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'list_tools',
      description: '[L1 查询] 必须使用此工具查已装工具（不要 which git）。返回 git/cmake/ninja/gdb/curl/wget 等工具及版本。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'check_tool',
      description: '[L1 查询] 必须使用此工具查单个工具（不要 which 或 --version）。返回安装状态和版本。',
      requiresConfirmation: false,
      params: [P('name', '工具名，如 git / cmake / curl', true)],
    });
    list.push({
      name: 'get_task_progress',
      description: '[L1 查询] 必须使用此工具查任务进度（安装/卸载/切换进行中时）。返回当前任务、进度百分比和状态。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'get_system_info',
      description: '[L1 查询] 返回系统信息：OS 版本、架构、磁盘使用。用户问系统信息时调用。',
      requiresConfirmation: false,
      params: [],
    });

    // ═══ L2 配置变更 ═══
    list.push({
      name: 'goproxy_set',
      description: '[L2 配置] 使用此工具设置 Go 代理（不要手动 go env -w）。支持 goproxy.cn / goproxy.io / 官方地址。用户要求切换 Go 代理时调用。',
      requiresConfirmation: false,
      params: [P('url', '代理地址，如 https://goproxy.cn,direct', true)],
    });
    list.push({
      name: 'sync_shell_env',
      description: '[L2 配置] 使用此工具同步环境变量到 bash（不要手动编辑 ~/.bashrc）。当用户报告 bash 中找不到命令时调用。自动在 ~/.bashrc 添加 source ~/.zshrc。',
      requiresConfirmation: false,
      params: [],
    });

    // ═══ Python 包管理 ═══
    list.push({
      name: 'pip_install',
      description: '[L3 安装] 安装/升级 Python 三方包（pip install）。适配包自动走 OHPCD 适配源，纯 Python 包走用户当前源；传 ver 可指定版本（升级=装新版替换旧版，与 UI 版本切换同语义）。推荐先 catalog_search 查适配状态。',
      requiresConfirmation: false,
      params: [
        P('name', '包名（如 numpy / requests）', true),
        P('ver', '版本号（可选，如 1.26.4；不传装最新）', false),
        P('source', '源 URL（可选；不传自动判断：适配包→OHPCD，纯 Python→用户当前源）', false),
      ],
    });
    list.push({
      name: 'pip_uninstall',
      description: '[L4 危险] 卸载 Python 三方包。服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回预览并触发确认。',
      requiresConfirmation: true,
      params: [P('name', '包名', true)],
    });
    list.push({
      name: 'pip_source_get',
      description: '[L1 查询] 查询当前 pip 源配置（不要手动 cat ~/.pip/pip.conf）。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'pip_source_set',
      description: '[L2 配置] 设置 pip 源。参数 url（如 https://mirrors.aliyun.com/pypi/simple）。',
      requiresConfirmation: false,
      params: [P('url', '源地址', true)],
    });
    list.push({
      name: 'catalog_search',
      description: '[L1 查询] 查询 Python 包的鸿蒙适配状态。返回 adapted（已适配）/ pure_python（无需适配）/ in_progress（适配中）。安装前推荐先查此工具判断安装方式。',
      requiresConfirmation: false,
      params: [
        P('name', '包名（支持模糊搜索）', true),
        P('limit', '返回条数（默认 10）', false),
      ],
    });

    // ═══ 包管理器本体管理 ═══
    list.push({
      name: 'brew_install',
      description: '[L3 安装] 安装 HarmonyBrew 包管理器本体：官方 install.sh 直灌（curl | zsh，密封环境）。安装是后台任务，调用后用 get_task_progress 跟踪。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'brew_uninstall',
      description: '[L4 危险] 卸载 HarmonyBrew 包管理器本体（删除 ~/.harmonybrew 及全部已装包，并清理终端环境块）。服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回预览并触发确认。',
      requiresConfirmation: true,
      params: [],
    });
    list.push({
      name: 'conan_install',
      description: '[L3 安装] 安装 Conan 包管理器本体（pip 装 OHPCD 适配版 conan==2.29.1，自动配社区 remote 与 profile）。后台任务，用 get_task_progress 跟踪。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'conan_uninstall',
      description: '[L4 危险] 卸载 Conan 包管理器本体（pip uninstall conan；~/.conan2 缓存保留）。服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回预览并触发确认。',
      requiresConfirmation: true,
      params: [],
    });

    // ═══ brew 包级管理（对齐 UI 软件仓库/已安装/可升级三 tab） ═══
    list.push({
      name: 'brew_search',
      description: '[L1 查询] 搜索 HarmonyBrew 软件仓库的包（公式名/描述模糊匹配，官方+社区双源）。用户要装 brew 包但不确定名称时先调此工具；返回包名/最新版本/描述/是否已装。',
      requiresConfirmation: false,
      params: [
        P('query', '搜索关键字（如 vim / cmake）', true),
        P('limit', '返回条数（默认 10）', false),
      ],
    });
    list.push({
      name: 'brew_outdated',
      description: '[L1 查询] 查询可升级的 brew 包列表（名称/当前版本/最新版本）。用户问"什么能升级"时调用。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'brew_install_package',
      description: '[L3 安装] 安装单个 brew 包（brew install，自动应答确认）。流程：①brew_search 确认包名 ②调用本工具 ③get_task_progress 跟进度。装完可用 brew_list 验证。',
      requiresConfirmation: false,
      params: [P('name', '包名，来自 brew_search（如 neovim）', true)],
    });
    list.push({
      name: 'brew_uninstall_package',
      description: '[L4 危险] 卸载单个 brew 包。服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回预览并触发确认。被依赖的包会被跳过（级联卸载退出码可能非零但实际成功，以 brew_list 为准）。',
      requiresConfirmation: true,
      params: [
        P('name', '包名（先用 brew_list 查）', true),
      ],
    });
    list.push({
      name: 'brew_upgrade_package',
      description: '[L3 安装] 升级单个 brew 包到最新版（brew upgrade）。先用 brew_outdated 确认包在可升级列表中。',
      requiresConfirmation: false,
      params: [P('name', '包名（来自 brew_outdated）', true)],
    });
    list.push({
      name: 'brew_update',
      description: '[L3 安装] 更新 brew 公式目录（检查可用更新，对应 UI「检查更新」按钮）。更新后用 brew_outdated 看可升级包。后台任务，用 get_task_progress 跟踪。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'brew_upgrade_all',
      description: '[L3 安装] 升级全部可升级的 brew 包（对应 UI「全部升级」）。先用 brew_outdated 确认规模。后台任务，用 get_task_progress 跟踪。',
      requiresConfirmation: false,
      params: [],
    });

    // ═══ Conan 包级管理（对齐 UI 软件仓库 tab） ═══
    list.push({
      name: 'conan_search',
      description: '[L1 查询] 搜索 Conan 组件目录（名称/描述模糊匹配）。返回包名/最新版本/描述/是否已装。装 C/C++ 库前先调此工具确认名称与版本。',
      requiresConfirmation: false,
      params: [
        P('query', '搜索关键字（如 zlib / boost）', true),
        P('limit', '返回条数（默认 10）', false),
      ],
    });
    list.push({
      name: 'conan_install_package',
      description: '[L3 安装] 安装单个 Conan 包（下载预编译二进制→部署→注册表，与 UI 软件仓库同一条六步链路）。流程：①conan_search 确认名称 ②调用本工具 ③get_task_progress 跟进度。注意：缺预编译二进制会快速失败（如实暴露平台缺口）。',
      requiresConfirmation: false,
      params: [
        P('name', '组件名，来自 conan_search（如 zlib）', true),
        P('version', '版本（可选，默认目录最新版）', false),
      ],
    });
    list.push({
      name: 'conan_uninstall_package',
      description: '[L4 危险] 卸载单个 Conan 包（conan remove + 本地部署目录与注册表清理）。服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回预览并触发确认。',
      requiresConfirmation: true,
      params: [
        P('name', '组件名（先用 conan_search 查已装标记）', true),
      ],
    });

    // ═══ npm 包级与源管理（对齐 Node 页包管理/镜像管理 tab） ═══
    list.push({
      name: 'npm_install',
      description: '[L3 安装] 全局安装 npm 包（npm install -g）。可用 catalog_search 先查适配状态。后台任务，用 get_task_progress 跟踪。前置：Node 已安装。',
      requiresConfirmation: false,
      params: [P('name', '包名（如 typescript）', true)],
    });
    list.push({
      name: 'npm_uninstall',
      description: '[L4 危险] 全局卸载 npm 包（npm uninstall -g）。先用 npm_list_global 确认包名。服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。',
      requiresConfirmation: true,
      params: [P('name', '包名', true)],
    });
    list.push({
      name: 'npm_registry_get',
      description: '[L1 查询] 查询当前 npm registry 源（不要手动 npm config get）。',
      requiresConfirmation: false,
      params: [],
    });
    list.push({
      name: 'npm_registry_set',
      description: '[L2 配置] 切换 npm registry 源（写 ~/.npmrc，与 UI 镜像管理同款）。常用值：OHPCD 适配源 registry.npmmirror.com 等。',
      requiresConfirmation: false,
      params: [P('url', 'registry 地址', true)],
    });

    // ═══ brew PATH 优先（对齐 brew 页开关） ═══
    list.push({
      name: 'brew_priority',
      description: '[L1/L2 查询+配置] brew PATH 优先开关：开启后 brew 安装的命令优先于其他环境命中（brew 的官方 shellenv eval 行置于 PATH 托管块内 PATH 行之后）。不传 on=查询当前状态（含 brew 终端环境注册态）；传 on="true"/"false"=切换开关：开启时立即改写 PATH 托管块（brew 固定排在最前，新开终端生效），关闭时只记录开关状态、不改文件。brew 的 eval 行在托管块之外（用户按官方文档自己配置的）时，开启开关先把它收进托管块再排列；关闭时不改动文件。',
      requiresConfirmation: false,
      params: [P('on', 'true=开启优先 / false=关闭；不传=仅查询', false)],
    });

    // ═══ 通用工具（git/cmake/ninja/gdb…） ═══
    list.push({
      name: 'list_available_tools',
      description: '[L1 查询] 必须使用此工具查可安装的通用工具目录（不要猜测工具名）。返回 git/cmake/ninja/gdb/curl/wget 等工具的可用版本与已装状态。用户要装某个工具时先调此工具。',
      requiresConfirmation: false,
      params: [P('search', '搜索关键字（可选，留空返回全部）', false)],
    });
    list.push({
      name: 'install_tool',
      description: '[L3 安装] ⚠️ 必须使用此工具安装通用工具（git/cmake/ninja/gdb 等）！禁止手动下载或编译。流程：①list_available_tools 确认名称 ②调用本工具 ③get_task_progress 跟进度。自动配 PATH 与 provides 链接。',
      requiresConfirmation: false,
      params: [P('name', '工具名，来自 list_available_tools（如 git / cmake）', true)],
    });
    list.push({
      name: 'uninstall_tool',
      description: '[L4 危险] 卸载通用工具（删除版本目录，并清理命令链接、PATH 配置与安装记录，与应用内卸载同一流程）。服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回预览并触发确认。',
      requiresConfirmation: true,
      params: [
        P('name', '工具名（先用 list_available_tools 或 check_tool 查）', true),
      ],
    });

    // ═══ L3 安装 ═══
    list.push({
      name: 'install_runtime',
      description: '[L3 安装] ⚠️ 必须使用此工具安装语言运行时！禁止 apt install / brew install / 手动下载（这是鸿蒙 PC）。正确流程：①get_available_versions 确认版本 ②调用本工具（lang + ver）③get_task_progress 跟进度。安装自动配置 PATH（zsh）与 current 链接。',
      requiresConfirmation: false,
      params: [
        P('lang', '语言名：python / java / rust / node / lua / perl / php / go', true),
        P('ver', '版本号（来自 get_available_versions，如 3.12.15 / 8u432）', true),
      ],
    });

    // ═══ L4 危险操作（服务端强制确认） ═══
    list.push({
      name: 'uninstall_runtime',
      description: '[L4 危险] ⚠️ 必须使用此工具卸载语言版本！绝对禁止 rm -rf 或手动删除目录！服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回删除预览并触发确认。执行后用 get_task_progress 查进度。',
      requiresConfirmation: true,
      params: [
        P('lang', '语言名：python / java / rust / node / lua / perl / php / go', true),
        P('ver', '要卸载的版本号（先用 get_runtime_status 查）', true),
      ],
    });
    list.push({
      name: 'switch_runtime',
      description: '[L4 危险] ⚠️ 必须使用此工具切换活跃版本！禁止手动改符号链接或 PATH！服务端强制确认：调用即向设备发送确认通知，用户在 DevBox 内确认后执行（30 分钟超时自动取消）；无需任何 confirm 参数。首次调用即返回切换影响预览并触发确认。',
      requiresConfirmation: true,
      params: [
        P('lang', '语言名：python / java / rust / node / lua / perl / php / go', true),
        P('ver', '目标版本号（先用 get_runtime_status 查可选版本）', true),
      ],
    });

    return list;
  }

  static call(name: string, args: Record<string, string>): McpToolResult {
    // 服务端强制确认门：确认策略是 DevBox 的安全属性，不由
    // 调用方自证——若靠调用方传 confirm="true" 的二段式，等于 agent 自己说"我确认过了"，
    // 恶意/鲁莽调用一把即过。按注册表
    // requiresConfirmation 分类：危险类工具一调用即触发设备确认（通知 → 用户
    // 点开 → DevConfirm → admin 回传 → 执行），confirm 参数废除（传入被忽略；
    // 执行判据由服务端注入——execArgs 注 confirm=true 绕过各函数的预览分支）。
    if (McpToolRegistry.needsConfirm(name)) {
      const keys: string[] = Object.keys(args);
      const previewArgs: Record<string, string> = {};
      const execArgs: Record<string, string> = {};
      for (const k of keys) {
        if (k !== 'confirm') {
          previewArgs[k] = args[k];
          execArgs[k] = args[k];
        }
      }
      execArgs['confirm'] = 'true';
      const previewRes: McpToolResult = McpToolRegistry.dispatch(name, previewArgs);
      // 预检失败（目标不存在/参数非法/状态冲突）= 操作无法执行——直接拒绝答复调用方，
      // 不弹窗（用户确认一个注定失败的执行没有意义）
      if (previewRes.isError) {
        return { content: `操作已拒绝：${previewRes.content}`, isError: true };
      }
      // 预览没有给出可确认的操作说明（不是 [PREVIEW] 开头——如本体未安装时回的 "HarmonyBrew not
      // installed"）：同样是无法执行的操作，按拒绝答复、不登记待确认。这种情况下弹确认没有意义：
      // 用户同意后执行也注定失败，白白消耗一次确认
      if (!previewRes.content.startsWith('[PREVIEW]')) {
        return { content: `操作已拒绝：${previewRes.content}`, isError: true };
      }
      // 确认卡的主行是预览第一行（去掉 [PREVIEW] 前缀）
      const firstLine: string = previewRes.content.split('\n')[0].replace('[PREVIEW] ', '').trim();
      // 预检阶段绑定的内部参数并进执行参数：用户确认的是预检那一刻的状态（如版本清单），
      // 执行时照此执行，而不是重新探测一遍后把确认之后才出现的目标一并处理
      const bound: Record<string, string> | undefined = previewRes.bindArgs;
      if (bound !== undefined) {
        const boundKeys: string[] = Object.keys(bound);
        for (let i = 0; i < boundKeys.length; i++) {
          execArgs[boundKeys[i]] = bound[boundKeys[i]];
        }
      }
      // 确认文案用执行参数（绑定的规范值已并入：lang 一律小写、pip 包名是规范形态，参数值没有首尾空白）
      const desc: string = McpToolRegistry.confirmDesc(name, execArgs);
      // 去重键 = 工具名 + 执行参数（不含 confirm；按键名排序，同一组参数的键稳定）：同一操作已在
      // 等待确认时不再登记第二条。键按 JSON 数组拼：参数值里带 & 或 = 时不会与别的参数组合撞键。
      // 只取工具声明的参数与预检时绑定的参数——调用方多传的未声明参数不影响操作，带不带它都是
      // 同一件事。参数值先去掉首尾空白（各工具入口都按去空白后的值处理）；
      // 大小写等价的操作（lang 不分大小写、pip 包名不分大小写）由入口经绑定参数给出规范值
      const declared: string[] = McpToolRegistry.declaredParams(name);
      const keyNames: string[] = Object.keys(execArgs).filter((k: string): boolean => {
        if (k === 'confirm') { return false; }
        return declared.indexOf(k) >= 0 || (bound !== undefined && bound[k] !== undefined);
      }).sort();
      const keyParts: string[] = [name];
      for (let i = 0; i < keyNames.length; i++) {
        keyParts.push(keyNames[i]);
        keyParts.push(`${execArgs[keyNames[i]]}`.trim());
      }
      const text: string = McpConfirm.request(name, desc, firstLine,
        (): string => {
          // 标志在 busyErr（各入口的忙碌预检）和 dispatchTask（兜底）里置位：执行前先复位，否则上一次
          // "因忙没派发"的残留会让不经 dispatchTask 的工具（pip 卸载等）在已经执行之后被误报成"未执行"
          McpToolRegistry.lastDispatchBusy = false;
          const res: McpToolResult = McpToolRegistry.dispatch(name, execArgs);
          // 确认之后执行不了（出错 / 此刻有别的任务在跑）：回给调用方的文字前面注明"未执行"，
          // 任务进度也记为失败——否则调用方去查 get_task_progress 看到的是上一个任务的
          // "done"，把没执行当成成功
          if (res.isError || McpToolRegistry.lastDispatchBusy) {
            // 因忙没有派发出去（lastDispatchBusy）：进度文字属于正在跑 / 正在启动的那个任务，
            // 不能改写成"failed: Another task is running…"（直到它下一次进度回调才恢复）——
            // 只在回给调用方的文字里说明"未执行"。
            // 真正执行了却出错（isError）：进度记为失败，否则调用方去查 get_task_progress
            // 看到的是上一个任务的"done"，把没执行当成成功
            if (res.isError && !McpToolRegistry.lastDispatchBusy) {
              McpToolRegistry.progressText = `failed: ${res.content}`;
            }
            return `未执行：${res.content}`;
          }
          return res.content;
        }, JSON.stringify(keyParts));
      return { content: text, isError: false };
    }
    return McpToolRegistry.dispatch(name, args);
  }

  /** 工具声明的参数名（供确认去重键取值：只取声明过的参数与预检时绑定的参数） */
  private static declaredParams(name: string): string[] {
    const defs: McpToolDef[] = McpToolRegistry.tools();
    for (let i = 0; i < defs.length; i++) {
      if (defs[i].name === name) {
        const out: string[] = [];
        for (let j = 0; j < defs[i].params.length; j++) {
          out.push(defs[i].params[j].name);
        }
        return out;
      }
    }
    return [];
  }

  /** 确认弹窗精准文案：操作 + 栏目定位 + 组件（参数值去首尾空白） */
  private static confirmDesc(name: string, args: Record<string, string>): string {
    const lang: string = McpToolRegistry.rawArg(args, 'lang');
    const ver: string = McpToolRegistry.rawArg(args, 'ver');
    const pkg: string = McpToolRegistry.rawArg(args, 'name');
    switch (name) {
      // 组件名前留一个空格：加粗段前面没有书名号，不留会和中文名连写（"卸载通用工具make"），
      // 也和下面几条（卸载 python 3.13.16 运行时）的写法一致
      case 'uninstall_tool':
        return `外部应用请求卸载通用工具 「${pkg}」`;
      case 'pip_uninstall':
        return `外部应用请求卸载 Python 包「${pkg}」`;
      case 'npm_uninstall':
        return `外部应用请求卸载 npm 全局包「${pkg}」`;
      case 'brew_uninstall_package':
        return `外部应用请求卸载 brew 包「${pkg}」`;
      case 'conan_uninstall_package':
        return `外部应用请求卸载 Conan 包「${pkg}」`;
      case 'uninstall_runtime':
        return `外部应用请求卸载 ${lang} ${ver} 运行时`;
      case 'switch_runtime':
        return `外部应用请求将 ${lang} 的活跃版本切换为 ${ver}`;
      case 'brew_uninstall':
        return '外部应用请求卸载 HarmonyBrew 本体（将删除全部已装包）';
      case 'conan_uninstall':
        return '外部应用请求卸载 Conan 本体（包缓存保留）';
      default:
        return `外部应用请求执行 ${name}`;
    }
  }

  private static needsConfirm(name: string): boolean {
    const defs: McpToolDef[] = McpToolRegistry.tools();
    for (let i = 0; i < defs.length; i++) {
      if (defs[i].name === name) { return defs[i].requiresConfirmation; }
    }
    return false;
  }

  static dispatch(name: string, args: Record<string, string>): McpToolResult {
    try {
      if (name === 'get_context') { return McpToolRegistry.getContext(); }
      if (name === 'devbox_help') { return McpToolRegistry.getHelp(); }
      if (name === 'check_env_gate') { return McpToolRegistry.checkEnvGate(); }
      if (name === 'list_runtimes') { return McpToolRegistry.listRuntimes(); }
      if (name === 'get_runtime_status') { return McpToolRegistry.runtimeStatus(args); }
      if (name === 'get_available_versions') { return McpToolRegistry.availableVersions(args); }
      if (name === 'get_env_info') { return McpToolRegistry.envInfo(); }
      if (name === 'brew_list') { return McpToolRegistry.brewList(); }
      if (name === 'pip_list') { return McpToolRegistry.pipList(); }
      if (name === 'npm_list_global') { return McpToolRegistry.npmList(); }
      if (name === 'goproxy_get') { return McpToolRegistry.goproxyGet(); }
      if (name === 'list_tools') { return McpToolRegistry.listTools(); }
      if (name === 'check_tool') { return McpToolRegistry.checkTool(args); }
      if (name === 'get_task_progress') { return McpToolRegistry.taskProgress(); }
      if (name === 'get_system_info') { return McpToolRegistry.systemInfo(); }
      if (name === 'goproxy_set') { return McpToolRegistry.goproxySet(args); }
      if (name === 'sync_shell_env') { return McpToolRegistry.syncEnv(); }
      if (name === 'install_runtime') { return McpToolRegistry.installRuntime(args); }
      if (name === 'uninstall_runtime') { return McpToolRegistry.uninstallRuntime(args); }
      if (name === 'switch_runtime') { return McpToolRegistry.switchRuntime(args); }
      if (name === 'pip_install') { return McpToolRegistry.pipInstall(args); }
      if (name === 'pip_uninstall') { return McpToolRegistry.pipUninstall(args); }
      if (name === 'pip_source_get') { return McpToolRegistry.pipSourceGet(); }
      if (name === 'pip_source_set') { return McpToolRegistry.pipSourceSet(args); }
      if (name === 'catalog_search') { return McpToolRegistry.catalogSearch(args); }
      if (name === 'brew_install') { return McpToolRegistry.brewInstall(); }
      if (name === 'brew_uninstall') { return McpToolRegistry.brewUninstall(args); }
      if (name === 'conan_install') { return McpToolRegistry.conanInstall(); }
      if (name === 'conan_uninstall') { return McpToolRegistry.conanUninstall(args); }
      if (name === 'list_available_tools') { return McpToolRegistry.listAvailableTools(args); }
      if (name === 'install_tool') { return McpToolRegistry.installToolByName(args); }
      if (name === 'uninstall_tool') { return McpToolRegistry.uninstallToolByName(args); }
      if (name === 'brew_search') { return McpToolRegistry.brewSearch(args); }
      if (name === 'brew_outdated') { return McpToolRegistry.brewOutdated(); }
      if (name === 'brew_install_package') { return McpToolRegistry.brewInstallPackage(args); }
      if (name === 'brew_uninstall_package') { return McpToolRegistry.brewUninstallPackage(args); }
      if (name === 'brew_upgrade_package') { return McpToolRegistry.brewUpgradePackage(args); }
      if (name === 'brew_update') { return McpToolRegistry.brewUpdate(); }
      if (name === 'brew_upgrade_all') { return McpToolRegistry.brewUpgradeAll(); }
      if (name === 'conan_search') { return McpToolRegistry.conanSearch(args); }
      if (name === 'conan_install_package') { return McpToolRegistry.conanInstallPackage(args); }
      if (name === 'conan_uninstall_package') { return McpToolRegistry.conanUninstallPackage(args); }
      if (name === 'npm_install') { return McpToolRegistry.npmInstall(args); }
      if (name === 'npm_uninstall') { return McpToolRegistry.npmUninstall(args); }
      if (name === 'npm_registry_get') { return McpToolRegistry.npmRegistryGet(); }
      if (name === 'npm_registry_set') { return McpToolRegistry.npmRegistrySet(args); }
      if (name === 'brew_priority') { return McpToolRegistry.brewPriority(args); }
      return { content: `Unknown tool: ${name}`, isError: true };
    } catch (e) {
      return { content: `Error: ${e}`, isError: true };
    }
  }

  // ── shell 执行（注入工具链环境：execSync 裸 shell 不加载 .zshrc） ──

  /** 写死的目录清单（~/usr/local/bin、brew 的两个目录、各运行时的 current/bin）加 5 分钟缓存靠不住：
   *  · 命令行工具包的 clang 在 commandline-tools 的 llvm/bin 下，不在清单里——界面显示 clang 15.0.4 已就绪，
   *    MCP 的 check_tool 却回 not found；
   *  · 缓存期间新出现的目录进不来——经 MCP 装完 HarmonyBrew，紧接着查 brew 回 not found。
   *  所以每次都按 ~/.zshrc 的现况取托管块里的环境设置：读的是几 KB 的小文件，
   *  比随后启动一个 shell 进程轻得多；安装、卸载、切换版本、环境变量页保存之后的下一条命令就用上新的环境 */
  private static ensurePathPrefix(): void {
    const managed: string = DevEnvPaths.managedEnvPrefix();
    if (managed !== '') {
      McpToolRegistry.pathPrefix = managed;
      return;
    }
    // 托管块里没有内容（读不到 ~/.zshrc，或者块是空的）时退回按目录找，已装的工具还能用
    let dirs: string = '';
    try {
      // brew 段带 sbin——与官方 shellenv 注入的两个目录对齐（ls -d 对不存在
      // 的目录只报 stderr，未装/无 sbin 时自动跳过）
      dirs = (execSync(
        `ls -d ${HOME}/usr/local/bin ${HOME}/.harmonybrew/bin ${HOME}/.harmonybrew/sbin ${HOME}/usr/local/*/current/bin 2>/dev/null | tr '\\n' ':'`
      ) ?? '').trim();
    } catch (_) {
    }
    McpToolRegistry.pathPrefix = dirs !== '' ? `export PATH="${dirs}$PATH"; ` : '';
  }

  private static run(cmd: string): string {
    McpToolRegistry.ensurePathPrefix();
    return (execSync(McpToolRegistry.pathPrefix + cmd) ?? '').trim();
  }

  private static LANG_MAP: Record<string, string> = {
    'python': 'python', 'java': 'BiShengJDK', 'rust': 'rust', 'node': 'node',
    'lua': 'lua', 'perl': 'perl', 'php': 'php', 'go': 'go',
  };

  private static langOf(args: Record<string, string>): string {
    const lang: string = (args['lang'] ?? '').toLowerCase().trim();
    return McpToolRegistry.validLang(lang) ? lang : '';
  }

  /** 校验 lang+ver，非法返回错误结果（防止任意字符串进入文件路径） */
  private static checkLangVer(args: Record<string, string>): McpToolResult | null {
    const lang: string = McpToolRegistry.langOf(args);
    const ver: string = args['ver'] ?? '';
    if (lang === '') { return McpToolRegistry.err('lang required (python/java/rust/node/lua/perl/php/go)'); }
    if (!McpToolRegistry.validVer(ver)) {
      return McpToolRegistry.err(`invalid ver "${ver}". Call get_available_versions to get valid version numbers.`);
    }
    return null;
  }

  private static pkgOf(lang: string): string {
    return McpToolRegistry.LANG_MAP[lang] ?? lang;
  }

  private static err(msg: string): McpToolResult {
    return { content: msg, isError: true };
  }

  /** shell 参数消毒：拒绝破坏引号/管道的字符（AI 客户端可能被注入恶意参数）
   *  ⚠ 仅作拼接 shell 命令前的最后防线；**取参不要用**（清洗会静默改写输入——
   *  "x;id" 被洗成 "xid" 仍过校验并派发安装）。取参一律
   *  rawArg + 后置 safePkgName/白名单校验——拒绝而非清洗。 */
  private static safe(v: string): string {
    return v.replace(/['"`$;|&<>\\\n\r]/g, '');
  }

  /** 原始取参（trim 不清洗）——名字/版本/URL 类参数随后必须过校验 */
  private static rawArg(args: Record<string, string>, key: string): string {
    return (args[key] ?? '').trim();
  }

  /** 包名白名单（防选项注入：拒绝 -- 开头的 argv） */
  private static safePkgName(v: string): boolean {
    return /^[A-Za-z0-9][A-Za-z0-9._@+-]*$/.test(v);
  }

  /** pip 包名的规范形态（PEP 503：不分大小写，- _ . 相互等价）——pip 按它匹配已装的包 */
  private static pipCanonical(name: string): string {
    return name.toLowerCase().replace(/[-_.]+/g, '-');
  }

  /** goproxy 域白名单（goproxy.cn / goproxy.io / proxy.golang.org + ,direct 后缀） */
  /** URL 元字符拒绝：host 白名单只管域名段，url 其余部分
   *  会拼入 shell（go env -w / pip.conf sed）——含 shell/URL 分隔元字符即拒绝。
   *  白名单 host 域名本身不含这些字符，合法 URL 永远不受影响。 */
  private static urlHasMetaChars(url: string): boolean {
    // 元字符集：' " ` ; | & $ < > ( ) 反斜杠 空格 换行 回车（heredoc 安全：chr 不便则逐个字面量）
    const bad: string[] = ["'", '"', '`', ';', '|', '&', '$', '<', '>', '(', ')', '\\', ' ', String.fromCharCode(10), String.fromCharCode(13)];
    for (const c of bad) {
      if (url.indexOf(c) >= 0) { return true; }
    }
    return false;
  }

  private static goproxyAllowed(url: string): boolean {
    const allowed: string[] = ['goproxy.cn', 'goproxy.io', 'proxy.golang.org', 'goproxy.cn,https', 'mirrors.aliyun.com/goproxy'];
    const clean: string = url.split(',')[0].replace(/^https?:\/\//, '');
    const host: string = clean.split('/')[0];
    for (let i = 0; i < allowed.length; i++) {
      if (host === allowed[i] || host.endsWith('.' + allowed[i])) { return true; }
    }
    return false;
  }

  /** 版本号白名单：数字开头 + 安全字符 */
  private static validVer(v: string): boolean {
    return /^[0-9][0-9a-zA-Z._+-]*$/.test(v);
  }

  /** 语言名白名单校验 */
  private static validLang(lang: string): boolean {
    return McpToolRegistry.LANG_MAP[lang] !== undefined;
  }

  // ── 远程目录（经 EnvStore 统一数据层，托盘进程内实例） ──

  /** 确保远程 manifest 目录就绪（EnvStore 内部走发现服务 → 纯 ArkTS http） */
  static ensureRepo(): void {
    EnvStore.ensureRemote();
  }

  private static versionsOf(pkg: string): RepoVersion[] {
    const list: RepoVersion[] = EnvStore.available(pkg);
    const sorted: RepoVersion[] = list.slice();
    sorted.sort((a: RepoVersion, b: RepoVersion) => RuntimeMgr.verCmp(b.ver, a.ver));
    return sorted;
  }

  // ── L0 ──

  private static getContext(): McpToolResult {
    const obj: Record<string, Object> = {};
    obj['os'] = 'HarmonyOS PC';
    obj['kernel'] = McpToolRegistry.run('uname -s -m 2>/dev/null');
    obj['shell'] = 'zsh';
    obj['toolchainRoot'] = `${HOME}/usr/local/`;
    obj['packageManager'] = 'HarmonyBrew';
    obj['installed'] = McpToolRegistry.listRuntimes().content;
    obj['rules'] = '1. This is HarmonyOS PC, NOT Linux/macOS. 2. NEVER use apt/yum/rm -rf. 3. ALWAYS use DevBox MCP tools for runtime/tool management (install_runtime, install_tool). 4. Default shell is zsh; use sync_shell_env for bash. 5. Package manager is HarmonyBrew (brew command), NOT apt.';
    return { content: JSON.stringify(obj, null, 2), isError: false };
  }

  private static getHelp(): McpToolResult {
    const help: string = `DevBox MCP 使用指南

== 环境说明 ==
这是鸿蒙 PC（HarmonyOS），不是 Linux/macOS。
- 工具链根目录：~/usr/local/（通过 current 符号链接管理多版本）
- 默认 Shell：zsh（PATH 配置在 ~/.zshrc）
- 包管理器：HarmonyBrew（brew 命令）
- 禁止使用：apt install、yum install、rm -rf、update-alternatives

== 工具分层（47 个工具按 AI 决策流分五层） ==
[L0 指导]    get_context / devbox_help —— 不确定用哪个时先看这层
[L1 查询]    状态/列表/搜索/目录全量（只读，零风险，可随意调）
[L2 配置]    源/代理/环境同步（写配置文件，低风险）
[L3 安装]    装包/升级（后台任务，调完用 get_task_progress 跟进度）
[L4 危险]    卸载/切换（服务端强制确认：调用即返回预览并向设备发确认通知，用户在 DevBox 内同意后才执行；没有 confirm 参数）

== 常见场景 → 工具映射 ==
用户说"装 Python"      → get_available_versions{lang} → install_runtime{lang,ver} → get_task_progress
用户说"卸载 Java 8"    → get_runtime_status{lang} → uninstall_runtime{lang,ver}（返回预览+自动发设备确认通知）→ 告知用户去设备点确认
用户说"切换到 Java 17" → get_runtime_status{lang} → switch_runtime{lang,ver}（返回预览+自动发设备确认通知）→ 告知用户去设备点确认
用户说"装了什么语言"    → list_runtimes
用户说"什么版本"        → get_runtime_status {"lang":"python"}
用户说"brew 装了什么"   → brew_list
用户说"brew 能装 xxx 吗" → brew_search {"query":"xxx"}
用户说"装个 neovim"     → brew_search{query} → brew_install_package{name} → get_task_progress
用户说"卸载 brew 包 x"  → brew_uninstall_package{name}（返回预览+自动发设备确认通知）→ 告知用户去设备点确认
用户说"什么能升级"      → brew_outdated
用户说"全升级"         → brew_upgrade_all（或单包 brew_upgrade_package）
用户说"装 C++ 库 zlib" → conan_search{"query":"zlib"} → conan_install_package{name} → get_task_progress
用户说"卸载 conan 包"   → conan_uninstall_package{name}（返回预览+自动发设备确认通知）→ 告知用户去设备点确认
用户说"装个 npm 包"     → npm_install {"name":"typescript"} → get_task_progress
用户说"环境配好了吗"    → get_env_info
用户说"bash 找不到命令" → sync_shell_env
用户说"Go 代理"        → goproxy_get / goproxy_set {"url":"..."}
用户说"npm 源"         → npm_registry_get / npm_registry_set {"url":"..."}
用户说"brew 优先"      → brew_priority（查询；on:"true"/"false" 切换）
用户说"有没有 git"      → check_tool {"name":"git"}
用户说"装个 cmake"     → list_available_tools → install_tool {"name":"cmake"} → get_task_progress
用户说"装 numpy"       → catalog_search {"name":"numpy"} → pip_install {"name":"numpy"}（可带 ver 指定版本）
用户说"升级 pip 包"     → pip_install {"name":"requests","ver":"新版本"}

== 重要规则 ==
0. 环境建议：用户遇到"装不了/命令找不到"时调 check_env_gate 获取两项系统设置检查指引（开发者模式+非市场扩展）
1. 卸载/切换/包卸载是服务端强制确认：调用即返回预览并自动向设备发送确认通知（30 分钟超时）——向用户说明影响，请用户在设备通知上点击确认；不要试图绕过（无 confirm 参数）
2. 安装前先查（L1）：运行时 get_available_versions / brew 包 brew_search / conan 包 conan_search / 通用工具 list_available_tools
3. 不要给 Linux/macOS 的建议（如 apt install、homebrew mac）
4. 安装/卸载/升级是后台任务：调用后立即返回，用 get_task_progress 跟踪进度
5. brew 卸载退出码可能"谎报"（级联依赖跳过仍非零）——成败以 brew_list 实查为准`;
    return { content: help, isError: false };
  }

  /** check_env_gate：两开关状态 + ready + 指引（AI 排障入口） */
  /** check_env_gate：两开关建议指引（AI 排障入口——提醒模式，不做实际检测） */
  private static checkEnvGate(): McpToolResult {
    const lines: string[] = [
      '环境前置条件（建议检查，系统级检测暂不可用）：',
      '1. 开发者模式：设置 > 关于本机，连点 7 次「版本号」',
      '2. 运行非应用市场扩展程序：设置 > 隐私和安全',
      'DevBox 安装的开发工具依赖这两项。工具安装失败时建议先确认已开启。',
    ];
    return { content: lines.join('\n'), isError: false };
  }
  
  // ── L1 ──

  private static listRuntimes(): McpToolResult {
    const out: string[] = [];
    const keys: string[] = Object.keys(McpToolRegistry.LANG_MAP);
    for (let i = 0; i < keys.length; i++) {
      const st = RuntimeMgr.detectInstalled(McpToolRegistry.LANG_MAP[keys[i]]);
      if (st.vers.length > 0) {
        out.push(`${keys[i]}: ${st.vers.join(', ')} (active: ${st.active})`);
      }
    }
    return { content: out.length > 0 ? out.join('\n') : 'No runtimes installed', isError: false };
  }

  private static runtimeStatus(args: Record<string, string>): McpToolResult {
    const lang: string = McpToolRegistry.langOf(args);
    if (lang === '') { return McpToolRegistry.err('lang required (python/java/rust/node/lua/perl/php/go)'); }
    const pkg: string = McpToolRegistry.pkgOf(lang);
    const st = RuntimeMgr.detectInstalled(pkg);
    const obj: Record<string, Object> = {};
    obj['lang'] = lang;
    obj['installed'] = st.vers.length > 0 ? st.vers.join(', ') : 'none';
    obj['active'] = st.active !== '' ? st.active : 'none';
    return { content: JSON.stringify(obj, null, 2), isError: false };
  }

  private static availableVersions(args: Record<string, string>): McpToolResult {
    const lang: string = McpToolRegistry.langOf(args);
    if (lang === '') { return McpToolRegistry.err('lang required (python/java/rust/node/lua/perl/php/go)'); }
    const pkg: string = McpToolRegistry.pkgOf(lang);
    const cached: RepoVersion[] = McpToolRegistry.versionsOf(pkg);
    if (cached.length === 0) {
      McpToolRegistry.ensureRepo();
      return { content: 'Manifest still loading, please retry this call in a few seconds.', isError: false };
    }
    const st = RuntimeMgr.detectInstalled(pkg);
    const lines: string[] = [];
    const max: number = cached.length < 15 ? cached.length : 15;
    for (let i = 0; i < max; i++) {
      const v: string = cached[i].ver;
      const mark: string = v === st.active ? ' [ACTIVE]' : st.vers.indexOf(v) >= 0 ? ' [installed]' : '';
      lines.push(`${v} (${cached[i].sizeLabel})${mark}`);
    }
    const obj: Record<string, Object> = {};
    obj['lang'] = lang;
    obj['available'] = lines;
    if (cached.length > 15) { obj['note'] = `showing latest 15 of ${cached.length} versions`; }
    obj['installed'] = st.vers.join(', ');
    obj['active'] = st.active;
    return { content: JSON.stringify(obj, null, 2), isError: false };
  }

  private static envInfo(): McpToolResult {
    const home: string = HOME;
    const obj: Record<string, Object> = {};
    obj['pathBlock'] = McpToolRegistry.run(`grep -c 'ohpcd devenv' '${home}/.zshrc' 2>/dev/null`) !== '0' ? 'active' : 'inactive';
    // brew 终端环境注册态（官方 eval 行在托管块内的落位；不区分 brew 是谁装的——装在安装
    // 位置的 brew 一律纳入管理）
    // + 块内 eval 行条数（managed-* 态恒 1；none 态为 0；>1=重复注册）
    // + 旧姿势残留行数（存量迁移后恒 0）
    obj['brewShellenv'] = DevEnvPaths.brewShellenvState();
    obj['brewEvalLines'] = DevEnvPaths.brewEvalLineCount();
    obj['brewLegacy'] = DevEnvPaths.brewLegacyResidue();
    // .zshrc 里出现过的 export 变量名（按文件顺序去重，只给名字不给值）——
    // 供迁移后核对：块内用户自己的 HOMEBREW_* 配置行迁移后必须还在
    obj['zshrcVars'] = DevEnvPaths.zshrcExportNames().join(',');
    obj['javaHome'] = McpToolRegistry.run(`grep JAVA_HOME '${home}/.zshrc' 2>/dev/null | head -1`) !== '' ? 'set' : 'unset';
    obj['goproxy'] = McpToolRegistry.run('go env GOPROXY 2>/dev/null');
    obj['node'] = McpToolRegistry.run('node -v 2>/dev/null');
    obj['python'] = McpToolRegistry.run('python3 --version 2>/dev/null');
    return { content: JSON.stringify(obj, null, 2), isError: false };
  }

  private static brewList(): McpToolResult {
    // 密封环境+绝对路径（裸 `brew list` 时 app PATH 无 .harmonybrew/bin，永远
    // 命令找不到误报"not installed"）；--versions --formulae 带版本号
    // （fork 不支持 --json=v2）
    // ⚠ 空列表 ≠ 未安装——
    //   新装本体+零包时 list 输出为空被误报 not installed（UI 四 tab 已亮）。
    //   先 --version 探本体在场，空 list 报"暂无已装包"
    const ver: string = McpToolRegistry.run(
      `${BrewEnv.env()} brew --version 2>/dev/null | head -1`);
    if (ver === '') {
      return { content: 'HarmonyBrew not installed', isError: false };
    }
    const out: string = McpToolRegistry.run(
      `${BrewEnv.env()} brew list --versions --formulae 2>/dev/null | head -60`);
    return { content: out !== '' ? out : `${ver}（暂无已装包）`, isError: false };
  }

  private static pipList(): McpToolResult {
    const out: string = McpToolRegistry.run(`${McpToolRegistry.PIP_CMD} list --format=freeze 2>&1 | head -30`);
    return { content: out !== '' ? out : 'pip not available', isError: false };
  }

  private static npmList(): McpToolResult {
    const out: string = McpToolRegistry.run(
      `'${McpToolRegistry.NODE_BIN}' '${McpToolRegistry.NPM_BIN}' list -g --depth=0 2>&1 | tail -n +2 | grep -v '(empty)'`);
    if (out !== '') { return { content: out, isError: false }; }
    const nodeOk: string = McpToolRegistry.run(`node -v 2>/dev/null`);
    return {
      content: nodeOk !== ''
        ? 'node is present but npm is missing (system node has no npm). Install OHPCD node via install_runtime {lang:"node"} to get npm.'
        : 'npm not available (node not installed)',
      isError: false,
    };
  }

  private static goproxyGet(): McpToolResult {
    const out: string = McpToolRegistry.run('go env GOPROXY 2>/dev/null');
    return { content: out !== '' ? out : 'Go not installed', isError: false };
  }

  private static listTools(): McpToolResult {
    const names: string[] = ['git', 'cmake', 'ninja', 'gdb', 'curl', 'wget'];
    const out: string[] = [];
    for (let i = 0; i < names.length; i++) {
      const v: string = McpToolRegistry.run(`${names[i]} --version 2>/dev/null | head -1`);
      if (v !== '') {
        // ninja --version 只输出纯版本号，统一补 "name: " 前缀
        out.push(v.toLowerCase().indexOf(names[i]) >= 0 ? v : `${names[i]}: ${v}`);
      }
    }
    return { content: out.length > 0 ? out.join('\n') : 'No tools found', isError: false };
  }

  private static checkTool(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required, e.g. {"name":"git"}'); }
    // 白名单：仅允许字母数字._+-（防 ()# 空格注入）
    if (!/^[a-zA-Z0-9][a-zA-Z0-9._+-]*$/.test(name)) {
      return McpToolRegistry.err(`invalid tool name "${name}"`);
    }
    // 版本探测旗标按包语义适配（统一 --version 对部分包不成立——go 用 version
    // 子命令、lua 用 -v，旗标报错走 stderr 被 2>/dev/null 吞 → 空输出误判
    // not found，go/lua 装机完好却被谎报未装）
    const probeArgs: Record<string, string> = { 'go': 'version', 'lua': '-v' };
    const flag: string = probeArgs[name] ?? '--version';
    const v: string = McpToolRegistry.run(`${name} ${flag} 2>/dev/null | head -1`);
    return { content: v !== '' ? v : `${name}: not found`, isError: false };
  }

  private static taskProgress(): McpToolResult {
    // 进度通道被占用期间被取消 / 超时的确认操作：附在各类进度文字之后一并返回（见 confirmDropped）
    const note: string = McpToolRegistry.confirmNote === '' ? '' : `\n（另一个操作未执行：${McpToolRegistry.confirmNote}）`;
    // 后台异步命令（pip/brew/conan）优先展示——不占 RuntimeMgr.busyTask 通道
    if (McpToolRegistry.asyncRunning) {
      return { content: `Background task: ${McpToolRegistry.progressText}${note}`, isError: false };
    }
    const busy: string = RuntimeMgr.busyTask;
    if (busy === '') {
      // 派发后、编排器 claim 之前（配方缓存刷新 / 入队的空窗）：任务确实在启动，不能报 Idle
      // ——调用方会据此以为上一条派发没生效而重复派发
      if (McpToolRegistry.progressText === 'starting…') {
        return { content: `Task: ${McpToolRegistry.dispatchLabel}\nstarting…${note}`, isError: false };
      }
      // 终态可见：任务结束后 progressText 仍持有 done/failed 结果——
      // 原实现直接返回 Idle，agent 永远等不到安装成败信号只能盲目重试
      const last: string = McpToolRegistry.progressText;
      if (last.startsWith('done:') || last.startsWith('failed:')) {
        return { content: `Idle (last: ${last})${note}`, isError: false };
      }
      return { content: `Idle${note}`, isError: false };
    }
    const parts: string[] = busy.split('|');
    const txt: string = McpToolRegistry.progressText !== '' ? McpToolRegistry.progressText : 'starting…';
    return { content: `Task: ${parts[0]} ${parts[1]}\n${txt}${note}`, isError: false };
  }

  private static systemInfo(): McpToolResult {
    const os: string = McpToolRegistry.run('uname -s -m 2>/dev/null');
    const disk: string = McpToolRegistry.run('df -h /storage 2>/dev/null | tail -1');
    return { content: `OS: ${os}\nDisk: ${disk}`, isError: false };
  }

  // ── L2 ──

  private static goproxySet(args: Record<string, string>): McpToolResult {
    const url: string = McpToolRegistry.rawArg(args, 'url');
    if (url === '') { return McpToolRegistry.err('url required'); }

    // 元字符拒绝（url 裸拼入 go env -w）
    if (McpToolRegistry.urlHasMetaChars(url)) {
      return McpToolRegistry.err('url contains forbidden characters');
    }
    // goproxy 域白名单（防 GOPROXY 指向恶意代理——与 pip 源白名单对称）
    if (!McpToolRegistry.goproxyAllowed(url)) {
      return McpToolRegistry.err('goproxy domain not allowed (goproxy.cn / goproxy.io / proxy.golang.org)');
    }
    const out: string = McpToolRegistry.run(`go env GOPROXY 2>/dev/null`);
    if (out === '') {
      return McpToolRegistry.err('Go is not installed. Install it first via install_runtime {lang:"go"}.');
    }
    McpToolRegistry.run(`go env -w GOPROXY=${url}`);
    return { content: `GOPROXY set to ${url}`, isError: false };
  }

  private static syncEnv(): McpToolResult {
    const home: string = HOME;
    McpToolRegistry.run(`grep -q 'source ~/.zshrc' '${home}/.bashrc' 2>/dev/null || echo 'source ~/.zshrc' >> '${home}/.bashrc'`);
    return { content: 'bashrc synced (bash now sources zshrc for PATH)', isError: false };
  }

  // ── L3/L4 任务执行（托盘进程内直接跑 RuntimeMgr 编排器） ──

  /** 最近一次派发的 "<包> <版本>"：派发之后、编排器 claim 之前（配方缓存刷新 / 入队的
   *  那段时间）RuntimeMgr.busyTask 还是空的——get_task_progress 据此报"启动中"，
   *  不报 Idle */
  private static dispatchLabel: string = '';
  /** 最近一次派发是什么动作（install / uninstall / switch）：同任务豁免要动作也相同——标签只有
   *  "<包> <版本>"，安装与卸载链在启动空窗里标签可以一模一样 */
  private static dispatchKind: string = '';

  /** 派发任务前，把 brew PATH 优先的进程内偏好位换成磁盘上的最新值。托盘进程的这个位只在
   *  启动时水化一次：UI 进程里拨过开关之后，经 MCP 派发的安装 / 卸载 / 切换重写 .zshrc
   *  托管块时仍按旧值给 brew eval 行落位——文件落位与应用里亮着的开关相反。
   *  偏好存在沙箱标记文件里，两个进程每次都从磁盘读：
   *  读取是同步的，派发返回时任务已经开始；读不出则保留现有位，任务不因此卡住。
   *  编排器同步抛出时按失败收尾——不能让进度永远停在 starting… */
  private static startWithFreshPref(start: (onDone: (ok: boolean, msg: string) => void) => void,
    onDone: (ok: boolean, msg: string) => void): void {
    let settled: boolean = false;
    const done = (ok: boolean, msg: string): void => {
      if (settled) { return; }
      settled = true;
      onDone(ok, msg);
    };
    // 读偏好与启动编排器同在 try 里：BrewPathPrefs.read 自己不抛（内部兜底返回 null），
    // 这里再兜一层——任何同步异常都收尾成 failed，进度不停在 starting…
    try {
      const ctx = AppStorage.get<common.Context>('ui_context_ctx');
      if (ctx) {
        const on: boolean | null = BrewPathPrefs.read(ctx);
        if (on !== null) {
          DevEnvPaths.brewPathPriority = on;
        }
      }
      start(done);
    } catch (e) {
      // 抛出来的未必是 Error（字符串 / 普通对象）：不能让回执里出现 "undefined"
      const reason: string = e instanceof Error ? e.message : `${e}`;
      done(false, `任务启动失败${reason !== '' ? `：${reason}` : ''}`);
    }
  }

  /** 运行时任务处在启动空窗（已派发、编排器还没 claim）：busyTask 为空，但任务确实在启动 */
  private static dispatchStarting(): boolean {
    return McpToolRegistry.progressText === 'starting…';
  }

  private static dispatchTask(pkg: string, ver: string, start: (onDone: (ok: boolean, msg: string) => void) => void,
    kind: string = ''): McpToolResult {
    McpToolRegistry.lastDispatchBusy = false;
    // 启动空窗里对同一个任务再次派发：它已经在启动，如实回"正在启动"——到这里就返回。第二次
    // 也回"Task dispatched"的话，随后的入队被队列按 id 去重拒掉，它的回调把正在跑的那个任务的进度
    // 文字改写成"failed: 已在队列中，请勿重复添加"。同一个任务 = 同一个标签
    // + 同一种动作：卸载链的启动空窗里标签同样是"<名> <版本>"，安装不是"已经在启动"
    if (McpToolRegistry.dispatchStarting() && McpToolRegistry.dispatchKind === kind
      && McpToolRegistry.dispatchLabel === `${pkg} ${ver}`) {
      return {
        content: `Task already starting: ${pkg} ${ver}. Call get_task_progress to track progress.`,
        isError: false,
      };
    }
    // 后台长命令（pip / brew / conan…）在跑时同样按忙处理：runAsync 那一侧早就把运行时任务
    // 算作忙，这里不设防的话两者同时运行、共用同一份进度文字
    if (RuntimeMgr.busyTask !== '' || McpToolRegistry.dispatchStarting() || McpToolRegistry.asyncRunning) {
      // 留给确认后的执行闭包识别"没派发出去"（见 call）
      McpToolRegistry.lastDispatchBusy = true;
      const busy: string = RuntimeMgr.busyTask !== ''
        ? RuntimeMgr.busyTask
        : (McpToolRegistry.asyncRunning ? 'a background command' : `${McpToolRegistry.dispatchLabel} (starting)`);
      return {
        content: `Another task is running: ${busy}. Use get_task_progress to track progress.`,
        isError: false,
      };
    }
    McpToolRegistry.dispatchLabel = `${pkg} ${ver}`;
    McpToolRegistry.dispatchKind = kind;
    McpToolRegistry.confirmNote = '';   // 附注说的是上一个操作，不跟着新任务走
    McpToolRegistry.progressText = 'starting…';
    // 同一个任务已经在队列里 / 正在跑时，编排器回"已在队列中，请勿重复添加"：这次派发没有产生任务，
    // 进度如实记成 failed（上面的同标签检查已经拦住了启动空窗里的重复派发——那是唯一会把正在跑的
    // 任务的进度改写掉的路径；能走到这里的重复只可能来自别的入口排队的同一个任务，没有进行中的
    // 进度可保护，更不能把进度留在 starting…）
    McpToolRegistry.startWithFreshPref(start, (ok: boolean, msg: string) => {
      McpToolRegistry.progressText = ok ? `done: ${msg}` : `failed: ${msg}`;
    });
    return { content: `Task dispatched: ${pkg} ${ver}. Call get_task_progress to track progress.`, isError: false };
  }


  private static installRuntime(args: Record<string, string>): McpToolResult {
    // 参数校验排在忙碌预检之前：参数错误的调用无论忙不忙都该拿到参数错误
    const bad: McpToolResult | null = McpToolRegistry.checkLangVer(args);
    if (bad !== null) { return bad; }
    const lang: string = McpToolRegistry.langOf(args);
    const ver: string = args['ver'] ?? '';
    const pkg: string = McpToolRegistry.pkgOf(lang);
    // 本进程的进度通道被占着（运行时任务 / 后台命令 / 启动中的别的派发）时直接回绝（isError）。
    // 只靠 dispatchTask 兜底时，回的是 isError=false 的"Another task is running…"——只看 isError
    // 的调用方会把没派发当成已派发。本进程的判断
    // 排在跨进程之前：锁文件不区分进程，本进程的任务在跑时先查锁会被说成"UI 正在执行任务"
    const occupied: McpToolResult | null = McpToolRegistry.entryBusy(`${pkg} ${ver}`, 'install');
    if (occupied !== null) { return occupied; }
    // 跨进程任务检查（UI 侧正在安装/卸载——文件层冲突防线）
    const busy: string = RuntimeMgr.crossProcessBusy();
    if (busy !== '') {
      return McpToolRegistry.busyErr(`UI 正在执行任务（${busy}），请稍后再试`);
    }
    const st = RuntimeMgr.detectInstalled(pkg);
    if (st.vers.indexOf(ver) >= 0) {
      // 假绿防线：账本 active 但主命令运行无输出 → 不短路，转入重装。
      // 探测旗标按包语义适配（go 用 version 子命令、lua 用 -v——统一 --version
      // 对它们报错走 stderr 被吞，健康安装也被误判假绿反复重装）。
      // 真假绿的兜底拦截在 DevEnvInstall.verifyLinkedBins（装完 fail loud）。
      const probeFlags: Record<string, string> = { 'go': 'version', 'lua': '-v' };
      const flag: string = probeFlags[pkg] ?? '--version';
      const mc: string = pkg;
      {
        const probe: string = McpToolRegistry.run(`${mc} ${flag} 2>/dev/null | head -1`);
        if (probe.trim() === '') {
          hilog.info(0x0000, 'testTag', `[verify-install] already-installed 短路解除：${pkg} 主命令无输出（假绿），转入重装`);
        } else {
          return { content: `${lang} ${ver} already installed (active: ${st.active})`, isError: false };
        }
      }
    }
    McpToolRegistry.ensureRepo();
    const candidates: RepoVersion[] = McpToolRegistry.versionsOf(pkg);
    let target: RepoVersion | null = null;
    for (let i = 0; i < candidates.length; i++) {
      if (candidates[i].ver === ver) { target = candidates[i]; break; }
    }
    if (target === null) {
      const hint: string = candidates.length > 0
        ? `Available: ${candidates.slice(0, 8).map((r: RepoVersion): string => r.ver).join(', ')}`
        : 'call get_available_versions to load the list';
      return McpToolRegistry.err(`Version ${ver} not found for ${lang}. ${hint}`);
    }
    return McpToolRegistry.dispatchTask(pkg, ver, (onDone) => {
      RuntimeMgr.install(pkg, target as RepoVersion,
        (pct: number, text: string) => {
          McpToolRegistry.progressText = `[${pct}%] ${text}`;
        }, onDone);
    }, 'install');
  }

  private static uninstallRuntime(args: Record<string, string>): McpToolResult {
    // 参数校验排在忙碌预检之前（同 installRuntime）
    const bad: McpToolResult | null = McpToolRegistry.checkLangVer(args);
    if (bad !== null) { return bad; }
    const lang: string = McpToolRegistry.langOf(args);
    const ver: string = args['ver'] ?? '';
    const confirm: string = args['confirm'] ?? '';
    const pkg: string = McpToolRegistry.pkgOf(lang);
    // 本进程的进度通道被占着时不登记待确认：确认之后执行那一刻任务多半还在，等于白白消耗用户的一次
    // 确认（与 uninstall_tool 的预检一致）。
    // "同一个任务正在启动"的豁免只给执行那一次：预览阶段豁免等于为已经在启动的同一个
    // 任务再登记一条确认，用户晚些同意时它多半已经卸完
    const occupied: McpToolResult | null = McpToolRegistry.entryBusy(`${pkg} ${ver}`, confirm === 'true' ? 'uninstall' : '');
    if (occupied !== null) { return occupied; }
    // 跨进程任务检查（UI 侧正在安装/卸载——文件层冲突防线）
    const busy: string = RuntimeMgr.crossProcessBusy();
    if (busy !== '') {
      return McpToolRegistry.busyErr(`UI 正在执行任务（${busy}），请稍后再试`);
    }
    const st = RuntimeMgr.detectInstalled(pkg);
    if (st.vers.indexOf(ver) < 0) {
      return McpToolRegistry.err(`${lang} ${ver} is not installed. Installed: ${st.vers.join(', ') || 'none'}`);
    }
    const remaining: string[] = st.vers.filter((v: string): boolean => v !== ver);
    if (confirm !== 'true') {
      // 卸后活跃版本与执行器同一套规则（auto_activate=highest_remaining）：卸完一律指向剩余版本里
      // 最高的一个——它恰好是当前活跃版本时才说"仍为"，否则说"将变为"（卸掉的是活跃版本、当前
      // 活跃版本不是剩余里最高的、或当前没有活跃版本）。
      // 预览文案与执行后的回执一致
      const sorted: string[] = remaining.slice().sort((a: string, b: string): number => RuntimeMgr.verCmp(b, a));
      const next: string = sorted.length === 0 ? '该语言将不再可用（无剩余版本）'
        : (sorted[0] === st.active ? `活跃版本仍为 ${st.active}` : `活跃版本将变为 ${sorted[0]}`);
      // 绑定规范化的语言名（一律小写）：确认去重键与执行参数都用它——"Node" 与 "node" 是同一个操作，
      // 否则会登记两条、弹两次通知
      const bind: Record<string, string> = {};
      bind['lang'] = lang;
      return {
        content: `[PREVIEW] 将卸载 ${lang} ${ver}（目录 ~/usr/local/${pkg}/${ver}，并清理 bin 链接与 PATH）。${next}。`,
        isError: false,
        bindArgs: bind,
      };
    }
    McpToolRegistry.ensureRepo();
    const available: RepoVersion[] = McpToolRegistry.versionsOf(pkg);
    return McpToolRegistry.dispatchTask(pkg, ver, (onDone) => {
      RuntimeMgr.uninstall(pkg, ver, available,
        (pct: number, text: string) => {
          McpToolRegistry.progressText = `[${pct}%] ${text}`;
        }, onDone);
    }, 'uninstall');
  }

  private static switchRuntime(args: Record<string, string>): McpToolResult {
    // 参数校验排在忙碌预检之前（同 installRuntime）
    const bad: McpToolResult | null = McpToolRegistry.checkLangVer(args);
    if (bad !== null) { return bad; }
    const lang: string = McpToolRegistry.langOf(args);
    const ver: string = args['ver'] ?? '';
    const confirm: string = args['confirm'] ?? '';
    const pkg: string = McpToolRegistry.pkgOf(lang);
    // 本进程的进度通道被占着时不登记待确认（同 uninstallRuntime；"同一个任务正在启动"的豁免同样只给
    // 执行那一次）
    const occupied: McpToolResult | null = McpToolRegistry.entryBusy(`${pkg} ${ver}`, confirm === 'true' ? 'switch' : '');
    if (occupied !== null) { return occupied; }
    // 跨进程任务检查（UI 侧正在安装/卸载——文件层冲突防线）
    const busy: string = RuntimeMgr.crossProcessBusy();
    if (busy !== '') {
      return McpToolRegistry.busyErr(`UI 正在执行任务（${busy}），请稍后再试`);
    }
    const st = RuntimeMgr.detectInstalled(pkg);
    if (st.vers.indexOf(ver) < 0) {
      return McpToolRegistry.err(`${lang} ${ver} is not installed. Installed: ${st.vers.join(', ') || 'none'}. Install it first via install_runtime.`);
    }
    if (st.active === ver) {
      // 没有可执行的操作：按预检不通过处理，不弹确认（不按错误回的话，确认弹窗照弹、
      // 用户点了同意却什么也不做）
      return McpToolRegistry.err(`${lang} ${ver} is already the active version; nothing to switch.`);
    }
    if (confirm !== 'true') {
      // 绑定规范化的语言名（同 uninstallRuntime）
      const bind: Record<string, string> = {};
      bind['lang'] = lang;
      return {
        content: `[PREVIEW] 将把 ${lang} 的活跃版本从 ${st.active} 切换到 ${ver}（current 链接 + PATH 自动维护）。`,
        isError: false,
        bindArgs: bind,
      };
    }
    // 切换任务排队时提示走进度通道（setActive 的 onProgress）：onDone 只在任务有了结果时回调。
    // 排队提示若由 onDone 带回，派发链会把它当本次任务的结果收尾——
    // 进度记成"failed: 已加入队列（第 N 位）"、启动标记被清掉，
    // 而任务其实排着队、稍后才执行
    return McpToolRegistry.dispatchTask(pkg, ver, (onDone) => {
      RuntimeMgr.setActive(pkg, ver, onDone, (pct: number, text: string) => {
        McpToolRegistry.progressText = `[${pct}%] ${text}`;
      });
    }, 'switch');
  }

  // ── Python 包管理 ──

  private static PIP_CONF: string = `${HOME}/.pip/pip.conf`;
  // NO_COLOR=1（P2）：pip 21+ 尊重该变量——notice/warning 输出色码经 runAsync
  // tail 回传后成 ANSI 残段（`1;31mWarning0m`），对 AI 调用方是噪声
  private static PIP_CMD: string = `NO_COLOR=1 ${HOME}/usr/local/bin/python3 -m pip`;

  /** pip 源域白名单（source 参数可注入 --extra-index-url 供链） */
  private static pipSourceAllowed(url: string): boolean {
    const u: string = url.trim();
    if (!u.startsWith('https://')) { return false; }
    const host: string = u.substring(8).split('/')[0].split(':')[0];
    const allowed: string[] = ['pypi.org', 'files.pythonhosted.org', 'pypi.cnb.cool',
      'pypi.tuna.tsinghua.edu.cn', 'mirrors.aliyun.com', 'mirrors.cloud.tencent.com', 'repo.huaweicloud.com'];
    return allowed.indexOf(host) >= 0;
  }
  // npm 全链走 node + npm-cli.js（bin/npm 软链 shebang=env node，MCP 子进程
  // PATH 无 node 时 env 失败且管道吞退出码=假完成——与 UI 页 node_manager 对齐）
  private static NODE_BIN: string = `${HOME}/usr/local/node/current/bin/node`;
  private static NPM_BIN: string = `${HOME}/usr/local/node/current/lib/node_modules/npm/bin/npm-cli.js`;

  private static pipInstall(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    const ver: string = McpToolRegistry.rawArg(args, 'ver');
    const sourceOverride: string = McpToolRegistry.rawArg(args, 'source');
    if (name === '') { return McpToolRegistry.err('name required'); }
    if (!McpToolRegistry.safePkgName(name)) {
      return McpToolRegistry.err('invalid package name (letters/digits/dot/underscore/hyphen only, must start with letter/digit)');
    }
    // 版本拼装（ver 校验同包名规则——防注入：ver 是命令拼接点）
    const spec: string = ver !== '' ? `${name}==${ver}` : name;
    if (ver !== '' && !McpToolRegistry.safePkgName(ver)) {
      return McpToolRegistry.err('invalid version (letters/digits/dot only)');
    }
    // 适配检测（PyCatalogService，托盘进程内实例）：adapted → OHPCD 适配源；其余 → 用户当前源
    let source: string = sourceOverride;
    if (source !== '' && !McpToolRegistry.pipSourceAllowed(source)) {
      // source 裸拼可注入 --extra-index-url 指向攻击者源——仅放行可信域
      return McpToolRegistry.err('source host not allowed (pypi.org / pypi.cnb.cool / mirrors)');
    }
    if (source !== '' && McpToolRegistry.urlHasMetaChars(source)) {
      return McpToolRegistry.err('source contains forbidden characters');
    }
    let statusNote: string = '';
    let isolated: boolean = false;
    if (source === '') {
      const catStatus: string = PyCatalogService.statusOf(name);
      const recommended: string = DiscoveryService.latest().recommendedPipIndex();
      const current: string = McpToolRegistry.run(`cat '${McpToolRegistry.PIP_CONF}' 2>/dev/null | grep 'index-url' | head -1 | sed 's/.*= *//'`);
      if (catStatus === 'adapted' && recommended !== '') {
        source = recommended;
        isolated = true;
        statusNote = `[adapted] ${name} 已适配鸿蒙，使用 OHPCD 适配源安装（单索引隔离，用户源配置不受影响）\n`;
      } else if (catStatus === 'in_progress') {
        statusNote = `[warn] ${name} 适配中，安装可能失败；可先用 catalog_search 确认\n`;
        source = current !== '' ? current : recommended;
      } else {
        // pure_python 或目录未收录（多数纯 Python 包）→ 用户当前源
        source = current !== '' ? current : recommended;
      }
    } else if (McpToolRegistry.pipSourceAllowed(source)) {
      // 调用方显式指定源：同样单索引隔离（sourceOverride 语义=本次安装用这个源）
      isolated = true;
    }
    // 异步：pip 的分钟级命令会冻结托盘事件循环——后台执行 + 终态经
    // get_task_progress 可见（Idle (last: done/failed: ... 含输出尾部)）。
    // 禁用 `| grep | tail` 管道——sh 管道退出码取末位（tail 恒 0），pip
    // 真实失败被吞成假成功；--disable-pip-version-check 免
    // notice 噪声，runAsync tail 数组自身限行。
    // isolated：PIP_CONFIG_FILE=/dev/null 仅作用于本命令进程，用户 pip.conf
    // 原样不动——catalog 判定已适配的包必须从 OHPCD 拿适配轮，用户配置的
    // extra-index 会引发跨索引同版本解析歧义（numpy latest 在双索引下：
    // pip 走 sdist 构建失败；pinned/单索引 wheel 直装成功）
    const envArg: string = isolated ? 'PIP_CONFIG_FILE=/dev/null ' : '';
    const trustHost: string = isolated && source.indexOf('pypi.cnb.cool') >= 0 ? ' --trusted-host pypi.cnb.cool' : '';
    return McpToolRegistry.runAsync(`pip install ${spec}`,
      `${envArg}${McpToolRegistry.PIP_CMD} install '${spec}' -i ${source}${trustHost} --disable-pip-version-check --progress-bar off 2>&1`);
  }

  private static pipUninstall(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required'); }
    if (!McpToolRegistry.safePkgName(name)) {
      return McpToolRegistry.err('invalid package name');
    }
    // 忙碌预检排在预览和执行两处（五个包卸载工具同此）：预览被回绝就不登记待确认操作；预览登记之后
    // 别的进程才开始任务时，用户同意后的执行同样回绝——只在预览阶段查的话，同意后的包卸载会与
    // 那个任务并发执行
    const occupied: McpToolResult | null = McpToolRegistry.previewBusy();
    if (occupied !== null) { return occupied; }
    if (args['confirm'] !== 'true') {
      // 卸不掉的包不弹确认：Python 没装、或活跃环境里没有这个包——预览照常通过的话，用户同意后
      // 执行才发现（pip 卸一个没装的包静默成功，什么也没发生），白耗一次确认
      if (McpToolRegistry.run(`'${HOME}/usr/local/bin/python3' --version 2>/dev/null`) === '') {
        return McpToolRegistry.err('Python is not installed. Call install_runtime {lang:"python"} first.');
      }
      if (McpToolRegistry.run(`${McpToolRegistry.PIP_CMD} show '${name}' 2>/dev/null`) === '') {
        return McpToolRegistry.err(`${name} is not installed in the active Python environment (pip list).`);
      }
      // 绑定规范形态的包名（pip 按它匹配已装的包）："Requests" 与 "requests" 是同一个卸载操作，
      // 去重键与执行参数都用规范形态
      const bind: Record<string, string> = {};
      bind['name'] = McpToolRegistry.pipCanonical(name);
      return {
        content: `[PREVIEW] 将从活跃 Python 环境卸载包 ${name}（pip3 uninstall -y）。`,
        isError: false,
        bindArgs: bind,
      };
    }
    // 分钟级命令走异步（同步 run() 冻结托盘事件循环）
    // 不接 tail 管道（退出码取末位恒 0=假成功；输出限行由 runAsync 负责）
    return McpToolRegistry.runAsync(`pip uninstall ${name}`,
      `${McpToolRegistry.PIP_CMD} uninstall -y '${name}' 2>&1`);
  }

  private static pipSourceGet(): McpToolResult {
    const current: string = McpToolRegistry.run(
      `cat '${McpToolRegistry.PIP_CONF}' 2>/dev/null | grep 'index-url' | head -1 | sed 's/.*= *//'`);
    const recommended: string = DiscoveryService.latest().recommendedPipIndex();
    const obj: Record<string, Object> = {};
    obj['current'] = current !== '' ? current : 'not set';
    obj['recommended'] = recommended;
    return { content: JSON.stringify(obj, null, 2), isError: false };
  }

  private static pipSourceSet(args: Record<string, string>): McpToolResult {
    const url: string = McpToolRegistry.rawArg(args, 'url');
    if (url === '') { return McpToolRegistry.err('url required'); }
    if (McpToolRegistry.urlHasMetaChars(url)) {
      return McpToolRegistry.err('url contains forbidden characters');
    }
    if (!McpToolRegistry.pipSourceAllowed(url)) {
      return McpToolRegistry.err('url host not allowed (pypi.org / pypi.cnb.cool / mirrors)');
    }
    McpToolRegistry.run(
      `mkdir -p '${HOME}/.pip'; ` +
      `if [ -f '${McpToolRegistry.PIP_CONF}' ] && grep -q '^index-url' '${McpToolRegistry.PIP_CONF}'; then ` +
      `sed -i 's|^index-url.*|index-url = ${url}|' '${McpToolRegistry.PIP_CONF}'; ` +
      `else echo 'index-url = ${url}' >> '${McpToolRegistry.PIP_CONF}'; fi`);
    return { content: `pip source set to ${url}`, isError: false };
  }

  private static catalogSearch(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    const limitStr: string = args['limit'] ?? '10';
    const limit: number = Math.min(Math.max(parseInt(limitStr) || 10, 1), 30);
    if (name === '') { return McpToolRegistry.err('name required'); }
    if (!PyCatalogService.ready()) {
      PyCatalogService.ensure(); // 触发加载（磁盘缓存/网络 .gz）
      return { content: 'Catalog still loading, please retry in a few seconds.', isError: false };
    }
    const hits: PyCatalogEntry[] = PyCatalogService.search(name, limit);
    if (hits.length === 0) {
      return {
        content: `No matches for "${name}" in the catalog. If it is a well-known pure-Python package, pip_install works directly.`,
        isError: false,
      };
    }
    const results: Record<string, Object>[] = [];
    for (let i = 0; i < hits.length; i++) {
      const e: PyCatalogEntry = hits[i];
      const item: Record<string, Object> = {};
      item['name'] = e.name;
      item['status'] = e.status;
      item['category'] = e.category;
      item['install_hint'] = e.status === 'adapted'
        ? 'adapted: pip_install auto-uses OHPCD source'
        : e.status === 'pure_python'
        ? 'pure_python: pip_install uses current source'
        : 'in_progress: may not work yet';
      results.push(item);
    }
    return { content: JSON.stringify(results, null, 2), isError: false };
  }

  // ── 包管理器本体 ──

  private static brewInstall(): McpToolResult {
    // 原样执行发现服务下发的命令 + 密封环境（与 UI 页同款；平台事实：系统 curl 直接过
    // TLS——出现 (60) 说明被工具 curl 影子化；PATH 钉死防 brew 自检 zsh 命中我们装的 bash）
    const cmd: string = DiscoveryService.latest().brewInstallScript;
    return McpToolRegistry.runAsync('brew install',
      `export HOME='${HOME}' PATH='/usr/bin:/bin' NO_COLOR=1; ${cmd}`,
      () => {
        // runAsync 不等待这个回调：await 之后的异常会成为未处理的 rejection——整体兜住
        try {
          // 装完即注册终端环境（官方 eval 行入托管块）。只在 brew 页里注册是不够的——
          // 经 MCP 装的用户不打开应用，get_env_info 一直报 brewShellenv: none
          if (McpToolRegistry.brewVersion() === '') { return; }
          // 托盘进程的偏好位可能落后于 UI 进程的拨动——磁盘上的标记文件才是跨进程真值；
          // 读不出时保留现有位
          let prefOn: boolean = DevEnvPaths.brewPathPriority;
          const ctx = AppStorage.get<common.Context>('ui_context_ctx');
          if (ctx) {
            const on: boolean | null = BrewPathPrefs.read(ctx);
            if (on !== null) { prefOn = on; }
          }
          DevEnvPaths.brewPathPriority = prefOn;
          if (!DevEnvPaths.ensureBrewShellenv()) {
            // 装完即注册没有回执通道：失败只记日志，brew_priority 的查询会按文件实况报"未注册"
            console.error('[McpToolRegistry] brew install post-register: .zshrc sync failed');
          }
        } catch (e) {
          console.error(`[McpToolRegistry] brew install post-register failed: ${e}`);
        }
      });
  }

  private static brewUninstall(args: Record<string, string>): McpToolResult {
    // 同步执行、不经任务队列，没有"同一个任务正在启动"可言：任何启动空窗都按忙回绝（标签传空 = 不豁免）。
    // 不做忙碌判断的话，运行时任务进行中批准这个卸载，rm -rf 照跑，
    // 进度文字被写成"done: HarmonyBrew 卸载完成"——轮询方把正在跑的安装当成已完成；落在启动空窗里
    // 还会清掉启动标记。预览与执行两处都按忙回绝（预览时不白登记一次确认）。
    // 本进程的判断排在跨进程之前（锁文件不区分进程，理由见 installRuntime）
    const occupied: McpToolResult | null = McpToolRegistry.entryBusy('');
    if (occupied !== null) { return occupied; }
    const uiBusy: string = RuntimeMgr.crossProcessBusy();
    if (uiBusy !== '') {
      return McpToolRegistry.busyErr(`UI 正在执行任务（${uiBusy}），请稍后再试`);
    }
    if (args['confirm'] !== 'true') {
      // 没有可卸的东西就不弹确认：brew 本体不在、~/.harmonybrew 目录也不在（照常弹确认的话，同意后
      // 执行的是一次空操作，回"已卸载"，白耗一次确认）。目录还在时（本体坏了、用户
      // 手动删了可执行文件）卸载仍可用——它同时清理 ~/.zshrc 托管块里的 brew 环境行
      if (McpToolRegistry.brewVersion() === ''
        && McpToolRegistry.run(`[ -d '${HOME}/.harmonybrew' ] && echo yes`) === '') {
        return McpToolRegistry.err('HarmonyBrew not installed. Nothing to uninstall.');
      }
      return {
        content: '[PREVIEW] 将删除 ~/.harmonybrew 及全部已装包。',
        isError: false,
      };
    }
    // 同步执行也算一次新的操作：上一个操作留下的附注不再跟着走（同 runAsync / dispatchTask）
    McpToolRegistry.confirmNote = '';
    // 与 UI 行为对齐——一并调 stripBrewEnv（清 .zshrc 托管块死段）
    // + BrewTapService.reset（重置标记防重装后 tap 永不重建）
    McpToolRegistry.run(`rm -rf '${HOME}/.harmonybrew'`);
    let envStripped: boolean = false;
    try {
      envStripped = DevEnvPaths.stripBrewEnv();
      BrewTapService.reset();
    } catch (_) {
      envStripped = false;
    }
    // 终端环境行没清干净（.zshrc 读不出/写入失败）：回执和进度文字都要说，否则新开终端
    // 每次都报 command not found，调用方却以为卸载已完成——只查 get_task_progress 的调用方
    // 看到的会是固定的"卸载完成"
    if (!envStripped) {
      const envNote: string = '注意：.zshrc 里的 brew 环境行清理失败（读取或写入 ~/.zshrc 失败），新开终端会报 command not found——请打开应用的 HarmonyBrew 页重试或手动删除该行。';
      McpToolRegistry.progressText = `failed: HarmonyBrew 已卸载。${envNote}`;
      return { content: `HarmonyBrew 已卸载。${envNote}`, isError: true };
    }
    // 同步卸载也写终态——runAsync 类卸载由 onDone 回写，本函数是唯一
    // 同步执行点，不写的话终态会停留在上一个任务的文案（轮询方无法得知卸载结局）
    McpToolRegistry.progressText = 'done: HarmonyBrew 卸载完成';
    return { content: 'HarmonyBrew 已卸载', isError: false };
  }

  private static conanInstall(): McpToolResult {
    // 单一社区源直装（社区源已配套加速源，单一源完整
    // 解析安装——若用 pypi.org，依赖解析会在 files.pythonhosted.org 读超时）；
    // PIP_CONFIG_FILE=/dev/null 防同号官方 wheel 抢跑；装后配 ohpcd remote
    // 异步：安装分钟级——后台执行 + 终态经 get_task_progress。
    // --disable-pip-version-check：升级 notice 的 ANSI 残段
    // （`1m34;49m`）在 NO_COLOR 剥码后仍穿透——源头禁输出而非事后剥；
    // conan remote add 段补 NO_COLOR（conan 程序自身的输出着色）
    return McpToolRegistry.runAsync('conan install (OHOS 适配版 2.29.1)',
      `${McpToolRegistry.PIP_CMD} uninstall -y conan 2>&1; ` +
      `PIP_CONFIG_FILE=/dev/null ${McpToolRegistry.PIP_CMD} install --disable-pip-version-check --force-reinstall --no-cache-dir -i https://pypi.cnb.cool/OpenHarmonyPCDeveloper/pypi/-/packages/simple --trusted-host pypi.cnb.cool 'conan==2.29.1' distro chardet 2>&1; ` +
      `NO_COLOR=1 '${HOME}/usr/local/bin/python3' -m conans.conan remote add --force ohpcd https://conan.cnb.cool/OpenHarmonyPCDeveloper/Conan/-/packages/ 2>&1`);
  }

  private static conanUninstall(args: Record<string, string>): McpToolResult {
    // 忙碌预检排在预览和执行两处（理由同 pipUninstall）
    const occupied: McpToolResult | null = McpToolRegistry.previewBusy();
    if (occupied !== null) { return occupied; }
    if (args['confirm'] !== 'true') {
      // 没有可卸的东西就不弹确认（照常弹的话，同意后 pip 卸一个没装的包，什么也没发生）。
      // 按 pip 的安装记录判断（卸载做的就是 pip uninstall）：conan 装着但坏了
      // （--version 跑不出来）时卸载仍可用
      if (McpToolRegistry.run(`${McpToolRegistry.PIP_CMD} show 'conan' 2>/dev/null`) === '') {
        return McpToolRegistry.err('Conan not installed. Nothing to uninstall.');
      }
      return {
        content: '[PREVIEW] 将卸载 conan 及其配置（~/.conan2 保留）。',
        isError: false,
      };
    }
    // 分钟级命令走异步
    return McpToolRegistry.runAsync(`conan uninstall`,
      `${McpToolRegistry.PIP_CMD} uninstall -y conan 2>&1`);
  }

  // ── 通用工具（manifest tool 类，RuntimeMgr.installTool 编排） ──

  private static listAvailableTools(args: Record<string, string>): McpToolResult {
    McpToolRegistry.ensureRepo();
    const kw: string = McpToolRegistry.safe(args['search'] ?? '').trim().toLowerCase();
    const all: string[] = EnvStore.toolNames();
    if (all.length === 0) {
      return { content: 'Tool catalog still loading, please retry this call in a few seconds.', isError: false };
    }
    const out: string[] = [];
    for (let i = 0; i < all.length && out.length < 40; i++) {
      if (kw === '' || all[i].toLowerCase().indexOf(kw) >= 0) {
        const vers: RepoVersion[] = McpToolRegistry.versionsOf(all[i]);
        const v: string = McpToolRegistry.run(`command -v ${all[i]} 2>/dev/null`);
        out.push(`${all[i]}${v !== '' ? ' [in PATH]' : ''} latest=${vers.length > 0 ? vers[0].ver : '?'}`);
      }
    }
    return {
      content: out.length > 0 ? out.join('\n') : `No tools matching "${kw}"`,
      isError: false,
    };
  }

  private static installToolByName(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required. Call list_available_tools first.'); }
    McpToolRegistry.ensureRepo();
    if (EnvStore.toolNames().indexOf(name) < 0) {
      return McpToolRegistry.err(`Unknown tool "${name}". Call list_available_tools to get valid names.`);
    }
    const candidates: RepoVersion[] = McpToolRegistry.versionsOf(name);
    if (candidates.length === 0) {
      return McpToolRegistry.err('Version data still loading, please retry in a few seconds.');
    }
    // 忙碌预检（同 install_runtime）：直接进 dispatchTask 的话，忙时回的是 isError=false 的
    // "Another task is running…"——只看 isError 的调用方会把没派发当成已派发；install_tool 不需要
    // 确认，确认闭包里的标志补偿也帮不上它
    const occupied: McpToolResult | null = McpToolRegistry.entryBusy(`${name} ${candidates[0].ver}`, 'install');
    if (occupied !== null) { return occupied; }
    const uiBusy: string = RuntimeMgr.crossProcessBusy();
    if (uiBusy !== '') {
      return McpToolRegistry.busyErr(`UI 正在执行任务（${uiBusy}），请稍后再试`);
    }
    return McpToolRegistry.dispatchTask(name, candidates[0].ver, (onDone) => {
      RuntimeMgr.installTool(name, candidates[0],
        (pct: number, text: string) => {
          McpToolRegistry.progressText = `[${pct}%] ${text}`;
        }, onDone);
    }, 'install');
  }

  /** ~/usr/local 下不是工具目录的名字。按目录清理分支会 rm -rf 整个目录，这些名字永远不进
   *  卸载流程（name=bin 会把全局命令链接连同用户自己放进去的文件一起删掉） */
  private static readonly NOT_TOOL_DIRS: string[] =
    ['bin', 'sbin', 'lib', 'lib64', 'libexec', 'include', 'share', 'etc', 'tmp'];

  /** 包名是不是某个语言运行时的包目录（lua / node / BiShengJDK…） */
  private static isRuntimePkg(name: string): boolean {
    const keys: string[] = Object.keys(McpToolRegistry.LANG_MAP);
    for (let i: number = 0; i < keys.length; i++) {
      if (McpToolRegistry.LANG_MAP[keys[i]] === name) { return true; }
    }
    return false;
  }

  /** 目录里的第一个条目名（含隐藏项）；目录不存在、是空目录或读不出时返回空串。
  *  预览这类只读的判断直接读文件系统，不在托盘进程里起 shell */
  private static firstDirEntry(dir: string): string {
    try {
      const names: string[] = fs.listFileSync(dir);
      return names.length > 0 ? names[0] : '';
    } catch (_) {
      return '';
    }
  }

  /** 删除空目录（只对空目录有效，非空不动）；目录不在或删不掉时什么都不做 */
  private static removeEmptyDir(dir: string): void {
    try {
      fs.rmdirSync(dir);
    } catch (_) {
    }
  }

  private static uninstallToolByName(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required'); }
    // 路径安全：名称必须字母数字开头（拒绝 .. 等路径穿越），且在目录内
    if (!/^[a-zA-Z0-9][a-zA-Z0-9._-]*$/.test(name)) {
      return McpToolRegistry.err(`invalid tool name "${name}"`);
    }
    if (McpToolRegistry.NOT_TOOL_DIRS.indexOf(name) >= 0) {
      return McpToolRegistry.err(`"${name}" is not a tool directory (reserved name); nothing to uninstall`);
    }
    // 语言运行时的包目录（lua / node / BiShengJDK…）不走这里：它们的版本由 uninstall_runtime
    // 按语言卸（预览里写明卸后活跃版本），从本工具进去等于绕过了那套说明
    if (McpToolRegistry.isRuntimePkg(name)) {
      return McpToolRegistry.err(`"${name}" is a language runtime; call uninstall_runtime (lang + ver) instead.`);
    }
    // 忙碌预检排在登记待确认操作之前：确认通过后才发现忙，等于白白消耗用户的一次确认。
    // 占用进度通道的三种情况都算忙——运行时任务、后台命令、启动中的派发；别的进程里有运行时任务
    // 在跑时同样算忙
    // 在别的进程里有运行时任务时与其他入口同一句文案：本进程的进度通道看不到那个任务，让调用方去查
    // get_task_progress 查到的是 Idle
    const local: string = McpToolRegistry.localBusy();
    if (local !== '') {
      return McpToolRegistry.busyErr(`Another task is running: ${local}. Retry after it finishes (get_task_progress).`);
    }
    const uiBusy: string = RuntimeMgr.crossProcessBusy();
    if (uiBusy !== '') {
      return McpToolRegistry.busyErr(`UI 正在执行任务（${uiBusy}），请稍后再试`);
    }
    McpToolRegistry.ensureRepo();
    const catalog: string[] = EnvStore.toolNames();
    // 目录里有内容才算"目录在"：最后一个版本卸载后工具目录可能只剩空壳，空壳不是已安装
    const dir: string = McpToolRegistry.firstDirEntry(`${HOME}/usr/local/${name}`);
    // 安装记录在账本里 → 与 UI 同一条卸载链路（配方驱动）；账本里没有而目录在（旧版裸装留下
    // 的）→ 按目录清理
    // 卸载范围取磁盘此刻的真值（快照缓存 ∪ 目录清单，链接现读）：只看快照缓存时，缓存一冷
    // （进程刚起、纠正扫描还没回填）目录里没登记的版本不在范围里，按目录清理的预览会把它们
    // 说成"确认之后才装上的"
    const st = RuntimeMgr.installedNow(name);
    if (dir === '' && st.vers.length === 0) {
      // 旧版本卸载留下的空壳目录顺手清掉（rmdir 只删空目录，非空不动）——只对工具目录里
      // 登记过的工具名：这里是预览阶段，用户在 ~/usr/local 下自建的空目录不能因为一次
      // 查询性质的调用被删。语言运行时的包目录（lua / node…）同样算
      // DevBox 登记过的名字——它们不在工具目录里，旧版本同样会留下空壳
      if (catalog.indexOf(name) >= 0 || McpToolRegistry.isRuntimePkg(name)) {
        McpToolRegistry.removeEmptyDir(`${HOME}/usr/local/${name}`);
      }
      return McpToolRegistry.err(`${name} is not installed (no ${HOME}/usr/local/${name})`);
    }
    const byLedger: boolean = st.vers.length > 0;
    if (!byLedger) {
      // 按目录清理删的是 ~/usr/local/<name> 整个目录：只对工具目录里登记过的工具名开放
      // （旧版本直接解压安装的遗留）。账本里没有、工具目录里也没有的目录是用户自己的，
      // 不动——工具目录没加载出来时同样不动
      if (catalog.length === 0) {
        return McpToolRegistry.err('Tool catalog still loading, please retry this call in a few seconds.');
      }
      if (catalog.indexOf(name) < 0) {
        return McpToolRegistry.err(`${HOME}/usr/local/${name} exists but has no DevBox install record and is not a catalog tool; left untouched. Remove it manually if that is intended.`);
      }
    }
    const mode: string = byLedger ? 'ledger' : 'dir';
    if (args['confirm'] === 'true') {
      // 用户确认的是预览时看到的那种卸载方式（按安装记录逐版本卸 / 整目录删除）。确认之后
      // 安装记录变了（例如预览走账本分支、此刻版本已被别处卸光而目录还在）就不再执行——
      // 整目录删除会连用户放进目录的文件一起删，而用户看到的预览不是这个
      const confirmedMode: string = args['mode'] ?? '';
      if (confirmedMode !== '' && confirmedMode !== mode) {
        return McpToolRegistry.err(`${name}: the install state changed after the preview (confirmed as "${confirmedMode}", now "${mode}"). Call again for a new preview.`);
      }
    }
    if (args['confirm'] !== 'true') {
      // 预览时的版本清单与卸载方式随确认绑定（call() 把它们并进确认后的执行参数）：待确认
      // 操作 30 分钟内有效，期间新装出来的版本不在用户看过的文案里，不能一并卸掉
      const bind: Record<string, string> = {};
      bind['mode'] = mode;
      if (byLedger) { bind['vers'] = st.vers.join(','); }
      return {
        content: byLedger
          ? `[PREVIEW] 将卸载工具 ${name} ${st.vers.join(' / ')}（删除 ~/usr/local/${name} 下这些版本目录，` +
            `并清理命令链接、PATH 配置与安装记录）。`
          : `[PREVIEW] ~/usr/local/${name} 有文件但不在安装记录里（旧版本直接解压安装的遗留），` +
            `将删除整个目录及其全部内容，并移除 ~/usr/local/bin 里指向该目录的命令链接与包装脚本` +
            `（~/.zshrc 里若有指向该目录的配置行不会改动，需要的话请手动清理）。`,
        isError: false,
        bindArgs: bind,
      };
    }
    if (byLedger) {
      McpToolRegistry.ensureRepo();
      const available: RepoVersion[] = McpToolRegistry.versionsOf(name);
      // 只卸确认清单里此刻仍在装的版本；清单缺失（不该发生）时退回当前全部已装版本
      const confirmed: string[] = (args['vers'] ?? '').split(',').filter((v: string): boolean => v !== '');
      const now: string[] = RuntimeMgr.installedNow(name).vers;
      const vers: string[] = confirmed.length > 0
        ? now.filter((v: string): boolean => confirmed.indexOf(v) >= 0) : now;
      const unconfirmed: number = now.length - vers.length;
      if (vers.length === 0) {
        return McpToolRegistry.err(`${name}: none of the confirmed versions (${confirmed.join(' / ')}) is installed any more; nothing to uninstall`);
      }
      return McpToolRegistry.dispatchTask(name, vers[0], (onDone) => {
        // 逐个版本走协议卸载：删版本目录 → 摘 PATH 目录段与配方行 → 清悬空命令链接 → 删账本。
        // 不能用裸 rm -rf 代替：那样安装记录不删（之后一直显示已装）、命令链接与 .zshrc 里的
        // 配置行留下
        const removed: string[] = [];
        // 已由别的入口（工具页 / 语言环境页）排队卸载的版本：本链不再排同一个任务，跳过它接着
        // 卸后面的版本——把它当失败就地结束的话，后面的版本不再处理，
        // 回执只有一句"已在队列中"
        const delegated: string[] = [];
        const runOne = (i: number): void => {
          if (i >= vers.length) {
            // 逐段拼回执：本链卸掉的 / 确认之后才装上没卸的 / 已由别的入口排队卸载的
            // （全部被别的入口接手时不写"已卸载（）"）。排队中被移出队列的版本在下面单独收尾
            const parts: string[] = [];
            if (removed.length > 0) { parts.push(`${name} 已卸载（${removed.join(' / ')}）`); }
            if (unconfirmed > 0) { parts.push(`另有 ${unconfirmed} 个版本是确认之后才装上的，未卸载`); }
            if (delegated.length > 0) { parts.push(`${delegated.join(' / ')} 已由其他入口排队卸载`); }
            onDone(true, parts.join('；'));
            return;
          }
          // 上一版收尾到下一版开跑之间编排器是空闲的（busyTask 为空）：进度文字若停在上一版的
          // [100%]，get_task_progress 会把它当终态之外的状态报 Idle——调用方据此以为整条链
          // 已结束。逐版本登记启动态，空窗期报"Task: <名> <版本> starting…"
          McpToolRegistry.dispatchLabel = `${name} ${vers[i]}`;
          McpToolRegistry.progressText = 'starting…';
          RuntimeMgr.uninstall(name, vers[i], available, (pct: number, text: string) => {
            McpToolRegistry.progressText = `[${pct}%] ${text}`;
          }, (ok: boolean, msg: string) => {
            if (!ok && RuntimeMgr.dropped(msg)) {
              // 本链排队的这个版本被移出队列：它没有卸，本链到此为止，后面的版本不再排——用户刚在
              // 队列里取消了一条卸载，接着再排出下一条等于让他一条条取消（工具页的卸载链同样到此
              // 为止）。回执里如实写明哪些卸了、哪个被移出、哪些因此没卸，不并入"卸载失败"（没有
              // 东西卸失败）。被移出的一句带上工具名：第一个版本就被移出时，
              // 回执里别无出处说明它是谁的版本；确认之后才装上、本链不碰的版本照常列在最后
              // （与正常完成的回执一致）。
              // 说明：页面的"取消"只作用于页面所在进程自己的队列，碰不到本进程排队的任务——本进程
              // 目前没有移出队列的调用点，这个分支是防御性的
              const rest: string[] = vers.slice(i + 1);
              const stopParts: string[] = [];
              if (removed.length > 0) { stopParts.push(`${name} 已卸载（${removed.join(' / ')}）`); }
              if (delegated.length > 0) { stopParts.push(`${delegated.join(' / ')} 已由其他入口排队卸载`); }
              stopParts.push(`${name} ${vers[i]} 已从队列移除，未卸载`);
              if (rest.length > 0) { stopParts.push(`${rest.join(' / ')} 未卸载（卸载链已停止）`); }
              if (unconfirmed > 0) { stopParts.push(`另有 ${unconfirmed} 个版本是确认之后才装上的，未卸载`); }
              onDone(false, stopParts.join('；'));
              return;
            }
            if (!ok && msg.startsWith('已在队列')) {
              delegated.push(vers[i]);
              runOne(i + 1);
              return;
            }
            if (!ok) {
              // 中途失败要说清楚：哪些版本已经删了、哪个没删成
              onDone(false, removed.length === 0 ? msg :
                `${name} ${vers[i]} 卸载失败：${msg}（已卸载 ${removed.length} 个版本：${removed.join(' / ')}）`);
              return;
            }
            removed.push(vers[i]);
            runOne(i + 1);
          });
        };
        runOne(0);
      }, 'uninstall');
    }
    // 按目录清理不经过任务队列：上面的忙碌预检在预览和确认之后各做一次，删除期间本进程的进度通道
    // 被这条后台命令占着，别的入口按忙回绝
    // 分钟级删除走异步；目录删掉之后清掉指向它的命令链接与包装脚本
    return McpToolRegistry.runAsync(`uninstall tool ${name}`,
      `rm -rf '${HOME}/usr/local/${name}' 2>/dev/null; rm -f '${HOME}/usr/local/bin/${name}' 2>/dev/null`,
      (): void => { DevEnvUninstall.sweepToolLinks(name); });
  }

  // ── brew 包级（对齐 UI 软件仓库/已安装/可升级 tab；密封环境，入口与终端一致） ──

  /** brew 本体在场预检（在场返回版本行，否则空） */
  private static brewVersion(): string {
    return McpToolRegistry.run(`${BrewEnv.env()} brew --version 2>/dev/null | head -1`);
  }

  private static brewSearch(args: Record<string, string>): McpToolResult {
    const kw: string = McpToolRegistry.rawArg(args, 'query').toLowerCase();
    if (kw === '') { return McpToolRegistry.err('query required, e.g. {"query":"cmake"}'); }
    if (kw.length > 64) { return McpToolRegistry.err('query too long (max 64 chars)'); }
    const limit: number = Math.max(1, Math.min(30, parseInt(args['limit'] ?? '10') || 10));
    const rows: string[] = [];
    const sources: BrewFormulaInfo[][] = [BrewCatalogService.core(), BrewCatalogService.tap()];
    for (let si = 0; si < sources.length && rows.length < limit; si++) {
      const list: BrewFormulaInfo[] = sources[si];
      for (let i = 0; i < list.length && rows.length < limit; i++) {
        const f: BrewFormulaInfo = list[i];
        if (f.name.toLowerCase().indexOf(kw) >= 0 || f.desc.toLowerCase().indexOf(kw) >= 0) {
          rows.push(`${f.name} ${f.version}${si === 1 ? ' [社区源]' : ''} — ${f.desc}`);
        }
      }
    }
    if (rows.length === 0) {
      return { content: `No formula matches "${kw}" (官方+社区双源目录). 安装本体后可用 brew 安装。`, isError: false };
    }
    return { content: `官方+社区双源命中 ${rows.length} 条：\n` + rows.join('\n'), isError: false };
  }

  private static brewOutdated(): McpToolResult {
    if (McpToolRegistry.brewVersion() === '') {
      return { content: 'HarmonyBrew not installed', isError: false };
    }
    // fork 无 --json——文本输出直读
    const out: string = McpToolRegistry.run(
      `${BrewEnv.env()} brew outdated 2>/dev/null | head -40`);
    return { content: out !== '' ? out : '（无待升级包）', isError: false };
  }

  private static brewInstallPackage(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required. Call brew_search first.'); }
    if (!McpToolRegistry.safePkgName(name)) { return McpToolRegistry.err(`invalid package name "${name}"`); }
    if (McpToolRegistry.brewVersion() === '') {
      return McpToolRegistry.err('HarmonyBrew not installed. Call brew_install first.');
    }
    // -y 预答 fork 的 [y/n] 依赖确认；退出码谎报以 brew_list 为准
    return McpToolRegistry.runAsync(`brew install ${name}`,
      `${BrewEnv.env()} brew install ${name} -y 2>&1`);
  }

  private static brewUninstallPackage(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required. Call brew_list first.'); }
    if (!McpToolRegistry.safePkgName(name)) { return McpToolRegistry.err(`invalid package name "${name}"`); }
    // 忙碌预检排在预览和执行两处，且先于本体探测（理由同 pipUninstall）：忙的时候不跑
    // brew --version——本体正在重装等情况下探测结果靠不住，回绝理由应当是"忙"
    const occupied: McpToolResult | null = McpToolRegistry.previewBusy();
    if (occupied !== null) { return occupied; }
    if (McpToolRegistry.brewVersion() === '') {
      // 预览阶段保持 isError:false（call() 按非 [PREVIEW] 回执拒绝，不弹确认）；执行阶段（确认之后
      // 本体已被卸掉）按出错回：执行闭包据此回"未执行"并写入进度终态，否则调用方查进度看到的是
      // 上一个任务的终态
      if (args['confirm'] === 'true') { return McpToolRegistry.err('HarmonyBrew not installed'); }
      return { content: 'HarmonyBrew not installed', isError: false };
    }
    if (args['confirm'] !== 'true') {
      // 没装这个包就不弹确认（brew uninstall 一个没装的包只报错，什么也不会发生）
      if (!McpToolRegistry.brewPackageInstalled(name)) {
        return McpToolRegistry.err(`${name} is not installed (brew_list). Nothing to uninstall.`);
      }
      return {
        content: `[PREVIEW] 将卸载 brew 包 ${name}（级联依赖会被跳过，退出码可能非零但实际成功——以 brew_list 为准）。`,
        isError: false,
      };
    }
    return McpToolRegistry.runAsync(`brew uninstall ${name}`,
      `${BrewEnv.env()} brew uninstall ${name} 2>&1`);
  }

  /** brew 包是否装着（已装清单里有没有它）。清单命令与 brew_list 同源（fork 没有按单个包查询的
   *  JSON 输出）；每行"包名 版本…"，按整词比——zlib 不算 zlib-ng。包名与版本之间按空白切（与页面
   *  解析同一规则），不假设一定是单个空格 */
  private static brewPackageInstalled(name: string): boolean {
    const out: string = McpToolRegistry.run(
      `${BrewEnv.env()} brew list --versions --formulae 2>/dev/null`);
    const lines: string[] = out.split('\n');
    for (let i = 0; i < lines.length; i++) {
      if (lines[i].trim().split(/\s+/)[0] === name) { return true; }
    }
    return false;
  }

  private static brewUpgradePackage(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required. Call brew_outdated first.'); }
    if (!McpToolRegistry.safePkgName(name)) { return McpToolRegistry.err(`invalid package name "${name}"`); }
    if (McpToolRegistry.brewVersion() === '') {
      return { content: 'HarmonyBrew not installed', isError: false };
    }
    return McpToolRegistry.runAsync(`brew upgrade ${name}`,
      `${BrewEnv.env()} brew upgrade ${name} -y 2>&1`);
  }

  private static brewUpdate(): McpToolResult {
    if (McpToolRegistry.brewVersion() === '') {
      return { content: 'HarmonyBrew not installed', isError: false };
    }
    return McpToolRegistry.runAsync('brew update (公式目录更新)',
      `${BrewEnv.env()} brew update 2>&1 | tail -5`);
  }

  private static brewUpgradeAll(): McpToolResult {
    if (McpToolRegistry.brewVersion() === '') {
      return { content: 'HarmonyBrew not installed', isError: false };
    }
    return McpToolRegistry.runAsync('brew upgrade (全部升级)',
      `${BrewEnv.env()} brew upgrade -y 2>&1 | tail -5`);
  }

  // ── conan 包级（对齐 UI 软件仓库 tab；PkgRepository 六步链路同源） ──

  /** conan 本体在场预检（python -m 模块入口——裸 conan 是坏脚本） */
  private static conanVersion(): string {
    return McpToolRegistry.run(`'${HOME}/usr/local/bin/python3' -m conans.conan --version 2>/dev/null`);
  }

  private static conanSearch(args: Record<string, string>): McpToolResult {
    const kw: string = McpToolRegistry.rawArg(args, 'query').toLowerCase();
    if (kw === '') { return McpToolRegistry.err('query required, e.g. {"query":"zlib"}'); }
    if (kw.length > 64) { return McpToolRegistry.err('query too long (max 64 chars)'); }
    const limit: number = Math.max(1, Math.min(30, parseInt(args['limit'] ?? '10') || 10));
    // 目录初始化（幂等）：托盘进程 AppStorage ctx → 磁盘缓存秒出/后台拉远程
    const ctx = AppStorage.get<common.Context>('ui_context_ctx');
    if (ctx) { ConanCatalogService.init(ctx); }
    const entries = ConanCatalogService.search(kw, limit);
    if (entries.length === 0) {
      const retry: string = ConanCatalogService.ready() ? '' : '（目录加载中，数秒后重试）';
      return { content: `No component matches "${kw}" ${retry}`, isError: false };
    }
    const rows: string[] = entries.map((e) => `${e.name} ${e.version}`);
    return { content: `Conan 目录命中 ${rows.length} 条：\n` + rows.join('\n'), isError: false };
  }

  private static conanInstallPackage(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required. Call conan_search first.'); }
    if (!McpToolRegistry.safePkgName(name)) { return McpToolRegistry.err(`invalid package name "${name}"`); }
    if (McpToolRegistry.conanVersion() === '') {
      return McpToolRegistry.err('Conan not installed. Call conan_install first.');
    }
    // 版本解析：显式 ver > 目录精确名条目（不能用 search(name,1)
    // 取模糊命中第一名的 version 拼给本包——"zlib"会拿到 aiohttp-fast-zlib 的
    // 0.3.0、"openssl"会拿到 acf-openssl 的 0.11.0、"fmt"会拿到 binfmtc 的 0.17，
    // 拼出 remote 不存在的 ref → exit 1 被模板贴成"缺预编译二进制"误导归因。
    // 子串命中（*zlib*）绝不能给本包供版本——精确名无命中即拒绝）
    const ver: string = McpToolRegistry.rawArg(args, 'version');
    let version: string = ver;
    if (version === '') {
      const ctx = AppStorage.get<common.Context>('ui_context_ctx');
      if (ctx) { ConanCatalogService.init(ctx); }
      const hits = ConanCatalogService.search(name, 30);
      for (let i = 0; i < hits.length; i++) {
        if (hits[i].name === name) { version = hits[i].version; break; }
      }
      if (version === '') {
        return McpToolRegistry.err(`Unknown component "${name}". Call conan_search first.`);
      }
    }
    const ref: string = `${name}/${version}`;
    // 与 runAsync 同一把锁（asyncBusy）：conan 安装同样把进度写进 progressText
    const conanBusy: string = McpToolRegistry.asyncBusy();
    if (conanBusy !== '') {
      return McpToolRegistry.busyErr(`Busy (${conanBusy}). Use get_task_progress to track it, retry later.`);
    }
    McpToolRegistry.asyncRunning = true;
    McpToolRegistry.confirmNote = '';
    McpToolRegistry.progressText = `conan install ${ref} running…`;
    // PkgRepository 六步链路（与 UI 软件仓库同一条：download→deploy→注册表）。
    // 终态带 conan 输出尾行——不能只按 exit≠0 拼"缺预编译二进制"预设文案，
    // 否则 conan 真实 stderr 被覆盖，归因被误导（如 zlib/0.3.0：实为版本解析拼错
    // ref，与二进制无关）
    const conanTail: string[] = [];
    PkgRepository.getInstance().installAsync(ref,
      (line: string) => {
        const t: string = line.trim();
        if (t !== '') {
          conanTail.push(t);
          if (conanTail.length > 3) { conanTail.shift(); }
        }
        McpToolRegistry.progressText = `[conan ${ref}] ${t}`.substring(0, 200);
      },
      (code: number) => {
        McpToolRegistry.asyncRunning = false;
        const out: string = conanTail.join(' | ').substring(0, 300);
        McpToolRegistry.progressText = code === 0
          ? `done: conan install ${ref} 完成 (exit 0${out !== '' ? `; ${out}` : ''})`
          : `failed: conan install ${ref} (exit ${code}${out !== '' ? `; ${out}` : ''})`;
      });
    return { content: `Task dispatched: conan install ${ref}. Call get_task_progress to track progress.`, isError: false };
  }

  private static conanUninstallPackage(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required'); }
    if (!McpToolRegistry.safePkgName(name)) { return McpToolRegistry.err(`invalid package name "${name}"`); }
    // 忙碌预检排在预览和执行两处，且先于本体探测（理由同 brewUninstallPackage）
    const occupied: McpToolResult | null = McpToolRegistry.previewBusy();
    if (occupied !== null) { return occupied; }
    if (McpToolRegistry.conanVersion() === '') {
      // 预览 / 执行两个阶段的回法同 brewUninstallPackage
      if (args['confirm'] === 'true') { return McpToolRegistry.err('Conan not installed'); }
      return { content: 'Conan not installed', isError: false };
    }
    if (args['confirm'] !== 'true') {
      return {
        content: `[PREVIEW] 将卸载 Conan 包 ${name}（conan remove + 部署目录清理）。`,
        isError: false,
      };
    }
    // 版本取账本已装版（卸载语义按当前安装版本）
    const ver: string = McpToolRegistry.run(
      `'${HOME}/usr/local/bin/python3' -m conans.conan list "${name}/*" 2>/dev/null | grep -m1 "^${name}" | head -1`).trim();
    const ref: string = ver !== '' ? `${name.split(' ')[0]}/${ver.split(' ')[1] ?? ''}` : name;
    const conanBusy: string = McpToolRegistry.asyncBusy();
    if (conanBusy !== '') {
      return McpToolRegistry.busyErr(`Busy (${conanBusy}). Use get_task_progress to track it, retry later.`);
    }
    McpToolRegistry.asyncRunning = true;
    McpToolRegistry.confirmNote = '';
    McpToolRegistry.progressText = `conan remove ${ref} running…`;
    PkgRepository.getInstance().conanRemove(ref)
      .then(() => {
        McpToolRegistry.asyncRunning = false;
        McpToolRegistry.progressText = `done: conan remove ${ref} 完成`;
      })
      .catch((e: Object) => {
        McpToolRegistry.asyncRunning = false;
        McpToolRegistry.progressText = `failed: conan remove ${ref} (${JSON.stringify(e).substring(0, 100)})`;
      });
    return { content: `Task dispatched: conan remove ${ref}. Call get_task_progress to track progress.`, isError: false };
  }

  // ── npm 包级与源（对齐 Node 页；NPM_BIN=npm-cli.js 全链——bin 软链不可用） ──

  private static npmInstall(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required'); }
    if (!McpToolRegistry.safePkgName(name)) { return McpToolRegistry.err(`invalid package name "${name}"`); }
    if (McpToolRegistry.run('node -v 2>/dev/null') === '') {
      return McpToolRegistry.err('Node.js not installed. Call install_runtime {lang:"node"} first.');
    }
    return McpToolRegistry.runAsync(`npm install -g ${name}`,
      `NO_COLOR=1 '${McpToolRegistry.NODE_BIN}' '${McpToolRegistry.NPM_BIN}' install -g ${name} --no-progress --no-fund --no-audit 2>&1`);
  }

  private static npmUninstall(args: Record<string, string>): McpToolResult {
    const name: string = McpToolRegistry.rawArg(args, 'name');
    if (name === '') { return McpToolRegistry.err('name required. Call npm_list_global first.'); }
    if (!McpToolRegistry.safePkgName(name)) { return McpToolRegistry.err(`invalid package name "${name}"`); }
    // 忙碌预检排在预览和执行两处（理由同 pipUninstall）
    const occupied: McpToolResult | null = McpToolRegistry.previewBusy();
    if (occupied !== null) { return occupied; }
    // Node 没装时预览就说明（只在执行时查的话：预览照常通过 → 弹确认 → 用户同意 → 回"未执行：
    // Node.js not installed"，白耗一次确认）。探测的就是执行命令用的那个 node
    if (McpToolRegistry.run(`'${McpToolRegistry.NODE_BIN}' -v 2>/dev/null`) === '') {
      return McpToolRegistry.err('Node.js not installed. Call install_runtime {lang:"node"} first.');
    }
    if (args['confirm'] !== 'true') {
      // 没有全局装这个包就不弹确认（npm 卸一个没装的包什么也不会发生）
      if (!McpToolRegistry.npmGlobalInstalled(name)) {
        return McpToolRegistry.err(`${name} is not installed globally (npm list -g).`);
      }
      return { content: `[PREVIEW] 将全局卸载 npm 包 ${name}（npm uninstall -g）。`, isError: false };
    }
    return McpToolRegistry.runAsync(`npm uninstall -g ${name}`,
      `NO_COLOR=1 '${McpToolRegistry.NODE_BIN}' '${McpToolRegistry.NPM_BIN}' uninstall -g ${name} 2>&1`);
  }

  /** 全局包是否装着：看 npm 的全局目录里有没有这个包的目录（npm uninstall -g 删的就是它）。
   *  全局目录问 npm 自己（用户可能改过 prefix）；目录定位不到时不做判断（不拦卸载） */
  private static npmGlobalInstalled(name: string): boolean {
    const root: string = McpToolRegistry.run(
      `'${McpToolRegistry.NODE_BIN}' '${McpToolRegistry.NPM_BIN}' root -g 2>/dev/null`);
    if (root === '' || /['"\s]/.test(root)) { return true; }
    return McpToolRegistry.run(`[ -d '${root}/${name}' ] && echo yes`) !== '';
  }

  private static npmRegistryGet(): McpToolResult {
    if (McpToolRegistry.run('node -v 2>/dev/null') === '') {
      return { content: 'Node.js not installed', isError: false };
    }
    const out: string = McpToolRegistry.run(`'${McpToolRegistry.NODE_BIN}' '${McpToolRegistry.NPM_BIN}' config get registry 2>/dev/null`);
    return { content: out !== '' ? out : 'registry not configured (npm default)', isError: false };
  }

  private static npmRegistrySet(args: Record<string, string>): McpToolResult {
    const url: string = McpToolRegistry.rawArg(args, 'url');
    if (url === '') { return McpToolRegistry.err('url required'); }
    // URL 白名单（与 UI 镜像管理同源集合 + 安全形态校验）
    const allowed: string[] = ['registry.npmmirror.com', 'registry.npmjs.org', 'npm.cnb.cool',
      'repo.huaweicloud.com', 'mirrors.cloud.tencent.com', 'registry.npmmirror.com'];
    if (!/^https:\/\/[a-z0-9.-]+\/?[a-z0-9/.-]*$/.test(url)) {
      return McpToolRegistry.err('url must be https:// form');
    }
    const host: string = url.replace(/^https:\/\//, '').split('/')[0];
    let ok: boolean = false;
    for (let i = 0; i < allowed.length; i++) {
      if (host === allowed[i] || host.endsWith('.' + allowed[i])) { ok = true; break; }
    }
    if (!ok) {
      return McpToolRegistry.err(`url host not allowed (${allowed.join(' / ')})`);
    }
    McpToolRegistry.run(`'${McpToolRegistry.NODE_BIN}' '${McpToolRegistry.NPM_BIN}' config set registry ${url} 2>&1`);
    return { content: `npm registry set to ${url}`, isError: false };
  }

  // ── brew PATH 优先（对齐 brew 页开关；托盘进程水化位 + BrewPathPrefs 同源） ──

  private static brewPriority(args: Record<string, string>): McpToolResult {
    const on: string = McpToolRegistry.rawArg(args, 'on');
    if (on === '') {
      // 查询：状态 + brew 终端环境注册态（官方 eval 行落位，按 .zshrc 实况）
      // + 块内序前 3 段。brew 的 PATH 段由 eval 行在开 shell 时现算提供，不在
      // 托管块 PATH 行里——只看段序判断不了 brew 是否优先
      // 开关状态以两个进程共用的存储为准（页面所在进程拨动开关后，本进程的静态位是旧值）
      const ctx0: common.Context | undefined = AppStorage.get<common.Context>('ui_context_ctx');
      const disk: boolean | null = ctx0 !== undefined ? BrewPathPrefs.read(ctx0) : null;
      if (disk !== null) { DevEnvPaths.brewPathPriority = disk; }
      const onNow: boolean = DevEnvPaths.brewPathPriority;
      const state: string = DevEnvPaths.brewShellenvState();
      const dirs: string[] = DevEnvPaths.currentDirs().slice(0, 3);
      const legacy: number = DevEnvPaths.brewLegacyResidue();
      const outside: number = DevEnvPaths.outsideBrewEvalCount();
      const stateDesc: string = state === 'none' ? '未注册' : '已注册（托管块内的 eval 行）';
      const switchDesc: string = state === 'none' ? `已${onNow ? '开启' : '关闭'}（brew 终端环境未注册，安装后按此生效）`
        : (onNow ? '已开启（Homebrew 固定排在最前）' : '已关闭（PATH 顺序可在应用「环境变量」页调整）');
      return {
        content: `brew PATH 优先: ${switchDesc}\n` +
          `brew 终端环境: ${stateDesc}\n` +
          `PATH 托管块序（前 3 段）: ${dirs.length > 0 ? dirs.join(' → ') : '（块内无静态目录段）'}\n` +
          (legacy > 0 ? `⚠ 托管块内仍有 ${legacy} 行旧版 brew 静态配置未迁移（进入应用 brew 页，或带 on 参数再调一次本开关，即自动迁移）\n` : '') +
          (outside > 0 ? '⚠ ~/.zshrc 托管块外有 brew eval 行——打开应用的 HarmonyBrew 页，或带 on 参数再调一次本开关，DevBox 会把它纳入管理（挪进托管块）。\n' : ''),
        isError: false,
      };
    }
    if (on !== 'true' && on !== 'false') {
      return McpToolRegistry.err('on must be "true" or "false" (omit to query)');
    }
    const want: boolean = on === 'true';
    const ctx = AppStorage.get<common.Context>('ui_context_ctx');
    // 拿不到应用上下文时选择保存不了（进程内的偏好位重启后会被旧值覆盖）：不改文件、不动
    // 偏好位，如实拒绝。照常改位 / 重写托管块的话，回执里再补一句"未能保存"，
    // 前后矛盾
    if (!ctx) {
      return {
        content: 'brew PATH 优先未完成：应用上下文不可用，无法保存你的选择；本次没有改动开关与 ~/.zshrc。请打开应用的 HarmonyBrew 页切换。',
        isError: true,
      };
    }
    const prevOn: boolean = DevEnvPaths.brewPathPriority;
    DevEnvPaths.brewPathPriority = want;
    // 托管块写不成时调用：选择不留，进程内偏好位退回——与页面开关一致（开关一起退回）。
    // 留着一个没落到文件上的选择，本进程后续重写托管块会按它给 eval 行落位，而用户看到的
    // 回执是"未完成"。只退回进程内的位，不动存储：回滚时若把本进程
    // 启动时读到的旧值写回磁盘，会覆盖另一个进程（应用页面）在那之后刚保存的
    // 新选择。
    const rollback = (): void => {
      DevEnvPaths.brewPathPriority = prevOn;
    };
    // 选择在 .zshrc 这边成功之后才落盘（先写存储再干活的话：回执报"未完成"而磁盘上已经
    // 记下了这次选择）。保存失败时开关此刻已经生效，如实说明重启后可能恢复
    const persist = (receipt: McpToolResult): McpToolResult => {
      if (BrewPathPrefs.write(ctx, want)) { return receipt; }
      return {
        content: `${receipt.content} 你的选择未能保存（应用存储写入失败），重启应用后可能恢复为之前的设置。`,
        isError: true,
      };
    };
    const kept: string = `开关保持${prevOn ? '开启' : '关闭'}`;
    if (McpToolRegistry.brewVersion() === '') {
      // brew 不在而块内还留着 eval 行（用户在终端手动 rm -rf 了 brew）→ 顺手
      // 摘掉，免得每次开 shell 都报 command not found
      if ((DevEnvPaths.brewEvalLineCount() > 0 || DevEnvPaths.outsideBrewEvalCount() > 0) &&
        !DevEnvPaths.stripBrewEnv()) {
        return persist({
          content: `HarmonyBrew 未安装，且 ~/.zshrc 托管块里残留的 brew eval 行清理失败（读取或写入失败），新开终端会报 command not found，请打开应用的 HarmonyBrew 页重试或手动删除该行。你的选择（${want ? '开启' : '关闭'}）已记下。`,
          isError: true,
        });
      }
      return persist({
        content: `HarmonyBrew 未安装，开关暂不生效；已记下你的选择（${want ? '开启' : '关闭'}），安装后按此生效。`,
        isError: false,
      });
    }
    // 读不出 ~/.zshrc 时托管块现状的探测结论都不可信：按失败处理
    if (!DevEnvPaths.zshrcReadable()) {
      rollback();
      return {
        content: `brew PATH 优先未完成：读取 ~/.zshrc 失败；${kept}，文件未改动。请打开应用的 HarmonyBrew 页重试。`,
        isError: true,
      };
    }
    // 托管块需要补写 / 迁移 brew 环境（旧版静态行残留、块外有官方 brew 行——在这里纳入
    // 管理、或装着 brew 块内却没有 eval 行）：走完整同步——只走 MCP 不进
    // 应用的用户在这里完成
    const synced: boolean = DevEnvPaths.brewEnvNeedsSync();
    if (synced && !DevEnvPaths.ensureBrewShellenv(want ? 1 : 0)) {
      rollback();
      return {
        content: `brew PATH 优先未完成：同步 brew 终端环境到 ~/.zshrc 托管块失败，${kept}。请打开应用的 HarmonyBrew 页重试。`,
        isError: true,
      };
    }
    // 开启：Homebrew 固定排到最前；关闭：不改文件
    if (want && !EnvFileModel.applyBrewTop()) {
      rollback();
      return {
        content: `brew PATH 优先未完成：改写 ~/.zshrc 失败，${kept}。请打开应用的 HarmonyBrew 页重试。`,
        isError: true,
      };
    }
    // 回执按文件实况：改写没成功不能报成功
    if (want && DevEnvPaths.brewShellenvState() !== 'managed-after') {
      rollback();
      return {
        content: `brew PATH 优先未完成：~/.zshrc 托管块里的 brew eval 行没有排到 PATH 行之后。${kept}。请打开应用的 HarmonyBrew 页查看。`,
        isError: true,
      };
    }
    return persist({
      content: want
        ? `brew PATH 优先已开启：Homebrew 固定排在 PATH 最前，新开终端生效${synced ? '；已把 brew 终端环境注册进托管块' : ''}。`
        : `brew PATH 优先已关闭：${synced ? '~/.zshrc 托管块里的 brew 环境行已同步' : '~/.zshrc 未改动'}，PATH 顺序可在应用「环境变量」页调整。`,
      isError: false,
    });
  }
}
