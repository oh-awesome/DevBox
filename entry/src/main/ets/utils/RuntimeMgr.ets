/**
 * RuntimeMgr —— 语言运行时页共享控制器（live 模式）
 *
 * 协议对齐：PolarisTerm DEVENV-SPEC §6（多版本装/切/卸 + <name>-registry.json 共用）
 * 与 §8（GUI 任务协议：单任务、相位进度、装卸落账）。
 * 已装检测：~/usr/local/<name>/<ver> 目录扫描 + current 链接目标
 * 可装列表：ArtifactsRepo manifest（category=runtime：BiShengJDK/lua/node/perl/php/python/rust）
 * 装卸切换：DevEnvInstall 六步 / DevEnvUninstall 三步 / DevEnvSwitch，成功后落账 DevEnvRegistry
 */
import { ArtifactsRepo, RepoVersion } from './ArtifactsRepo';
import { DevEnvInstall, InstallOp, InstallProgress, DevEnvUninstall, DevEnvSwitch, RecipeParser, Recipe, ActivateSpec, UninstallSpec, UninstallRc, StepSpec } from './DevEnvInstall';
import { TaskQueue } from './TaskQueue';
import hilog from '@ohos.hilog';
import { DevEnvRegistry } from './DevEnvRegistry';
import { DevEnvPaths } from './DevEnvPaths';
import { DiscoveryService } from './DiscoveryService';
import { DevTask } from './DevTask';
import fs from '@ohos.file.fs';
import { common } from '@kit.AbilityKit';
import { EnvStore } from './EnvStore';










const HOME: string = '/storage/Users/currentUser';

export interface RuntimeInstalled {
  vers: string[];    // 已装版本（降序）
  active: string;    // current 指向的版本（可为空）
}

export class RuntimeMgr {

  /** §8 单任务队列（全局）：形如 'lua|5.4.8'，空串=空闲 */
  static busyTask: string = '';

  /** 任务完成纪元：AppStorage 'runtime_epoch'，任何存活页面实例 @Watch 后自刷新 */
  private static bump(): void {
    const cur: number = Number(AppStorage.get<number>('runtime_epoch') ?? 0) + 1;
    AppStorage.setOrCreate('runtime_epoch', cur);
  }

  /** 跨进程任务锁（filesDir 主/托盘进程共享：UI 与 MCP 同时安装的文件层冲突防线——
   *  claim 写锁+心跳，release 清锁；MCP 侧执行前调 crossProcessBusy 判断） */
  private static LOCK_FILE: string = '';
  // 任务持有期间每 30 秒刷一次跨进程锁的心跳（见 claim）；-1 = 没有在跑的定时器
  private static HEARTBEAT: number = -1;

  private static lockPath(): string {
    if (RuntimeMgr.LOCK_FILE === '') {
      const ctx = AppStorage.get<common.UIAbilityContext>('ui_context_ctx');
      RuntimeMgr.LOCK_FILE = ctx !== undefined && ctx !== null ? `${ctx.filesDir}/busy.lock` : '';
    }
    return RuntimeMgr.LOCK_FILE;
  }

  private static writeLock(): void {
    const p: string = RuntimeMgr.lockPath();
    if (p === '') { return; }
    try {
      const f = fs.openSync(p, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, `${RuntimeMgr.busyTask}|${Date.now()}`);
      fs.closeSync(f.fd);
    } catch (_) {
    }
  }

  private static clearLock(): void {
    const p: string = RuntimeMgr.lockPath();
    if (p === '') { return; }
    try {
      fs.unlinkSync(p);
    } catch (_) {
    }
  }

  /** 跨进程任务判断（MCP 侧用）：锁存在且心跳新鲜（90s 内——长下载 progress 更新心跳）即忙 */
  static crossProcessBusy(): string {
    const p: string = RuntimeMgr.lockPath();
    if (p === '') { return ''; }
    try {
      fs.accessSync(p);
      const text: string = fs.readTextSync(p);
      const seg: string[] = text.split('|');
      const at: number = Number(seg[2] ?? '0');
      if (Date.now() - at < 90000) {
        return seg.length >= 2 ? `${seg[0]} ${seg[1]}` : '未知任务';
      }
    } catch (_) {
    }
    return '';
  }

  // ── 准备超时看门狗（卡"准备中"60s 自动取消——疑似网络不佳场景） ──
  // 任务 claim 后到首个进度回调之间卡死（下载 create 挂起/预检挂起等）无任何兜底，
  // 用户只能重启应用。60s 无进展 → 自动取消 + toast 说明。
  private static stageTimer: number = -1;
  private static stageGen: number = 0;

  private static armStageWatch(): void {
    RuntimeMgr.stageGen += 1;
    const myGen: number = RuntimeMgr.stageGen;
    if (RuntimeMgr.stageTimer >= 0) { clearTimeout(RuntimeMgr.stageTimer); }
    RuntimeMgr.stageTimer = setTimeout(() => {
      RuntimeMgr.stageTimer = -1;
      if (myGen !== RuntimeMgr.stageGen) { return; }   // 已被新任务/进度接管
      RuntimeMgr.onStageTimeout();
    }, 60000);
  }

  private static disarmStageWatch(): void {
    RuntimeMgr.stageGen += 1;   // 作废在途超时
    if (RuntimeMgr.stageTimer >= 0) {
      clearTimeout(RuntimeMgr.stageTimer);
      RuntimeMgr.stageTimer = -1;
    }
  }

  private static onStageTimeout(): void {
    if (RuntimeMgr.busyTask === '') { return; }
    DevEnvInstall.cancelWith('准备超时（60 秒无进展，疑似网络异常），已自动取消，可重新安装');
  }

  private static claim(pkg: string, ver: string): boolean {
    if (RuntimeMgr.busyTask !== '') {
      return false;
    }
    // 跨进程双向防线：托盘进程（MCP）正在安装时本进程内存 busyTask 为空——
    // 原实现直接 claim → 双进程并发写 ~/usr/local。查锁文件，命中则失败走排队路径
    const cross: string = RuntimeMgr.crossProcessBusy();
    if (cross !== '') {
      hilog.warn(0x0000, 'testTag', 'claim blocked by cross-process task: %{public}s', cross);
      return false;
    }
    RuntimeMgr.busyTask = `${pkg}|${ver}`;
    AppStorage.setOrCreate('runtime_busy', RuntimeMgr.busyTask);
    RuntimeMgr.writeLock();
    // 锁心跳定时器：安装靠进度回调刷锁，卸载 / 切换全程可能一个进度都不报——大包删目录
    // 超过 90 秒后另一进程会把锁当成停摆而并发进入
    if (RuntimeMgr.HEARTBEAT >= 0) { clearInterval(RuntimeMgr.HEARTBEAT); }
    RuntimeMgr.HEARTBEAT = setInterval((): void => {
      if (RuntimeMgr.busyTask !== '') { RuntimeMgr.writeLock(); }
    }, 30000);
    return true;
  }

  /** 异常 → 一行说明：错误对象取 message，其他按文本（回执里不带 "Error: " 前缀） */
  private static errText(e: Object): string {
    return e instanceof Error ? e.message : `${e}`;
  }

  /** 回执是不是"装上了，但安装账本没写成"——调用方据此按成功处理并如实提示
   *  （运行时文件都在，只是安装记录缺失；重新安装一次即可修复） */
  static ledgerFailed(msg: string): boolean {
    return msg.startsWith('已安装但登记失败') || msg.startsWith('已切换但登记失败');
  }

  /** "登记失败"的回执里属于账本读不出的那一类（文件在却读不了 / 内容不是合法账本）：账本写入
   *  都是先读后写，这时重装同样登记不上——"卸载后重新安装可修复"
   *  修复指引不能说 */
  static ledgerUnreadable(msg: string): boolean {
    return msg.indexOf('安装账本读取失败') >= 0;
  }

  /** 排队中的任务被移出队列（取消）时，回调给调用方的结果：run 没有执行。页面收到它只复位
   *  自己的忙碌显示、不再弹回执（取消动作自己有提示）；MCP 派发链据此以失败收尾，不停在"启动中" */
  static readonly QUEUED_REMOVED: string = '已从队列移除，未执行';

  static dropped(msg: string): boolean {
    return msg === RuntimeMgr.QUEUED_REMOVED;
  }

  private static release(): void {
    if (RuntimeMgr.HEARTBEAT >= 0) {
      clearInterval(RuntimeMgr.HEARTBEAT);
      RuntimeMgr.HEARTBEAT = -1;
    }
    RuntimeMgr.busyTask = '';
    AppStorage.setOrCreate('runtime_busy', '');
    RuntimeMgr.clearLock();
    // 任务完成 → 统一数据层本地纠正（ensureLocal 内部 DevTask.shell 异步扫描）
    EnvStore.ensureLocal(true);
    // bump 必须等异步扫描完成后再触发——否则 epoch→refresh→detectInstalled 拿到旧数据
    setTimeout(() => { RuntimeMgr.bump(); }, 800);
  }

  /** 手动失效已装缓存（外部变更后调用；release 内部也会失效） */
  static invalidateDetect(): void {
    EnvStore.ensureLocal(true);
  }

  /**
   * 检测某运行时的已装版本与活跃版本。
   * 数据源 = EnvStore 统一数据层（安装账本为源 + shell 异步纠正），切页零 shell；
   * 纠正完成 / 任务完成会 bump epoch，页面 @Watch 自动刷新。
   */
  static detectInstalled(name: string): RuntimeInstalled {
    EnvStore.ensureLocal();
    const snap = EnvStore.installed(name);
    const vers: string[] = snap.vers.slice();
    vers.sort((a: string, b: string) => RuntimeMgr.verCmp(b, a));
    return { vers: vers, active: snap.active };
  }

  /** 语义化版本比较（降序用 b-a；数字段逐位比） */
  static verCmp(a: string, b: string): number {
    const pa: string[] = a.replace(/[^0-9.].*$/, '').split('.');
    const pb: string[] = b.replace(/[^0-9.].*$/, '').split('.');
    const n: number = Math.max(pa.length, pb.length);
    for (let i = 0; i < n; i++) {
      const x: number = Number(pa[i]) || 0;
      const y: number = Number(pb[i]) || 0;
      if (x !== y) {
        return x - y;
      }
    }
    return 0;
  }

  /** 拉取可装版本（EnvStore 统一远程目录：manifest 一次全量拉取按包切片） */
  static fetchAvailable(pkgName: string, onDone: (list: RepoVersion[]) => void): void {
    EnvStore.ensureRemote();
    const cached: RepoVersion[] = EnvStore.available(pkgName);
    if (cached.length > 0) {
      onDone(cached);
      return;
    }
    // 远程未就绪：等一个 epoch 再取（manifest 加载完成会 bump envstore_epoch）
    let tries: number = 0;
    const timer: number = setInterval(() => {
      tries++;
      const list: RepoVersion[] = EnvStore.available(pkgName);
      if (list.length > 0 || EnvStore.remoteReady()) {
        clearInterval(timer);
        onDone(EnvStore.available(pkgName));
      }
      // 上限 20 次（10s）：离线/慢网时 remoteReady 永不真 → 不设上限会永久轮询 +
      // 闭包持已销毁页面（stallAbort 风暴同族）
      if (tries >= 20) {
        clearInterval(timer);
        onDone(EnvStore.available(pkgName));
      }
    }, 500);
  }

  /**
   * 配方解析（陈旧缓存兜底）：内存快照解析失败 → 强制刷新 manifest 重试一次（最多 6s）→ 仍失败回 null。
   * 场景：启动后台指纹对比未完成时用户已操作，磁盘缓存旧 manifest 缺协议段（fail loud 前的最后自救）。
   * 制品目录里没有的已装版本先看安装账本的清单快照（EnvStore.withLedger）：离线时卸载不必等这 6 秒。
   */
  private static recipeOf(kind: string, pkgName: string, ver: string,
    pick: (rv: RepoVersion) => Object | null,
    onReady: (spec: Object | null, refreshed: boolean) => void): void {
    // 先把磁盘上的制品目录读进内存（本进程还没读过时）：离线时目录只可能在磁盘上
    EnvStore.ensureRemote();
    const tryPick = (): Object | null => {
      // 制品目录里没有的已装版本看安装账本的清单快照（装的时候记下了配方）
      const list: RepoVersion[] = EnvStore.withLedger(pkgName);
      for (let i = 0; i < list.length; i++) {
        if (list[i].ver === ver) {
          const s: Object | null = pick(list[i]);
          if (s !== null) {
            return s;
          }
        }
      }
      return null;
    };
    const first: Object | null = tryPick();
    if (first !== null) {
      onReady(first, false);
      return;
    }
    // 卸载：制品目录是本次会话刚从网络拉回来的（10 分钟内）时，里面就是没有这个版本（装过之后
    // 被下架的孤儿版本），不必再刷新、再等 6 秒——一律刷新并轮询到超时的话，孤儿版本的卸载从
    // 调用到入队空等约 6 秒，期间不在队列里、没有进度，MCP 的 get_task_progress 报 Idle。
    //
    // 安装、切换仍然刷新一次：调用方点名要装的版本可能是制品目录刚发布的（按版本号安装的
    // MCP 调用不在页面上刷新目录），这 10 分钟窗口里不刷新就装不上
    if (kind === 'uninstall' && EnvStore.catalogFresh()) {
      onReady(null, false);
      return;
    }
    // 缺失 → 强制刷新（discovery 指纹对比 + 必要时拉新 manifest），轮询至多 6s；刷新一旦完成
    // 而版本仍然查不到，也不必等满
    EnvStore.ensureRemote(true);
    let waited = 0;
    const timer: number = setInterval(() => {
      waited += 400;
      const s: Object | null = tryPick();
      if (s !== null || EnvStore.catalogFresh() || waited >= 6000) {
        clearInterval(timer);
        onReady(s, true);
      }
    }, 400);
  }

  /** 安装某版本（六步 + 相位进度 0-100 + 成功落账） */
  /** 包名/版本白名单（UI 与 MCP 双入口共用）——远程 manifest 值会拼入 shell
   *  脚本（回滚/链接链），白名单是最外层防线（拒绝引号/分号/
   *  反引号/$() 等元字符）。首字符限字母或 @（scope 包名）。 */
  static safeNameVer(t: string): boolean {
    return /^[A-Za-z0-9@][A-Za-z0-9@\/._+\-]*$/.test(t);
  }

  static install(pkgName: string, rv: RepoVersion,
    onProgress: (pct: number, text: string) => void,
    onDone: (ok: boolean, msg: string) => void): void {
    // 白名单闸门：任一不合法即拒绝（fail-loud，防 shell 注入下游）
    if (!RuntimeMgr.safeNameVer(pkgName) || !RuntimeMgr.safeNameVer(rv.ver)) {
      onDone(false, `非法的包名或版本号：${pkgName} ${rv.ver}`);
      return;
    }
    let provides: string[] = [];
    try {
      provides = JSON.parse(rv.provides) as string[];
    } catch (_) {
      provides = [];
    }
    // 安装协议：install 配方驱动（缺失即失败——manifest 侧责任；陈旧缓存兜底刷一次）
    RuntimeMgr.recipeOf('install', pkgName, rv.ver, (cur: RepoVersion): Object | null =>
      RecipeParser.parse('install', cur.installRaw, pkgName, cur.ver, cur.kernel), (spec: Object | null) => {
      if (spec === null) {
        onDone(false, `manifest 未提供 ${pkgName} ${rv.ver} 的 install 配方（已刷新重试）`);
        return;
      }
      const recipe = spec as Recipe;
      const op: InstallOp = {
        kind: 'install',
        name: pkgName,
        ver: rv.ver,
        url: ArtifactsRepo.resolveUrl(rv),
        sha256: rv.sha256,
        size: rv.sizeBytes,
        recipe: recipe,
      };
      // P1 分队列：G1 忙时入队（排队提示）而非拒绝；完成时 TaskQueue.done 调度队首
      const pos: number = TaskQueue.enqueue({
        id: `install_${pkgName}_${rv.ver}`,
        label: `安装 ${pkgName} ${rv.ver}`,
        group: 'runtime',
        onDrop: (): void => { onDone(false, RuntimeMgr.QUEUED_REMOVED); },
        run: (): void => {
          if (!RuntimeMgr.claim(pkgName, rv.ver)) {
            TaskQueue.done('runtime');
            onDone(false, '已有任务进行中（本页或 AI/MCP 通道），请稍候重试');
            return;
          }
          // claim 之后的收尾只走这一个口：任务体同步抛异常（配方 / 账本数据畸形）时也必须
          // release → 推进队列 → 回调，否则 busyTask 不清、锁心跳一直续锁，另一个进程会被
          // 一直判忙直到本进程重启
          let finished: boolean = false;
          const finish = (ok: boolean, msg: string): void => {
            if (finished) { return; }
            finished = true;
            RuntimeMgr.disarmStageWatch();   // 任务终态：清在途看门狗（幂等）
            RuntimeMgr.release();
            TaskQueue.done('runtime');
            onDone(ok, msg);
          };
          try {
            RuntimeMgr.armStageWatch();   // claim 后无首个进度 60s → 自动取消（网络挂起兜底）
            DevEnvInstall.install(op, (p: InstallProgress) => {
              RuntimeMgr.disarmStageWatch();   // 首个进度到达：看门狗退役（幂等）
              onProgress(Math.max(2, p.percent), p.text);
            }, (ok: boolean, msg: string) => {
              let resOk: boolean = ok;
              let resMsg: string = msg;
              if (ok) {
                try {
                  const snap: Record<string, Object> = {};
                  snap['path'] = rv.path;
                  snap['sha256'] = rv.sha256;
                  snap['size'] = rv.sizeBytes;
                  snap['provides'] = JSON.stringify(provides);
                  // 配方也记下来：制品目录没有加载成功时（离线、应用卸载重装后应用数据是
                  // 空的），卸载、切换按账本里的这份配方执行（EnvStore.fromSnapshot）
                  snap['kernel'] = rv.kernel;
                  snap['install'] = rv.installRaw;
                  snap['activate'] = rv.activateRaw;
                  snap['uninstall'] = rv.uninstallRaw;
                  DevEnvRegistry.put(pkgName, rv.ver, snap);
                } catch (e) {
                  resOk = false;
                  resMsg = `已安装但登记失败：${RuntimeMgr.errText(e)}`;
                }
              }
              finish(resOk, resMsg);
            });
          } catch (e) {
            const msg: string = `安装 ${pkgName} ${rv.ver} 失败：${RuntimeMgr.errText(e)}`;
            // 通知安装执行器：回滚已落盘的残骸、清掉它在途的状态与句柄（它会经完成回调走到 finish，
            // finished 标志保证只收尾一次）。回滚路径自身抛异常也不能盖住这次失败。
            // 完成回调已经收过尾时不再取消：那时队列可能已经推进到下一个任务，取消会落到它的头上
            if (!finished) {
              try { DevEnvInstall.cancelWith(msg); } catch (_) {
              }
            }
            finish(false, msg);
          }
        },
      });
      if (pos === -1) {
        onDone(false, '已在队列中，请勿重复添加');
        return;
      }
      if (pos > 0) {
        onProgress(2, `已加入队列（第 ${pos} 位）`);
      }
    });
  }

  /**
   * 通用工具安装（manifest tool 类）。
   * 与 install() 的步骤完全相同（行为差异完全由 manifest
   * 配方决定——两者在 current 链接上也没有差异）。
   * 所以直接委托 install()。
   */
  static installTool(pkgName: string, rv: RepoVersion,
    onProgress: (pct: number, text: string) => void,
    onDone: (ok: boolean, msg: string) => void): void {
    RuntimeMgr.install(pkgName, rv, onProgress, onDone);
  }

  /** 已装工具版本探测（经统一数据层：账本 + 纠正，无独立通道） */

  /**
   * 装完运行时自动配对包源（pip/npm/maven；全部两段异步命令，零 shell 控制结构）。
   * 仅当用户尚未配置时写入（不覆盖任何已有配置）。
   */

  /** 切换活跃版本（activate 配方驱动；缺失时强制刷新重试一次）。
   *  onProgress 可选：传入时排队提示走进度通道（与 install / uninstall 一致），onDone 只在任务有了
   *  结果时回调；不传时（语言环境页）排队提示仍由 onDone 带回——页面据此弹提示 */
  static setActive(name: string, ver: string, onDone: (ok: boolean, msg: string) => void,
    onProgress?: (pct: number, text: string) => void): void {
    RuntimeMgr.recipeOf('activate', name, ver, (cur: RepoVersion): Object | null =>
      RecipeParser.parse('activate', cur.activateRaw, name, cur.ver, cur.kernel), (spec: Object | null) => {
      if (spec === null) {
        onDone(false, `manifest 未提供 ${name} ${ver} 的 activate 配方（已刷新重试）`);
        return;
      }
      const pos: number = TaskQueue.enqueue({
        id: `activate_${name}_${ver}`,
        label: `切换 ${name} ${ver}`,
        group: 'runtime',
        onDrop: (): void => { onDone(false, RuntimeMgr.QUEUED_REMOVED); },
        run: (): void => {
          if (!RuntimeMgr.claim(name, ver)) {
            TaskQueue.done('runtime');
            onDone(false, '已有任务进行中（本页或 AI/MCP 通道），请稍候重试');
            return;
          }
          // 同 install：收尾只走 finish（任务体同步抛异常也不能把忙碌状态留下）
          let finished: boolean = false;
          const finish = (ok: boolean, msg: string): void => {
            if (finished) { return; }
            finished = true;
            RuntimeMgr.release();
            TaskQueue.done('runtime');
            onDone(ok, msg);
          };
          try {
            DevEnvSwitch.switch(name, ver, spec as ActivateSpec, () => {
            }, (ok: boolean, msg: string) => {
              // 切换不改安装账本：账本记的是装了哪些版本，切换只改安装目录下的 current 链接。
              // 不能把该包的每条记录都改成切换后的版本——那样旧版本的记录没了（卸载旧版本时
              // 删不到自己的记录），别的应用登记的记录也会被改写。
              // 进程内的已装快照则要同步：活跃版本不靠它表达（看 current 链接），但切换刚完成
              // 时快照里还是旧版本，紧接着的状态查询 / 卸载预检会按旧版本算
              if (ok) {
                EnvStore.noteActive(name, ver);
              }
              finish(ok, msg);
            });
          } catch (e) {
            finish(false, `切换 ${name} ${ver} 失败：${RuntimeMgr.errText(e)}`);
          }
        },
      });
      if (pos === -1) {
        onDone(false, '已在队列中，请勿重复添加');
        return;
      }
      if (pos > 0) {
        // 排队提示不能走 onDone（传了进度回调时）：onDone 是"这个任务有结果了"——MCP 派发链把它
        // 当本次任务的结果收尾，进度记成"failed: 已加入队列（第 N 位）"、启动标记也被清掉，
        // 而任务其实排着队、稍后才执行。install / uninstall 一直走 onProgress
        if (onProgress !== undefined) {
          onProgress(3, `已加入队列（第 ${pos} 位）`);
        } else {
          onDone(false, `已加入队列（第 ${pos} 位）`);
        }
      }
    });
  }

  /** 取某版本的 activate 配方（同步读缓存）：制品目录里没有这个版本时看安装账本的清单快照
   *  （离线卸载后剩余版本顶替 current 也要激活配方） */
  private static activateRecipeOf(name: string, ver: string): ActivateSpec | null {
    const rv: RepoVersion | null = EnvStore.entryOf(name, ver);
    if (rv === null) { return null; }
    return RecipeParser.parse('activate', rv.activateRaw, name, ver, rv.kernel) as ActivateSpec | null;
  }

  /** 卸载某版本（三步：删目录→清理链接/PATH→自愈链；剩余版本自动顶替 current） */
  static uninstall(pkgName: string, ver: string, available: RepoVersion[],
    onProgress: (pct: number, text: string) => void,
    onDone: (ok: boolean, msg: string) => void): void {
    // 白名单闸门（与 install 对称）：包名/版本会拼进回滚与链接清理的 shell 片段
    if (!RuntimeMgr.safeNameVer(pkgName) || !RuntimeMgr.safeNameVer(ver)) {
      onDone(false, `非法的包名或版本号：${pkgName} ${ver}`);
      return;
    }
    // uninstall 配方（取该版本条目；缺失时按 recipeOf 的规则处理：目录是刚同步的就不等刷新）
    RuntimeMgr.recipeOf('uninstall', pkgName, ver, (cur: RepoVersion): Object | null =>
      RecipeParser.parse('uninstall', cur.uninstallRaw, pkgName, cur.ver, cur.kernel),
      (spec: Object | null, refreshed: boolean) => {
      let useSpec: UninstallSpec | null = spec as UninstallSpec;
      let orphan: boolean = false;
      if (useSpec === null && !RuntimeMgr.inCatalog(pkgName, ver)) {
        // 这个版本不在制品目录里（装过之后被下架 / 目录更新后不再收录），没有 uninstall 配方
        // 可查。已装版本是"账本 ∪ 目录扫描"认定的，这种版本照样列在卸载范围里——若直接回
        // "manifest 未提供 … 的 uninstall 配方"，工具页卸载到它这里就中断，后面的版本也不再
        // 处理。版本目录是 DevBox 的固定布局，按通用卸载处理：删版本目录，
        // 收尾与配方卸载相同（摘 PATH 目录段、清悬空链接、删安装记录、剩余版本顶替）
        orphan = true;
        useSpec = RuntimeMgr.genericUninstall();
      }
      if (useSpec === null) {
        // 回执如实：只有真的刷新过制品目录才说"已刷新重试"
        onDone(false, `manifest 未提供 ${pkgName} ${ver} 的 uninstall 配方${refreshed ? '（已刷新重试）' : ''}`);
        return;
      }
      const finalSpec: UninstallSpec = useSpec;
      // remaining 与要摘的配方行在任务真正开始执行时再算（见 run 内）：入队时算会把
      // 排队期间已经卸掉的版本算进去——UI 上连点两个版本、MCP 逐版本卸载时，第二个任务
      // 入队时第一个还没卸完，最后一个版本被当成"还有剩余"：配方行不摘、current 被
      // 切向已删除的版本
      const pos: number = TaskQueue.enqueue({
        id: `uninstall_${pkgName}_${ver}`,
        label: `卸载 ${pkgName} ${ver}`,
        group: 'runtime',
        onDrop: (): void => { onDone(false, RuntimeMgr.QUEUED_REMOVED); },
        run: (): void => {
          if (!RuntimeMgr.claim(pkgName, ver)) {
            TaskQueue.done('runtime');
            onDone(false, '已有任务进行中（本页或 AI/MCP 通道），请稍候重试');
            return;
          }
          // 同 install：收尾只走 finish。uninstallRc 会对每个已装版本解析配方，数据畸形时抛异常
          let finished: boolean = false;
          const finish = (ok: boolean, msg: string): void => {
            if (finished) { return; }
            finished = true;
            RuntimeMgr.release();
            TaskQueue.done('runtime');
            onDone(ok, msg);
          };
          try {
            // 已装版本 / 活跃版本以任务开始时磁盘上的为准（installedNow）：快照缓存冷时只有
            // 账本登记的版本、活跃版本为空，目录里没登记的版本不算"剩余"
            const st: RuntimeInstalled = RuntimeMgr.installedNow(pkgName);
            const remaining: string[] = st.vers.filter(v => v !== ver);
            DevEnvUninstall.uninstall({
              kind: 'uninstall',
              name: pkgName,
              ver: ver,
              remaining: remaining,
              activeBefore: st.active,
              spec: finalSpec,
              activateOf: (v: string): ActivateSpec | null => RuntimeMgr.activateRecipeOf(pkgName, v),
              rc: RuntimeMgr.uninstallRc(pkgName, remaining, st.vers),
              orphan: orphan,
            }, (p: InstallProgress) => {
              onProgress(Math.max(3, Math.round(p.step / (p.totalSteps + 1) * 100)), p.text);
            }, (ok: boolean, msg: string) => {
              finish(ok, msg);
            });
          } catch (e) {
            finish(false, `卸载 ${pkgName} ${ver} 失败：${RuntimeMgr.errText(e)}`);
          }
        },
      });
      if (pos === -1) {
        onDone(false, '已在队列中，请勿重复添加');
        return;
      }
      if (pos > 0) {
        onProgress(3, `已加入队列（第 ${pos} 位）`);
      }
    });
  }

  /** 工具目录里已经列不出任何版本时的整目录清理（通用工具页「卸载」的兜底分支）。与逐版本
   *  卸载走同一条任务队列和跨进程锁：不能在页面直接删目录、不排队也不看另一个进程——那边正在
   *  安装同一个工具时，会把装到一半的目录删掉。目录删掉之后清掉指向它的命令链接与包装脚本，
   *  再删掉安装账本里这个工具的记录（版本目录已经不在，这些记录是残留；留着的话页面照旧
   *  显示已安装）。回执：成功时为空串，或者以「；」开头的附注（命令链接或安装记录没清理干净）；
   *  失败时为原因 */
  static purgeToolDir(pkgName: string, onProgress: (pct: number, text: string) => void,
    onDone: (ok: boolean, msg: string) => void): void {
    if (!RuntimeMgr.safeNameVer(pkgName)) {
      onDone(false, `非法的包名：${pkgName}`);
      return;
    }
    const dir: string = `${HOME}/usr/local/${pkgName}`;
    const pos: number = TaskQueue.enqueue({
      id: `uninstall_${pkgName}_dir`,
      label: `卸载 ${pkgName}`,
      group: 'runtime',
      onDrop: (): void => { onDone(false, RuntimeMgr.QUEUED_REMOVED); },
      run: (): void => {
        if (!RuntimeMgr.claim(pkgName, '目录清理')) {
          TaskQueue.done('runtime');
          onDone(false, '已有任务进行中（本页或 AI/MCP 通道），请稍候重试');
          return;
        }
        let finished: boolean = false;
        const finish = (ok: boolean, msg: string): void => {
          if (finished) { return; }
          finished = true;
          RuntimeMgr.release();
          TaskQueue.done('runtime');
          onDone(ok, msg);
        };
        try {
          // 以任务开始执行时的目录为准：排队期间这个工具可能已经装上了版本（或者刚才没读出来），
          // 这时不能把整个目录删掉，改由逐版本卸载处理
          const now: RuntimeInstalled = RuntimeMgr.installedNow(pkgName);
          if (now.vers.length > 0) {
            finish(false, `${pkgName} 的目录里有版本 ${now.vers.join(' / ')}，请重新点「卸载」`);
            return;
          }
          onProgress(40, '删除目录…');
          // 与版本目录的删除相同：删除之后查一次目录还在不在，以查到的结果为准
          const lines: string[] = [];
          DevTask.shell(`rm -rf '${dir}' 2>&1; echo "EXIT=$?"; ls -d '${dir}' 2>/dev/null || echo GONE`,
            (t: string, _e: boolean) => { lines.push(t.trim()); },
            (_ok: boolean, _d: string) => {
              if (lines.join('|').indexOf('GONE') < 0) {
                finish(false, '删除目录失败，请确认目录未被占用后重试');
                return;
              }
              onProgress(85, '清理命令链接与安装记录…');
              const delNote: string = DevEnvRegistry.del(pkgName, '') ? '' : `；${DevEnvRegistry.delFailNote()}`;
              DevEnvUninstall.sweepToolLinksNote(pkgName, (note: string): void => {
                finish(true, note + delNote);
              });
            });
        } catch (e) {
          finish(false, `卸载 ${pkgName} 失败：${RuntimeMgr.errText(e)}`);
        }
      },
    });
    if (pos === -1) {
      onDone(false, '已在队列中，请勿重复添加');
      return;
    }
    if (pos > 0) {
      onProgress(3, `已加入队列（第 ${pos} 位）`);
    }
  }

  /** 卸载任务开始时磁盘上的已装版本与活跃版本（快照缓存 ∪ 目录清单，链接现读）。缓存冷时
   *  快照里只有账本登记的版本、活跃版本为空（目录扫描与 current 链接是异步纠正才回填的）——
   *  只按它算，目录里没登记的版本不算"剩余"，最后一个登记版本会被当成最后一个版本处理
   *  （摘 PATH 段、清 current）；回执也会把"卸前本来就是活跃版本"说成"活跃已切至"
   *  。工具页卸载与 MCP uninstall_tool 预览取卸载范围时同样用它，
   *  否则缓存一冷就把目录里没登记的版本漏在范围外 */
  static installedNow(pkgName: string): RuntimeInstalled {
    const st: RuntimeInstalled = RuntimeMgr.detectInstalled(pkgName);
    const vers: string[] = st.vers.slice();
    let active: string = st.active;
    const base: string = `${HOME}/usr/local/${pkgName}`;
    try {
      const names: string[] = fs.listFileSync(base);
      for (let i = 0; i < names.length; i++) {
        const n: string = names[i];
        // 版本目录一律是目录：工具目录里散落的普通文件不算已装版本（否则最后一个真正的版本
        // 卸掉后会被当成"还有剩余版本"，不摘 ~/.zshrc，current 还可能重连到它上面）
        if (n !== '' && n !== 'current' && !n.startsWith('.') && vers.indexOf(n) < 0 &&
          RuntimeMgr.isDir(`${base}/${n}`)) {
          vers.push(n);
        }
      }
    } catch (_) {
    }
    // SDK 的 fileIo 没有 readLink 接口（只有 symlink / lstat）：读链接目标沿用仓库约定——shell readlink
    // （DevEnvPaths.readCurrentVersion，读不到返回空串）
    const target: string = DevEnvPaths.readCurrentVersion(pkgName);
    if (target !== '') {
      const seg: string[] = target.split('/');
      const last: string = seg[seg.length - 1];
      if (vers.indexOf(last) >= 0) { active = last; }
    } else if (!DevEnvUninstall.currentValid(pkgName)) {
      // current 不存在 = 没有活跃版本（缓存里那个是旧的）
      active = '';
    }
    vers.sort((a: string, b: string): number => RuntimeMgr.verCmp(b, a));
    return { vers: vers, active: active };
  }

  /** 路径存在且是目录 */
  private static isDir(path: string): boolean {
    try {
      return fs.statSync(path).isDirectory();
    } catch (_) {
      return false;
    }
  }

  /** 不在制品目录里的版本的通用卸载配方：只删版本目录（{prefix} = ~/usr/local/<名>/<版本>，
   *  目录不存在也算成功），收尾（摘 PATH 段 / 清链接 / 删账本 / 剩余版本顶替 current）由
   *  卸载链统一处理——与配方卸载的常规形态一致。
   *  每次现拼一份（ ArkTS 下带嵌套字面量的静态字段初始化过不了类型检查，分步声明再组） */
  private static genericUninstall(): UninstallSpec {
    // ArkTS 下 Record<string, Object> 的非空字面量过不了类型检查：先建空表再逐项赋值（同 McpServer 的写法）
    const params: Record<string, Object> = {};
    params['target'] = '{prefix}';
    const step: StepSpec = {
      id: 'remove_dir', title: '删除版本目录', action: 'remove_dir', weight: 1,
      optional: false, params: params
    };
    const spec: UninstallSpec = {
      steps: [step],
      autoActivate: 'highest_remaining',
      onLastRemoved: 'clear_current_and_block',
    };
    return spec;
  }

  /** 该版本此刻查不查得到制品目录条目——制品目录里没有时看安装账本的清单快照
   *  （recipeOf 刷新之后再问，结论是当前的） */
  private static inCatalog(pkgName: string, ver: string): boolean {
    return EnvStore.entryOf(pkgName, ver) !== null;
  }

  /** 卸载收尾要摘的配方行：只剩最后一个版本时这些行才没人用（还有剩余版本时照旧）。
   *  该包各个版本的安装配方都算——版本之间配方不同时，早先版本装进块的行也要摘。
   *  all = 卸载前的全部已装版本：其中不在制品目录里的、或配方解析不了的，它写进块的行
   *  摘不到——ownUnknown 置位，回执里如实说明 */
  private static uninstallRc(pkgName: string, remaining: string[], all: string[]): UninstallRc {
    const rc: UninstallRc = { lines: [], shared: null, ownUnknown: false };
    if (remaining.length > 0) {
      return rc;
    }
    // 制品目录里没有的已装版本从账本快照补（见 EnvStore.withLedger）
    const list: RepoVersion[] = EnvStore.withLedger(pkgName);
    for (let v: number = 0; v < all.length; v++) {
      let known: boolean = false;
      for (let i: number = 0; i < list.length; i++) {
        if (list[i].ver === all[v]) { known = true; break; }
      }
      if (!known) { rc.ownUnknown = true; }
    }
    for (let i = 0; i < list.length; i++) {
      const inst: Object | null = RecipeParser.parse('install', list[i].installRaw, pkgName,
        list[i].ver, list[i].kernel);
      if (inst === null) {
        // 只有已装过的版本才要紧：目录里别的版本解析失败与这次卸载无关
        if (all.indexOf(list[i].ver) >= 0) { rc.ownUnknown = true; }
        continue;
      }
      const ls: string[] = RecipeParser.shellRcLines(pkgName, list[i].ver, inst as Recipe);
      for (let k = 0; k < ls.length; k++) {
        if (rc.lines.indexOf(ls[k]) < 0) { rc.lines.push(ls[k]); }
      }
    }
    rc.shared = RecipeParser.sharedShellRcLines(pkgName);
    return rc;
  }

  /** 取消进行中的安装 */
  static cancel(): void {
    DevEnvInstall.cancel();
  }
}
