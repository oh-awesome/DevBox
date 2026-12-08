/**
 * 通用工具 —— 制品仓目录驱动（manifest tool 类，65+ 工具）
 * 数据源：EnvStore 统一数据层
 * 布局：brew 软件中心同款——DevSegmentTabs（软件仓库/
 * 已安装，每 tab 独立搜索）+ 左列表（BrewListRow 38%）+ 右详情卡（操作
 * 与进度集中）。性能：视图模型 rows 在数据侧一次收口（tab×搜索×装态），
 * 渲染层只读现成行——在渲染层做 detail×18/row×N 重复全表扫描 + @State 元素级
 * 观察注册（每渲染 4000+ tracked reads）是切换卡顿根因；@Builder 参数化
 * 使详情数据每帧只算一次。操作按钮在 tap 时按名回查 ToolPkg（事件上下
 * 文 O(n)，零渲染成本）。
 */
import { DevTheme } from '../common/DevTheme';
import { DevPageHeader, DevChip, DevInput, DevToast, DevConfirm, DevPagination, PageCalc, DevRowProgress, DevKVRow, DevCard, DevBtn, DevSegmentTabs } from '../common/component';
import { BrewListRow } from '../common/brewcomponents';
import { DevTask } from '../utils/DevTask';
import fs from '@ohos.file.fs';
import { RepoVersion } from '../utils/ArtifactsRepo';
import { RuntimeMgr, RuntimeInstalled } from '../utils/RuntimeMgr';
import { TaskQueue } from '../utils/TaskQueue';
import { EnvStore } from '../utils/EnvStore';
import { DevEnvPaths } from '../utils/DevEnvPaths';
import { DevEnvUninstall } from '../utils/DevEnvInstall';

const HOME: string = '/storage/Users/currentUser';
/** BrewListRow 行高（名称+desc+meta 三行——与 brew 页同规格） */
const ROW_H: number = 66;

interface ToolPkg {
  name: string;
  summary: string;
  versions: RepoVersion[];
}

/** 行视图模型（渲染层只读——派生字段数据侧收口） */
interface ToolRow {
  name: string;
  summary: string;
  ver: string;         // 展示版本（已装非?→已装版，否则最新）
  meta: string;        // 已安装 | sizeLabel
  latest: string;      // 最新版（队列 id / 更新目标）
  sizeLabel: string;
  installed: boolean;
  canUpdate: boolean;
  providesStr: string; // provides 命令逗号串（搜索用——"find" 命中 "findutils"）
}

const EMPTY_ROW: ToolRow = {
  name: '', summary: '', ver: '', meta: '', latest: '', sizeLabel: '',
  installed: false, canUpdate: false, providesStr: '',
};

let cachedCatalog: ToolPkg[] = [];
// 进程级安装状态（切页后恢复 UI 进度）
let gBusyName: string = '';
let gBusyPct: number = -1;
let cachedCatalogSig: string = '';
let cachedProbe: string[] = [];
let cachedInstalled: string[] = [];

/** 已装的各个版本（探测结果里用逗号隔开）是否都比制品目录里的最新版旧——提示「更新到」的条件 */
function allOlderThanLatest(vers: string, latest: string): boolean {
  const parts: string[] = vers.split(', ');
  if (parts.length === 0) { return false; }
  for (let i = 0; i < parts.length; i++) {
    if (RuntimeMgr.verCmp(latest, parts[i]) <= 0) { return false; }
  }
  return true;
}

@Component
export struct CommonToolsPage {
  @StorageProp('themeMode') themeReact: string = 'dark';
  @StorageProp('runtime_epoch') @Watch('onEpoch') runtimeEpoch: number = 0;
  @StorageProp('task_queue_epoch') @Watch('onQueueEpoch') queueEpoch: number = 0;
  @State queueRev: number = 0;  // 行 key 依赖：队列任何变化（入队/出队/推进）→ 行即时重渲染
  @StorageProp('envstore_epoch') @Watch('onEpoch') envstoreEpoch: number = 0;
  @State catalog: ToolPkg[] = [];
  @State rows: ToolRow[] = [];          // 视图模型（当前 tab × 搜索 × 装态）
  @State installedMap: string[] = [];
  @State pathMap: string[] = [];
  @State catalogLoading: boolean = false;
  @State tab: number = 0;               // 0=软件仓库 1=已安装
  @State search: string = '';           // 软件仓库搜索
  @State installedSearch: string = '';  // 已安装搜索
  @State currentPage: number = 1;
  @State pageSize: number = 12;
  @State selectedTool: string = '';     // 选中（右详情跟随；空/失效回落第一行）
  @State busyName: string = gBusyName;
  @State busyPct: number = gBusyPct;
  @State busyText: string = '';
  @State uninstallChains: string[] = [];   // 本页进行中的卸载链（每条一个元素；同一个工具可以有两条——确认框连点两次）
  private searchTimer: number = -1;
  private probing: boolean = false;     // PATH 探测命令正在跑
  private probeStartedAt: number = 0;   // 这一次探测开始的时刻
  private probeAgain: boolean = false;  // 探测跑着的时候又收到请求：结束后补跑一次

  aboutToAppear(): void {
    this.busyName = gBusyName;
    this.busyPct = gBusyPct;
    this.catalog = cachedCatalog;
    this.installedMap = cachedInstalled;
    this.pathMap = cachedProbe;
    // 已装版本取自安装账本和纠正结果（见 probeAll）：先刷新一次
    EnvStore.ensureLocal();
    this.rebuildRows();
    this.loadCatalog(false);
    // 列表先用上次的探测结果，再在后台重新探测一次：终端里装了 / 删了工具，回到本页时要能看到
    this.probeAll();
  }

  private onEpoch(): void {
    this.catalog = cachedCatalog;
    this.probeAll();
  }

  /** 队列变化（入队/出队/推进）→ 行重渲染（位次/取消按钮/按钮翻转） */
  private onQueueEpoch(): void {
    this.queueRev += 1;
  }

  private loadCatalog(force: boolean): void {
    EnvStore.ensureRemote(force);
    if (this.catalogLoading) { return; }
    if (EnvStore.remoteReady()) { this.buildCatalog(); return; }
    this.catalogLoading = true;
    const timer: number = setInterval(() => {
      if (EnvStore.remoteReady()) {
        clearInterval(timer); this.catalogLoading = false; this.buildCatalog();
      }
    }, 400);
    setTimeout(() => { clearInterval(timer); if (this.catalogLoading) { this.catalogLoading = false; this.buildCatalog(); } }, 8000);
  }

  private buildCatalog(): void {
    const all: string[] = EnvStore.toolNames();
    const list: ToolPkg[] = [];
    for (let i = 0; i < all.length; i++) {
      const vers: RepoVersion[] = EnvStore.available(all[i]).slice();
      vers.sort((a: RepoVersion, b: RepoVersion) => RuntimeMgr.verCmp(b.ver, a.ver));
      list.push({ name: all[i], summary: EnvStore.summary(all[i]), versions: vers });
    }
    list.sort((a: ToolPkg, b: ToolPkg): number => a.name.localeCompare(b.name));
    const sig: string = list.map((t: ToolPkg): string => t.name).join(',');
    if (sig !== cachedCatalogSig) { cachedCatalogSig = sig; this.currentPage = 1; }
    cachedCatalog = list;
    this.catalog = list;
    this.rebuildRows();
    if (cachedProbe.length === 0) { this.probeAll(); }
  }

  private probeAll(): void {
    // 同一时刻只跑一次探测：页面刚打开时（目录加载前后、账本刷新各触发一次）和别的进程安装、卸载的
    // 过程中（已装情况每变一次就触发一次）会接连收到多次请求，每次都开一个 shell 没有必要。
    // 跑的过程中又来的请求：开始不到 2 秒的那次查到的就是现况，不重复跑；再往后的
    // （切到「已安装」、安装或卸载完成）等这一次结束后补跑一次
    if (this.probing && Date.now() - this.probeStartedAt > 20000) { this.probing = false; }
    if (this.probing) {
      if (Date.now() - this.probeStartedAt > 2000) { this.probeAgain = true; }
      return;
    }
    const tools: ToolPkg[] = this.catalog.length > 0 ? this.catalog : cachedCatalog;
    if (tools.length === 0) { return; }
    const names: string[] = [];
    for (let i = 0; i < tools.length; i++) { names.push(tools[i].name); }
    // 每个工具的命令清单 = 包名 + 制品目录里登记的它提供的命令。包名和命令名常常不一样
    // （commandline-tools 提供 clang、ohpm、hvigorw……），只按包名查会把装好的工具显示成「未链接」
    const cmdsOf: string[][] = [];
    const probeNames: string[] = [];
    for (let i = 0; i < tools.length; i++) {
      const list: string[] = [tools[i].name];
      try {
        const prov: string[] = JSON.parse(tools[i].versions.length > 0 ? tools[i].versions[0].provides : '[]') as string[];
        if (prov !== null) {
          for (let j = 0; j < prov.length; j++) {
            // 只收干净的命令名：带空格、路径或引号的条目不放进命令行
            if (/^[A-Za-z0-9_.+-]+$/.test(prov[j]) && list.indexOf(prov[j]) < 0) { list.push(prov[j]); }
          }
        }
      } catch (_) {
      }
      cmdsOf.push(list);
      for (let j = 0; j < list.length; j++) {
        if (probeNames.indexOf(list[j]) < 0) { probeNames.push(list[j]); }
      }
    }

    // fs 直读目录名（省一次 shell spawn；command -v 批量探测仍走 shell——PATH 解析语义）
    const dirLines: string[] = [];
    try {
      const entries: string[] = fs.listFileSync(`${HOME}/usr/local`);
      for (const e of entries) { dirLines.push(e); }
    } catch (_) {
    }
    {
      const pathLines: string[] = [];
      // H-3 纵深防御：names 来自 manifest（上游已有白名单），此处再加单引号包裹
      const safeNames: string[] = probeNames.map((n: string): string => `'${n.replace(/'/g, '')}'`);
      // 和新开的终端一样，在托管块的环境设置里查：应用进程自己的 PATH 里没有 DevBox 装的工具目录，
      // 直接查会把已经能用的 make 也报成「未链接」。
      // 系统的 sh 里 command -v 带多个名字时，遇到第一个找不到的名字就停下、后面的不再查
      // （名单第一个是没装的 appium 时，整个探测没有输出，已装的全显示「未链接」），
      // 所以逐个名字查，仍然只开一个 shell
      this.probing = true;
      this.probeStartedAt = Date.now();
      DevTask.shell(`${DevEnvPaths.managedEnvPrefix()}for n in ${safeNames.join(' ')}; do command -v "$n" 2>/dev/null; done`,
        (t2: string, _e2: boolean) => { pathLines.push(t2); },
        (_ok2: boolean, _d2: string) => {
          this.probing = false;
          const installedNames: Set<string> = new Set<string>();
          for (let i = 0; i < dirLines.length; i++) {
            const toks: string[] = dirLines[i].split(/\s+/);
            for (let j = 0; j < toks.length; j++) {
              const tk: string = toks[j].trim();
              if (tk === '' || tk.startsWith('.')) { continue; }
              // 深检：空壳目录不算已装（失败回滚残留的父目录——autoconf
              // exec_check 失败后目录名探测假已装）
              try {
                if (fs.listFileSync(`${HOME}/usr/local/${tk}`).length > 0) {
                  installedNames.add(tk);
                }
              } catch (_) {
                // 非目录/不可读——按未装处理
              }
            }
          }
          const pathNames: Set<string> = new Set<string>();
          for (let i = 0; i < pathLines.length; i++) {
            const t: string = pathLines[i].trim();
            if (t === '') { continue; }
            const seg: string[] = t.split('/');
            pathNames.add(seg[seg.length - 1]);
          }
          const installed: string[] = [];
          const probe: string[] = [];
          for (let i = 0; i < names.length; i++) {
            // 已装版本：安装账本里有记录；没登记过的（别的应用装的）取纠正时按目录扫出来的版本。
            // 只看目录在不在时不知道版本，详情里的「已装版本」一直是「—」
            let ver: string = '';
            if (installedNames.has(names[i])) {
              const vers: string[] = EnvStore.installed(names[i]).vers;
              ver = vers.length > 0 ? vers.join(', ') : '?';
            }
            installed.push(`${names[i]}:${ver}`);
            // 提供的命令里有任何一个能按名字找到，这个工具的命令就是可用的
            let usable: boolean = false;
            for (let j = 0; j < cmdsOf[i].length; j++) {
              if (pathNames.has(cmdsOf[i][j])) { usable = true; break; }
            }
            probe.push(`${names[i]}:${usable ? 'yes' : ''}`);
          }
          this.installedMap = installed;
          this.pathMap = probe;
          cachedInstalled = installed;
          cachedProbe = probe;
          this.rebuildRows();
          if (this.probeAgain) {
            this.probeAgain = false;
            this.probeAll();
          }
        });
    }
  }

  private installedVerOf(name: string): string {
    for (let i = 0; i < this.installedMap.length; i++) {
      if (this.installedMap[i].indexOf(`${name}:`) === 0) {
        return this.installedMap[i].substring(name.length + 1);
      }
    }
    return '';
  }

  private inPathOf(name: string): boolean {
    for (let i = 0; i < this.pathMap.length; i++) {
      if (this.pathMap[i].indexOf(`${name}:`) === 0) {
        return this.pathMap[i].substring(name.length + 1).trim() !== '';
      }
    }
    return false;
  }

  // ═══ 视图模型（数据侧一次收口——渲染层零扫描） ═══

  private latestVerOf(t: ToolPkg): string {
    return t.versions.length > 0 ? t.versions[0].ver : '';
  }

  /** 当前行集：tab × 搜索 × 装态。所有数据变化（目录/probe/搜索/切 tab/
   *  乐观翻转）都经此处重算——渲染层只读 rows（@State 整组赋值触发重渲染） */
  private rebuildRows(): void {
    const kw: string = (this.tab === 0 ? this.search : this.installedSearch).trim().toLowerCase();
    const out: ToolRow[] = [];
    const src: ToolPkg[] = this.catalog;
    for (let i = 0; i < src.length; i++) {
      const t: ToolPkg = src[i];
      const ver: string = this.installedVerOf(t.name);
      const installed: boolean = ver !== '';
      if (this.tab === 1 && !installed) { continue; }
      // provides 命令串预解析（搜索用——搜 "find" 命中 "findutils" 的行）
      let providesStr: string = '';
      if (kw !== '') {
        try {
          const prov: string[] = JSON.parse(t.versions.length > 0 ? t.versions[0].provides : '[]') as string[];
          if (prov !== null && prov.length > 0) { providesStr = prov.join(' ').toLowerCase(); }
        } catch (_) { providesStr = ''; }
      }
      // 搜索：包名 ∪ 描述 ∪ provides 命令（如搜 "dig" 命中 "bind"）
      const kwOk: boolean = kw === ''
        || t.name.toLowerCase().indexOf(kw) >= 0
        || t.summary.toLowerCase().indexOf(kw) >= 0
        || (providesStr !== '' && providesStr.indexOf(kw) >= 0);
      if (!kwOk) { continue; }
      const latest: string = this.latestVerOf(t);
      out.push({
        name: t.name,
        summary: t.summary,
        ver: installed && ver !== '?' ? ver : latest,
        meta: installed ? '已安装' : (t.versions.length > 0 ? t.versions[0].sizeLabel : ''),
        latest: latest,
        sizeLabel: t.versions.length > 0 ? t.versions[0].sizeLabel : '',
        installed: installed,
        // 已装的每一个版本都比制品目录里的最新版旧才提示更新：装了更新的版本、
        // 或者版本还不知道（ver 是 '?'）时不提示。
        canUpdate: installed && latest !== '' && ver !== '?' && allOlderThanLatest(ver, latest),
        providesStr: providesStr,
      });
    }
    this.rows = out;
  }

  private pagedRows(): ToolRow[] {
    const start = (this.currentPage - 1) * this.pageSize;
    return this.rows.slice(start, start + this.pageSize);
  }

  /** 详情行（每帧一次——@Builder 参数传入；选中失效回落第一行） */
  private detailRow(): ToolRow {
    for (let i = 0; i < this.rows.length; i++) {
      if (this.rows[i].name === this.selectedTool) { return this.rows[i]; }
    }
    return this.rows.length > 0 ? this.rows[0] : EMPTY_ROW;
  }

  /** 选中包的 provides 命令列表（manifest provides 数组——brew 同款 mono 芯片） */
  private detailProvides(): string[] {
    const row: ToolRow = this.detailRow();
    if (row.name === '') { return []; }
    const vers: RepoVersion[] = EnvStore.available(row.name);
    if (vers.length === 0) { return []; }
    try {
      const prov: string[] = JSON.parse(vers[0].provides) as string[];
      return prov !== null ? prov : [];
    } catch (_) { return []; }
  }

  /** 按名回查 ToolPkg（操作按钮 tap 时解析——事件上下文，零渲染成本） */
  private toolPkgOf(name: string): ToolPkg | null {
    for (let i = 0; i < this.catalog.length; i++) {
      if (this.catalog[i].name === name) { return this.catalog[i]; }
    }
    return null;
  }

  private selectTool(name: string): void {
    this.selectedTool = name;
  }

  /** 任务在 G1 队列中的位次（组内首位=running）：-1=不在队；0=running；n>0=第 n 位排队。
   *  安装任务按 id 精确对；卸载任务卸的是已装版本（未必是最新版），按 uninstall_<名>_ 前缀认。
   *  只认安装 id 是不够的：那样排队中的卸载在页面上没有任何显示，详情照常摆着卸载按钮，再点一次
   *  只得到"卸载失败：已在队列中"。
   *  位次只按运行时组内的任务数：snapshot 把 pip / npm 组的任务也拼在一起，拿跨组的下标当位次，
   *  pip 组有任务在前时运行中的卸载会被算成"排队第 1 位"，
   *  详情摆出一个点了无效的"取消" */
  private queuePosOf(name: string, latest: string): number {
    const installId = `install_${name}_${latest}`;
    const uninstallPrefix = `uninstall_${name}_`;
    const snap = TaskQueue.snapshot();
    let pos: number = -1;
    for (let i = 0; i < snap.length; i++) {
      if (snap[i].group !== 'runtime') { continue; }
      pos++;
      if (snap[i].id === installId || snap[i].id.startsWith(uninstallPrefix)) { return pos; }
    }
    return -1;
  }

  /** 该工具在队列里的卸载任务 id（没有 = 空串） */
  private queuedUninstallId(name: string): string {
    const prefix = `uninstall_${name}_`;
    const snap = TaskQueue.snapshot();
    for (let i = 0; i < snap.length; i++) {
      if (snap[i].group === 'runtime' && snap[i].id.startsWith(prefix)) { return snap[i].id; }
    }
    return '';
  }

  /** 详情"卸载中"判定：本页有这个工具的卸载链在进行，或运行时队列里有它的卸载任务（别的入口
   *  排进来的同样算）。进行中的链按条记，不能只记一个工具名：两个工具的卸载链重叠时后一个把前一个顶掉，先开工的
   *  详情变回"安装中 + 取消"；链中途退出时不收尾的话，详情一直
   *  停在"卸载中"，没有任何可点的按钮 */
  private isUninstalling(name: string): boolean {
    return this.uninstallChains.indexOf(name) >= 0 || this.queuedUninstallId(name) !== '';
  }

  /** 卸载链开始 / 结束（同名可有多条：按条记） */
  private chainBegin(name: string): void {
    this.uninstallChains = this.uninstallChains.concat([name]);
  }

  private chainEnd(name: string): void {
    const i: number = this.uninstallChains.indexOf(name);
    if (i < 0) { return; }
    this.uninstallChains = this.uninstallChains.filter((_v: string, k: number): boolean => k !== i);
  }

  /** 结束本页这个工具的全部卸载链（排队中的卸载被移出队列后，等它回调的链不会再被唤醒） */
  private chainEndAll(name: string): void {
    this.uninstallChains = this.uninstallChains.filter((v: string): boolean => v !== name);
  }

  /** 详情面板"安装中"判定（busy 或在队列）。期间一切"已装"派生 UI 须抑制：
   *  安装中途 probeAll 的目录扫描会看到 extract 已落盘的非空目录 → 行被翻成
   *  "已装"，出现"安装中 + 卸载"同屏；失败场景 probeAll 还会跑在异步回滚
   *  之前 → 假"已装"卡死。busy 期间详情一律按"安装中"呈现。 */
  private detailBusy(): boolean {
    const row: ToolRow = this.detailRow();
    if (row.name === '') { return false; }
    return this.busyName === row.name || this.queuePosOf(row.name, row.latest) >= 0
      || this.isUninstalling(row.name);
  }

  /** 行 desc：运行中显示实时文案，排队/准备显示位次，否则摘要 */
  private rowDesc(t: ToolRow): string {
    const qpos: number = this.queuePosOf(t.name, t.latest);
    if (this.busyName === t.name && this.busyText !== '') { return this.busyText; }
    if (qpos > 0) { return `排队中（${this.queuedUninstallId(t.name) !== '' ? '卸载，' : ''}第 ${qpos} 位）`; }
    if (qpos === 0 && this.busyName !== t.name) { return '准备中…'; }
    return t.summary;
  }

  private onTabEnter(idx: number): void {
    this.selectedTool = '';   // 切 tab 清选中——详情跟当前 tab 行走
    this.currentPage = 1;
    this.rebuildRows();
    if (idx === 1) { this.probeAll(); }   // 已安装 tab 进入即校准装态
  }

  private doInstall(t: ToolPkg): void {
    // P1 分队列：busy 时入队（排队提示）而非拒绝——前置守卫去掉让 TaskQueue 接管
    const latest: RepoVersion | null = t.versions.length > 0 ? t.versions[0] : null;
    if (latest === null) { DevToast.show($r('app.string.common_tools_1')); return; }
    RuntimeMgr.installTool(t.name, latest as RepoVersion,
      (pct: number, text: string) => { this.onProgressFrom(t.name, pct, text); },
      (ok: boolean, msg: string) => {
        // 排队中被取消（任务已移出队列）：不弹回执——取消动作自己有提示。被移出的任务自己没跑过，
        // 不产生忙碌显示（onProgressFrom 只认正在跑的任务）；同名工具另有任务在跑时（安装进行中，
        // 它的某个旧版本卸载排队中被移出）忙碌显示是那个任务的，不能在这里清
        if (RuntimeMgr.dropped(msg)) {
          if (!RuntimeMgr.busyTask.startsWith(`${t.name}|`)) { this.onProgressDone(t.name); }
          return;
        }
        // 同一任务已在队列里（安装进行中又点了一次安装）：这次没有产生任务，正在跑的那个的忙碌
        // 显示不能清——无条件清的话，行上的进度会消失到下一次进度回调
        if (!msg.startsWith('已在队列')) { this.onProgressDone(t.name); }
        if (ok) {
          DevToast.ok(`${t.name} 安装完成`);
          // 乐观翻转：即标已装（'?'=版本未知，probeAll 随后校准）
          if (this.installedVerOf(t.name) === '') {
            this.installedMap.push(`${t.name}:?`);
            cachedInstalled = this.installedMap;
            this.rebuildRows();
          }
          this.probeAll();
        }
        else if (msg.startsWith('已在队列')) {
          DevToast.show(msg);
          this.probeAll();
        }
        else if (RuntimeMgr.ledgerFailed(msg)) {
          // 工具已经装上、只是安装记录没写成：按已装处理并如实提示（目录探测随后校准），
          // 不能说成"安装失败"。修复办法是卸载后重新安装（安装时会重新写安装记录）——
          // 已装的行没有安装按钮，"重新安装一次"做不到。
          // 账本是"读不出"（文件在却读不了 / 内容不是合法账本）时，重装同样写不进去——
          // 账本读写都先读后写；这时该做的是检查账本文件本身。
          // 账本路径已在回执原文里（安装账本读取失败：<路径>），这里不重复拼一遍；提示里对
          // 这个文件只叫"安装账本"（与回执同一叫法），"读取失败"也只说一遍
          DevToast.show(RuntimeMgr.ledgerUnreadable(msg)
            ? `${msg}。重新安装无法修复安装记录：请检查安装账本文件是否可读、内容是否完整`
            : `${msg}。卸载后重新安装可修复安装记录（仍失败请检查磁盘空间）`);
          if (this.installedVerOf(t.name) === '') {
            this.installedMap.push(`${t.name}:?`);
            cachedInstalled = this.installedMap;
            this.rebuildRows();
          }
          this.probeAll();
        }
        else {
          DevToast.show(`安装失败：${msg}`);
          // 失败时异步回滚还在后台删残留（rm 非空目录），立即探测会扫到
          // extract 落盘的目录 → 假"已装"卡死——延迟重探等回滚落地
          setTimeout(() => { this.probeAll(); }, 1500);
        }
      });
  }

  /** 进度更新：只更新当前 running 任务对应行的状态（多任务时区分行） */
  private onProgressFrom(name: string, pct: number, text: string): void {
    if (RuntimeMgr.busyTask.startsWith(`${name}|`)) {
      this.busyName = name; gBusyName = name;
      this.busyPct = pct; gBusyPct = pct; this.busyText = text;
    }
  }

  /** 任务完成：清 busy（只有当前 running 的才清——防误清排队任务的显示） */
  private onProgressDone(name: string): void {
    if (this.busyName === name) {
      this.busyName = ''; gBusyName = ''; this.busyText = '';
      this.busyPct = -1; gBusyPct = -1;
    }
  }

  private doUninstall(t: ToolPkg): void {
    DevConfirm.danger(`卸载 ${t.name}`, '将删除此工具及其链接。', () => {
      DevToast.show(`正在卸载 ${t.name}…`);
      // 与 MCP uninstall_tool 同一条链路。不能用裸 rm -rf：那样安装
      // 记录没删（del 传空版本号一条也删不掉，卸完仍显示已装）、~/.zshrc 里本工具的 PATH
      // 目录段与配方行不摘，也不进任务队列与跨进程锁——能和另一个进程里的安装同时动 ~/usr/local
      // 卸载范围 = 安装记录登记的版本 ∪ 目录里实际存在的版本（installedNow）。只看已装快照
      // 时缓存一冷就只剩登记过的版本：目录里没登记的版本原样留着，收尾却提示"已卸载"，
      // 随后探测又把这个工具标回已安装
      const st: RuntimeInstalled = RuntimeMgr.installedNow(t.name);
      if (st.vers.length > 0) {
        // 逐版本走协议卸载（删版本目录 → 摘 PATH 目录段与配方行 → 清命令链接 → 删账本）
        this.uninstallByLedger(t, st.vers);
        return;
      }
      // 目录已经列不出任何版本（目录不在，或只剩隐藏项 / current 链接）：整个目录清掉，再清掉
      // 指向它的命令链接与包装脚本。与逐版本卸载一样进任务队列与跨进程锁（RuntimeMgr.purgeToolDir）
      this.chainBegin(t.name);
      RuntimeMgr.purgeToolDir(t.name,
        (pct: number, text: string) => { this.onProgressFrom(t.name, pct, text); },
        (ok: boolean, msg: string) => {
          if (!ok && RuntimeMgr.dropped(msg)) {
            // 排队中被取消：本页这条卸载链到此为止，提示由取消动作给
            this.chainEndAll(t.name);
            return;
          }
          this.chainEnd(t.name);
          this.onProgressDone(t.name);
          // rm 没成功（目录还在）时如实报失败；命令链接没清干净的话作为附注弹出
          const notes: string[] = ok && msg !== '' ? [msg] : [];
          this.onUninstalled(t, ok, ok ? '' : msg, '', notes);
        });
    }, '确认卸载');
  }

  /** 逐版本走协议卸载（进任务队列与跨进程锁；上一版卸完再卸下一版）。
   *  某个版本卸载失败不中断后面的版本：继续卸其余版本，收尾时把失败的版本逐个列出来
   *  （第一个失败就停的话，它后面的版本一个都没处理——
   *  回执却只说得出这一个） */
  private uninstallByLedger(t: ToolPkg, vers: string[]): void {
    this.chainBegin(t.name);   // 卸载链进行中：详情按"卸载中"呈现
    const failed: string[] = [];
    const delegated: string[] = [];   // 已由别的入口排队卸载、本链跳过的版本
    // 卸载成功回执里的附注（"；"之后的部分：安装记录没删成 / ~/.zshrc 的环境行没摘干净 / 其他工具的
    // 配方查不全…）。成功时只弹一句"已卸载"的话，这些附注全丢——工具会一直显示为已安装、环境行
    // 指向已删除的目录，用户却不知道
    const notes: string[] = [];
    // 本页这条链自己卸掉的版本数（全部由其他入口接手时为 0：收尾不说"已卸载"，见 onUninstalled）
    let own: number = 0;
    const runOne = (i: number): void => {
      if (i >= vers.length) {
        this.chainEnd(t.name);
        this.onUninstalled(t, failed.length === 0, failed.join('；'), delegated.join(' / '), notes, own);
        return;
      }
      RuntimeMgr.uninstall(t.name, vers[i], t.versions,
        (pct: number, text: string) => { this.onProgressFrom(t.name, pct, text); },
        (ok: boolean, msg: string) => {
          if (!ok && RuntimeMgr.dropped(msg)) {
            // 排队中被取消（任务已移出队列，不会再执行）：本页这个工具的卸载链到此为止，后面的版本
            // 不再卸。提示由取消动作给（本页"取消"按钮 / 顶栏队列面板）
            this.chainEndAll(t.name);
            return;
          }
          if (!ok && msg.startsWith('已在队列')) {
            // 同一版本的卸载已经在队列里，按排进它的入口分两种：
            // · 本页的另一条链（确认框连点两次的第二条链）：不是失败，那条先入队的链会走完并
            //   收尾——这条就此退出，不动进行中的显示
            // · 别的入口（MCP uninstall_tool / 语言环境页）：那个版本由它卸、它的收尾也归它。
            //   不能一律原地返回：那样链路不收尾，详情一直停在"卸载中"，后面的版本也不
            //   处理。这条链接着处理后面的版本，排在它的任务之后执行
            if (this.uninstallChains.filter((v: string): boolean => v === t.name).length > 1) {
              this.chainEnd(t.name);
              DevToast.show(msg);
              return;
            }
            DevToast.show(`${t.name} ${vers[i]} 已由其他入口排队卸载`);
            delegated.push(vers[i]);
            runOne(i + 1);
            return;
          }
          this.onProgressDone(t.name);
          if (!ok) {
            failed.push(`${vers[i]}：${msg}`);
          } else {
            own += 1;
            // 成功回执 = "<工具> <版本> 已卸载…" + 附注（每条以"；"起头）。第一个"；"之后全是附注
            const cut: number = msg.indexOf('；');
            if (cut >= 0) { notes.push(msg.substring(cut + 1)); }
          }
          runOne(i + 1);
        });
    };
    runOne(0);
  }

  /** 卸载收尾：移出已装集、提示、重探校准。delegated = 已由其他入口排队卸载、本链没有碰的版本
   *  （空串 = 没有）：这些版本卸没卸成要看那个入口，提示里点明，不说成本页卸掉的。
   *  notes = 成功回执里的附注（没有 = 空表）：有的话用普通提示连同附注一起弹出。
   *  own = 本页这条链自己卸掉的版本数（-1 = 调用方没有这个信息，按"有"处理） */
  private onUninstalled(t: ToolPkg, ok: boolean, msg: string, delegated: string, notes: string[], own: number = -1): void {
    if (ok) {
      // 一个版本都不是本页卸的（全部由其他入口排队卸载）：不说"已卸载"，也不把行翻成未安装——
      // 那些版本卸没卸成要看那个入口（"已由其他入口排队卸载"的提示弹过了），
      // 重探后按实况显示。
      if (own === 0 && delegated !== '') {
        this.probeAll();
        return;
      }
      this.installedMap = this.installedMap.filter((e: string): boolean => e.indexOf(`${t.name}:`) !== 0);
      cachedInstalled = this.installedMap;
      this.rebuildRows();
      const head: string = `${t.name} 已卸载${delegated !== '' ? `（${delegated} 由其他入口卸载）` : ''}`;
      if (notes.length > 0) {
        DevToast.show(`${head}；${notes.join('；')}`);
      } else {
        DevToast.ok(head);
      }
    } else {
      DevToast.show(`卸载失败：${msg}`);
    }
    this.probeAll();
  }

  /** 取消（排队中先出队；running 中走 RuntimeMgr.cancel——下载/步骤停） */
  private doCancel(name: string): void {
    const tp: ToolPkg | null = this.toolPkgOf(name);
    const latest: RepoVersion | null = tp !== null && tp.versions.length > 0 ? tp.versions[0] : null;
    // 排队中的卸载：这个工具在运行时队列里的卸载任务全部出队（不分排进它的入口——页面上只看得到
    // "这个工具的卸载在排队"；只出队排在前面的那一个时，本页排在后面的任务照常执行，取消等于没点）。
    // 等这些任务回调的卸载链由出队通知收尾（TaskQueue.dequeue → onDrop），本页的链一并结束，
    // 详情才不会停在"卸载中"
    let removed: boolean = false;
    let uid: string = this.queuedUninstallId(name);
    while (uid !== '' && TaskQueue.dequeue(uid)) {
      removed = true;
      uid = this.queuedUninstallId(name);
    }
    if (removed) {
      this.chainEndAll(name);
      DevToast.show(`${name} 的卸载已从队列移除`);
      return;
    }
    const vid: string = latest !== null ? `install_${name}_${latest.ver}` : `install_${name}`;
    if (TaskQueue.dequeue(vid)) {
      DevToast.show(`${name} 已从队列移除`);
    } else {
      RuntimeMgr.cancel();
      DevToast.show($r('app.string.common_tools_2'));
    }
  }

  build() {
    Column() {
      DevPageHeader({ title: '通用工具', subtitle: '基础命令行工具的安装与管理', showDivider: false })
        .margin({ bottom: 12 })

      DevSegmentTabs({
        options: ['软件仓库', '已安装'],
        active: this.tab,
        onChange: (idx: number) => {
          if (idx !== this.tab) { this.tab = idx; this.onTabEnter(idx); }
        },
      }).margin({ bottom: 8 })

      // 搜索在 tab 下方（每 tab 独立——brew 同规）
      if (this.tab === 0) {
        DevInput({ value: this.search, placeholder: '搜索工具（名称/描述）…', mono: false,
          onChange: (v: string) => {
            // 300ms 防抖（与 Python 页同款——搜索含 provides JSON 解析，防每击键全量解析）
            if (this.searchTimer >= 0) { clearTimeout(this.searchTimer); }
            this.searchTimer = setTimeout(() => {
              this.searchTimer = -1;
              this.search = v; this.currentPage = 1; this.rebuildRows();
            }, 300);
          } })
          .margin({ bottom: 8 })
      } else {
        DevInput({ value: this.installedSearch, placeholder: '搜索已安装的工具…', mono: false,
          onChange: (v: string) => { this.installedSearch = v; this.currentPage = 1; this.rebuildRows(); } })
          .margin({ bottom: 8 })
      }

      if (!EnvStore.remoteReady()) {
        Row({ space: 8 }) {
          LoadingProgress().width(14).height(14).color(DevTheme.PRIMARY)
          Text($r('app.string.common_tools_3')).fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
        }.width('100%').padding({ top: 4, bottom: 4 })
      }

      // ── 三分支（brew 页同规）：目录冷启动→居中加载；无行→全宽空态（无
      // 面板防闪现）；有行→主从布局。目录缓存秒显 + 后台刷新由上行提示表达 ──
      if (this.catalog.length === 0 && !EnvStore.remoteReady()) {
        Column({ space: 10 }) {
          LoadingProgress().width(28).height(28).color(DevTheme.PRIMARY)
          Text($r('app.string.common_tools_4'))
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
        }
        .width('100%').layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.rows.length === 0) {
        Column({ space: 8 }) {
          Text(this.search.trim() !== '' || this.installedSearch.trim() !== ''
            ? '无匹配工具' : (this.tab === 1 ? '暂未安装任何工具' : '暂无工具'))
            .fontSize(DevTheme.FS_H3).fontColor(DevTheme.TEXT_TERTIARY)
        }
        .width('100%').layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else {
        // ── 主从布局：左列表（38%）+ 右详情 ──
        Row({ space: 10 }) {
          Column({ space: 4 }) {
            Scroll() {
              Column({ space: 3 }) {
                ForEach(this.pagedRows(), (t: ToolRow) => {
                  BrewListRow({
                    name: t.name,
                    desc: this.rowDesc(t),
                    ver: t.ver,
                    meta: t.meta,
                    selected: t.name === this.selectedTool,
                    installed: t.installed,
                    canUpgrade: t.canUpdate,
                    installing: this.busyName === t.name
                      || this.queuePosOf(t.name, t.latest) === 0,
                    deprecated: false,
                    onRowClick: () => { this.selectTool(t.name); },
                  })
                }, (t: ToolRow) => `${t.name}_${t.installed}_${t.canUpdate}_${this.queueRev}_${this.busyName === t.name}`)
              }.width('100%')
            }
            .width('100%').layoutWeight(1)
            .align(Alignment.TopStart)

            if (this.rows.length > this.pageSize) {
              DevPagination({
                currentPage: this.currentPage,
                totalItems: this.rows.length,
                itemsPerPage: this.pageSize,
                onChange: (p: number) => { this.currentPage = p; },
              })
            }
          }
          .width('38%').height('100%')

          // ── 右详情卡（brew 详情面板同款样式；无参 @Builder——按值传参
          // 不具响应性（ArkUI 语义：值参数不随状态刷新，点击行详情不跟；
          // 无参内联随父 build 重渲染 ✓） ──
          Scroll() {
            this.buildToolDetail()
          }
          .layoutWeight(1).height('100%')
          .align(Alignment.TopStart)
          .backgroundColor(DevTheme.BG_CARD)
          .borderRadius(DevTheme.RADIUS_MD)
          .border({ width: 1, color: DevTheme.BORDER })
        }
        .width('100%').layoutWeight(1)
        .onAreaChange((_o: Area, n: Area) => {
          const h: number = n.height as number;
          if (h > 100) { this.pageSize = PageCalc.computePageSize(h, ROW_H); }
        })
      }
    }
    .width('100%').height('100%')
    .padding({ left: 24, right: 24, top: 8, bottom: 16 })
  }

  @Builder
  buildToolDetail() {
    if (this.detailRow().name !== '') {
      Column({ space: 14 }) {
        // ── 标题 + 安装状态 ──
        Row({ space: 10 }) {
          Text(this.detailRow().name)
            .fontSize(DevTheme.FS_H2).fontWeight(FontWeight.Bold).fontColor(DevTheme.TEXT_PRIMARY)
            .layoutWeight(1)
          DevChip({ text: this.isUninstalling(this.detailRow().name) ? '卸载中'
            : this.detailBusy() ? '安装中' : (this.detailRow().installed ? '已安装' : '未安装'),
            tone: this.detailBusy() ? 'warning' : (this.detailRow().installed ? 'primary' : 'neutral'), mono: false })
        }.width('100%')

        // ── 描述 ──
        if (this.detailRow().summary !== '') {
          Text(this.detailRow().summary)
            .fontSize(DevTheme.FS_BODY).fontColor(DevTheme.TEXT_SECONDARY)
            .width('100%')
        }

        // ── 信息卡 ──
        DevCard({ title: '信息', subtitle: '', accent: '', pad: 12 }) {
          Column({ space: 8 }) {
            DevKVRow({ k: '最新版本', v: this.detailRow().latest !== '' ? this.detailRow().latest : '—', copyable: false, mono: true })
            DevKVRow({
              k: '已装版本',
              v: this.installedVerOf(this.detailRow().name) !== '' && this.installedVerOf(this.detailRow().name) !== '?'
                ? this.installedVerOf(this.detailRow().name) : '—',
              copyable: false, mono: true,
            })
            DevKVRow({ k: '包大小', v: this.detailRow().sizeLabel !== '' ? this.detailRow().sizeLabel : '—', copyable: false, mono: true })
            // 没安装时不查命令：系统里可能有同名的其他命令（bash、grep……），显示「已可用」会让人以为装过了
            DevKVRow({
              k: 'PATH',
              v: !this.detailRow().installed ? '—' : (this.inPathOf(this.detailRow().name) ? '已可用' : '未链接'),
              copyable: false, mono: false,
            })
            // ── 以下为 manifest 提供的其余字段 ──
            if (EnvStore.licenseOf(this.detailRow().name) !== '') {
              DevKVRow({ k: '开源协议', v: EnvStore.licenseOf(this.detailRow().name), copyable: false, mono: true })
            }
            if (EnvStore.homepageOf(this.detailRow().name) !== '') {
              DevKVRow({ k: '主页', v: EnvStore.homepageOf(this.detailRow().name), copyable: true, mono: true })
            }
            if (EnvStore.maintainerOf(this.detailRow().name) !== '') {
              DevKVRow({ k: '维护者', v: EnvStore.maintainerOf(this.detailRow().name), copyable: false, mono: false })
            }
            // 描述不进信息卡（Hero 区已展示——brew 同款大字 desc，KV 行重复）
          }.width('100%')
        }

        // ── 提供的命令（manifest provides——bind 有 10 个、cmake 3 个）──
        if (this.detailProvides().length > 0) {
          DevCard({ title: `提供命令（${this.detailProvides().length}）`, subtitle: '', accent: '', pad: 12 }) {
            Column({ space: 6 }) {
              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                ForEach(this.detailProvides(), (cmd: string) => {
                  Text(cmd)
                    .fontSize(DevTheme.FS_CAPTION).fontFamily(DevTheme.MONO_FONT)
                    .fontColor(DevTheme.TEXT_SECONDARY)
                    .padding({ left: 8, right: 8, top: 3, bottom: 3 })
                    .borderRadius(DevTheme.RADIUS_SM)
                    .backgroundColor(DevTheme.BG_ACCENT_PRIMARY)
                    .margin({ right: 6, bottom: 6 })
                }, (cmd: string) => cmd)
              }.width('100%')
            }.width('100%')
          }
        }

        // ── 进度区（运行中实时 / 排队位次 / 准备中） ──
        if (this.busyName === this.detailRow().name) {
          DevRowProgress({
            progress: this.busyPct,
            trailingText: `${this.busyPct}%`,
            trailingWidth: 40,
            subTrailingText: this.busyText,
            subTrailingWidth: 90,
          })
        } else if (this.queuePosOf(this.detailRow().name, this.detailRow().latest) > 0) {
          Text(`排队中（${this.queuedUninstallId(this.detailRow().name) !== '' ? '卸载，' : ''}第 ${this.queuePosOf(this.detailRow().name, this.detailRow().latest)} 位）`)
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
        } else if (this.queuePosOf(this.detailRow().name, this.detailRow().latest) === 0) {
          Row({ space: 8 }) {
            LoadingProgress().width(14).height(14).color(DevTheme.PRIMARY)
            Text($r('app.string.common_tools_5')).fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
          }.width('100%')
        }

        // ── 操作区（集中详情；tap 时按名回查 ToolPkg——零渲染成本） ──
        // busy/排队期间按"安装中"呈现（抑制中途探测翻装带来的卸载/更新按钮）
        // 按钮语义与语言页 DevVersionRow 统一：busy 时安装钮反转成「取消」，
        // 安装中由上方进度区（DevRowProgress/排队位次）渲染，不再另出取消按钮
        DevCard({ title: '操作', subtitle: '', accent: '', pad: 12 }) {
          Row({ space: 10 }) {
            if (this.isUninstalling(this.detailRow().name)) {
              // 卸载进行中：删目录只有几步 shell，不支持中途取消（停在一半比做完更糟）——
              // 详情里不显示"安装中"，也不摆一个点了没有反应的"取消"。
              // 排队中的卸载可以出队
              if (this.queuePosOf(this.detailRow().name, this.detailRow().latest) > 0) {
                DevBtn({
                  text: '取消',
                  buttonSize: 'normal', plain: true,
                  onTap: () => { this.doCancel(this.detailRow().name); },
                }).layoutWeight(1)
              } else {
                Text('卸载中…')
                  .fontSize(DevTheme.FS_BODY).fontColor(DevTheme.TEXT_MUTED)
                  .width('100%').textAlign(TextAlign.Center)
              }
            } else if (this.detailBusy()) {
              DevBtn({
                text: '取消',
                buttonSize: 'normal', plain: true,
                onTap: () => { this.doCancel(this.detailRow().name); },
              }).layoutWeight(1)
            } else if (!this.detailRow().installed) {
              DevBtn({
                text: '安装',
                buttonSize: 'normal',
                onTap: () => {
                  const tp: ToolPkg | null = this.toolPkgOf(this.detailRow().name);
                  if (tp !== null) { this.doInstall(tp); }
                },
              }).layoutWeight(1)
            } else if (this.detailRow().canUpdate) {
              DevBtn({
                text: `更新到 ${this.detailRow().latest}`,
                buttonSize: 'normal',
                onTap: () => {
                  const tp: ToolPkg | null = this.toolPkgOf(this.detailRow().name);
                  if (tp !== null) { this.doInstall(tp); }
                },
              }).layoutWeight(1)
            }
            if (this.detailRow().installed && !this.detailBusy()) {
              DevBtn({
                text: '卸载',
                buttonSize: 'normal', danger: true,
                onTap: () => {
                  const tp: ToolPkg | null = this.toolPkgOf(this.detailRow().name);
                  if (tp !== null) { this.doUninstall(tp); }
                },
              }).layoutWeight(1)
            }
          }.width('100%')
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 16, bottom: 16 })
    }
  }
}
