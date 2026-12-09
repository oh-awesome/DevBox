/**
 * 环境变量管理器
 * - 左列表右详情：变量按文件顺序列出，值一段一行展开；PATH 按生效顺序单独排列
 * - DevBox 写入的（托管块内）和用户自己写的 export 放在一起管理：查看、新增、改值、删除、调整顺序
 * - PATH 排序：用户目录、DevBox 工具目录、brew（HarmonyBrew 的 eval 行）都能调整先后；DevBox 和
 *   brew 的条目只能调顺序，不能改值和删除；$PATH 固定在最后。brew 优先开启时 brew 固定排在最前
 * - 其他变量和 PATH 是同一个规格：值自上而下依次生效，自己的值可以添加、删除、调整顺序，
 *   DevBox 写入的值只能调整顺序（EnvFileModel.analyzeVar）
 * - 条目按来源标注：自己的、brew、DevBox 写入的按安装包标注（commandline-tools、python、git、通用工具…）
 * - 顶部的按钮管文件（同步、添加文件、刷新），右下角的按钮管编辑（新增变量、撤销、保存）
 * - 改动即时记在快照上，点保存才写文件；没改动的行逐字保留
 * - 支持自定义环境变量文件，信息保存到应用沙箱
 * - 支持多文件间同步变量
 * 解析、PATH 生效顺序、写回、引号规则在 EnvFileModel（纯逻辑）；本页只管读写磁盘和界面
 */
import { DevTheme } from '../common/DevTheme';
import { DevPageHeader, DevCard, DevChip, DevInput, DevToast, DevDialogPanel, DevConfirm, DevConfirmChoice, DevBtn, DevSegmentTabs } from '../common/component';
import { fileIo as fs, fileUri, picker, fileShare } from '@kit.CoreFileKit';

import { common } from '@kit.AbilityKit';



import preferences from '@ohos.data.preferences';
import { pasteboard } from '@kit.BasicServicesKit';

import Logger from '../utils/Logger';
import { DevEnvPaths } from '../utils/DevEnvPaths';
import { RecipeParser } from '../utils/DevEnvInstall';
import { FileLine, VarItem, PathModel, PathRow, VarRow, VarOrder, LineWrites, MoveResult, PathMoveResult, EnvFileModel, EditCheck } from '../utils/EnvFileModel';
import { BrewPathPrefs } from '../utils/McpPrefs';
import { IBestSwitch, IBestStringNumber } from '@ibestservices/ibest-ui-v2';

const TAG: string = '[EnvManager] ';
const HOME_PATH: string = '/storage/Users/currentUser';
const PREF_CUSTOM_FILES: string = 'env_custom_files';
const PREF_NAME_FILES: string = 'env_files_config';
/** readFileContent 的短读哨兵：NUL 开头，不可能出现在真实文件文本里 */
const SHORT_READ: string = '\u0000<short-read>';

/** "裸值行"（不带引号的 export）改写保护：DevBox 写入的值一律加引号，而裸写法里
 *  ~ 会展开、`\ ` 是转义、" ' 是引号语法——同一个文本加引号后含义就变了（bash 里
 *  `export GOPATH=~/go:~/work` 展开成绝对路径，写成 `'~/go:~/work'` 后 ~ 是字面量）。
 *  所以原行不带引号时，只有值里不含这些字符（加不加引号含义相同）才允许由 DevBox
 *  改写；否则提示用户直接编辑文件 */
function isPlainBareValue(v: string): boolean {
  return /^[A-Za-z0-9_\/:.\-+$(){}=@%,#]*$/.test(v);
}

/** 文件源信息 */
class SourceInfo {
  id: string = '';        // 唯一标识，如 'zshrc', 'bashrc', 'custom_xxx'
  label: string = '';     // 显示名，如 '~/.zshrc'
  path: string = '';      // 文件路径
  isBuiltIn: boolean = true; // 是否内置文件
  missing: boolean = false;  // 磁盘文件不存在（其他应用删除等，需有可见标识）
}

/** 一次同步要写进目标文件的内容，都取自源文件、逐字复制 */
class SyncCopy {
  pre: string[] = [];     // 源文件里排在托管块前面的行
  post: string[] = [];    // 源文件里排在托管块后面的行（源文件没有托管块时都在这里）
  block: string[] = [];   // 源文件的托管块：两条标记行和中间的每一行，按原顺序。不复制托管块时为空
  drop: number[] = [];    // 目标文件里要删掉的行（文件里的行下标）：旧版同步写进去的拼接行
  vars: number = 0;       // 复制的变量个数
  blocker: string = '';   // 这次同步不能执行的原因；'' 表示可以
}

@Entry
@Component
export struct EnvManager {
  @StorageProp('themeMode') themeReact: string = 'dark';
  @State sources: SourceInfo[] = [];
  @State currentSourceId: string = 'zshrc';
  @State searchKeyword: string = '';
  @State filteredList: VarItem[] = [];
  @State hasUnsaved: boolean = false;
  /** 未保存态镜像到 AppStorage：本页由 Index 的 if/else 链托管，侧栏切页即销毁，
   *  页面内的守卫拦不到——Index.navigateByString 据此先弹确认（见 setUnsaved） */
  @StorageLink('env_unsaved') unsavedMirror: boolean = false;
  @State editOrigName: string = '';
  @State isAddMode: boolean = true;
  @State deleteTargetName: string = '';
  @State saving: boolean = false;
  @State loading: boolean = true;
  @State expandedSet: string = '';
  @State syncFromId: string = '';
  @State syncTargetIds: string = ''; // 逗号分隔
  @State selectedVar: string = '';   // 右侧详情显示的变量名；'' = PATH 排序
  /** 以下几项是快照的派生值，每次改动后由 refreshAll 重算（界面只读它们，不在 build 里现算） */
  @State version: number = 0;
  @State modifiedCount: number = 0;
  @State currentDirty: boolean = false;
  @State pathRows: PathRow[] = [];
  @State pathViolations: number = 0;
  // 把 PATH 整个重设的定义行（没有引用 $PATH）；-1 = 没有。它生效顺序后面的目录都不生效
  @State pathResetLine: number = -1;
  @State pathDeadCount: number = 0;   // PATH 里排在重设 PATH 之后、不会生效的目录数
  @State pathBrewDead: boolean = false;  // brew 排在重设 PATH 的那一行前面：它的目录被重设，在这个文件里不起作用（和优先开关无关）
  @State missingDirs: string = '';   // PATH 里磁盘上不存在的目录（换行分隔）
  @State newPathEntry: string = '';
  /** 右侧详情选中的变量（PATH 除外）的生效顺序，规格和 PATH 相同；同样是 refreshAll 重算的派生值 */
  @State varRows: VarRow[] = [];
  @State varEditable: boolean = false;   // 能不能在这个变量的详情里添加、删除、调整顺序
  @State varReason: string = '';         // 不能时的原因
  @State newVarValue: string = '';
  /** brew PATH 优先（与 brew 页是同一个开关：AppStorage 里的值决定显示，改写文件走同一个 DevEnvPaths） */
  @StorageProp('brew_path_priority') @Watch('onBrewPriorityWatch') brewPriority: boolean = false;
  /** 已装快照的纪元：别的进程（MCP）里安装 / 卸载、切换 brew 优先之后 ~/.zshrc 变了，
   *  停在本页时按文件现况重新加载（见 onEpoch） */
  @StorageProp('runtime_epoch') @Watch('onEpoch') runtimeEpoch: number = 0;

  private editDialogCtrl: CustomDialogController | null = null;
  private editStartValue: string = '';  // 编辑弹窗打开时的值（确认时没变就不算修改）
  private addForName: string = '';      // 不为空：正在为这个 DevBox 写入的变量补一条用户定义
  private syncDialogCtrl: CustomDialogController | null = null;
  private addFileDialogCtrl: CustomDialogController | null = null;
  private context: common.UIAbilityContext | null = null;
  // 平行数组存储各 source 的数据：快照（含未保存的改动）/ 加载时读到的全文（'' = 文件不存在；SHORT_READ = 读不出）
  private sourceIds: string[] = [];
  private fileLinesArr: FileLine[][] = [];
  private loadedTextArr: string[] = [];
  /** 当前文件快照的 PATH 结构（refreshAll 重算） */
  private pathM: PathModel = new PathModel();
  /** 托管块里按路径认不出归属的行 → 来源包名（对照安装配方得出；文件重新读入时清空） */
  private recipeOwners: Map<string, string> = new Map<string, string>();

  // ─── 每个文件的数据 ─────────────────────────────────

  private indexOfSource(id: string): number {
    for (let i = 0; i < this.sourceIds.length; i++) {
      if (this.sourceIds[i] === id) return i;
    }
    return -1;
  }

  private getFileLines(id: string): FileLine[] {
    const i: number = this.indexOfSource(id);
    return i < 0 ? [] : this.fileLinesArr[i];
  }

  private setFileLines(id: string, data: FileLine[]): void {
    const i: number = this.indexOfSource(id);
    if (i < 0) {
      this.sourceIds.push(id);
      this.fileLinesArr.push(data);
      this.loadedTextArr.push(SHORT_READ);
      this.recipeOwners.clear();
      return;
    }
    this.fileLinesArr[i] = data;
    this.recipeOwners.clear();
  }

  private loadedTextOf(id: string): string {
    const i: number = this.indexOfSource(id);
    return i < 0 ? SHORT_READ : this.loadedTextArr[i];
  }

  private setLoadedText(id: string, text: string): void {
    const i: number = this.indexOfSource(id);
    if (i < 0) {
      this.sourceIds.push(id);
      this.fileLinesArr.push([]);
      this.loadedTextArr.push(text);
      return;
    }
    this.loadedTextArr[i] = text;
  }

  /** 加载时读到的全文对应的行（读不出的按空文件——它上面的任何内容都算未保存的改动） */
  private loadedLinesOf(id: string): FileLine[] {
    const t: string = this.loadedTextOf(id);
    return EnvFileModel.parse(t === SHORT_READ ? '' : t);
  }

  /** 变量列表（文件顺序；同名多行按 shell 语义给出失效值以外的生效值） */
  private getDisplayList(id: string): VarItem[] {
    return EnvFileModel.listVariables(this.getFileLines(id));
  }

  private currentFileLines(): FileLine[] {
    return this.getFileLines(this.currentSourceId);
  }

  private currentDisplayList(): VarItem[] {
    return this.getDisplayList(this.currentSourceId);
  }

  /** 变量 name 的全部定义行文本（托管块内外都在内） */
  private defTexts(lines: FileLine[], name: string): string[] {
    const out: string[] = [];
    for (const fl of lines) {
      if (fl.isExport && fl.exportName === name) { out.push(fl.text); }
    }
    return out;
  }

  /** 两个行集合的差异行数：a 里对不上 b 的（新增）与 b 里剩下来的（删除）取大 */
  private lineDiff(a: string[], b: string[]): number {
    const pool: string[] = b.slice();
    let added: number = 0;
    for (const t of a) {
      const i: number = pool.indexOf(t);
      if (i >= 0) { pool.splice(i, 1); } else { added++; }
    }
    return Math.max(added, pool.length);
  }

  /** 这份文件有没有未保存的改动：快照（含改动）与加载时读到的全文不一致 */
  private isSourceDirty(id: string): boolean {
    const loaded: string = this.loadedTextOf(id);
    if (loaded === SHORT_READ) { return this.getFileLines(id).length > 0; }
    return EnvFileModel.textOf(this.getFileLines(id)) !== loaded;
  }

  private anyDirty(): boolean {
    for (const id of this.sourceIds) {
      if (this.isSourceDirty(id)) { return true; }
    }
    return false;
  }

  private isNew(name: string): boolean {
    // 按"全部定义"判断（含 DevBox 不解析的定义行和它们的续行）：只按能改写的定义算的话，
    // `export A=1 B=2` 里的 A、B 没有一行是能改写的，会被标成「新增」——它们明明写在文件里
    return EnvFileModel.linesOfName(this.loadedLinesOf(this.currentSourceId), name).length === 0;
  }

  private isModified(name: string): boolean {
    const now: string[] = this.defTexts(this.currentFileLines(), name);
    const old: string[] = this.defTexts(this.loadedLinesOf(this.currentSourceId), name);
    if (old.length === 0) { return false; }   // 新增的变量由 isNew 标
    return this.lineDiff(now, old) > 0;
  }

  /** 未保存态的唯一写点：页面状态 + AppStorage 镜像同步改（侧栏切页守卫读镜像） */
  private setUnsaved(v: boolean): void {
    this.hasUnsaved = v;
    this.unsavedMirror = v;
  }

  /** 快照变了之后统一走这里：重算列表、PATH 结构、未保存标记 */
  private refreshAll(): void {
    this.applyFilter();
    // 第三项：这份文件是不是 zsh 的启动文件。小写的 path=… 只有在 zsh 里才和 PATH 绑定，.bashrc 里的
    // `path=.:/opt/lib` 是和 PATH 无关的普通变量，不是 PATH 配置
    this.pathM = EnvFileModel.analyzePath(this.currentFileLines(), DevEnvPaths.brewPathPriority,
      this.currentSourceId !== 'bashrc');
    this.pathRows = this.pathM.rows;
    let violations: number = 0;
    let deadCount: number = 0;
    const missing: string[] = [];
    for (const row of this.pathM.rows) {
      if (row.violating) { violations++; }
      if (row.dead) { deadCount++; }
      if ((row.kind === 'user' || row.kind === 'devbox') && !row.dead && !this.dirExists(row.entry)) { missing.push(row.entry); }
    }
    this.pathViolations = violations;
    this.pathResetLine = this.pathM.resetLine;
    this.pathDeadCount = deadCount;
    this.pathBrewDead = this.pathM.brewDead;
    this.missingDirs = missing.join('\n');
    this.modifiedCount = this.lineDiff(this.textsOf(this.currentFileLines()), this.textsOf(this.loadedLinesOf(this.currentSourceId)));
    this.currentDirty = this.isSourceDirty(this.currentSourceId);
    this.setUnsaved(this.anyDirty());
    this.refreshVarOrder();
    this.version++;
  }

  /** 右侧详情选中的变量（PATH 除外）的生效顺序：每一行一个值，自上而下依次生效；能不能在这里
   *  添加、删除、调整顺序由 EnvFileModel.analyzeVar 判定 */
  private refreshVarOrder(): void {
    const item: VarItem | undefined = this.selectedVar === '' ? undefined : this.findItem(this.selectedVar);
    if (item === undefined) {
      this.varRows = [];
      this.varEditable = false;
      this.varReason = '';
      return;
    }
    const o: VarOrder = EnvFileModel.analyzeVar(this.currentFileLines(), this.selectedVar, item);
    this.varRows = o.rows;
    this.varEditable = o.editable;
    this.varReason = o.reason;
  }

  /** 在左侧列表里选中一个变量（'' = PATH）：详情换人，添加框里的输入不带到下一个变量上 */
  private selectVar(name: string): void {
    if (this.selectedVar !== name) { this.newVarValue = ''; }
    this.selectedVar = name;
    this.refreshVarOrder();
    this.version++;
  }

  private textsOf(lines: FileLine[]): string[] {
    const out: string[] = [];
    for (const fl of lines) { out.push(fl.text); }
    return out;
  }

  /** PATH 里的目录在磁盘上是否存在（~ / $HOME 换成主目录再查；判不出来的按存在，不误报） */
  private dirExists(entry: string): boolean {
    let p: string = entry;
    if (p === '~') {
      p = HOME_PATH;
    } else if (p.startsWith('~/')) {
      p = HOME_PATH + p.substring(1);
    }
    p = p.split('${HOME}').join(HOME_PATH).split('$HOME').join(HOME_PATH);
    if (!p.startsWith('/')) { return true; }
    try {
      return fs.accessSync(p);
    } catch (_) {
      return true;
    }
  }

  /** 把改动应用到当前文件的快照上（不写磁盘） */
  private applyText(text: string): void {
    this.setFileLines(this.currentSourceId, EnvFileModel.parse(text));
    this.refreshAll();
  }

  aboutToAppear(): void {
    Logger.info(TAG, 'env aboutToAppear 触发（切页重建验证）');
    this.context = getContext(this) as common.UIAbilityContext;
    // 开关可能已被 MCP（托盘进程）切换：按磁盘上的值对齐，PATH 列表和开关行才与实际一致
    BrewPathPrefs.sync(this.context);
    this.loadSources();
    this.initPermissionAndLoad();
  }

  aboutToDisappear(): void {
    // 页面销毁（侧栏切页）时修改随之丢弃——镜像位必须一起清，否则下次进页会被
    // 旧值初始化成"未保存"，且此后每次切页都弹确认
    this.unsavedMirror = false;
  }

  // ─── Source 管理 ─────────────────────────────────

  private loadSources(): void {
    const builtIn: SourceInfo[] = [
      { id: 'zshrc', label: '~/.zshrc', path: `${HOME_PATH}/.zshrc`, isBuiltIn: true, missing: false },
      { id: 'bashrc', label: '~/.bashrc', path: `${HOME_PATH}/.bashrc`, isBuiltIn: true, missing: false },
    ];
    // 从 preferences 加载自定义文件
    const customList: SourceInfo[] = this.loadCustomSources();
    this.sources = [...builtIn, ...customList];
    this.markMissing();
  }

  /** 标记磁盘上已不存在的文件（其他应用删除——卡片显示「已失效」标识；重进/刷新时重估） */
  private markMissing(): void {
    for (const s of this.sources) {
      // fs.accessSync 返回 boolean（不抛异常——误用 try/catch 判断会得到恒 false 的结果）
      s.missing = !fs.accessSync(s.path);
      if (s.missing) {
        Logger.info(TAG, `markMissing: ${s.label} path=${s.path} 已失效`);
      }
    }
    this.sources = [...this.sources];   // 触发列表重渲染
  }

  private loadCustomSources(): SourceInfo[] {
    if (!this.context) return [];
    const result: SourceInfo[] = [];
    try {
      const pref = preferences.getPreferencesSync(this.context, { name: PREF_NAME_FILES });
      const val = pref.getSync(PREF_CUSTOM_FILES, '');
      if (typeof val !== 'string' || val.length === 0) return result;
      // 格式: id1|label1|path1;id2|label2|path2
      const items: string[] = val.split(';');
      for (const item of items) {
        const parts: string[] = item.split('|');
        if (parts.length >= 3) {
          const si: SourceInfo = new SourceInfo();
          si.id = parts[0];
          si.label = parts[1];
          si.path = parts[2];
          si.isBuiltIn = false;
          result.push(si);
        }
      }
    } catch (e) {
      Logger.info(TAG, `loadCustomSources failed: ${JSON.stringify(e)}`);
    }
    return result;
  }

  private saveCustomSources(): void {
    if (!this.context) return;
    const parts: string[] = [];
    for (const s of this.sources) {
      if (!s.isBuiltIn) {
        parts.push(`${s.id}|${s.label}|${s.path}`);
      }
    }
    try {
      const pref = preferences.getPreferencesSync(this.context, { name: PREF_NAME_FILES });
      pref.putSync(PREF_CUSTOM_FILES, parts.join(';'));
      pref.flushSync();
    } catch (e) {
      Logger.info(TAG, `saveCustomSources failed: ${JSON.stringify(e)}`);
    }
  }

  addCustomSource(label: string, path: string): void {
    const id: string = `custom_${Date.now()}`;
    const si: SourceInfo = new SourceInfo();
    si.id = id;
    si.label = label;
    si.path = path;
    si.isBuiltIn = false;
    this.sources = [...this.sources, si];
    this.saveCustomSources();
    // 加载新文件数据
    this.loadSingleSource(si);
    this.markMissing();
    this.refreshAll();
  }

  /** 移除自定义文件：三选项确认（DevConfirm.choice——AlertDialog 横排按钮） */
  private askRemoveFile(): void {
    const src = this.currentSource();
    const opts: DevConfirmChoice[] = [];
    const o0: DevConfirmChoice = { text: '取消' };
    const o1: DevConfirmChoice = { text: '仅移除' };
    const o2: DevConfirmChoice = { text: '删除文件', danger: true };
    opts.push(o0, o1, o2);
    DevConfirm.choice(`移除 ${src.label}`, '仅移除：应用中不再显示，磁盘保留。删除文件：磁盘一并删除（不可恢复）。',
      opts,
      (idx: number) => {
        if (idx === 1) {
          setTimeout(() => { this.removeCustomSource(src.id); }, 50);
        } else if (idx === 2) {
          setTimeout(() => { this.removeCustomSourceAndDelete(src.id, src.path); }, 50);
        }
      });
  }

  /** 仅移除（应用列表不再显示，磁盘文件保留）+ 删除文件（连盘一起删） */
  private removeCustomSourceAndDelete(id: string, path: string): void {
    // HOME 守卫（防御性：只删主目录下文件）
    if (path.startsWith(HOME_PATH + '/')) {
      try {
        fs.unlinkSync(path);
        DevToast.ok(`已删除文件 ${path}`);
      } catch (e) {
        // 文件删除失败仍移除列表（半途状态最糟：列表在文件不在）
        DevToast.show(`文件删除失败（${e}），已仅从列表移除`);
      }
    } else {
      DevToast.show($r('app.string.env_manager_1'));
    }
    this.removeCustomSource(id);
  }

  removeCustomSource(id: string): void {
    const newList: SourceInfo[] = [];
    for (const s of this.sources) {
      if (s.id !== id) newList.push(s);
    }
    this.sources = [...newList];
    // 它的快照一起清掉（否则留在平行数组里：再次添加同一个文件时读到的还是旧快照）
    const i: number = this.indexOfSource(id);
    if (i >= 0) {
      this.sourceIds.splice(i, 1);
      this.fileLinesArr.splice(i, 1);
      this.loadedTextArr.splice(i, 1);
    }
    if (this.currentSourceId === id) {
      this.currentSourceId = this.sources.length > 0 ? this.sources[0].id : '';
      // 被移除的是当前文件：它的未保存修改随之作废。搜索词/展开态/选中项按变量名记，
      // 留在新文件上会出现"搜不到 / 展开着别的文件里的同名变量"
      this.searchKeyword = '';
      this.expandedSet = '';
      this.selectedVar = '';
    }
    this.saveCustomSources();
    this.refreshAll();
  }

  private currentSource(): SourceInfo {
    for (const s of this.sources) {
      if (s.id === this.currentSourceId) return s;
    }
    return this.sources.length > 0 ? this.sources[0] : new SourceInfo();
  }

  /** 当前文件在分段 Tab 中的下标 */
  private sourceIndex(): number {
    for (let i = 0; i < this.sources.length; i++) {
      if (this.sources[i].id === this.currentSourceId) return i;
    }
    return 0;
  }

  /** 文件 Tab 标签数组 */
  private sourceLabels(): string[] {
    const out: string[] = [];
    for (const s of this.sources) {
      out.push(s.label);
    }
    return out;
  }

  // ─── 权限管理 ─────────────────────────────────

  /** 自定义文件选中后的持久化授权（fileShare URI 链）。
   *  内置 ~/.zshrc / ~/.bashrc 不经此——READ_WRITE_USER_FILE ACL 主进程直读直写。 */
  private async persistPermission(uri: string): Promise<boolean> {
    try {
      const p: fileShare.PolicyInfo = { uri: uri, operationMode: fileShare.OperationMode.READ_MODE | fileShare.OperationMode.WRITE_MODE };
      await fileShare.persistPermission([p]);
      return true;
    } catch (e) { return false; }
  }

  /** 入口加载。READ_WRITE_USER_FILE ACL 下主进程可直读直写用户
   *  目录（同进程安装链 DevEnvPaths fs 直写 ~/.zshrc 同理）——不需要授权门与
   *  home_uri/fileShare 恢复链。不能把 ENOENT（文件不存在）当成无权限，否则
   *  全新机器无 .zshrc 时误弹授权；文件缺失由 markMissing 呈现「已失效」态。 */
  initPermissionAndLoad(): void {
    this.loadAllSources();
  }

  // ─── 文件读写 ─────────────────────────────────

  loadAllSources(): void {
    this.loading = true;
    this.sourceIds = [];
    this.fileLinesArr = [];
    this.loadedTextArr = [];
    for (const s of this.sources) {
      this.loadSingleSource(s);
    }
    // 重载即重估缺失态（刷新按钮/入口统一走此——同步、保存都可能新建文件，
    // 只在进页重估会出现"点了刷新失效标识也不掉"）
    this.markMissing();
    this.expandedSet = '';
    this.selectedVar = '';
    this.refreshAll();
    this.loading = false;
  }

  private loadSingleSource(si: SourceInfo): void {
    const content: string = this.readFileContent(si.path);
    if (content === SHORT_READ) {
      // 读不出（权限/IO 错误）或不完整（读取期间文件被改短）：不拿残缺内容或"空"建快照——
      // 加载时的全文记成哨兵，之后保存时的磁盘对账必然不相等，写不下去（除非文件已被删除）
      DevToast.show(`读取 ${si.label} 失败或不完整，请刷新重试`);
      Logger.error(TAG, `short read: ${si.path}`);
      this.setFileLines(si.id, []);
      this.setLoadedText(si.id, SHORT_READ);
      return;
    }
    this.setFileLines(si.id, EnvFileModel.parse(content));
    this.setLoadedText(si.id, content);
  }

  /** 读文件全文。读不出（权限/IO 错误）时返回 SHORT_READ 哨兵（不等于任何真实快照）：
   *  调用方要么只拿它做"变没变"的比较，要么必须显式识别——不能当内容往下用。
   *  文件存在却读不出同样返回哨兵：按空文件处理的话，加载时快照为空、保存时对账
   *  "空 = 空"通过，整份文件被只含新增行的内容顶替。
   *  只有文件确实不存在（内置 .bashrc 尚未创建等）才按空文件。
   *  读取走 DevEnvPaths.readTextStrict（readTextSync 一次读全），不用 stat 取长度 +
   *  readSync 按 offset 分段补读：补读那一轮依赖"offset 是文件位置"这个语义假设，
   *  假设不成立时短读后拼出的是错位内容且字节数凑满、不会触发哨兵；
   *  也避开了 stat 与 read 之间文件被改长的窗口 */
  private readFileContent(path: string): string {
    const text: string | null = DevEnvPaths.readTextStrict(path);
    if (text === null) {
      Logger.error(TAG, `read ${path} failed`);
      return SHORT_READ;
    }
    if (text === '') {
      Logger.info(TAG, `File empty or not found: ${path}`);
    }
    return text;
  }

  // ─── 展开/搜索 ─────────────────────────────────

  private isExpanded(name: string): boolean {
    if (this.expandedSet.length === 0) return false;
    const parts: string[] = this.expandedSet.split(',');
    for (const p of parts) { if (p === name) return true; }
    return false;
  }

  toggleExpand(name: string): void {
    const current: boolean = this.isExpanded(name);
    if (current) {
      const parts: string[] = this.expandedSet.split(',');
      const np: string[] = [];
      for (const p of parts) { if (p !== name && p.length > 0) np.push(p); }
      this.expandedSet = np.join(',');
    } else {
      this.expandedSet = this.expandedSet.length > 0 ? this.expandedSet + ',' + name : name;
    }
  }

  /** 左侧列表里的变量（不含 PATH——它固定排在第一行） */
  applyFilter(): void {
    const list: VarItem[] = this.currentDisplayList();
    const kw: string = this.searchKeyword ?? '';
    const out: VarItem[] = [];
    for (const item of list) {
      if (item.name === 'PATH') { continue; }
      if (kw.length === 0 || item.name.toLowerCase().includes(kw.toLowerCase()) ||
        item.value.toLowerCase().includes(kw.toLowerCase())) {
        out.push(item);
      }
    }
    this.filteredList = out;
  }

  private valuesOf(item: VarItem): string[] {
    return EnvFileModel.splitValues(item.value);
  }

  // ─── 保存 / 撤销 ─────────────────────────────────

  /** 撤销当前文件的未保存修改：按磁盘内容重新加载（brew 优先的开关也按存储里的值对齐——
   *  它可能在编辑期间被 MCP 切换过） */
  private revertChanges(): void {
    BrewPathPrefs.sync(this.context);
    this.loadSingleSource(this.currentSource());
    this.markMissing();
    this.refreshAll();
    DevToast.ok($r('app.string.env_manager_2'));
  }

  async saveToFile(): Promise<void> {
    this.saveSource(this.currentSourceId);
  }

  /** 保存一份文件。返回保存之后它是否还有未保存的修改 */
  private saveSource(id: string): boolean {
    const si: SourceInfo | null = this.sourceById(id);
    if (si === null) { return false; }
    const lines: FileLine[] = this.getFileLines(id);
    const target: SourceInfo = si;
    // 对账和写入放在同一段写锁里：托盘进程（MCP 开关、安装 / 卸载改 ~/.zshrc）不会夹在
    // "对账"和"写入"之间改这个文件
    const saved: boolean | null = DevEnvPaths.withLock<boolean>((): boolean => this.saveSourceLocked(id, target, lines));
    if (saved === null) {
      DevToast.show('~/.zshrc 正在被其他操作修改，请稍后再保存');
      return false;
    }
    return saved;
  }

  private saveSourceLocked(id: string, si: SourceInfo, lines: FileLine[]): boolean {
    if (this.diskChangedSinceLoad(si)) {
      DevToast.show($r('app.string.env_manager_23'));
      Logger.info(TAG, `save aborted: ${si.path} changed on disk after load`);
      return false;
    }
    // 快照里的行就是文件的全文：没改动的行逐字是读取时的样子
    this.doSaveLines(EnvFileModel.textOf(lines).split('\n'), si);
    return !this.isSourceDirty(id);
  }

  /** 落盘前对账：加载之后文件在磁盘上变过（别的程序、或 DevBox 自己——后台装完语言重写了
   *  托管块、托盘进程走了 MCP 开关）就不能整文件覆盖写，会把那些改动静默冲掉。
   *  对账的基准是**加载时读到的全文**，不是快照（快照里有未保存的改动）。
   *  此刻读不出同样按"变了"处理；加载时就读不出的文件，只要它还在磁盘上就永远对不上账
   *  （不能拿空快照顶替它）——文件已被删除的按新建处理 */
  private diskChangedSinceLoad(si: SourceInfo): boolean {
    const now: string = this.readFileContent(si.path);
    if (now === SHORT_READ) { return true; }
    const loaded: string = this.loadedTextOf(si.id);
    if (loaded === SHORT_READ) { return now !== ''; }
    return now !== loaded;
  }

  /** 自定义文件在沙箱之外（文件选择器授权的路径），旁边不一定写得进 .bak-devenv：备份放进
   *  应用自己的目录 <filesDir>/env-backups/，文件名是原路径的编码。原文件不存在（新建）不备份；
   *  拿不到沙箱路径或备份失败都不阻断保存 */
  private backupCustomFile(si: SourceInfo): void {
    if (this.context === null) { return; }
    try {
      const dir: string = `${this.context.filesDir}/env-backups`;
      if (!fs.accessSync(dir)) { fs.mkdirSync(dir); }
      if (fs.accessSync(si.path)) {
        fs.copyFileSync(si.path, `${dir}/${encodeURIComponent(si.path)}.bak`);
      }
    } catch (e) {
      Logger.warn(TAG, `backup skipped for ${si.path}: ${JSON.stringify(e)}`);
    }
  }

  /** 落盘语义与安全约束统一在 DevEnvPaths.writeFileExact（临时文件 + rename、写满才替换、
   *  临时文件写不满时不碰原文件、直写兜底失败时写回原内容——兜底直写不能先 TRUNC
   *  原文件：直写再失败时 .zshrc 就成了空文件/半截文件）。
   *  文本原样写入：环境页保证未改动的行逐字保留，文件原本没有结尾换行也不替它补。
   *  写失败抛错，由调用方的 catch 提示。
   *  写之前留备份：内置的 rc 文件与托管块重写共用同一份滚动备份（<文件>.bak-devenv），
   *  自定义文件备份进应用沙箱（见 backupCustomFile）。保存 / 同步也是整文件替换，
   *  同样要先留底 */
  private writeFileSafe(si: SourceInfo, text: string): void {
    if (si.isBuiltIn) {
      DevEnvPaths.backupFile(si.path);
    } else {
      this.backupCustomFile(si);
    }
    if (!DevEnvPaths.writeFileExact(si.path, text)) {
      throw new Error(`write ${si.path} failed`);
    }
  }

  private doSaveLines(lines: string[], si: SourceInfo): void {
    this.saving = true;
    try {
      this.writeFileSafe(si, lines.join('\n'));
      this.loadSingleSource(si);
      // 保存可能新建文件（原「已失效」态）——重估 missing，卡片即时摘掉失效标识
      // （markMissing 只在进页/刷新时跑，保存后不重估=失效标识残留）
      this.markMissing();
      this.refreshAll();
      // 文件以换行结束时拆出来的最后一项是空串，不是一行。把它也数进去的话，
      // 3 行的文件会提示"已保存 4 行"
      const count: number = lines.length - ((lines.length > 0 && lines[lines.length - 1] === '') ? 1 : 0);
      DevToast.ok(`已保存 ${count} 行到 ${si.label}`);
      Logger.info(TAG, `saveToFile OK: ${count} lines -> ${si.path}`);
    } catch (e) {
      // Error 对象转成 JSON 是 {}，直接拿它拼提示的话只剩"保存失败：{}"
      const reason: string = e instanceof Error ? e.message : `${JSON.stringify(e)}`;
      DevToast.show((reason.length > 0 ? `保存失败：${reason}` : '保存失败，请检查存储空间后重试').slice(0, 120));
      Logger.error(TAG, `Save failed: ${JSON.stringify(e)}`);
    }
    this.saving = false;
  }

  switchSource(id: string): void {
    if (this.currentSourceId === id) return;
    // 每个文件的改动各记在各的快照上：切换文件不丢修改，不需要确认
    this.currentSourceId = id;
    this.searchKeyword = '';
    this.expandedSet = '';
    this.selectedVar = '';
    this.refreshAll();
  }

  /** 有未保存修改时先确认再执行 action（刷新会丢弃所有文件里的修改）；没有修改直接执行 */
  private confirmDiscardThen(action: () => void): void {
    if (!this.hasUnsaved) {
      action();
      return;
    }
    // 与"移除文件"确认同一顺序：安全项在左，破坏性项在右并标 danger
    DevConfirm.choice('有未保存的修改', '刷新会丢弃所有文件里未保存的修改。',
      [{ text: '继续编辑' }, { text: '放弃修改', danger: true }],
      (idx: number) => { if (idx === 1) { action(); } });
  }

  // ─── 变量的增 / 改 / 删 / 排序 ─────────────────────────────────

  private openEditDialog(entryName: string, entryValue: string): void {
    this.isAddMode = false; this.editOrigName = entryName; this.addForName = '';
    // "没改"的判定基准：弹窗确认值 = 各段 trim、去空段后按 : 拼回，基准按同一规则归一
    this.editStartValue = entryValue.split(':').map((s: string) => s.trim())
      .filter((s: string) => s !== '').join(':');
    this.editDialogCtrl = new CustomDialogController({
      builder: EditDialogBuilder({
        isAddMode: false, editName: entryName, editValue: entryValue,
        existingNames: this.getExistingNames(),
        onConfirm: (n: string, v: string) => this.confirmEdit(n, v),
        onCancel: () => { if (this.editDialogCtrl) { try { this.editDialogCtrl.close(); } catch (e) { } } },
      }),
      alignment: DialogAlignment.Center, autoCancel: true, customStyle: true, maskColor: DevTheme.BG_OVERLAY,
    });
    this.editDialogCtrl.open();
  }

  private openAddVarDialog(): void {
    this.isAddMode = true;
    this.editOrigName = '';
    this.addForName = '';
    this.editStartValue = '';
    this.editDialogCtrl = new CustomDialogController({
      builder: EditDialogBuilder({
        isAddMode: true, editName: '', editValue: '', existingNames: this.getExistingNames(),
        onConfirm: (n: string, v: string) => this.confirmEdit(n, v),
        onCancel: () => {
          if (this.editDialogCtrl) {
            try { this.editDialogCtrl.close(); } catch (e) {
            }
          }
        },
      }),
      alignment: DialogAlignment.Center,
      autoCancel: true,
      customStyle: true,
      maskColor: DevTheme.BG_OVERLAY,
    });
    this.editDialogCtrl.open();
  }

  /** 给 DevBox 写入的变量（只有托管块里的定义）补一条自己的定义：落在托管块之外，
   *  按文件顺序后出现，所以生效。托管块里的那一行不动（卸载对应的工具时由 DevBox 摘掉） */
  private openAddOwnDialog(name: string): void {
    this.isAddMode = true;
    this.editOrigName = name;
    this.addForName = name;
    this.editStartValue = '';
    this.editDialogCtrl = new CustomDialogController({
      builder: EditDialogBuilder({
        isAddMode: true, editName: name, editValue: '', existingNames: '',
        onConfirm: (n: string, v: string) => this.confirmEdit(n, v),
        onCancel: () => {
          if (this.editDialogCtrl) {
            try { this.editDialogCtrl.close(); } catch (e) {
            }
          }
        },
      }),
      alignment: DialogAlignment.Center,
      autoCancel: true,
      customStyle: true,
      maskColor: DevTheme.BG_OVERLAY,
    });
    this.editDialogCtrl.open();
  }

  /**
   * 弹窗确认：改动直接记到快照上（保存时才写文件）。
   · 新增变量（isAddMode）：追加在文件末尾的最后一个内容行之后、结尾换行之前；空文件由 DevBox 起稿
   · 改值：改写这个变量的第一条用户行（保持它原来的写法和行尾注释），同名其余用户行并入它；
     变量只有托管块里的定义（DevBox 写入的）时，新值追加为块外的用户行
   · 改名撞上已有变量拒绝；原行不带引号而新值加引号后会变含义（~、"、' 等）、或追加行的值含 ~ 时
     不写入，提示用户改用 $HOME 或直接编辑文件（规则见 isPlainBareValue）
   · DevBox 不能改写的定义不碰：只写在条件 / 循环 / 函数里的（在原位改值会跟着那段代码的条件走，
     先后也由代码决定）、定义里有不解析的写法的（一行里定义了多个变量、值跨了多行）——都不改，
     提示直接编辑文件；多处用户定义里靠后的一处引用了变量自己时同样不改写（改写第一处、删掉
     后面的，等于把它的自引用展开了一遍）；用户定义的后面还有托管块里的定义时也不改写（后定义的
     覆盖先定义的，改了不会生效）。这两种情况的判定都在 EnvFileModel.editBlocker
   */
  confirmEdit(name: string, value: string): void {
    name = name.trim(); value = value.trim();
    if (!EnvFileModel.isValidVarName(name)) {
      DevToast.show('变量名格式不合法（字母数字下划线）');
      return;
    }
    const lines: FileLine[] = this.currentFileLines();
    const origName: string = this.addForName !== '' ? this.addForName : this.editOrigName;
    // 能改写的用户定义：托管块之外、写在文件顶层（不在条件 / 循环 / 函数里）的 export 行
    const user: number[] = [];
    // 只能看不能改的定义：写在条件 / 循环 / 函数里的、跟在同一行别的命令后面的（`cmd && export A=1`、
    // `time export A=1`）。两种分开数，提示里说的是哪一种要说对
    let compound: number = 0;
    let afterCmd: number = 0;
    if (!this.isAddMode) {
      for (const fl of lines) {
        if (!fl.isExport || fl.inManagedBlock || fl.exportName !== origName) { continue; }
        if (!fl.inCompound) { user.push(fl.lineNum); } else if (fl.afterCmd) { afterCmd++; } else { compound++; }
      }
      // 比较基准与确认值按同一规则归一（各段 trim、去空段）：确认值由弹窗各段拼回，
      // 空段/两侧空白不算用户的修改。起始值也按同一规则归一后再比：`export A="a : b"` 的起始值是
      // a : b，弹窗里原样确认时拼回的是 a:b，不归一就会被当成"改了"
      // 保存后文件被改写成 a:b
      const normalized: string = this.listNormalized(value);
      if (name === origName && normalized === this.listNormalized(this.editStartValue)) {
        // 名字和值都没变：直接关弹窗，不标修改
        if (this.editDialogCtrl) { try { this.editDialogCtrl.close(); } catch (e) { } }
        return;
      }
      // 改名撞上已有变量：拒绝（弹窗层已拦，这里是最后一道）
      if (name !== origName && this.defTexts(lines, name).length > 0) {
        DevToast.show($r('app.string.env_manager_24'));
        return;
      }
      // 没有能改写的用户定义、却有不解析或写在条件 / 循环 / 函数里 / 跟在别的命令后面的定义：不改（只有
      // 托管块里的定义时不算，走到下面追加一条用户行）。弹窗的起始值取自这些行，照着它改写会改变含义
      if (user.length === 0 && (compound > 0 || afterCmd > 0)) {
        DevToast.show(`「${origName}」在托管块之外${this.whereDefined(compound, afterCmd, this.afterCmdCondDefs(origName), this.afterCmdPipedDefs(origName),
          this.afterCmdBgDefs(origName))}，DevBox 不能改写。请直接编辑文件，或用「新增自己的定义」`);
        return;
      }
      if (user.length === 0) {
        const item: VarItem | undefined = this.findItem(origName);
        if (item !== undefined && item.isLocked()) {
          DevToast.show(`「${origName}」的定义里有 DevBox 不解析的写法，DevBox 不能改写。请直接编辑文件，或用「新增自己的定义」`);
          return;
        }
      }
      // 多处用户定义里靠后的一处引用了变量自己，或者用户定义的后面还有托管块里的定义：改写第一处
      // 会改变最终结果 / 不会生效，不改（原因与详情里不显示「编辑」的一致）
      const blocked: string = EnvFileModel.editBlocker(lines, origName);
      if (blocked !== '') {
        DevToast.show(blocked);
        return;
      }
    } else {
      // 新增：名字已被占用拒绝。给 DevBox 写入的变量补定义时，沿用原名是预期之内的
      const own: boolean = this.addForName !== '' && name === this.addForName;
      if (!own && this.defTexts(lines, name).length > 0) {
        DevToast.show($r('app.string.env_manager_24'));
        return;
      }
    }
    const w: LineWrites = new LineWrites();
    if (user.length === 0) {
      // 新增变量 / 给托管块里的变量补一条用户行：值由 DevBox 加引号写入，引号里的 ~ 不展开
      if (value.includes('~')) {
        DevToast.show(`「${name}」的值含 ~，写入时不会展开。请改用 $HOME（如 $HOME/bin），或直接编辑文件`);
        return;
      }
      // 新行追加在文件末尾。末尾还在没写完的结构里（没有闭合的 if / for，没写完的引号、
      // here-document）时，追加的行会落进它里面，成了有条件的定义或上一个值的一部分
      if (EnvFileModel.openTail(lines) >= 0) {
        DevToast.show(this.openTailText(this.currentSource().label, lines, '添加'));
        return;
      }
      w.addInsert(EnvFileModel.contentEnd(lines) - 1, `export ${name}=${EnvFileModel.quoteExportValue(value)}`);
      if (lines.length === 0) {
        // 空文件 / 新建文件由 DevBox 起稿，以换行结尾
        w.addInsert(-1, '');
      }
    } else {
      const first: FileLine = lines[user[0]];
      if (first.exportQuote === '' && !isPlainBareValue(value)) {
        DevToast.show(this.bareRefuseText(name, value, first));
        return;
      }
      w.rewrite.set(user[0], EnvFileModel.formatExport(name, value, first));
      for (let i: number = 1; i < user.length; i++) { w.remove.push(user[i]); }
    }
    this.applyText(EnvFileModel.applyWrites(lines, w));
    if (this.editDialogCtrl) { try { this.editDialogCtrl.close(); } catch (e) { } }
  }

  /** 冒号分隔的值按编辑弹窗的规则归一：各段去掉两侧空白、去掉空段 */
  private listNormalized(v: string): string {
    return v.split(':').map((s: string) => s.trim())
      .filter((s: string) => s !== '').join(':');
  }

  /** 变量的定义写在哪里（提示文字用）：compound 是写在条件 / 循环 / 函数里的处数，afterCmd 是跟在
   *  同一行别的命令后面的处数，afterCond 是其中前面为 && / || / | 的处数。跟在别的命令后面的定义不说成
   *  "写在条件 / 循环 / 函数里"，也不对哪一种跟在命令后面的定义都说"执行与否取决于前面的命令"：
   *  time / ! / command / builtin 后面的、用 ; 隔开的、写在结束关键字后面的其实每次都执行。
   *  piped 是其中写在管道里的处数（`… | export A=1 | …`，执行了也不影响终端） */
  private whereDefined(compound: number, afterCmd: number, afterCond: number, piped: number = 0,
    bg: number = 0): string {
    // 写在管道里、放在后台执行的都执行了也不影响终端。afterCond 不含写在管道里的那些（见 afterCmdCondDefs）
    const inSub: string = bg > 0 ? (piped > bg ? '写在管道里或放在后台执行' : '放在后台执行') : '写在管道里';
    if (compound > 0 && afterCmd > 0) { return '写在条件 / 循环 / 函数里，或者同一行里别的命令后面'; }
    if (afterCmd > 0) {
      if (piped >= afterCmd) { return `写在同一行里别的命令后面（${inSub}，执行了也不影响终端）`; }
      if (piped > 0) {
        // 既不一定执行、又每次都执行、还有写在管道里的三种都有时都说出来
        if (afterCond > 0 && afterCmd - afterCond - piped > 0) {
          return `写在同一行里别的命令后面（其中有的每次打开终端都会执行，有的执行与否取决于前面的命令，有的${inSub}）`;
        }
        return afterCond > 0 ? `写在同一行里别的命令后面（其中有的执行与否取决于前面的命令，有的${inSub}）`
          : `写在同一行里别的命令后面（其中有的每次打开终端都会执行，有的${inSub}）`;
      }
      if (afterCond === 0) { return '写在同一行里别的命令后面（每次打开终端都会执行）'; }
      if (afterCond < afterCmd) { return '写在同一行里别的命令后面（其中有的执行与否取决于前面的命令）'; }
      return '写在同一行里别的命令后面（执行与否取决于前面的命令）';
    }
    return '只写在条件 / 循环 / 函数里';
  }

  /** brew 排在重设 PATH 的那一行前面时的说明。优先开关开着时说明开关在这个文件里不起作用；
   *  开关关着时 brew 本来就排在所有用户目录之前，不提开关 */
  brewDeadNote(): string {
    const line: number = this.pathResetLine + 1;
    const fix: string = `请把第 ${line} 行移到文件更靠前的位置，或在它的值里引用 $PATH。`;
    if (this.brewPriority) {
      return `brew 优先在此文件中不生效：第 ${line} 行重设了 PATH，brew 排在它前面。${fix}`;
    }
    return `brew 在此文件中不生效：第 ${line} 行重设了 PATH，brew 排在它前面。${fix}`;
  }

  /** 原行不带引号、新值不能由 DevBox 改写时的原因：DevBox 写入时会加引号，~、"、' 等字符的含义会变 */
  private bareRefuseText(name: string, value: string, first: FileLine): string {
    if (value.includes('~')) {
      return `「${name}」原行不带引号，改写时会加引号，~ 的含义会变。请改用 $HOME，或直接编辑文件`;
    }
    if (first.exportValue.indexOf("'") >= 0 || first.exportValue.indexOf('"') >= 0) {
      return `「${name}」原行的引号写法无法原样保留，请直接编辑文件`;
    }
    const bad: string[] = [];
    for (let i: number = 0; i < value.length; i++) {
      const ch: string = value.charAt(i);
      if (!isPlainBareValue(ch) && bad.indexOf(ch) < 0) { bad.push(ch === ' ' ? '空格' : ch); }
    }
    return `「${name}」原行不带引号，新值中的 ${bad.join('、')} 加引号后含义会变。请直接编辑文件`;
  }

  /** 编辑弹窗的起始值 = 这个变量的用户定义（托管块之外、写在文件顶层的 export 行）合起来的值，
   *  不是列表里的生效值。列表里的生效值还含托管块里的行、写在条件里的行的贡献，以它为编辑起点，
   *  保存时会把那些行的值写死进用户行。保存时改写第一处用户定义、其余用户定义并入它，写完后
   *  变量的值就是弹窗里的值，所以起点取用户定义自己的结果（EDITOR=vi 之后又写 EDITOR=nano，
   *  起点是 nano） */
  private editValue(d: VarItem): string {
    const own: string | null = EnvFileModel.userValue(this.currentFileLines(), d.name);
    if (own !== null) { return own; }
    // 只有托管块里的定义：PATH 给自引用 $PATH（块里的目录由 DevBox 维护，排序在 PATH 列表里做），
    // 其他变量给生效值——改它的结果是追加一条用户行
    return d.name === 'PATH' ? '$PATH' : d.value;
  }

  /** 这个变量的用户定义不能在详情里改写的原因（详情里不显示「编辑」，原因显示在按钮下面）；
   *  能改写时为空 */
  private editBlockerOf(name: string): string {
    return EnvFileModel.editBlocker(this.currentFileLines(), name);
  }

  /** 删除变量 = 删掉它的全部用户行（托管块之外、写在文件顶层的 export 行）。
   *  只有托管块里的定义（DevBox 写入）时没有可删的行；有写在条件 / 循环 / 函数里的定义时不删——
   *  只删顶层那几行，变量就从"无条件定义"变成"只在那段代码的条件成立时才有值" */
  confirmDelete(): void {
    const name: string = this.deleteTargetName;
    const lines: FileLine[] = this.currentFileLines();
    const w: LineWrites = new LineWrites();
    let n: number = 0;
    let compound: number = 0;
    let afterCmd: number = 0;
    for (const fl of lines) {
      if (!fl.isExport || fl.inManagedBlock || fl.exportName !== name) { continue; }
      if (!fl.inCompound) {
        w.remove.push(fl.lineNum);
        n++;
      } else if (fl.afterCmd) { afterCmd++; } else { compound++; }
    }
    if (compound > 0 || afterCmd > 0) {
      DevToast.show(`「${name}」有 ${compound + afterCmd} 处定义${this.whereDefined(compound, afterCmd, this.afterCmdCondDefs(name), this.afterCmdPipedDefs(name),
        this.afterCmdBgDefs(name))}，不能删除。请直接编辑文件`);
      return;
    }
    // 用户定义之外还有 DevBox 不解析的定义行里有这个变量（`cmd && export A=1 && export V=2`、`time export V=2 B=1`、
    // 值跨了多行的）：只删能改写的那几行，变量照样有值。只数能解析的行是不够的：删除按钮照常出现，删完还提示成功。
    // 不解析的那几处里没有一处每次打开终端都会执行、并且会影响当前终端的（写在管道里、放在后台
    // 执行、不一定执行的）时，删掉其余的定义以后变量不一定还有值，不能提示成"这个变量照样有值"
    // （`export V=1` 加上 `export V=2 | cat`，删掉第一行以后 V 没有值）
    const lockedN: number = this.lockedDefs(name);
    if (lockedN > 0) {
      const keeps: boolean = EnvFileModel.lockedDefKeepsValue(this.currentFileLines(), name);
      // 不解析的定义里只有不带 export 的赋值时（`export V=1` 之后再写 `V=2`）：删掉能删的那一行以后 V 不再是环境变量。
      // 这时不能提示成"这个变量照样有值"（删掉 export 以后 V 没有导出）
      const bareOnly: boolean = !keeps && EnvFileModel.onlyBareDefs(this.currentFileLines(), name);
      DevToast.show(`「${name}」有 ${lockedN} 处定义无法单独删改（${this.lockReasonOf(name)}），` +
        (keeps ? '删除其余定义也不会生效。' : (bareOnly ?
          '删除其余定义后，这个变量将不再导出。' : '删除其余定义后，这个变量不一定还有值。')) +
        '如需删除请直接编辑文件。');
      return;
    }
    if (n === 0) {
      const item: VarItem | undefined = this.findItem(name);
      if (item !== undefined && item.isLocked()) {
        DevToast.show(`「${name}」的定义中有 DevBox 无法解析的写法，不能删除。请直接编辑文件`);
        return;
      }
      DevToast.show(`「${name}」由 DevBox 维护，没有可删除的定义`);
      return;
    }
    this.applyText(EnvFileModel.applyWrites(lines, w));
    if (this.selectedVar === name) { this.selectedVar = ''; }
  }

  /** 调整变量在文件里的先后：和相邻的用户变量交换位置（紧贴上方的注释行跟着走）。
   *  PATH 的先后在 PATH 排序里调整 */
  moveVariable(name: string, up: boolean): boolean {
    const lines: FileLine[] = this.currentFileLines();
    const r: MoveResult = EnvFileModel.moveVariable(lines, name, up);
    if (!r.ok) {
      DevToast.show(r.reason);
      return false;
    }
    this.applyText(EnvFileModel.applyWrites(lines, r.writes));
    return true;
  }

  // ─── PATH 排序 ─────────────────────────────────

  private pathEdits(): string[][] {
    return EnvFileModel.editsFrom(this.currentFileLines(), this.pathM);
  }

  private applyPathEdits(edits: string[][]): boolean {
    const text: string | null = EnvFileModel.renderPathEdits(this.currentFileLines(), this.pathM, edits);
    if (text === null) { return false; }
    this.applyText(text);
    return true;
  }

  /** 添加一个目录：排在用户目录的最后（优先级最低的位置），再用上移调整 */
  addPathEntry(entry: string): boolean {
    const err: string = EnvFileModel.validateEntry(entry);
    if (err !== '') {
      DevToast.show(err);
      return false;
    }
    const edits: string[][] = this.pathEdits();
    if (!EnvFileModel.appendEntry(this.pathM, edits, entry.trim())) {
      // 没有能放目录的位置，是因为文件末尾还在没写完的结构里、新行落不出去时说明这一条
      // （有可改写的 PATH 行的分区不受影响：目录直接写进那些行）
      let tailBlocked: boolean = false;
      for (const g of this.pathM.gaps) { if (g.insertOpen) { tailBlocked = true; } }
      if (tailBlocked && EnvFileModel.openTail(this.currentFileLines()) >= 0) {
        DevToast.show(this.openTailText(this.currentSource().label, this.currentFileLines(), '添加'));
      } else {
        DevToast.show('这个文件里没有可以添加目录的位置');
      }
      return false;
    }
    if (!this.applyPathEdits(edits)) { return false; }
    this.newPathEntry = '';
    return true;
  }

  removePathEntry(gap: number, pos: number): boolean {
    const edits: string[][] = this.pathEdits();
    if (!EnvFileModel.removeEntry(edits, gap, pos)) { return false; }
    return this.applyPathEdits(edits);
  }

  /** PATH 列表里的一行上移 / 下移一位（用户目录、DevBox 目录、brew 都可以，值不变）。不能移动时说明原因 */
  movePathRow(row: PathRow, up: boolean): boolean {
    const r: PathMoveResult = EnvFileModel.movePathRow(this.currentFileLines(), this.pathM, row, up);
    if (r.text === null) {
      if (r.reason !== '') { DevToast.show(r.reason); }
      return false;
    }
    this.applyText(r.text);
    return true;
  }

  /** brew 优先开启时，把排在 brew 之前的用户 PATH 行整行挪到它后面（保存后生效） */
  fixPathViolations(): boolean {
    const text: string | null = EnvFileModel.renderRelocation(this.currentFileLines(), this.pathM);
    if (text === null) {
      // 有要挪的行却挪不过去（brew 之后没有可以放的分区）和没有要挪的行，提示分开说
      DevToast.show(EnvFileModel.relocationBlocked(this.currentFileLines(), this.pathM)
        ? 'brew 之后没有可以放的分区，这些目录挪不过去，请在列表里调整顺序' : '没有排在 brew 之前的目录');
      return false;
    }
    this.applyText(text);
    DevToast.show('已移到 brew 之后，保存后生效');
    return true;
  }

  // ─── 变量的值顺序（PATH 以外的变量；规格和 PATH 相同） ─────────────────────────────────

  /** 给选中的变量添加一个值：排在自己的值的最后（优先级最低的位置），再用上移调整 */
  private addVarValue(): void {
    const err: string = EnvFileModel.validateValue(this.newVarValue);
    if (err !== '') {
      DevToast.show(err);
      return;
    }
    const r: PathMoveResult = EnvFileModel.addVarValue(this.currentFileLines(), this.selectedVar, this.newVarValue.trim());
    if (r.text === null) {
      if (r.reason !== '') { DevToast.show(r.reason); }
      return;
    }
    this.applyText(r.text);
    this.newVarValue = '';
  }

  /** 删除生效顺序里第 idx 个值（只能删自己的；不能删时说明原因） */
  private removeVarRowAt(idx: number): void {
    const r: PathMoveResult = EnvFileModel.removeVarRow(this.currentFileLines(), this.selectedVar, idx);
    if (r.text === null) {
      if (r.reason !== '') { DevToast.show(r.reason); }
      return;
    }
    this.applyText(r.text);
  }

  /** 生效顺序里第 idx 个值上移 / 下移一位（和相邻的值互换位置，值都不改；不能移动时说明原因） */
  private moveVarRowAt(idx: number, up: boolean): void {
    const r: PathMoveResult = EnvFileModel.moveVarRow(this.currentFileLines(), this.selectedVar, idx, up);
    if (r.text === null) {
      if (r.reason !== '') { DevToast.show(r.reason); }
      return;
    }
    this.applyText(r.text);
  }

  // ─── brew 优先开关 ─────────────────────────────────

  /** 优先位 AppStorage 变化（水化/别页切换）→ 同步 DevEnvPaths 静态位（与 brew 页同一处理） */
  private onBrewPriorityWatch(): void {
    DevEnvPaths.brewPathPriority = this.brewPriority;
  }

  /** 与 brew 页的「PATH 优先」是同一个开关。开启会改写 ~/.zshrc，它有未保存的修改时先保存
   *  （不保存就开启，之后的保存会被"文件已被修改"拦下，修改只能丢弃）；关闭不改文件 */
  toggleBrewPriority(on: boolean): void {
    if (on && this.isSourceDirty('zshrc')) {
      DevConfirm.choice('有未保存的修改', '开启 brew 优先需要改写 ~/.zshrc，请先保存。',
        [{ text: '继续编辑' }, { text: '保存并开启' }],
        (idx: number) => {
          if (idx !== 1) { return; }
          if (!this.saveSource('zshrc')) {
            DevToast.show('~/.zshrc 保存失败，未开启');
            return;
          }
          this.applyBrewPriorityNow(true);
        });
      return;
    }
    this.applyBrewPriorityNow(on);
  }

  /** 开关本体。开启：brew 固定排到最前——brew 已装而 eval 行还没登记在托管块里时（没有 eval 行，
   *  或者用户把官方 eval 行写在了托管块外）先收进托管块，托管块里的 brew eval 行挪到块内容的最后，
   *  还排在它前面的用户 PATH 行挪到它后面；改写失败时开关退回原状。关闭：只记下选择，不改文件，
   *  先后由 PATH 列表决定。选择在 ~/.zshrc 这边处理成功之后才保存 */
  private applyBrewPriorityNow(on: boolean): void {
    const prev: boolean = DevEnvPaths.brewPathPriority;
    this.brewPriority = on;
    AppStorage.setOrCreate('brew_path_priority', on);
    DevEnvPaths.brewPathPriority = on;
    const ctx: common.UIAbilityContext | null = this.context;
    // 拿不到应用上下文或写入失败：开关此刻已生效，但重启后会被之前保存的值覆盖
    const save = (): void => {
      if (ctx && BrewPathPrefs.write(ctx, on)) { return; }
      setTimeout((): void => {
        DevToast.fail('选择未能保存，重启应用后可能恢复为之前的设置');
      }, 2000);
    };
    if (on && !EnvFileModel.applyBrewTop()) {
      // 没有改成功：开关退回原状；这次的选择没有保存过，存储里仍是之前的值
      this.brewPriority = prev;
      AppStorage.setOrCreate('brew_path_priority', prev);
      DevEnvPaths.brewPathPriority = prev;
      this.refreshAll();
      DevToast.fail('改写 ~/.zshrc 失败，未开启');
      return;
    }
    save();
    this.reloadAfterBrewToggle();
    if (!on) {
      DevToast.ok('已关闭 brew 优先');
      return;
    }
    // 提示按 ~/.zshrc 改写后的实况说：brew 排在重设 PATH 的定义前面时它的目录被重设掉了，
    // "优先"无从谈起，不能提示已开启
    const deadAt: number = EnvFileModel.brewDeadResetLine();
    if (deadAt >= 0) {
      DevToast.show(EnvFileModel.brewDeadText(deadAt));
      return;
    }
    DevToast.ok('已开启：brew 固定排在最前');
  }

  /** 已装快照更新了（本进程或别的进程里安装、卸载、切换版本、切换 brew 优先完成）：开关按存储里的值对齐；
   *  ~/.zshrc 没有未保存的修改时按文件现况重新加载，有未保存的修改时不重载文件、只按开关的现况重排列表
   *  ——否则经 MCP 切换 brew 优先之后，本页的 PATH 顺序和开关会一直停在旧状态，要点「刷新」才变。
   *  保存时照常先对账磁盘内容 */
  private onEpoch(): void {
    BrewPathPrefs.sync(this.context);
    this.reloadAfterBrewToggle();
  }

  /** 开关改写了 ~/.zshrc：按文件实况重新加载它（有未保存的修改时不重载），再刷新界面 */
  private reloadAfterBrewToggle(): void {
    const si: SourceInfo | null = this.sourceById('zshrc');
    if (si !== null && !this.isSourceDirty('zshrc')) { this.loadSingleSource(si); }
    this.markMissing();
    this.refreshAll();
  }

  // ─── 同步 ─────────────────────────────────

  private sourceById(id: string): SourceInfo | null {
    for (const s of this.sources) {
      if (s.id === id) return s;
    }
    return null;
  }

  /** 复制到别的文件时的一行原文：CRLF 文件里的行带着 \r，目标文件未必也是 CRLF，行尾的 \r 去掉，
   *  换行由目标文件决定；文件第一行的文字带着 BOM，不能带进别的文件 */
  private syncLineText(t: string): string {
    return EnvFileModel.withoutBom(t).replace(/\r$/, '');
  }

  /** 文件各行原文（按 \n 切开）里托管块的那几行：两条标记行和中间的每一行。文件里没有托管块时为空 */
  private syncBlockTexts(lines: string[]): string[] {
    const out: string[] = [];
    const range: number[] = DevEnvPaths.managedBlockRange(lines);
    if (range[0] < 0) { return out; }
    // 闭合的块：range[1] 是结束标记；缺结束标记时块内行到 range[1] 之前为止（见 managedBlockRange）
    const last: number = range[2] === 1 ? range[1] : range[1] - 1;
    for (let i: number = range[0]; i <= last; i++) { out.push(this.syncLineText(lines[i])); }
    return out;
  }

  /** 两组行的文字是否完全相同（逐行逐字） */
  private sameTexts(a: string[], b: string[]): boolean {
    if (a.length !== b.length) { return false; }
    for (let i: number = 0; i < a.length; i++) {
      if (a[i] !== b[i]) { return false; }
    }
    return true;
  }

  /** 这次同步要写进目标文件的内容，都取自源文件的快照、逐字复制（不能同步时 blocker 说明原因）。
   *  · 托管块：copyBlock 时整块复制（两条标记行和中间的每一行，用户在 PATH 列表里挪进去的自己的
   *    PATH 行也在内）。DevBox 工具目录的 PATH 行、brew 的 eval 行都在其中，在目标文件里同样由
   *    DevBox 管理
   *  · 变量：目标文件里没有的变量，把它在源文件里的用户行按原顺序复制（行尾注释、引号写法不变）。
   *    写在条件 / 循环 / 函数里的定义不同步：离开那段代码，"条件成立时才有值"就成了"总是有值"。
   *    定义全部在托管块里的变量不单独写，随托管块整块复制
   *  · 源文件里写在托管块外面的官方 brew eval 行，目标文件里一处 brew eval 行都没有时也复制
   *  · 复制的行按它在源文件里和托管块的先后分成两段：排在块前面的（pre）、排在块后面的（post）
   *  · 目标文件里可能留有旧版同步写入的行（export PATH=/a:/b:…）：旧版给只在托管块里定义的变量
   *    按生效值拼了这样一行。它不是用户写的，托管块复制过去之后和块里的定义重复，值也只是写入
   *    当时的快照。目标文件里的行和按现在的源文件拼出来的那一行逐字相同时删掉（drop），其余的行不动 */
  private planSync(fromLines: FileLine[], fromId: string, tLines: FileLine[], copyBlock: boolean): SyncCopy {
    const plan: SyncCopy = new SyncCopy();
    const srcTexts: string[] = [];
    for (const fl of fromLines) { srcTexts.push(fl.text); }
    const srcRange: number[] = DevEnvPaths.managedBlockRange(srcTexts);
    const hasSrcBlock: boolean = srcRange[0] >= 0;
    // 源文件托管块的最后一行：闭合的块是结束标记，缺结束标记时是最后一行块内行
    const srcLast: number = srcRange[2] === 1 ? srcRange[1] : srcRange[1] - 1;
    const inSrcBlock = (ln: number): boolean => {
      return copyBlock && hasSrcBlock && ln >= srcRange[0] && ln <= srcLast;
    };
    const srcVars: VarItem[] = EnvFileModel.listVariables(fromLines);
    const existing: VarItem[] = EnvFileModel.listVariables(tLines);
    const wanted: number[] = [];
    for (const src of srcVars) {
      let found: boolean = false;
      for (const t of existing) {
        if (t.name === src.name) { found = true; break; }
      }
      if (found) { continue; }
      let outside: number = 0;
      for (const ln of src.lineNums) {
        if (!inSrcBlock(ln)) { outside++; }
      }
      // 定义全部在托管块里：随托管块整块复制，不单独取行
      if (outside === 0) { continue; }
      const why: string = this.syncBlocker(src, fromId);
      if (why !== '') {
        plan.blocker = why;
        return plan;
      }
      for (const fl of fromLines) {
        if (fl.inManagedBlock || !fl.isExport || fl.inCompound) { continue; }
        if (src.lineNums.indexOf(fl.lineNum) < 0) { continue; }
        if (inSrcBlock(fl.lineNum)) { continue; }
        wanted.push(fl.lineNum);
      }
    }
    // 复制了几种变量（同一个变量的几行只算一种）
    let vars: number = 0;
    for (const src of srcVars) {
      for (const ln of src.lineNums) {
        if (wanted.indexOf(ln) >= 0) { vars++; break; }
      }
    }
    plan.vars = vars;
    // 目标文件里一处 brew eval 行都没有时，源文件里写在托管块外面的官方 eval 行也复制
    let wantBrew: boolean = true;
    for (const fl of tLines) {
      if (DevEnvPaths.isBrewEvalLine(fl.text)) { wantBrew = false; break; }
    }
    if (copyBlock && hasSrcBlock) {
      const tTexts: string[] = [];
      for (const fl of tLines) { tTexts.push(fl.text); }
      const tRange: number[] = DevEnvPaths.managedBlockRange(tTexts);
      const tLast: number = tRange[2] === 1 ? tRange[1] : tRange[1] - 1;
      for (const src of srcVars) {
        let plainOut: number = 0;
        let inBlock: number = 0;
        for (const fl of fromLines) {
          if (!fl.isExport || src.lineNums.indexOf(fl.lineNum) < 0) { continue; }
          if (inSrcBlock(fl.lineNum)) { inBlock++; } else if (!fl.inCompound) { plainOut++; }
        }
        // 旧版同步只给"定义全在托管块里、没有别的用户行"的变量按生效值拼行，值含 ~ 的不写；
        // 按同样的范围去找，免得误删用户自己的行
        if (inBlock === 0 || plainOut > 0 || src.value.includes('~')) { continue; }
        if (this.syncBlocker(src, fromId) !== '') { continue; }
        const generated: string = `export ${src.name}=${EnvFileModel.quoteExportValue(src.value)}`;
        for (const fl of tLines) {
          if (!fl.isExport || fl.inManagedBlock || fl.inCompound || fl.exportName !== src.name) { continue; }
          if (tRange[0] >= 0 && fl.lineNum >= tRange[0] && fl.lineNum <= tLast) { continue; }
          if (this.syncLineText(fl.text) === generated) { plan.drop.push(fl.lineNum); }
        }
      }
    }
    for (let i: number = 0; i < fromLines.length; i++) {
      if (inSrcBlock(i)) {
        if (i === srcRange[0]) {
          for (let k: number = srcRange[0]; k <= srcLast; k++) { plan.block.push(this.syncLineText(fromLines[k].text)); }
          // 源文件里的块缺结束标记：复制过去的那一块写成闭合的
          if (srcRange[2] !== 1) { plan.block.push(DevEnvPaths.managedBlockEndMark()); }
        }
        continue;
      }
      const take: boolean = wanted.indexOf(i) >= 0 ||
        (wantBrew && !fromLines[i].inManagedBlock && DevEnvPaths.isBrewEvalLine(fromLines[i].text));
      if (!take) { continue; }
      if (hasSrcBlock && i < srcRange[0]) {
        plan.pre.push(this.syncLineText(fromLines[i].text));
      } else {
        plan.post.push(this.syncLineText(fromLines[i].text));
      }
    }
    return plan;
  }

  /** 同步之后目标文件的全文。目标文件原有的行不动，只删掉 plan.drop 指定的行、写入 plan 里的内容：
   *  · 托管块：目标文件里已经有托管块的话原位替换成源文件的那一块（位置不变，块里的行数可以不同）；
   *    没有的话接在文件末尾，与前面的内容空一行
   *  · 逐行复制的行：源文件里排在托管块前面的，插到目标文件托管块的前面（块前空着一行的，插在
   *    那一行前面），保持它们和托管块的先后；其余的接在文件末尾。目标文件里没有托管块时按源文件
   *    里的先后接在文件末尾（前面的行、托管块、后面的行）
   *  新写入的行跟随目标文件的换行（CRLF 文件里写 CRLF 行）；文件结尾换行的有无不替它改，与保存同一口径 */
  private syncOutput(raw: string, plan: SyncCopy): string {
    const src: string[] = raw.split('\n');
    const tRaw: string[] = [];
    for (let i: number = 0; i < src.length; i++) {
      if (plan.drop.indexOf(i) < 0) { tRaw.push(src[i]); }
    }
    const eol: string = EnvFileModel.fileEol(tRaw);
    // 按换行结尾的文件，切出来的最后一段是空串：它不是一行，写回时再补上
    const tailNewline: boolean = raw.length === 0 || raw.endsWith('\n');
    let body: string[] = [];
    for (let i: number = 0; i < tRaw.length - (tailNewline ? 1 : 0); i++) { body.push(tRaw[i]); }
    const tRange: number[] = DevEnvPaths.managedBlockRange(tRaw);
    // 在文件末尾接行（后面的行，或者目标文件里没有托管块时接在末尾的托管块）、而最后一行没有换行时：
    // 接上去的行和它之间按目标文件的换行分开。只在末尾接行时补，文件末尾不多出换行
    const appendTail: boolean = plan.post.length > 0 || (tRange[0] < 0 && plan.block.length > 0);
    if (!tailNewline && appendTail && body.length > 0 && eol === '\r\n' &&
      !body[body.length - 1].endsWith('\r')) {
      body[body.length - 1] += '\r';
    }
    const put = (list: string[], lines: string[]): void => {
      for (const l of lines) { list.push(eol === '\r\n' ? l + '\r' : l); }
    };
    const isBlank = (t: string): boolean => {
      return t.replace(/\r$/, '') === '';
    };
    if (tRange[0] >= 0) {
      if (plan.block.length > 0) {
        // 原位替换：闭合的块到结束标记（tRange[1]）为止；缺结束标记的块到 tRange[1] 之前为止
        const after: number = tRange[2] === 1 ? tRange[1] + 1 : tRange[1];
        // 托管块在文件第一行时，文件开头的 BOM 在这一行上：换上新的一块时它还留在第一行
        if (tRange[0] === 0 && body.length > 0 && body[0].charCodeAt(0) === 0xFEFF) {
          plan.block[0] = '\uFEFF' + plan.block[0];
        }
        const kept: string[] = body.slice(0, tRange[0]);
        put(kept, plan.block);
        for (let i: number = after; i < body.length; i++) { kept.push(body[i]); }
        body = kept;
      }
      if (plan.pre.length > 0) {
        // 插到托管块前面；块的前一行空着时插在那一行前面，复制的行紧挨着托管块
        let at: number = tRange[0];
        if (at > 0 && isBlank(body[at - 1])) { at -= 1; }
        if (at === 0 && body.length > 0 && body[0].charCodeAt(0) === 0xFEFF) {
          // 托管块在文件第一行：文件开头的 BOM 挪到新插进去的第一行上
          body[0] = body[0].substring(1);
          plan.pre[0] = '\uFEFF' + plan.pre[0];
        }
        const keptPre: string[] = body.slice(0, at);
        put(keptPre, plan.pre);
        for (let i: number = at; i < body.length; i++) { keptPre.push(body[i]); }
        body = keptPre;
      }
      put(body, plan.post);
    } else {
      put(body, plan.pre);
      if (plan.block.length > 0) {
        if (body.length > 0 && !isBlank(body[body.length - 1])) {
          body.push(eol === '\r\n' ? '\r' : '');
        }
        put(body, plan.block);
      }
      put(body, plan.post);
    }
    // 文件的最后一行没有换行时写回后也不带：CRLF 文件里不能只剩一个 \r
    if (!tailNewline && body.length > 0 && body[body.length - 1].endsWith('\r')) {
      body[body.length - 1] = body[body.length - 1].substring(0, body[body.length - 1].length - 1);
    }
    let out: string = body.join('\n');
    if (tailNewline) { out += '\n'; }
    return out;
  }

  /** 这一条不能由 DevBox 同步的原因；返回 '' 表示可以（见 planSync）。
   *  · 定义里有 DevBox 不解析的写法（一行里定义了多个变量、值跨了多行）：不知道哪部分是这个
   *    变量的值，复制过去的是残缺的行。能解析的用户行和不解析的定义同时存在时也整条不同步：
   *    只复制用户行，目标文件里就没有不解析的那处定义，变量的值和源文件对不上
   *  · 没有顶层的用户行、只写在条件 / 循环 / 函数里：复制到目标文件顶层就丢了那段代码的条件。
   *    托管块里的定义不算用户行，所以"托管块里有 + 条件里也有"的同样不同步；完全没有用户行的
   *    （只有托管块里的定义）不在此列：它随源文件的托管块整块复制（见 planSync）
   *  · 只有跟在同一行别的命令后面的定义（`cmd && export A=1`）：
   *  同样不复制，提示里说的是这一种 */
  private syncBlocker(src: VarItem, fromId: string): string {
    if (src.lockedCount > 0) {
      return `「${src.name}」的定义里有 DevBox 不解析的写法，无法原样同步。请手动把这一项复制到目标文件`;
    }
    let plain: number = 0;
    let compound: number = 0;
    let afterCmd: number = 0;
    for (const fl of this.getFileLines(fromId)) {
      if (fl.inManagedBlock || !fl.isExport) { continue; }
      for (const ln of src.lineNums) {
        if (ln !== fl.lineNum) { continue; }
        if (!fl.inCompound) { plain++; } else if (fl.afterCmd) { afterCmd++; } else { compound++; }
        break;
      }
    }
    // 跟在别的命令后面的定义里，前面是 && / || / | 的处数（执行与否取决于前面的命令）
    let afterCond: number = 0;
    for (const fl of this.getFileLines(fromId)) {
      if (fl.isExport && !fl.inManagedBlock && fl.afterCmd && fl.afterCmdCond && src.lineNums.indexOf(fl.lineNum) >= 0) {
        afterCond++;
      }
    }
    if (plain === 0 && afterCmd > 0 && compound === 0) {
      return `「${src.name}」只有跟在别的命令后面写的定义（${afterCond > 0 ? '执行与否取决于前面的命令' : '和前面的命令写在同一行'}），DevBox 不复制这样的行。请手动把这一项复制到目标文件`;
    }
    if (plain === 0 && compound > 0 && afterCmd > 0) {
      return `「${src.name}」的定义有的写在条件 / 循环 / 函数里、有的跟在别的命令后面，离开那段代码含义不同，无法同步。请手动把这一项复制到目标文件`;
    }
    if (plain === 0 && compound > 0) {
      return `「${src.name}」只写在条件 / 循环 / 函数里，离开那段代码含义不同，无法同步。请手动把这一项复制到目标文件`;
    }
    // 用户定义之外还有每次都会执行、和别的命令写在同一行的定义（`time export V=2`、`fi; export V=2`）：DevBox 只复制
    // 用户行，目标文件里的值和源文件对不上（源文件里是 2，目标文件里是 1）。只拦"只有这种定义"的是不够的，
    // 用户定义和它同时存在时不能照常同步、提示成功
    let alwaysAfter: number = 0;
    for (const fl of this.getFileLines(fromId)) {
      if (fl.isExport && !fl.inManagedBlock && fl.afterCmd && !fl.afterCmdCond && !fl.piped &&
        src.lineNums.indexOf(fl.lineNum) >= 0) {
        alwaysAfter++;
      }
    }
    if (plain > 0 && alwaysAfter > 0) {
      return `「${src.name}」除了用户定义，还有 ${alwaysAfter} 处每次都会执行的定义和别的命令写在同一行` +
        '（如 time export …），DevBox 不复制这样的行，只复制用户定义的话值和源文件对不上。请手动把这一项复制到目标文件';
    }
    return '';
  }

  /** 同步：让目标文件和源文件保持一致，并沿用同一套管理方式——直接落盘并重载内存。
   *  源文件的托管块整块按原文复制到目标文件（目标文件里已有托管块的话原位更新），DevBox 工具目录的
   *  PATH 行、brew 的 eval 行都在其中，在目标文件里同样只读；用户自己的变量，目标文件缺少的按原文
   *  逐行复制，同名变量保留目标文件里的。目标文件是 ~/.zshrc 时不碰它的托管块（那一块由安装、卸载维护）。
   *  目标文件里旧版同步写入的拼接行（与托管块里的定义重复，见 planSync）一并删除 */
  async doSync(): Promise<void> {
    if (this.syncFromId.length === 0 || this.syncTargetIds.length === 0) return;
    // 同步的是"文件里的变量"：源文件有未保存修改时列表值 ≠ 磁盘内容，照列表同步
    // 会让目标文件拿到源文件里并不存在的值——先保存或撤销
    if (this.isSourceDirty(this.syncFromId)) {
      DevToast.show('有未保存的修改，请先保存或撤销后再同步');
      return;
    }
    const fromSi: SourceInfo | null = this.sourceById(this.syncFromId);
    if (fromSi === null) return;
    // 同步复制的是源文件的**原文**（逐字，取自快照）：快照之后源文件在磁盘上变过
    // （别的程序、DevBox 后台装完语言重写了托管块）时，内容也是旧的——
    // 与保存同一口径，拦下让用户刷新（读不出同样按"变了"处理）
    if (this.diskChangedSinceLoad(fromSi)) {
      DevToast.show(`${fromSi.label} 已被其他程序修改，请刷新后再同步`);
      Logger.info(TAG, `sync aborted: ${fromSi.path} changed on disk after load`);
      return;
    }
    const fromLines: FileLine[] = this.getFileLines(this.syncFromId);
    const targetIds: string[] = this.syncTargetIds.split(',');
    let totalAdded: number = 0;
    let totalBlocks: number = 0;
    let totalDrop: number = 0;
    let lastTarget: string = '';

    // 先算出全部目标文件要写的内容（此时不改任何文件）：有不能同步的条目、或目标文件读不完整时
    // 整次同步不执行，不会出现"第一个目标已写入、第二个才发现不行"的半截结果
    const planTargets: SourceInfo[] = [];
    const planOut: string[] = [];
    const planVars: number[] = [];
    const planBlocks: boolean[] = [];
    const planDrops: number[] = [];
    let blocker: string = '';
    for (const tid of targetIds) {
      if (tid.length === 0 || tid === this.syncFromId) continue;
      const tSi: SourceInfo | null = this.sourceById(tid);
      if (tSi === null) continue;
      // 目标文件有未保存的修改时不能同步：同步直接写磁盘，写完重载快照，那份修改就没了
      if (this.isSourceDirty(tSi.id)) {
        blocker = `${tSi.label} 有未保存的修改，请先保存或撤销后再同步`;
        break;
      }
      const raw: string = this.readFileContent(tSi.path);
      // 目标文件读不完整：写入后是残缺内容（NUL 哨兵也会跟着进文件）
      if (raw === SHORT_READ) {
        blocker = `同步失败：读取 ${tSi.label} 不完整，请重试`;
        break;
      }
      // 目标里已有哪些变量、有没有托管块按**刚读出的现稿**算：页面快照可能是旧的——
      // 别的程序在快照之后往目标文件写了同名变量，按旧快照判"缺失"就会再追加一条
      // 重复定义（同名多行在 shell 里逐行叠加生效，PATH 类变量会因此出现重复目录）
      const tLines: FileLine[] = EnvFileModel.parse(raw);
      const tRaw: string[] = raw.split('\n');
      const tRange: number[] = DevEnvPaths.managedBlockRange(tRaw);
      // 目标文件是 ~/.zshrc 时它的托管块不动：那一块由安装、卸载维护，不拿别的文件里的副本去替换
      const plan: SyncCopy = this.planSync(fromLines, this.syncFromId, tLines, tSi.id !== 'zshrc');
      if (plan.blocker !== '') {
        blocker = plan.blocker;
        break;
      }
      // 目标文件里的托管块已经和源文件的一模一样：不用再写
      if (plan.block.length > 0 && tRange[0] >= 0 && this.sameTexts(this.syncBlockTexts(tRaw), plan.block)) {
        plan.block = [];
      }
      if (plan.vars === 0 && plan.pre.length === 0 && plan.post.length === 0 && plan.block.length === 0 && plan.drop.length === 0) continue;
      // 要往文件末尾接行、而目标文件末尾还有没写完的结构：接上去的行会落进它里面，整次同步不执行
      const atEnd: boolean = plan.post.length > 0 ||
        (tRange[0] < 0 && plan.pre.length + plan.block.length > 0);
      if (atEnd && EnvFileModel.openTail(tLines) >= 0) {
        blocker = this.openTailText(tSi.label, tLines, '同步');
        break;
      }
      planTargets.push(tSi);
      planOut.push(this.syncOutput(raw, plan));
      planVars.push(plan.vars);
      planBlocks.push(plan.block.length > 0);
      planDrops.push(plan.drop.length);
    }
    if (blocker !== '') {
      DevToast.show(blocker);
      Logger.info(TAG, `sync aborted: ${blocker}`);
      return;
    }

    for (let k: number = 0; k < planTargets.length; k++) {
      const tSi: SourceInfo = planTargets[k];
      try {
        this.writeFileSafe(tSi, planOut[k]);
        this.loadSingleSource(tSi);
        totalAdded += planVars[k];
        if (planBlocks[k]) { totalBlocks++; }
        totalDrop += planDrops[k];
        lastTarget = tSi.label;
      } catch (e) {
        DevToast.show(`同步失败：${tSi.label}`);
        Logger.error(TAG, `sync write failed: ${JSON.stringify(e)}`);
        this.refreshAll();
        return;
      }
    }
    // 同步可能新建目标文件（原「已失效」态）——重估 missing
    this.markMissing();
    this.refreshAll();
    let msg: string = '目标文件已与源文件一致，无需同步';
    if (totalAdded > 0 && totalBlocks > 0) {
      msg = `已同步 ${totalAdded} 个变量和 DevBox 托管块到 ${lastTarget}`;
    } else if (totalAdded > 0) {
      msg = `已同步 ${totalAdded} 个变量到 ${lastTarget}`;
    } else if (totalBlocks > 0) {
      msg = `已同步 DevBox 托管块到 ${lastTarget}`;
    } else if (totalDrop > 0) {
      msg = `已更新 ${lastTarget}`;
    }
    if (totalDrop > 0) {
      msg += `，删除 ${totalDrop} 行旧版本同步写入的值`;
    }
    DevToast.ok(msg);
  }

  // ─── 辅助 ─────────────────────────────────

  private getExistingNames(): string {
    let r: string = '';
    for (const e of this.currentDisplayList()) { if (r.length > 0) r += ','; r += e.name; }
    return r;
  }

  /** 文件末尾还有没写完的结构时，不在末尾追加行的原因（行号按编辑器的习惯从 1 数）；
   *  action 说明被拦下的是哪种操作（添加 / 同步） */
  private openTailText(label: string, lines: FileLine[], action: string): string {
    const at: number = EnvFileModel.openTail(lines);
    return `「${label}」的末尾有没写完的内容（第 ${at + 1} 行开始），DevBox 写在文件末尾的行会落进它里面，所以没有${action}。请先在文件里把它补全`;
  }

  /** PATH 列表里这一行能不能调整顺序：用户目录、DevBox 目录、brew（优先开关关闭时） */
  private pathRowMovable(row: PathRow): boolean {
    if (row.kind === 'user' || row.kind === 'devbox') { return true; }
    return row.kind === 'brew' && !this.brewPriority;
  }

  /** 不能调整顺序的行在右侧的说明 */
  private pathRowNote(row: PathRow): string {
    if (row.kind === 'base') { return '末尾'; }
    if (row.kind === 'brew') { return '固定最前'; }
    if (row.reset) { return '重设 PATH'; }
    return '只读';
  }

  /** PATH 列表里一行的显示文字 */
  private pathRowLabel(row: PathRow): string {
    if (row.kind === 'brew') { return 'HarmonyBrew（~/.harmonybrew/bin）'; }
    return row.entry;
  }

  /** PATH 列表里一行的来源标签。重设 PATH 的那一行（没有引用 $PATH）和排在它后面、不会生效的
   *  目录各有一个标签，否则这样的行在列表里看不出来 */
  private pathRowChip(row: PathRow): string {
    if (row.kind === 'brew') { return 'brew'; }
    if (row.reset) { return '重设 PATH'; }
    if (row.dead) { return '不生效'; }
    if (row.kind === 'devbox') { return this.pkgLabelOf(row.entry); }
    if (row.kind === 'locked') { return '固定'; }
    if (row.kind === 'user') { return '自己的'; }
    return '';
  }

  private pathRowTone(row: PathRow): string {
    if (row.kind === 'brew') { return 'primary'; }
    if (row.kind === 'devbox') { return 'info'; }
    if (row.reset) { return 'danger'; }
    if (row.dead) { return 'neutral'; }
    return '';
  }

  /** PATH 列表里一行目录的文字颜色：不生效的目录淡显（它是不是存在都不要紧），其次是标红的情况 */
  private pathRowColor(row: PathRow, normal: string): string {
    if (row.dead) { return DevTheme.TEXT_TERTIARY; }
    if (this.isMissingDir(row.entry) || row.violating) { return DevTheme.DANGER; }
    return normal;
  }

  /** DevBox 写入的一个条目属于哪个安装包：先按路径认（DevBox 把每个工具装在 ~/usr/local/<包名>/ 之下；
   *  ~/usr/local/bin 是各个工具的命令共用的目录）；值里没有路径时（如 `export LLD_AUTOSIGN=1`）再拿这一行
   *  的原文去对照已安装工具的安装配方。raw 是这一行的原文，只有按路径认不出来时才用到。
   *  都认不出来时返回「DevBox」 */
  private pkgLabelOf(entry: string, raw: string = ''): string {
    const p: string = entry.split('${HOME}').join('$HOME');
    const k: number = p.indexOf('usr/local/');
    if (k < 0) { return raw.trim() === '' ? 'DevBox' : this.recipeOwnerOf(raw); }
    const rest: string = p.substring(k + 10);
    const seg: string = rest.split('/')[0];
    if (seg === 'bin') { return '通用工具'; }
    if (seg === '' || !/^[A-Za-z0-9._-]+$/.test(seg)) { return 'DevBox'; }
    return seg;
  }

  /** 托管块里的这一行是哪个安装包的安装配方写的（原文逐字对照已安装工具的配方）；没有匹配的算「DevBox」 */
  private recipeOwnerOf(raw: string): string {
    const t: string = raw.trim();
    const hit: string | undefined = this.recipeOwners.get(t);
    if (hit !== undefined) { return hit; }
    const owner: string = RecipeParser.shellRcOwnerOf(t);
    const lbl: string = owner === '' ? 'DevBox' : owner;
    this.recipeOwners.set(t, lbl);
    return lbl;
  }

  /** 来源行下标的原文（下标无效时为空串） */
  private rawLine(idx: number): string {
    const lines: FileLine[] = this.currentFileLines();
    return idx < 0 || idx >= lines.length ? '' : lines[idx].text;
  }

  /** 变量在托管块里的定义分别来自哪些安装包（去重；按文件顺序）。PATH 以外的变量用 */
  private managedLabels(name: string): string[] {
    const out: string[] = [];
    for (const fl of this.defLinesOf(name)) {
      if (!fl.isExport || !fl.inManagedBlock || fl.exportName !== name) { continue; }
      const lbl: string = this.pkgLabelOf(fl.exportValue, fl.text);
      if (out.indexOf(lbl) < 0) { out.push(lbl); }
    }
    return out;
  }

  /** 生效顺序里一个值的来源标签（打开终端时原有的值没有标签，和 PATH 列表末尾的 $PATH 一样） */
  private varRowChip(row: VarRow): string {
    if (row.line < 0) { return ''; }
    if (row.managed) { return this.pkgLabelOf(row.text, this.rawLine(row.line)); }
    return '自己的';
  }

  private varRowTone(row: VarRow): string {
    return row.managed ? 'info' : '';
  }

  /** 生效顺序里的一个值能不能往这个方向和相邻的值互换位置：相邻的也得是一个值（DevBox 写入的或
   *  自己的）；打开终端时原有的值（`$变量名`）自己不带按钮，只有自己的值能挪到它的另一边
   *  （DevBox 写入的值挪不了，朝它方向的箭头不画） */
  private varCanMove(row: VarRow, idx: number, up: boolean): boolean {
    if (!this.varEditable || row.line < 0) { return false; }
    const to: number = up ? idx - 1 : idx + 1;
    if (to < 0 || to >= this.varRows.length) { return false; }
    return this.varRows[to].line >= 0 || row.own;
  }

  /** 变量详情里一处定义的来源标签 */
  private defChipOf(fl: FileLine, name: string): string {
    if (fl.inManagedBlock) { return this.pkgLabelOf(fl.exportValue, fl.text); }
    if (!fl.isExport) { return fl.continuation ? '续行' : '不解析'; }
    if (fl.piped) { return fl.bgRun ? '放在后台执行' : '写在管道里'; }
    if (fl.afterCmd) { return '跟在别的命令后面'; }
    if (fl.inCompound) { return '条件 / 循环 / 函数里'; }
    return '自己的';
  }

  private defChipTone(fl: FileLine): string {
    if (fl.inManagedBlock) { return 'info'; }
    return (fl.isExport && !fl.inCompound) ? '' : 'warning';
  }

  private isMissingDir(entry: string): boolean {
    // 整行比对：/opt/tool 不能因为 /opt/tool/bin 不存在而被标红
    return this.missingDirs.split('\n').indexOf(entry) >= 0;
  }

  /** 当前文件里名为 name 的变量（没有返回 undefined） */
  private findItem(name: string): VarItem | undefined {
    for (const e of this.currentDisplayList()) {
      if (e.name === name) { return e; }
    }
    return undefined;
  }

  private editValueOf(name: string): string {
    const item: VarItem | undefined = this.findItem(name);
    return item === undefined ? '' : this.editValue(item);
  }

  /** 变量在托管块里（DevBox 写入）的定义行数 */
  private managedDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.isExport && fl.inManagedBlock) { n++; }
    }
    return n;
  }

  /** 变量在托管块之外、DevBox 能改写的定义行数（写在条件 / 循环 / 函数里的不算） */
  private userDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.isExport && !fl.inManagedBlock && !fl.inCompound) { n++; }
    }
    return n;
  }

  /** 变量写在条件 / 循环 / 函数里的定义行数：这些行能在原位改值，先后和删减由那段代码决定。
   *  跟在同一行别的命令后面的定义另算（afterCmdDefs），不算在这里：否则详情顶部的来源标签会把它们
   *  说成"写在条件 / 循环 / 函数里" */
  private compoundDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.isExport && !fl.inManagedBlock && fl.inCompound && !fl.afterCmd) { n++; }
    }
    return n;
  }

  /** 变量跟在同一行别的命令后面的定义行数（`cmd && export A=1`、`time export A=1`、`fi; export A=2`） */
  private afterCmdDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.isExport && !fl.inManagedBlock && fl.afterCmd) { n++; }
    }
    return n;
  }

  /** 其中前面是 && / || / | 的处数：这些定义执行与否取决于前面的命令。time / ! / command / builtin 后面的、
   *  用 ; 隔开的、写在结束关键字（fi / done / esac / }）后面的，每次都执行。写在管道里的不算在这里：它们另行
   *  计数（afterCmdPipedDefs），提示里分开说：不分开的话，`time export V=2` 加上一处写在管道里的，
   *  被说成"有的执行与否取决于前面的命令，有的写在管道里"——每次都会执行的那一处没有提到 */
  private afterCmdCondDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.isExport && !fl.inManagedBlock && fl.afterCmd && fl.afterCmdCond && !fl.piped) { n++; }
    }
    return n;
  }

  /** 其中写在管道里的处数（`… | export A=1 | …`）：管道里的命令在子 shell 里执行，不一定影响当前的终端 */
  private afterCmdPipedDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.isExport && !fl.inManagedBlock && fl.afterCmd && fl.piped) { n++; }
    }
    return n;
  }

  /** 其中放在后台执行的处数（`export V=1 &`）：后台的命令在子 shell 里执行，不一定影响当前的终端 */
  private afterCmdBgDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.isExport && !fl.inManagedBlock && fl.afterCmd && fl.bgRun) { n++; }
    }
    return n;
  }

  /** 定义里写在管道里的处数（放在后台执行的不算：后台的命令在 bash 和 zsh 里都在子 shell 里执行）。
   *  详情里据此说明 zsh 和 bash 的差别。不带 export 的赋值（`echo x | V=2`）、跨行的 export 语句里排在后面的赋值
   *  写在管道里时也算：只看整行的标记是不够的，那样这些定义在详情里标成了"写在管道里"，却不显示这条说明 */
  private pipedDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.inManagedBlock || fl.bgRun) { continue; }
      // 这一行上定义这个变量的那一处（能解析的定义、不解析的定义的第一处）写在管道里
      if (fl.piped && (fl.isExport || (fl.lockKind !== '' && fl.lockKind !== 'bare' && fl.lockedNames.length > 0 &&
        fl.lockedNames[0] === name))) {
        n++;
        continue;
      }
      for (const ld of fl.laterDefs) {
        if (ld.name === name && ld.piped && !ld.bgRun) { n++; break; }
      }
    }
    return n;
  }

  /** 变量在 DevBox 不解析的定义里，有没有一处删掉其余的定义以后仍然会让它有值的（见 EnvFileModel.lockedDefKeepsValue） */
  private lockedKeepsValue(name: string): boolean {
    return EnvFileModel.lockedDefKeepsValue(this.currentFileLines(), name);
  }

  /** 不解析的定义里只有不带 export 的赋值（`export V=1` 之后再写 `V=2`）：删掉能删的那几行以后变量不再导出
   *  （见 EnvFileModel.onlyBareDefs）。另有一处删掉其余的定义以后仍然会让它有值的（写在管道里的 export 之外）
   *  不算这种情况 */
  private lockedBareOnly(name: string): boolean {
    return !this.lockedKeepsValue(name) && EnvFileModel.onlyBareDefs(this.currentFileLines(), name);
  }

  /** 变量在 DevBox 不解析的定义行上的处数（一行里定义了多个变量、后面还接着别的命令、值跨了多行、不带 export 的
   *  赋值）：这些行 DevBox 不能单独删改，只动其余的定义不会生效 */
  private lockedDefs(name: string): number {
    let n: number = 0;
    for (const fl of this.defLinesOf(name)) {
      if (fl.lockKind !== '' && !fl.inManagedBlock) { n++; }
    }
    return n;
  }

  /** 生效值算不出来的说明（详情里显示）：按这个变量读不出值的定义各是哪一种说，不能一律说"值跨了多行"
   *  （`time export V=2; export V=5 | cat` 的值读不出来是因为后面的定义写在管道里） */
  private unknownValueText(name: string): string {
    const parts: string[] = EnvFileModel.unknownReasons(this.currentFileLines(), name);
    if (parts.length === 1 && parts[0] === '值跨了多行') {
      return '这个变量有一处定义的值跨了多行，DevBox 算不出它最终的值。下面按文件顺序列出每一处定义。';
    }
    return `这个变量的定义里，有的${parts.join('，有的')}，DevBox 算不出它最终的值。下面按文件顺序列出每一处定义。`;
  }

  /** 变量的定义全是 DevBox 不解析的写法：详情里只展示原文，不提供改写 */
  private isLockedVar(name: string): boolean {
    const item: VarItem | undefined = this.findItem(name);
    return item !== undefined && item.isLocked();
  }

  /** 不解析的原因（给界面显示），能解析时为空 */
  private lockReasonOf(name: string): string {
    const item: VarItem | undefined = this.findItem(name);
    return item === undefined ? '' : item.lockReason;
  }

  /** 变量在详情里列出的行：能改写的定义、写在条件 / 循环 / 函数里的定义、DevBox 不解析的定义和它的续行 */
  private defLinesOf(name: string): FileLine[] {
    return EnvFileModel.linesOfName(this.currentFileLines(), name);
  }

  // ─── UI ─────────────────────────────────

  build() {
    Column() {
      DevPageHeader({
        title: '环境变量',
        subtitle: '管理 shell 配置文件中的环境变量',
        showDivider: false,
      })
        .margin({ bottom: 12 })

      if (this.loading) {
        Column() {
          LoadingProgress().width(32).height(32).color(DevTheme.PRIMARY)
          Text($r('app.string.env_manager_4')).fontSize(DevTheme.FS_BODY).fontColor(DevTheme.TEXT_MUTED).margin({ top: 8 })
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
      } else {
        this.buildMainContent()
      }
    }
    .width('100%').height('100%')
    .padding({ left: 24, right: 24, top: 8, bottom: 16 })
  }

  @Builder
  buildMainContent() {
    Column({ space: 10 }) {
      // ── 顶部：文件切换 + 操作 ──
      // 文件切换标签自己带着 width('100%')，和右边的按钮放在同一行时要改成按剩余宽度排，
      // 否则它占满整行，同步 / 添加文件 / 刷新被挤到窗口外面（三个按钮都看不到）
      Row({ space: 8 }) {
        DevSegmentTabs({
          options: this.sourceLabels(),
          active: this.sourceIndex(),
          onChange: (idx: number) => {
            const s: SourceInfo | undefined = this.sources[idx];
            if (s !== undefined) { this.switchSource(s.id); }
          },
        }).layoutWeight(1)
        DevBtn({ text: '同步', buttonSize: 'mini', plain: true, onTap: () => { this.openSyncDialog(); } })
        DevBtn({ text: '添加文件', buttonSize: 'mini', plain: true, onTap: () => { this.openAddFileDialog(); } })
        if (!this.currentSource().isBuiltIn) {
          DevBtn({
            text: '移除此文件', buttonSize: 'mini', plain: true,
            onTap: () => { this.askRemoveFile(); },
          })
        }
        DevBtn({
          text: '刷新', buttonSize: 'mini', plain: true,
          onTap: () => {
            this.confirmDiscardThen(() => {
              // 开关可能已被 MCP（托盘进程）切换：刷新时按存储里的值对齐，否则文件按新状态
              // 重新加载了，开关行还显示旧状态
              BrewPathPrefs.sync(this.context);
              this.loadAllSources();
            });
          },
        })
      }.width('100%')
      // 当前文件是哪一个由上面的分段标签表示，不再单独写一行文件名

      // ── 左列表右详情：详情的下面是编辑区的按钮（右下角） ──
      Row({ space: 12 }) {
        Column({ space: 8 }) {
          DevInput({
            value: this.searchKeyword,
            placeholder: '搜索变量名或值…', mono: false,
            onChange: (v: string) => { this.searchKeyword = v; this.applyFilter(); },
          })
          List({ space: 2 }) {
            this.buildVarList()
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
        }
        .width(300)
        .height('100%')
        .alignItems(HorizontalAlign.Start)

        Column({ space: 10 }) {
          Scroll() {
            this.buildDetail()
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring)
          .align(Alignment.TopStart)

          this.buildEditBar()
        }
        .width('100%')
        .layoutWeight(1)
        .height('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(VerticalAlign.Top)
    }
    // 占页面标题下面剩下的高度。不能写 height('100%')：那样内容比窗口高出一个标题，
    // 右下角的编辑按钮条会被挤出窗口
    .width('100%')
    .layoutWeight(1)
  }

  /** 右下角：编辑区的按钮，和顶部的文件级操作（同步、添加文件、刷新）分开。左边是当前文件的状态
   *  （「未保存」只标当前文件，保存 / 撤销也只作用于它；别的文件有修改时做一行弱提示），右边是
   *  新增变量、撤销、保存 */
  @Builder
  buildEditBar() {
    Row({ space: 8 }) {
      if (this.currentSource().missing) {
        Text($r('app.string.env_manager_5')).fontSize(DevTheme.FS_CAPTION)
          .fontColor(DevTheme.DANGER)
      } else if (this.currentDirty) {
        DevChip({ text: '未保存', tone: 'danger', mono: false })
      } else if (this.hasUnsaved) {
        Text('其他文件有未保存的修改').fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
      }
      Blank()
      // 新增一个自己的变量（写在文件最后一个内容行之后）。给 DevBox 写入的变量补定义的入口
      // 在那个变量的详情里（「新增自己的定义」）
      DevBtn({
        text: '新增变量', buttonSize: 'mini', plain: true,
        onTap: () => { this.openAddVarDialog(); },
      })
      if (this.currentDirty) {
        DevBtn({ text: '撤销', buttonSize: 'mini', plain: true, onTap: () => { this.revertChanges(); } })
        DevBtn({
          text: this.saving ? '保存中…' : '保存', buttonSize: 'mini', loading: this.saving,
          onTap: () => { this.saveToFile(); },
        })
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 8, bottom: 8 })
    .borderRadius(DevTheme.RADIUS_LG)
    .backgroundColor(DevTheme.BG_CARD)
    .border({ width: 1, color: DevTheme.BORDER })
  }

  /** 左侧列表：PATH 固定第一行（展开后是一段一个目录），其余变量按文件顺序 */
  @Builder
  buildVarList() {
    if (this.searchKeyword.length === 0 || 'path'.includes(this.searchKeyword.toLowerCase())) {
      ListItem() {
        Row({ space: 8 }) {
          Text('›')
            .fontSize(DevTheme.FS_H3).fontColor(DevTheme.TEXT_TERTIARY)
            .width(14).textAlign(TextAlign.Center)
            .rotate({ angle: this.isExpanded('PATH') ? 90 : 0 })
            .onClick(() => { this.toggleExpand('PATH'); })
          Text('PATH').fontSize(DevTheme.FS_BODY).fontFamily(DevTheme.MONO_FONT)
            .fontColor(DevTheme.TEXT_PRIMARY)
          DevChip({ text: `${this.pathRows.length} 项`, tone: '', mono: false })
          if (this.pathViolations > 0) {
            DevChip({ text: `${this.pathViolations} 项在 brew 之前`, tone: 'danger', mono: false })
          }
          if (this.pathDeadCount > 0) {
            DevChip({ text: `${this.pathDeadCount} 项不生效`, tone: 'warning', mono: false })
          }
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .borderRadius(DevTheme.RADIUS_SM)
        .backgroundColor(this.selectedVar === '' ? DevTheme.BG_ACCENT_PRIMARY : Color.Transparent)
        .onClick(() => { this.selectVar(''); })
      }
      if (this.isExpanded('PATH')) {
        ForEach(this.pathRows, (row: PathRow) => {
          ListItem() {
            Row({ space: 6 }) {
              if (this.pathRowChip(row) !== '') {
                DevChip({ text: this.pathRowChip(row), tone: this.pathRowTone(row), mono: false })
              }
              Text(this.pathRowLabel(row)).fontSize(DevTheme.FS_CAPTION).fontFamily(DevTheme.MONO_FONT)
                .fontColor(this.pathRowColor(row, DevTheme.TEXT_SECONDARY))
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
            }
            .width('100%')
            .padding({ left: 34, right: 10, top: 4, bottom: 4 })
          }
        }, (row: PathRow) => `p_${row.line}_${row.unit}_${row.gap}_${row.pos}_${row.entry}_${row.kind}_${row.violating}_${row.dead}_${row.reset}_${this.missingDirs.length > 0}_${this.pathRowMovable(row)}_${this.version}`)
      }
    }
    ForEach(this.filteredList, (item: VarItem) => {
      ListItem() {
        // 名字单独占一行（长的变量名不被来源标签挤成省略号）；来源标签画在名字下面一行，和名字左对齐
        Column({ space: 3 }) {
          Row({ space: 8 }) {
            Text('›')
              .fontSize(DevTheme.FS_H3).fontColor(DevTheme.TEXT_TERTIARY)
              .width(14).textAlign(TextAlign.Center)
              .rotate({ angle: this.isExpanded(item.name) ? 90 : 0 })
              .onClick(() => { this.toggleExpand(item.name); })
            Text(item.name).fontSize(DevTheme.FS_BODY).fontFamily(DevTheme.MONO_FONT)
              .fontColor(DevTheme.TEXT_PRIMARY)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
            if (this.isNew(item.name)) {
              DevChip({ text: '新增', tone: 'success', mono: false })
            } else if (this.isModified(item.name)) {
              DevChip({ text: '已修改', tone: 'warning', mono: false })
            }
            if (item.isLocked()) {
              DevChip({ text: '只读', tone: 'warning', mono: false })
            }
          }
          .width('100%')
          if (!item.isLocked() && (this.managedLabels(item.name).length > 0 || item.userCount() > 0)) {
            // 几个工具都写了这个变量时每个工具一个标签；放不下时换行
            Flex({ wrap: FlexWrap.Wrap }) {
              ForEach(this.managedLabels(item.name), (lbl: string) => {
                DevChip({ text: lbl, tone: 'info', mono: false })
                  .margin({ right: 6 })
              }, (lbl: string) => `t_${item.name}_${lbl}`)
              if (item.userCount() > 0) {
                DevChip({ text: '自己的', tone: '', mono: false })
              }
            }
            .width('100%')
            .padding({ left: 22 })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .borderRadius(DevTheme.RADIUS_SM)
        .backgroundColor(this.selectedVar === item.name ? DevTheme.BG_ACCENT_PRIMARY : Color.Transparent)
        .onClick(() => { this.selectVar(item.name); })
      }
      if (this.isExpanded(item.name)) {
        ForEach(this.valuesOf(item), (v: string, i: number) => {
          ListItem() {
            Text(v === '' ? '（空）' : v).fontSize(DevTheme.FS_CAPTION).fontFamily(DevTheme.MONO_FONT)
              .fontColor(DevTheme.TEXT_SECONDARY)
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .padding({ left: 34, right: 10, top: 3, bottom: 3 })
          }
        }, (v: string, i: number) => `v_${item.name}_${i}_${v}_${this.version}`)
      }
    }, (item: VarItem) => `${item.name}_${this.selectedVar === item.name}_${this.isExpanded(item.name)}_${this.isNew(item.name)}_${this.isModified(item.name)}_${this.version}`)
  }

  /** 右侧详情：'' = PATH 排序，否则是这个变量的详情 */
  @Builder
  buildDetail() {
    Column() {
      if (this.selectedVar === '') {
        // ForEach 的 key 带上 version：快照每变一次，详情整体按新数据重建
        ForEach([this.version], (v: number) => {
          this.buildPathDetail()
        }, (v: number) => `pd_${v}`)
      } else {
        // 数组元素读的是状态 selectedVar：换一个变量时重建；key 带 version：数据变了也重建
        ForEach([this.selectedVar], (name: string) => {
          this.buildVarDetail(name)
        }, (name: string) => `vd_${name}_${this.version}`)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** PATH 的生效顺序（自上而下 = 优先级从高到低）+ brew 优先开关 + 添加目录 */
  @Builder
  buildPathDetail() {
    DevCard({ title: '', subtitle: '', accent: '', pad: 16 }) {
      Column({ space: 10 }) {
        Row({ space: 8 }) {
          Text('PATH 生效顺序').fontSize(DevTheme.FS_H3).fontWeight(FontWeight.Medium)
            .fontColor(DevTheme.TEXT_PRIMARY)
          Blank()
          Text('自上而下，依次生效').fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
        }.width('100%')

        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text('brew 优先').fontSize(DevTheme.FS_BODY).fontColor(DevTheme.TEXT_PRIMARY)
            Text(this.brewPriority ? 'brew 固定排在最前' : '按下方列表的顺序生效')
              .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          IBestSwitch({
            value: this.brewPriority,
            switchSize: 20,
            activeColor: DevTheme.SELECT,
            inactiveColor: DevTheme.BORDER_STRONG,
            onChange: (v: boolean | IBestStringNumber) => {
              this.toggleBrewPriority(v as boolean);
            },
          })
        }
        .width('100%')

        if (this.pathViolations > 0) {
          Row({ space: 8 }) {
            Text(`${this.pathViolations} 项排在 brew 之前`).fontSize(DevTheme.FS_CAPTION)
              .fontColor(DevTheme.DANGER)
              .layoutWeight(1)
            DevBtn({
              text: '移到 brew 之后', buttonSize: 'small',
              onTap: () => { this.fixPathViolations(); },
            })
          }
          .width('100%')
          .padding({ left: 10, right: 10, top: 8, bottom: 8 })
          .borderRadius(DevTheme.RADIUS_SM)
          .backgroundColor(DevTheme.BG_ACCENT_DANGER)
        }

        Column({ space: 2 }) {
          ForEach(this.pathRows, (row: PathRow, idx: number) => {
            Row({ space: 8 }) {
              Text(`${idx + 1}`).fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
                .width(20).textAlign(TextAlign.Center)
              if (this.pathRowChip(row) !== '') {
                DevChip({ text: this.pathRowChip(row), tone: this.pathRowTone(row), mono: false })
              }
              Text(this.pathRowLabel(row)).fontSize(DevTheme.FS_BODY).fontFamily(DevTheme.MONO_FONT)
                .fontColor(this.pathRowColor(row, DevTheme.TEXT_PRIMARY))
                .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              // 调整顺序：用户目录、DevBox 目录、brew（优先开关关闭时）。删除只对自己的目录
              if (this.pathRowMovable(row)) {
                Text('↑').fontSize(DevTheme.FS_H2).fontColor(DevTheme.TEXT_TERTIARY)
                  .width(24).height(24).textAlign(TextAlign.Center).borderRadius(4)
                  .onClick(() => { this.movePathRow(row, true); })
                Text('↓').fontSize(DevTheme.FS_H2).fontColor(DevTheme.TEXT_TERTIARY)
                  .width(24).height(24).textAlign(TextAlign.Center).borderRadius(4)
                  .onClick(() => { this.movePathRow(row, false); })
              }
              if (row.kind === 'user') {
                Text('✕').fontSize(DevTheme.FS_H2).fontColor(DevTheme.DANGER)
                  .width(24).height(24).textAlign(TextAlign.Center).borderRadius(4)
                  .onClick(() => { this.removePathEntry(row.gap, row.pos); })
              }
              if (!this.pathRowMovable(row) && this.pathRowNote(row) !== '') {
                Text(this.pathRowNote(row))
                  .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
              }
            }
            .width('100%')
            .padding({ left: 6, right: 6, top: 5, bottom: 5 })
            .borderRadius(DevTheme.RADIUS_SM)
            .backgroundColor(row.violating ? DevTheme.BG_ACCENT_DANGER
              : (row.kind === 'brew' ? DevTheme.BG_ACCENT_INFO : Color.Transparent))
          }, (row: PathRow, idx: number) => `d_${idx}_${row.line}_${row.unit}_${row.gap}_${row.pos}_${row.entry}_${row.kind}_${row.violating}_${row.dead}_${row.reset}_${this.missingDirs.length > 0}_${this.pathRowMovable(row)}_${this.version}`)
        }
        .width('100%')

        // 文件里有一行把 PATH 整个重设了（没有引用 $PATH）：列表里它下面的目录都不会生效
        if (this.pathResetLine >= 0) {
          Text(`第 ${this.pathResetLine + 1} 行重设了 PATH（未引用 $PATH），排在它后面的目录不生效。`)
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_SECONDARY)
            .width('100%')
        }

        // brew 排在重设 PATH 的那一行前面：它的目录被那一行重设，在这个文件里不起作用
        if (this.pathBrewDead) {
          Text(this.brewDeadNote())
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.DANGER)
            .width('100%')
        }

        if (this.missingDirs !== '') {
          Text(`以下目录不存在：${this.missingDirs.split('\n').join('、')}`)
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.DANGER)
            .width('100%')
        }

        Row({ space: 8 }) {
          // 输入框组件自带 width('100%')：和右边的「添加」放在同一行时要改成按剩余宽度排，
          // 否则它占满整行，「添加」被挤出卡片外面（添加目录的按钮点不到）
          DevInput({
            value: this.newPathEntry,
            placeholder: '添加目录，如 $HOME/bin 或 ~/bin', mono: true,
            onChange: (v: string) => { this.newPathEntry = v; },
          }).layoutWeight(1)
          DevBtn({
            text: '添加', buttonSize: 'small',
            onTap: () => { this.addPathEntry(this.newPathEntry); },
          })
        }.width('100%')

        Text('DevBox 写入的目录和 brew 只能调整顺序，不能修改或删除；自己的目录可以添加、删除、调整顺序。')
          .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
          .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
  }

  /** 一个变量的详情，和 PATH 的生效顺序是同一个规格：值自上而下依次生效，一行一个值（来源标签、
   *  上移 / 下移、删除），下面是添加；再往下是每一处定义，和针对整个变量的操作（编辑、在文件里
   *  上移 / 下移、删除）。外层 ForEach 在换变量、数据变化时重建，这里读到的都是当前值 */
  @Builder
  buildVarDetail(name: string) {
    if (this.findItem(name) !== undefined) {
      DevCard({ title: '', subtitle: '', accent: '', pad: 16 }) {
        Column({ space: 10 }) {
          Row({ space: 8 }) {
            Text(name).fontSize(DevTheme.FS_H3).fontWeight(FontWeight.Medium)
              .fontFamily(DevTheme.MONO_FONT).fontColor(DevTheme.TEXT_PRIMARY)
            Blank()
            Text('自上而下，依次生效').fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
          }.width('100%')

          Row({ space: 8 }) {
            if (this.isNew(name)) {
              DevChip({ text: '新增', tone: 'success', mono: false })
            } else if (this.isModified(name)) {
              DevChip({ text: '已修改', tone: 'warning', mono: false })
            }
            // DevBox 写入的定义来自哪个安装包（PATH 以外的变量，一处定义只属于一个安装包）
            ForEach(this.managedLabels(name), (lbl: string) => {
              DevChip({ text: lbl, tone: 'info', mono: false })
            }, (lbl: string) => `ml_${name}_${lbl}_${this.version}`)
            if (this.userDefs(name) > 0) {
              DevChip({ text: '自己的定义', tone: '', mono: false })
            }
            if (this.compoundDefs(name) > 0) {
              DevChip({ text: '写在条件 / 循环 / 函数里', tone: 'warning', mono: false })
            }
            // 跟在别的命令后面的定义不归在上一项里
            if (this.afterCmdDefs(name) > 0) {
              DevChip({ text: '跟在别的命令后面', tone: 'warning', mono: false })
            }
            if (this.isLockedVar(name)) {
              DevChip({ text: '只读', tone: 'warning', mono: false })
            }
          }.width('100%')

          // 定义全是 DevBox 不解析的写法时不算生效值：算出来的是按看懂的那部分拼的，可能不对
          if (this.isLockedVar(name)) {
            Text(`定义中有 DevBox 无法解析的写法（${this.lockReasonOf(name)}），这里只显示原文。修改请直接编辑文件，或新增一条自己的定义。`)
              .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_SECONDARY)
              .width('100%')
          } else if ((this.findItem(name) as VarItem).valueUnknown) {
            // 有一处定义的值 DevBox 读不出来：按看懂的那几处算出来的值不是最终结果
            Text(this.unknownValueText(name))
              .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_SECONDARY)
              .width('100%')
          } else {
            // 生效顺序：一行一个值。自己的值可以删除、调整顺序；DevBox 写入的只能调整顺序；
            // 打开终端时原有的值（`$变量名`）固定在它所在的位置
            Column({ space: 2 }) {
              ForEach(this.varRows, (row: VarRow, idx: number) => {
                Row({ space: 8 }) {
                  Text(`${idx + 1}`).fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
                    .width(20).textAlign(TextAlign.Center)
                  if (this.varRowChip(row) !== '') {
                    DevChip({ text: this.varRowChip(row), tone: this.varRowTone(row), mono: false })
                  }
                  Text(row.text).fontSize(DevTheme.FS_BODY).fontFamily(DevTheme.MONO_FONT)
                    .fontColor(DevTheme.TEXT_PRIMARY)
                    .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1)
                  // 调整顺序：和相邻的值互换（两个都是 DevBox 写入的也可以）。哪个方向换不了就不画那个箭头。
                  // 删除只对自己的值
                  if (this.varCanMove(row, idx, true)) {
                    Text('↑').fontSize(DevTheme.FS_H2).fontColor(DevTheme.TEXT_TERTIARY)
                      .width(24).height(24).textAlign(TextAlign.Center).borderRadius(4)
                      .onClick(() => { this.moveVarRowAt(idx, true); })
                  }
                  if (this.varCanMove(row, idx, false)) {
                    Text('↓').fontSize(DevTheme.FS_H2).fontColor(DevTheme.TEXT_TERTIARY)
                      .width(24).height(24).textAlign(TextAlign.Center).borderRadius(4)
                      .onClick(() => { this.moveVarRowAt(idx, false); })
                  }
                  if (this.varEditable && row.own) {
                    Text('✕').fontSize(DevTheme.FS_H2).fontColor(DevTheme.DANGER)
                      .width(24).height(24).textAlign(TextAlign.Center).borderRadius(4)
                      .onClick(() => { this.removeVarRowAt(idx); })
                  }
                  if (row.line < 0) {
                    Text(idx === this.varRows.length - 1 ? '末尾' : '原有值')
                      .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
                  }
                  if (!this.varEditable && row.line >= 0) {
                    Text('只读')
                      .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
                  }
                }
                .width('100%')
                .padding({ left: 6, right: 6, top: 5, bottom: 5 })
                .borderRadius(DevTheme.RADIUS_SM)
                .backgroundColor(row.managed ? DevTheme.BG_ACCENT_INFO : Color.Transparent)
              }, (row: VarRow, idx: number) => `d_${idx}_${row.text}_${row.line}_${row.managed}_${row.own}_${row.part}_${row.seg}_${this.varEditable}_${this.version}`)
            }
            .width('100%')

            // 只展示、不能在这里增删和调整顺序的原因
            if (!this.varEditable && this.varReason !== '') {
              Text(this.varReason)
                .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_SECONDARY)
                .width('100%')
            }

            if (this.varEditable) {
              Row({ space: 8 }) {
                // 输入框组件自带 width('100%')：和右边的「添加」放在同一行时要改成按剩余宽度排
                DevInput({
                  value: this.newVarValue,
                  placeholder: '添加一个值，如 $HOME/lib 或 ~/lib', mono: true,
                  onChange: (v: string) => { this.newVarValue = v; },
                }).layoutWeight(1)
                DevBtn({
                  text: '添加', buttonSize: 'small',
                  onTap: () => { this.addVarValue(); },
                })
              }.width('100%')

              Text('DevBox 写入的值只能调整顺序，不能修改或删除；自己的值可以添加、删除、调整顺序。')
                .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
                .width('100%')
            }
          }

          Text('定义（按文件顺序，后出现的生效）').fontSize(DevTheme.FS_CAPTION)
            .fontColor(DevTheme.TEXT_TERTIARY)
          Column({ space: 2 }) {
            ForEach(this.defLinesOf(name), (fl: FileLine) => {
              Row({ space: 8 }) {
                Text(`第 ${fl.lineNum + 1} 行`).fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
                  .width(56)
                // 写在管道里的 / 放在后台执行的排在最前面：跟在同一行别的命令后面的、写在 { …; } 组里而组放进了管道的
                // （`cat /dev/null | { export V=2; }`）也按它自己的实际情况标
                DevChip({ text: this.defChipOf(fl, name), tone: this.defChipTone(fl), mono: false })
                Text(fl.text).fontSize(DevTheme.FS_CAPTION).fontFamily(DevTheme.MONO_FONT)
                  .fontColor(DevTheme.TEXT_SECONDARY)
                  .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
              }
              .width('100%')
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
            }, (fl: FileLine) => `def_${fl.lineNum}_${fl.text}_${this.version}`)
          }
          .width('100%')

          Row({ space: 8 }) {
            if (this.userDefs(name) > 0) {
              // 改写会改变最终结果 / 不会生效的情况（EnvFileModel.editBlocker）不提供「编辑」，原因写在按钮下面
              if (this.editBlockerOf(name) === '') {
                DevBtn({
                  text: '编辑', buttonSize: 'small',
                  onTap: () => { this.openEditDialog(name, this.editValueOf(name)); },
                })
              }
              // 上移 / 下移挪的是这个变量的定义在文件里的位置（和相邻的用户定义交换），上面各行右侧的
              // 箭头挪的是变量的值在生效顺序里的位置
              DevBtn({
                text: '上移', buttonSize: 'small', plain: true,
                onTap: () => { this.moveVariable(name, true); },
              })
              DevBtn({
                text: '下移', buttonSize: 'small', plain: true,
                onTap: () => { this.moveVariable(name, false); },
              })
              // 有写在条件 / 循环 / 函数里的、跟在别的命令后面的、或者 DevBox 不解析的定义行里有这个变量时，不提供
              // 删除：只删顶层那几行会改变它的含义，或者删了也不生效
              if (this.compoundDefs(name) === 0 && this.afterCmdDefs(name) === 0 && this.lockedDefs(name) === 0) {
                DevBtn({
                  text: '删除', buttonSize: 'small', plain: true, danger: true,
                  onTap: () => {
                    this.deleteTargetName = name;
                    DevConfirm.danger(
                      `删除变量 ${name}`,
                      '删除后点击「保存」才会写入配置文件，在此之前可随时撤销。',
                      () => { this.confirmDelete(); },
                      '删除',
                    );
                  },
                })
              }
            } else if (!this.varEditable) {
              // 没有自己的定义、生效顺序在这里又不能调整（只有 DevBox 写入的、只写在条件 / 循环 / 函数里的、
              // 或定义不解析的）：要换值就在托管块之外追加一条自己的定义
              DevBtn({
                text: '新增自己的定义', buttonSize: 'small',
                onTap: () => { this.openAddOwnDialog(name); },
              })
            }
          }.width('100%')
          if (this.userDefs(name) > 0 && this.editBlockerOf(name) !== '') {
            Text(this.editBlockerOf(name))
              .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_SECONDARY)
              .width('100%')
          }
          if (this.userDefs(name) > 0 && this.lockedDefs(name) > 0) {
            // 不解析的那几处都是写在管道里、放在后台执行、不一定执行的时，
            // 删掉其余的定义以后变量不一定还有值。
            // 不解析的那几处只有不带 export 的赋值时，删掉能删的那几行以后变量不再导出。
            // 这里是 @Builder，里面不能声明局部变量，条件直接写在表达式里
            Text(`有 ${this.lockedDefs(name)} 处定义无法单独删改（${this.lockReasonOf(name)}），` +
              (this.lockedKeepsValue(name) ? '删除其余定义也不会生效。' :
                (this.lockedBareOnly(name) ? '删除其余定义后，这个变量将不再导出。' :
                  '删除其余定义后，这个变量不一定还有值。')) + '如需删除请直接编辑文件。')
              .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_SECONDARY)
              .width('100%')
          }
          // 定义里有写在管道里的：DevBox 按"执行了也不一定影响当前的终端"显示。zsh 里管道的
          // 最后一段是在当前终端里执行的，这样的定义可能仍然有值——同一个页面上别处只说"不一定"
          // 所以在这里把原因讲清楚。
          if (this.pipedDefs(name) > 0) {
            Text('说明：bash 中管道里的定义不影响终端；zsh 中管道的最后一段在当前终端执行，这样的定义可能仍然有效。')
              .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
              .width('100%')
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
    } else {
      Column() {
        Text('选择左侧的变量查看详情').fontSize(DevTheme.FS_BODY).fontColor(DevTheme.TEXT_TERTIARY)
      }
      .width('100%').padding({ top: 32 })
      .alignItems(HorizontalAlign.Center)
    }
  }

  private openSyncDialog(): void {
    // 守卫前移到开弹窗之前：同步的源文件有未保存修改时同步做不了（同步的是文件内容），
    // 等用户选完源和目标才被告知不行，是白填一遍表单
    if (this.isSourceDirty(this.currentSourceId)) {
      DevToast.show('有未保存的修改，请先保存或撤销后再同步');
      return;
    }
    this.syncFromId = this.currentSourceId;
    this.syncTargetIds = '';
    this.syncDialogCtrl = new CustomDialogController({
      builder: SyncDialogBuilder({
        sources: this.sources,
        currentId: this.currentSourceId,
                onConfirm: (sourceId: string, targetId: string) => {
          this.syncFromId = sourceId;
          this.syncTargetIds = targetId;
          // 先关弹窗再执行（CustomDialog 回调中直接做 UI/文件操作会崩溃）
          if (this.syncDialogCtrl) {
            try { this.syncDialogCtrl.close(); } catch (e) {
            }
          }
          setTimeout(() => { this.doSync(); }, 200);
        },
        onCancel: () => {
          if (this.syncDialogCtrl) {
            try { this.syncDialogCtrl.close(); } catch (e) {
            }
          }
        },
      }),
      alignment: DialogAlignment.Center,
      autoCancel: true,
      customStyle: true,
      maskColor: DevTheme.BG_OVERLAY,
    });
    this.syncDialogCtrl.open();
  }

  private openAddFileDialog(): void {
    this.addFileDialogCtrl = new CustomDialogController({
      builder: AddFileDialogBuilder({
        onConfirm: (label: string, path: string, uri: string) => {
          this.addCustomSource(label, path);
          // 浏览器选中的文件持久化授权（重启后按路径仍可读写）
          if (uri.startsWith('file://')) {
            this.persistPermission(uri);
          }
          if (this.addFileDialogCtrl) {
            try { this.addFileDialogCtrl.close(); } catch (e) {
            }
          }
        },
        onCancel: () => {
          if (this.addFileDialogCtrl) {
            try { this.addFileDialogCtrl.close(); } catch (e) {
            }
          }
        },
      }),
      alignment: DialogAlignment.Center,
      autoCancel: true,
      customStyle: true,
      maskColor: DevTheme.BG_OVERLAY,
    });
    this.addFileDialogCtrl.open();
  }
}

// ─── 编辑弹窗 ──────────────────────────

@CustomDialog
struct EditDialogBuilder {
  controller: CustomDialogController;
  @Prop isAddMode: boolean = true;
  @Prop editName: string = '';
  @Prop editValue: string = '';
  @Prop existingNames: string = '';
  onConfirm: (name: string, value: string) => void = (_n: string, _v: string) => {};
  onCancel: () => void = () => {};
  @State localName: string = '';
  @State localValues: string[] = [];
  @State localError: string = '';
  @State pressedKey: string = '';  // 行内按钮按下态（格式 'idx_↑'）
  @State swapVersion: number = 0;  // 交换计数器（触发 ForEach 重渲染）
  @State dragFrom: number = -1;

  aboutToAppear(): void {
    this.localName = this.editName;
    const raw: string = this.editValue.trim();
    if (raw === '') {
      this.localValues = [''];
    } else {
      this.localValues = raw.split(':');
    }
  }

  /** 从剪贴板读取文本追加为新值行（READ_PASTEBOARD 正式消费点：
   *  复制配置片段/路径后一键粘贴成变量值，免去手动中转） */
  pasteFromClipboard(): void {
    try {
      pasteboard.getSystemPasteboard().getData().then((data: pasteboard.PasteData) => {
        const text: string = data.getPrimaryText();
        if (text === '') {
          DevToast.show($r('app.string.env_manager_9'));
          return;
        }
        // 多行/多值（换行或冒号分隔）拆成多行粘贴
        const parts: string[] = text.split('\n').flatMap((line: string): string[] => line.split(':')).map((x: string): string => x.trim()).filter((x: string): boolean => x !== '');
        if (parts.length === 0) {
          DevToast.show($r('app.string.env_manager_10'));
          return;
        }
        const arr: string[] = this.localValues.slice();
        for (const p of parts) {
          if (arr.length === 1 && arr[0] === '') { arr[0] = p; }
          else { arr.push(p); }
        }
        this.localValues = arr;
        DevToast.ok(`已粘贴 ${parts.length} 个值`);
      }).catch((_e: object) => {
        DevToast.show($r('app.string.env_manager_11'));
      });
    } catch (_) {
      DevToast.show($r('app.string.env_manager_11'));
    }
  }

  private moveUp(idx: number): void {
    if (idx <= 0) { return; }
    const arr: string[] = this.localValues.slice();
    const t: string = arr[idx - 1];
    arr[idx - 1] = arr[idx];
    arr[idx] = t;
    this.localValues = arr;
    this.swapVersion++;  // 触发 ForEach 重渲染（key 含 swapVersion）
  }

  private moveDown(idx: number): void {
    if (idx >= this.localValues.length - 1) { return; }
    const arr: string[] = this.localValues.slice();
    const t: string = arr[idx + 1];
    arr[idx + 1] = arr[idx];
    arr[idx] = t;
    this.localValues = arr;
    this.swapVersion++;
  }

  private removeAt(idx: number): void {
    const arr: string[] = this.localValues.slice();
    arr.splice(idx, 1);
    this.localValues = arr.length > 0 ? arr : [''];
    this.swapVersion++;
  }

  private addRow(): void {
    const arr: string[] = this.localValues.slice();
    arr.push('');
    this.localValues = arr;
  }

  /** 拖拽换位（List onDrop） */
  private dropTo(to: number): void {
    if (this.dragFrom < 0 || this.dragFrom === to) { this.dragFrom = -1; return; }
    const arr: string[] = this.localValues.slice();
    const item: string = arr.splice(this.dragFrom, 1)[0];
    arr.splice(to > this.dragFrom ? to - 1 : to, 0, item);
    this.localValues = arr;
    this.dragFrom = -1;
  }

  /** 确认前的校验（变量名、撞名、至少一个值）与值的拼回都在 EnvFileModel.validateEdit：
   *  这里和页面 confirmEdit 用同一份规则。
   *  编辑的变量原来的值就是空的时，允许一个值都不填：只改名字、或者不改文字直接确认，
   *  都不是"忘了填值" */
  private tryConfirm(): void {
    const check: EditCheck = EnvFileModel.validateEdit(
      this.localName, this.localValues, this.isAddMode, this.editName, this.existingNames,
      !this.isAddMode && this.editValue.trim() === '');
    if (check.error !== '') { this.localError = check.error; return; }
    this.localError = '';
    this.onConfirm(this.localName.trim(), check.joined);
  }

  build() {
    DevDialogPanel({
      title: this.isAddMode ? '新增环境变量' : `编辑 ${this.editName}`,
      dialogWidth: 520,
      paddingValueLeft: 16,
      paddingValueRight: 16,
      paddingValueTop: 12,
      paddingValueBottom: 16,
    }) {
      Column({ space: 10 }) {
        // ── 变量名 ──
        DevInput({
          value: this.localName,
          placeholder: '变量名（如：JAVA_HOME）',
          mono: true,
          onChange: (v: string) => {
            this.localName = v;
            this.localError = '';
          },
        })
        if (this.localError.length > 0) {
          Text(this.localError).fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.DANGER)
        }

        // ── 值列表（每行行内 ↑↓✕，同 Python 镜像管理） ──
        Column({ space: 0 }) {
          List({ space: 0, initialIndex: 0 }) {
            ForEach(this.localValues, (v: string, idx: number) => {
              ListItem() {
                Row({ space: 4 }) {
                  Text(`${idx + 1}`)
                    .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
                    .width(16).textAlign(TextAlign.Center)
                  TextInput({ text: v, placeholder: '输入值' })
                    .fontSize(DevTheme.FS_BODY)
                    .fontFamily(DevTheme.MONO_FONT)
                    .fontColor(DevTheme.TEXT_PRIMARY)
                    .backgroundColor(Color.Transparent)
                    .border({ width: 0 })
                    .padding({ left: 4, right: 4, top: 2, bottom: 2 })
                    .layoutWeight(1)
                    .onChange((nv: string) => {
                      const arr: string[] = this.localValues.slice();
                      arr[idx] = nv;
                      this.localValues = arr;
                    })
                  // 行内按钮（第一行无↑，最后一行无↓）
                  if (idx > 0) {
                    Text('↑').fontSize(DevTheme.FS_H2).fontColor(DevTheme.TEXT_TERTIARY)
                      .width(24).height(24).textAlign(TextAlign.Center)
                      .borderRadius(4)
                      .backgroundColor(this.pressedKey === `${idx}_↑` ? DevTheme.BG_HOVER : Color.Transparent)
                      .scale({ x: this.pressedKey === `${idx}_↑` ? 0.85 : 1, y: this.pressedKey === `${idx}_↑` ? 0.85 : 1 })
                      .animation({ duration: 100, curve: Curve.EaseOut })
                      .onTouch((e: TouchEvent) => {
                        this.pressedKey = e.type === TouchType.Down ? `${idx}_↑` : '';
                      })
                      .onClick(() => { this.moveUp(idx); })
                  }
                  if (idx < this.localValues.length - 1) {
                    Text('↓').fontSize(DevTheme.FS_H2).fontColor(DevTheme.TEXT_TERTIARY)
                      .width(24).height(24).textAlign(TextAlign.Center)
                      .borderRadius(4)
                      .backgroundColor(this.pressedKey === `${idx}_↓` ? DevTheme.BG_HOVER : Color.Transparent)
                      .scale({ x: this.pressedKey === `${idx}_↓` ? 0.85 : 1, y: this.pressedKey === `${idx}_↓` ? 0.85 : 1 })
                      .animation({ duration: 100, curve: Curve.EaseOut })
                      .onTouch((e: TouchEvent) => {
                        this.pressedKey = e.type === TouchType.Down ? `${idx}_↓` : '';
                      })
                      .onClick(() => { this.moveDown(idx); })
                  }
                  Text('✕').fontSize(DevTheme.FS_H2).fontColor(DevTheme.DANGER)
                    .width(24).height(24).textAlign(TextAlign.Center)
                    .borderRadius(4)
                    .backgroundColor(this.pressedKey === `${idx}_✕` ? DevTheme.BG_HOVER : Color.Transparent)
                    .scale({ x: this.pressedKey === `${idx}_✕` ? 0.85 : 1, y: this.pressedKey === `${idx}_✕` ? 0.85 : 1 })
                    .animation({ duration: 100, curve: Curve.EaseOut })
                    .onTouch((e: TouchEvent) => {
                      this.pressedKey = e.type === TouchType.Down ? `${idx}_✕` : '';
                    })
                    .onClick(() => { this.removeAt(idx); })
                }.width('100%').padding({ left: 4, right: 4, top: 2, bottom: 2 })
              }
              .onDragStart(() => {
                this.dragFrom = idx;
                return undefined;
              })
            }, (v: string, idx: number) => `${idx}_${this.swapVersion}`)
          }
          .width('100%')
          .constraintSize({ maxHeight: 260 })
          .scrollBar(BarState.Auto)
          .onDrop(() => this.dropTo(this.localValues.length))
          .divider({ strokeWidth: 0.5, color: DevTheme.BORDER, startMargin: 20, endMargin: 4 })
        }
        .width('100%')
        .borderRadius(DevTheme.RADIUS_MD)
        .backgroundColor(DevTheme.BG_MUTED)
        .border({ width: 1, color: DevTheme.BORDER })

        // 添加值 / 从剪贴板粘贴
        Row({ space: 8 }) {
          Text($r('app.string.env_manager_12'))
            .fontSize(DevTheme.FS_H3).fontColor(DevTheme.TEXT_TERTIARY)
            .layoutWeight(1).textAlign(TextAlign.Center)
            .padding({ top: 6, bottom: 6 })
            .borderRadius(DevTheme.RADIUS_SM)
            .backgroundColor(DevTheme.BG_HOVER)
            .onClick(() => { this.addRow(); })
          Text($r('app.string.env_manager_13'))
            .fontSize(DevTheme.FS_H3).fontColor(DevTheme.TEXT_TERTIARY)
            .layoutWeight(1).textAlign(TextAlign.Center)
            .padding({ top: 6, bottom: 6 })
            .borderRadius(DevTheme.RADIUS_SM)
            .backgroundColor(DevTheme.BG_HOVER)
            .onClick(() => { this.pasteFromClipboard(); })
        }.width('100%')

        // 底部按钮
        Row({ space: 12 }) {
          Blank()
          DevBtn({ text: '取消', buttonSize: 'small', plain: true,
            onTap: () => { this.onCancel(); } })
          DevBtn({ text: this.isAddMode ? '添加' : '保存', buttonSize: 'small',
            onTap: () => { this.tryConfirm(); } })
        }.width('100%').margin({ top: 4 })
      }.width('100%')
    }
  }

}

@CustomDialog
struct SyncDialogBuilder {
  controller: CustomDialogController;
  @StorageProp('themeMode') themeReact: string = 'dark';
  @Prop sources: SourceInfo[] = [];
  @Prop currentId: string = '';
  onConfirm: (sourceId: string, targetId: string) => void = (_s, _t) => {};
  onCancel: () => void = () => {};
  @State srcIdx: number = 0;
  @State tgtIdx: number = 1;

  aboutToAppear(): void {
    let ci = -1;
    for (let i = 0; i < this.sources.length; i++) {
      if (this.sources[i].id === this.currentId) { ci = i; break; }
    }
    if (ci < 0) { ci = 0; }
    let ti = -1;
    for (let i = 0; i < this.sources.length; i++) {
      if (i !== ci) { ti = i; break; }
    }
    this.srcIdx = ci;
    this.tgtIdx = ti < 0 ? ci : ti;
  }

  /** 滚轮标签：纯文件名（原"（当前）/（编辑中）"标记都删——用户可能根本没编辑过，
   *  任何标记都暗示与 shell 生效/编辑状态有关的误导，语义诚实就是不加） */
  private labels(): string[] {
    return this.sources.map((s: SourceInfo): string => {
      return s.label.replace('~/.', '');
    });
  }

  private sameFile(): boolean {
    const a = this.sources[this.srcIdx];
    const b = this.sources[this.tgtIdx];
    return a !== undefined && b !== undefined && a.id === b.id;
  }

  private srcPath(): string {
    return this.sources[this.srcIdx]?.path ?? '—';
  }

  private tgtPath(): string {
    return this.sources[this.tgtIdx]?.path ?? '—';
  }

  /** 滚轮待选项（邻档）文字样式 */
  private normalStyle(): PickerTextStyle {
    return { color: DevTheme.TEXT_SECONDARY, font: { size: 13, weight: FontWeight.Regular } };
  }

  /** 滚轮边缘项（渐隐档）文字样式 */
  private fadeStyle(): PickerTextStyle {
    return { color: DevTheme.TEXT_MUTED, font: { size: 12, weight: FontWeight.Regular } };
  }

  /** 滚轮选中项文字样式 */
  private pickedStyle(): PickerTextStyle {
    return { color: DevTheme.PRIMARY, font: { size: 15, weight: FontWeight.Medium } };
  }

  build() {
    DevDialogPanel({
      title: '同步环境变量',
      dialogWidth: 420,
      dialogHeight: 364,
      paddingValueLeft: 14,
      paddingValueRight: 14,
      paddingValueTop: 10,
      paddingValueBottom: 14,
    }) {
      Column({ space: 8 }) {
        // ── 列头：源 → 目标 ──
        Row() {
          Text($r('app.string.env_manager_14'))
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
            .layoutWeight(1).textAlign(TextAlign.Center)
          Column().width(28)
          Text($r('app.string.env_manager_15'))
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
            .layoutWeight(1).textAlign(TextAlign.Center)
        }.width('100%')

        // ── 双滚轮：系统 TextPicker（原生物理效果，chrome 自动跟随应用深浅色） ──
        Row() {
          TextPicker({ range: this.labels(), selected: this.srcIdx })
            .canLoop(false)
            .defaultPickerItemHeight(36)
            .textStyle(this.normalStyle())
            .disappearTextStyle(this.fadeStyle())
            .selectedTextStyle(this.pickedStyle())
            .divider({ strokeWidth: 0.5, color: DevTheme.BORDER, startMargin: 6, endMargin: 6 })
            .gradientHeight(22)
            .height(172)
            .layoutWeight(1)
            .onChange((_v: string | string[], index: number | number[]) => {
              this.srcIdx = index as number;
            })

          // 方向指示：同文件时变红
          Column() {
            Text('→')
              .fontSize(DevTheme.FS_H2)
              .fontColor(this.sameFile() ? DevTheme.DANGER : DevTheme.PRIMARY)
              .fontWeight(FontWeight.Bold)
          }
          .width(28)
          .height(172)
          .justifyContent(FlexAlign.Center)

          TextPicker({ range: this.labels(), selected: this.tgtIdx })
            .canLoop(false)
            .defaultPickerItemHeight(36)
            .textStyle(this.normalStyle())
            .disappearTextStyle(this.fadeStyle())
            .selectedTextStyle(this.pickedStyle())
            .divider({ strokeWidth: 0.5, color: DevTheme.BORDER, startMargin: 6, endMargin: 6 })
            .gradientHeight(22)
            .height(172)
            .layoutWeight(1)
            .onChange((_v: string | string[], index: number | number[]) => {
              this.tgtIdx = index as number;
            })
        }.width('100%')

        // ── 同步路径摘要 ──
        Text(`${this.srcPath()}  →  ${this.tgtPath()}`)
          .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED)
          .width('100%').textAlign(TextAlign.Center)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        // ── 状态行（常驻，高度恒定）：同文件=红警告 / 正常=合并策略提示 ──
        if (this.sameFile()) {
          Text($r('app.string.env_manager_16'))
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.DANGER)
            .width('100%').textAlign(TextAlign.Center)
        } else {
          Text($r('app.string.env_manager_17'))
            .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_TERTIARY)
            .width('100%').textAlign(TextAlign.Center)
        }

        // ── 按钮 ──
        Row({ space: 12 }) {
          Blank()
          DevBtn({ text: '取消', buttonSize: 'small', plain: true,
            onTap: () => { this.onCancel(); } })
          DevBtn({
            text: '开始同步', buttonSize: 'small',
            disabled: this.sameFile(),
            onTap: () => {
              const a = this.sources[this.srcIdx];
              const b = this.sources[this.tgtIdx];
              if (a !== undefined && b !== undefined && a.id !== b.id) {
                this.onConfirm(a.id, b.id);
              }
            },
          })
        }.width('100%').margin({ top: 2 })
      }.width('100%')
    }
  }
}

// ─── 添加文件弹窗 ──────────────────────────


@CustomDialog
struct AddFileDialogBuilder {
  controller: CustomDialogController;
  onConfirm: (label: string, path: string, uri: string) => void = (_l: string, _p: string, _u: string) => {};
  onCancel: () => void = () => {};
  @State localLabel: string = '';
  @State localPath: string = '';
  @State localUri: string = '';
  @State localError: string = '';

  /** 选择器返回的 URI → 回填路径/名称（选已有与新建共用） */
  private applyPickedUri(uri: string): void {
    this.localUri = uri;
    // file://docs/... URI → 真实路径（fileUri 解析；失败退回字符串截断）
    let path: string = '';
    try {
      const u: fileUri.FileUri = new fileUri.FileUri(uri);
      path = u.path;
    } catch (_) {
      path = uri.replace('file://', '');
    }
    if (path.length > 0) {
      this.localPath = path;
      if (this.localLabel === '') {
        const name: string = path.split('/').pop() ?? '';
        if (name !== '' && name !== '.') { this.localLabel = `~/${name}`; }
      }
      this.localError = '';
    }
  }

  /** 选已有文件：系统文件选择器（单选） */
  private browseFilePath(): void {
    try {
      const docPicker = new picker.DocumentViewPicker();
      const opts: picker.DocumentSelectOptions = {
        selectMode: picker.DocumentSelectMode.FILE,
        maxSelectNumber: 1,
      };
      docPicker.select(opts).then((uris: Array<string>) => {
        if (uris.length > 0) {
          this.applyPickedUri(uris[0]);
        }
      }).catch(() => {
      });
    } catch (e) {
      DevToast.show($r('app.string.env_manager_18'));
    }
  }

  /** 新建文件场景预填的默认文件名：显示名称末段 > .env */
  private suggestFileName(): string {
    const seg: string = this.localLabel.trim().split('/').pop() ?? '';
    return seg !== '' ? seg : '.env';
  }

  /** 新建文件：系统保存选择器（Picker 预置空文件并返回 URI，解决"文件不存在选不了"） */
  private createNewFile(): void {
    try {
      const docPicker = new picker.DocumentViewPicker();
      const opts: picker.DocumentSaveOptions = {
        newFileNames: [this.suggestFileName()],
        // 环境变量文件无固定后缀（.zshrc/.profile/自定义），不给 fileSuffixChoices
      };
      docPicker.save(opts).then((uris: Array<string>) => {
        if (uris.length > 0) {
          this.applyPickedUri(uris[0]);
        }
      }).catch(() => {
      });
    } catch (e) {
      DevToast.show($r('app.string.env_manager_19'));
    }
  }

  private tryConfirm(): void {
    const label: string = this.localLabel.trim();
    const path: string = this.localPath.trim();
    if (label.length === 0) { this.localError = '请输入文件名称'; return; }
    if (path.length === 0) { this.localError = '请先"选已有"或"新建"文件'; return; }
    // 主目录守卫（防御性：路径只能来自系统选择器，正常不会越界）
    if (!path.startsWith(HOME_PATH + '/')) {
      this.localError = `仅支持主目录（${HOME_PATH}）下的文件`;
      return;
    }
    this.localError = '';
    this.onConfirm(label, path, this.localUri);
  }

  build() {
    DevDialogPanel({
      title: '添加环境变量文件',
      dialogWidth: 480,
      paddingValueLeft: 24,
      paddingValueRight: 24,
      paddingValueTop: 16,
      paddingValueBottom: 24,
    }) {
      Column({ space: 16 }) {
        Column({ space: 6 }) {
          Text($r('app.string.env_manager_20')).fontSize(DevTheme.FS_BODY).fontColor(DevTheme.TEXT_TERTIARY)
          DevInput({
            value: this.localLabel,
            placeholder: '如：~/.profile',
            mono: false,
            onChange: (v: string) => {
              this.localLabel = v;
              this.localError = '';
            },
          })
        }.width('100%').alignItems(HorizontalAlign.Start)

        // 文件区：路径直接跟随"文件："纯文本展示（非输入框样式——
        // 路径槽若带边框背景会酷似可输入框，造成误导），按钮独立一行
        Column({ space: 8 }) {
          if (this.localPath === '') {
            Text($r('app.string.env_manager_21'))
              .fontSize(DevTheme.FS_BODY).fontColor(DevTheme.TEXT_MUTED)
              .width('100%')
          } else {
            Text() {
              Span('文件：').fontColor(DevTheme.TEXT_TERTIARY)
              Span(this.localPath)
                .fontColor(DevTheme.TEXT_PRIMARY)
                .fontFamily(DevTheme.MONO_FONT)
            }
            .fontSize(DevTheme.FS_BODY)
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          }
          Row({ space: 8 }) {
            DevBtn({
              text: '选择',
              buttonSize: 'small',
              plain: true,
              onTap: () => {
                this.browseFilePath();
              },
            })
            DevBtn({
              text: '新建',
              buttonSize: 'small',
              plain: true,
              onTap: () => {
                this.createNewFile();
              },
            })
          }
          .width('100%')
        }.width('100%').alignItems(HorizontalAlign.Start)

        Text($r('app.string.env_manager_22'))
          .fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.TEXT_MUTED).width('100%')

        if (this.localError.length > 0) {
          Text(this.localError).fontSize(DevTheme.FS_CAPTION).fontColor(DevTheme.DANGER)
        }

        Row({ space: 12 }) {
          Blank()
          DevBtn({ text: '取消', buttonSize: 'small', plain: true,
            onTap: () => { this.onCancel(); } })
          DevBtn({ text: '添加', buttonSize: 'small',
            onTap: () => { this.tryConfirm(); } })
        }.width('100%')
      }
      .width('100%')
    }
  }
}
