/**
 * DevEnvPaths —— 统一 PATH/环境变量块管理器
 *
 * 协议对齐：PolarisTerm DEVENV-SPEC §5（rewriteEnvBlock 语义）
 * 红线 R1：zshrc 块标记沿用 `ohpcd devenv`（双兼容读 `devbox` 旧标记）
 * 红线 R2：所有装卸操作必须经本模块写块（唯一写块入口）
 *
 * 布局协议 §0：
 *   ~/usr/local/bin/               ← 全局命令链接
 *   ~/usr/local/<name>/<version>/  ← 每工具多版本目录
 *   ~/usr/local/<name>/current     ← 相对符号链接 → 当前版本
 */

import fs from '@ohos.file.fs';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { execSync } from 'libdevbox_native.so';

const HOME = '/storage/Users/currentUser';
const ZSHRC = `${HOME}/.zshrc`;
const BLOCK_START = '# >>> ohpcd devenv >>>';
const BLOCK_END = '# <<< ohpcd devenv <<<';
/** 双兼容：读时匹配旧标记（写入永远用新标记）。整行锚定：只认 `# >>> devbox >>>` /
 *  `# >>> ohpcd devenv >>>` 两种完整标记——不做前缀匹配，否则包管理页"一键添加 PATH"写
 *  的 `# >>> devbox base >>>` 块也会命中：块在前时 blockSpan 认进
 *  的是那个小块，真正的托管块落在"块外"，注册态被误报成"用户自行配置"；块在后时
 *  下次重写会把它的标记当协议记号删掉（PATH 段并进来不丢，但包管理页随即报"未配置"） */
const BLOCK_START_RE = /^#\s*>>>\s*(ohpcd\s+devenv|devbox)\s*>>>\s*$/;
const BLOCK_END_RE = /^#\s*<<<\s*(ohpcd\s+devenv|devbox)\s*<<<\s*$/;

/** PATH 段 rank（固定优先级排序，越小越前） */
const RANK_ORDER: string[][] = [
  ['usr/local/bin'],                              // rank 0
  [],                                              // rank 1 通用工具（动态填充）
  ['python', 'BiShengJDK', 'node', 'lua', 'perl', 'php', 'rust'],  // rank 2 运行时
  ['.harmonybrew'],                                // rank 3
];

/** lib 目录后缀（LD_LIBRARY_PATH 段 用） */
const LIB_SUFFIX = '/current/lib';

/**
 * brew 环境 eval 行——官方文档原样命令，不自造变体。
 * 官方安装步骤 04 给的就是这一句（harmonybrew.atomgit.com 文档）：
 *   echo 'eval "$(/storage/Users/currentUser/.harmonybrew/bin/brew shellenv)"' >> ~/.zshrc
 * 用户照文档手动敲进 .zshrc 的，和 DevBox 写进托管块的，是逐字相同的同一行。
 * 不加守卫、不加标记、不换路径——任何偏离都是 DevBox 自己的发明，与官方
 * 不一致时排错要对两份。值由 brew shellenv 每次开 shell 现算，DevBox 不
 * 解析不缓存，只管理这一行的生命周期（写入/保留/按开关移位/卸载摘除）。
 */
const BREW_EVAL_LINE = `eval "$(${HOME}/.harmonybrew/bin/brew shellenv)"`;
/** 识别 eval 行：trim 后与官方命令逐字相同 */
function isBrewEvalLine(line: string): boolean {
  return line.trim() === BREW_EVAL_LINE;
}

/**
 * 迁移前发布版写进托管块的静态 brew 行（旧 ensureBrewShellenv 逐行落下
 * shellenv 输出）：HOMEBREW_PREFIX / CELLAR / REPOSITORY 三项 + MANPATH /
 * INFOPATH，值里都带 .harmonybrew 路径。按"键 + 值"双条件认——块内用户
 * 自己加的其他 HOMEBREW_* 配置（如 HOMEBREW_BOTTLE_DOMAIN 镜像源）或与
 * brew 无关的 MANPATH/INFOPATH 不在迁移清理范围。
 */
function isLegacyBrewStaticLine(t: string): boolean {
  if (t.indexOf('export ') !== 0 || t.indexOf('.harmonybrew') < 0) { return false; }
  return /^export HOMEBREW_(PREFIX|CELLAR|REPOSITORY)=/.test(t) ||
    /^export (MANPATH|INFOPATH)=/.test(t);
}

/** DevBox 写进托管块的行形态（缺结束标记时用来认领块内行，见 blockSpan）：官方 eval 行、
 *  迁移前的旧 brew 静态行、DevBox 落的 JAVA_HOME 行、裸值的 export 行（PATH / LD_LIBRARY_PATH
 *  与值型配方行 SSL_CERT_DIR、GOROOT、RUST_MIN_STACK…——DevBox 从不写带引号的行；带引号的
 *  是用户主权行，如环境变量页保存的行、包管理页写的 `devbox base` 块。若只认 PATH/LD 与
 *  JAVA_HOME，缺结束标记时夹在中间的值型配方行把块体截断，重写后它们落到块外、卸载时
 *  永远摘不掉） */
function isBlockBodyLine(t: string): boolean {
  if (isBrewEvalLine(t) || isLegacyBrewStaticLine(t)) { return true; }
  if (t === `export JAVA_HOME=${HOME}/usr/local/BiShengJDK/current`) { return true; }
  if (t.indexOf('export ') !== 0) { return false; }
  // 值里出现引号的行不是 DevBox 写的（配方占位符解析结果不含引号）
  return /^[A-Za-z_][A-Za-z0-9_]*=/.test(t.substring(7)) && t.indexOf('"') < 0 && t.indexOf("'") < 0;
}

interface PathSegment {
  dir: string;         // 相对于 HOME 的路径段（如 usr/local/bin）
  rank: number;
}

/** 托管块内容的一项（重写块时按原来的先后逐项写回）：透传的行原样保留；可以重建的 PATH 行、
 *  LD 行记成占位，重建出来的那一行写回占位原来的位置。fresh = 这次新加进来的 PATH 行
 *  （块里原来没有，位置按开关决定） */
class BlockItem {
  kind: string = 'line';   // 'line' | 'path' | 'lib'
  text: string = '';
  dirs: string[] = [];     // path：这一行自己的目录段（相对 HOME，先后 = 行里从左到右）
  fresh: boolean = false;
}

/** 托管块范围（blockSpan 的返回）：块内行 = start < i < end */
interface BlockSpan {
  start: number;    // 起始标记下标；-1 = 文件里没有托管块
  end: number;      // 已闭合：结束标记下标；未闭合：START 之后连续受管形态行的末尾+1
  closed: boolean;  // 起始标记之后找到了结束标记
}

export class DevEnvPaths {

  /**
   * brew PATH 优先（用户勾选项；开关值由 McpPrefs.BrewPathPrefs 持久化——应用沙箱里的标记文件
   * brew_path_priority，界面进程和托盘进程各自由 EntryAbility / TrayAbility 启动时水化）。
   * brew PATH 由托管块内 eval 行提供（不走 rank 段），开关
   * 语义是移动 eval 行在块内的位置——brew shellenv 是前置形态，谁后执行
   * 谁排最前：开 → eval 行在静态 PATH 行之后（brew 最优先，环境变量页里不能再移动它）；
   * 关 → 只记下选择，文件不动，eval 行留在原地。
   * 首次写入（块里还没有 eval 行）时按这个位落位：开在 PATH 行之后，关在之前
   * （静态行把 usr/local/bin 前置到 brew 前，等价 rank 3）。
   * rank() 内 .harmonybrew 分支保留，仅用于迁移期清理存量旧段。
   */
  static brewPathPriority: boolean = false;

  /** 应用优先设置并置位。
   *  开启：brew 的 eval 行挪到托管块末尾（brew 排到最前）。返回是否真的写进了 .zshrc——
   *  读不出/写失败时为 false，调用方不能按成功提示。
   *  关闭：只记下选择，文件不动。排在哪由用户在环境变量页的 PATH 列表里调整——应用不把
   *  eval 行挪回 PATH 行之前，那样等于替用户改了顺序 */
  static applyBrewPriority(on: boolean): boolean {
    DevEnvPaths.brewPathPriority = on;
    if (!on) { return true; }
    return DevEnvPaths.rewriteEnvBlock([], [], [], 1);
  }

  /** 按行数组判开关在文件里的落位：1=开（eval 行在 PATH 行之后）/0=关/-1=判不出（块内无
   *  brew eval 行或无 PATH 行）——调用方自行回落。
   *  开关关闭后应用不再挪动 eval 行，文件里的落位和开关不一定一致——它只说明 Homebrew 此刻
   *  在文件里排在哪，不代表开关的状态（开关状态只看偏好位 brewPathPriority，各进程从共用的
   *  存储水化，不看文件） */
  private static brewPriorityFromLines(lines: string[]): number {
    const span: BlockSpan = DevEnvPaths.blockRange(lines);
    if (span.start < 0) {
      return -1;
    }
    let evalIdx: number = -1;
    let pathIdx: number = -1;
    for (let i = span.start + 1; i < span.end; i++) {
      if (evalIdx < 0 && isBrewEvalLine(lines[i])) {
        evalIdx = i;
      }
        // 只看 DevBox 自己写的 PATH 行：用户在环境变量页排进块里的 PATH 行不代表 DevBox 目录的位置
        if (pathIdx < 0 && DevEnvPaths.isDevBoxPathLine(lines[i].trim())) {
          pathIdx = i;
        }
    }
    if (evalIdx < 0 || pathIdx < 0) {
      return -1;
    }
    return evalIdx > pathIdx ? 1 : 0;
  }

  // ─── 路径段解析 ───────────────────────────────────────────

  /** 给定目录路径段计算 rank */
  static rank(dir: string): number {
    const d = dir.replace(/^\$?HOME\/?/, '').replace(/\/$/, '');
    // brew 优先须在 RANK_ORDER 表查找之前判（表内 .harmonybrew 固定 rank 3）
    if (DevEnvPaths.brewPathPriority && d.startsWith('.harmonybrew')) {
      return -1;
    }
    for (let r = 0; r < RANK_ORDER.length; r++) {
      if (RANK_ORDER[r].indexOf(d) >= 0) {
        return r;
      }
    }
    // usr/local/<name>/current/bin → 运行时 rank 2（默认）
    if (d.startsWith('usr/local/') && d.endsWith('/current/bin')) {
      return 2;
    }
    // .harmonybrew → rank 3
    if (d.startsWith('.harmonybrew')) {
      return 3;
    }
    return 1; // 通用工具
  }

  /** 排序：rank 优先，同 rank 字典序 */
  private static sortDirs(dirs: string[]): string[] {
    const segs: PathSegment[] = [];
    for (const d of dirs) {
      const seg: PathSegment = { dir: d, rank: DevEnvPaths.rank(d) };
      segs.push(seg);
    }
    segs.sort((a, b) => a.rank !== b.rank ? a.rank - b.rank : a.dir < b.dir ? -1 : 1);
    const out: string[] = [];
    for (const s of segs) {
      out.push(s.dir);
    }
    return out;
  }

  // ─── 跨进程写锁 ───────────────────────────────────────────
  // 界面进程和 MCP 托盘进程都会改 ~/.zshrc（环境变量页、brew 页开关、安装 / 卸载 / 切换、MCP 工具）
  // 和两个进程共用的开关文件。临时文件 + 改名只保证"单个文件不会被写坏"，保证不了"先读后改再写"
  // 的两步之间没有别的进程插进来——两个进程各按自己读到的旧内容改写，后写的会把先写的改动盖掉。
  // 所有"读文件 → 改 → 写回"的入口都在这把锁里做（lockFiles / withLock），写文件本身（writeFileExact）
  // 也在锁里。锁是应用沙箱 files 目录下的一个目录：mkdir 在系统调用一级只会有一个进程成功；别的进程
  // 看到目录已在就等。临界区都是几十毫秒内的文件读写，持有超过 LOCK_STALE_SEC 的锁只可能是持有它的
  // 进程已经不在（崩溃、被杀），这时把锁拆掉重拿

  /** 本进程持锁的重入深度（同一段临界区里再进别的写入口不重复加锁） */
  private static lockDepth: number = 0;
  /** 持有超过这么多秒的锁算残留 */
  private static readonly LOCK_STALE_SEC: number = 2;
  /** 等另一个进程释放的最长时间（毫秒） */
  private static readonly LOCK_WAIT_MS: number = 2500;
  /** 这次持锁的凭据，写在锁目录里；释放时对得上才拆锁（拆掉的可能是别的进程刚拿到的锁） */
  private static lockToken: string = '';

  private static lockPath(): string {
    try {
      const ctx = AppStorage.get<common.UIAbilityContext>('ui_context_ctx');
      if (ctx === undefined || ctx === null) { return ''; }
      const dir: string = ctx.filesDir;
      return dir !== '' && dir !== undefined ? `${dir}/env-write.lock` : '';
    } catch (_) {
      return '';
    }
  }

  /** 拿到写锁。拿不到沙箱目录时不加锁照常进行（不能因为锁用不了就不让保存）；另一个进程
   *  持有超过等待时间才返回 false，调用方按"写失败"处理，不动文件 */
  static lockFiles(): boolean {
    if (DevEnvPaths.lockDepth > 0) {
      DevEnvPaths.lockDepth++;
      return true;
    }
    const dir: string = DevEnvPaths.lockPath();
    if (dir === '') {
      DevEnvPaths.lockDepth++;
      return true;
    }
    const deadline: number = Date.now() + DevEnvPaths.LOCK_WAIT_MS;
    for (;;) {
      const taken: string = DevEnvPaths.tryTakeLock(dir);
      if (taken !== '') {
        DevEnvPaths.lockToken = taken;
        DevEnvPaths.lockDepth = 1;
        return true;
      }
      if (Date.now() > deadline) {
        console.error('[DevEnvPaths] env write lock busy, write skipped');
        return false;
      }
      // 等一小会儿再看。临界区很短，轮询十几毫秒就能等到
      const until: number = Date.now() + 15;
      while (Date.now() < until) {
      }
    }
  }

  /** 试一次拿锁：成功返回凭据。锁被别的进程正常持有返回空串（调用方接着等）；残留的锁在这里拆掉；
   *  目录建不出来也不是因为被占用（权限等）时返回一个特殊凭据，调用方不加锁继续 */
  private static tryTakeLock(dir: string): string {
    const token: string = `${Date.now()}-${Math.floor(Math.random() * 1000000)}`;
    try {
      fs.mkdirSync(dir);
    } catch (e) {
      let held: boolean = true;
      let stale: boolean = false;
      try {
        const st: fs.Stat = fs.statSync(dir);
        stale = Math.floor(Date.now() / 1000) - st.mtime >= DevEnvPaths.LOCK_STALE_SEC;
      } catch (_) {
        // 目录这会儿不在了：刚被释放，或者根本建不出来（不是"已被占用"）
        held = false;
      }
      if (!held) {
        // 再试一次建目录；还是建不成就是沙箱目录本身的问题，不加锁继续
        try {
          fs.mkdirSync(dir);
        } catch (e2) {
          console.error(`[DevEnvPaths] env write lock unavailable: ${e2}`);
          return '-';
        }
        DevEnvPaths.writeLockToken(dir, token);
        return token;
      }
      if (stale) {
        // 用改名把残留的锁挪走：改名只有一个进程能成功，成功的那个下一轮重新建锁，
        // 不会出现"两个进程同时拆锁、把对方刚拿到的锁拆掉"的情况
        const gone: string = `${dir}.stale-${token}`;
        try {
          fs.renameSync(dir, gone);
        } catch (_) {
          return '';
        }
        try { fs.unlinkSync(`${gone}/owner`); } catch (_) { }
        try { fs.rmdirSync(gone); } catch (_) { }
        return '';
      }
      return '';
    }
    DevEnvPaths.writeLockToken(dir, token);
    return token;
  }

  private static writeLockToken(dir: string, token: string): void {
    try {
      const f = fs.openSync(`${dir}/owner`, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fs.writeSync(f.fd, token);
      fs.closeSync(f.fd);
    } catch (_) {
    }
  }

  /** 释放写锁（与 lockFiles 成对；重入时只减计数） */
  static unlockFiles(): void {
    if (DevEnvPaths.lockDepth <= 0) { return; }
    DevEnvPaths.lockDepth--;
    if (DevEnvPaths.lockDepth > 0) { return; }
    const dir: string = DevEnvPaths.lockPath();
    const token: string = DevEnvPaths.lockToken;
    DevEnvPaths.lockToken = '';
    if (dir === '' || token === '-') { return; }
    // 锁目录里的凭据和这一次对得上才拆：对不上说明它已经被判为残留拆掉、又被另一个进程拿到了
    let mine: boolean = false;
    try {
      mine = fs.readTextSync(`${dir}/owner`) === token;
    } catch (_) {
      mine = false;
    }
    if (!mine) { return; }
    try { fs.unlinkSync(`${dir}/owner`); } catch (_) { }
    try { fs.rmdirSync(dir); } catch (_) { }
  }

  /** 在写锁里执行一段"读 → 改 → 写"启动文件的代码。里面抛出的异常原样抛出（锁照常释放）；
   *  拿不到锁时不执行，返回 null */
  static withLock<T>(fn: () => T): T | null {
    if (!DevEnvPaths.lockFiles()) { return null; }
    try {
      return fn();
    } finally {
      DevEnvPaths.unlockFiles();
    }
  }

  // ─── 文件操作 ─────────────────────────────────────────────

  /** 读文件（只读探测用）：不存在/读不出一律按空文件——探测答不出就当没有 */
  private static readFile(path: string): string {
    try {
      return fs.readTextSync(path);
    } catch (_) {
      return '';
    }
  }

  /** 写路径专用读：文件存在却读不出（IO 错误/权限）→ null，调用方必须放弃本次写入。
   *  readTextSync 抛错的原因不止"文件不存在"一种——按空文件继续，整份 .zshrc 会被
   *  替换成只有一个托管块的文件。
   *  "不存在"的判定：错误码 ENOENT（13900002），或 accessSync 明确返回 false；
   *  accessSync 自己抛错时判不出来——按"存在但读不出"处理（放弃写入：宁可不改，
   *  也不能拿"空"当底稿覆盖） */
  static readTextStrict(path: string): string | null {
    try {
      return fs.readTextSync(path);
    } catch (e) {
      const code: number = (e as BusinessError).code;
      if (code === 13900002) {
        return '';
      }
      let exists: boolean = true;
      try {
        exists = fs.accessSync(path);
      } catch (_) {
        exists = true;
      }
      if (exists) {
        console.error(`[DevEnvPaths] read ${path} failed, abort write: ${e}`);
        return null;
      }
      return '';
    }
  }

  /** ~/.zshrc 此刻读得出（文件不存在也算）：读不出时一切"块内有没有…"的探测结论都不可信
   *  ——按文件判开关落位（brewPriorityFromLines）时，读不出同样会被报成"没有 PATH 行"，开关
   *  会把一次读失败当成"暂无作用对象"而提示成功 */
  static zshrcReadable(): boolean {
    return DevEnvPaths.readTextStrict(ZSHRC) !== null;
  }

  /** ~/.zshrc 此刻的全文（读不出时是空串）：给 EnvFileModel 分析 Homebrew 的位置用 */
  static zshrcText(): string {
    return DevEnvPaths.readFile(ZSHRC);
  }

  /** 行内注释切点：第一个"引号外、前面是空白或分号"的 # 的下标（没有 → -1）。按 shell 规则
   *  识别转义——单引号外（含双引号内）的 `\x` 整体跳过：`\"` 不结束字符串、`\'` 是
   *  字面量单引号。见到引号就翻转状态的话，`'it'\''s #1'`、`"$X\" #"` 这类值里转义
   *  引号之后的 # 会被误当注释切掉，值被静默改写。
   *  紧跟在分号后面的 # 也是注释（`export A=1;# 注释`，bash 下 A=1）；紧跟在 & | 后面的
   *  同样是注释。
   *  命令替换 $(…) / $((…)) 和反引号里面的引号从零开始算、结束后恢复外面的：不认这一层的话，
   *  `export A="$(echo "x # y")"` 里的 # 被当成注释，值被截断。
   *  环境变量页解析与 brew PATH 段摘除共用这一个实现 */
  static commentCutIndex(v: string): number {
    let inS: boolean = false;
    let inD: boolean = false;
    // 命令替换 / 反引号的层数；每一层开始时的层数（marks）和那时外面的引号状态（outerS / outerD）
    let depth: number = 0;
    const marks: number[] = [];
    const outerS: boolean[] = [];
    const outerD: boolean[] = [];
    // 紧跟在"被转义的空白"之后：`a\ #b` 里被转义的是空格，# 仍在同一个词中间，不是注释
    // （bash 下赋值为 `a #b`）。只对紧随其后的那一个字符有效，之后失效——`a\  #b`
    // （转义空格后再一个普通空格）里的 # 仍是注释
    let afterEscapedWs: boolean = false;
    // 上一个字符是被反斜杠转义的（`x\;#c` 里的 # 接在被转义的分号后面，不是注释）
    let afterEsc: boolean = false;
    for (let ci = 0; ci < v.length; ci++) {
      const ch: string = v.charAt(ci);
      if (ch === '\\' && !inS) {
        const nx: string = ci + 1 < v.length ? v.charAt(ci + 1) : '';
        afterEscapedWs = nx === ' ' || nx === '\t';
        afterEsc = true;
        ci++;
        continue;
      }
      if (!inS && ch === '$' && ci + 1 < v.length && v.charAt(ci + 1) === '{') {
        // ${…} 参数展开到和它配对的 } 为止是一个整体：里面的 # 不是注释（`${#X}`、`${X#前缀}`、
        // `${X:-a|#b}`，bash 下最后一个的值是 a|#b）。否则 # 前面是 | 就被当成行尾注释，值到 | 为止。
        // 里面的引号单独算；没有配对的 } 时按原样继续
        let nest: number = 1;
        let q: number = ci + 2;
        let qS: boolean = false;
        let qD: boolean = false;
        while (q < v.length) {
          const qc: string = v.charAt(q);
          if (qc === '\\' && !qS) { q += 2; continue; }
          if (qc === "'" && !qD) { qS = !qS; } else if (qc === '"' && !qS) { qD = !qD; } else if (!qS && !qD) {
            if (qc === '{') { nest++; } else if (qc === '}') {
              nest--;
              if (nest === 0) { break; }
            }
          }
          q++;
        }
        if (nest === 0) {
          ci = q;
          afterEsc = false;
          afterEscapedWs = false;
          continue;
        }
      }
      if (!inS && ch === '$' && ci + 1 < v.length && v.charAt(ci + 1) === '(') {
        // $(…) 命令替换、$((…)) 算术展开：里面的引号从零开始算
        outerS.push(inS);
        outerD.push(inD);
        depth++;
        marks.push(depth);
        inS = false;
        inD = false;
        ci++;
        if (ci + 1 < v.length && v.charAt(ci + 1) === '(') { depth++; ci++; }
        afterEsc = false;
        afterEscapedWs = false;
        continue;
      }
      // 命令替换里的括号只数引号外面的：`"$(echo "(")"` 里引号中的 ( 不是又一层括号。把它也数进去的话，
      // 后面那个 ) 抵不掉，引号状态回不到外面，行尾注释被当成值的一部分，这一行被当成不解析的行
      if (!inS && !inD && depth > 0 && ch === '(') { depth++; continue; }
      if (!inS && !inD && depth > 0 && ch === ')') {
        depth--;
        if (marks.length > 0 && marks[marks.length - 1] === depth + 1) {
          marks.pop();
          inS = outerS.pop() === true;
          inD = outerD.pop() === true;
        }
        continue;
      }
      if (!inS && ch === '`') {
        // 反引号命令替换：同上；反斜杠转义的反引号在上面已经跳过，不会走到这里
        if (marks.length > 0 && marks[marks.length - 1] === depth) {
          depth--;
          marks.pop();
          inS = outerS.pop() === true;
          inD = outerD.pop() === true;
        } else {
          outerS.push(inS);
          outerD.push(inD);
          depth++;
          marks.push(depth);
          inS = false;
          inD = false;
        }
        afterEsc = false;
        afterEscapedWs = false;
        continue;
      }
      if (ch === "'" && !inD) { inS = !inS; afterEscapedWs = false; continue; }
      if (ch === '"' && !inS) { inD = !inD; afterEscapedWs = false; continue; }
      // # 前面是空白、; & | 之一才算注释（`export A=1&#c`，bash 下 #c 是注释）；被转义的 ; & | 不算
      const isComment: boolean = depth === 0 && !inS && !inD && ch === '#' && ci > 0 && !afterEscapedWs &&
        ((v.charAt(ci - 1) === ' ' || v.charAt(ci - 1) === '\t') || (/[;&|]/.test(v.charAt(ci - 1)) && !afterEsc));
      afterEscapedWs = false;
      afterEsc = false;
      if (isComment) {
        return ci;
      }
    }
    return -1;
  }

  /** 把 text 的 UTF-8 字节全部写入 fd。writeSync 可能短写（磁盘满/IO 错误），不核对
   *  返回值时残缺的临时文件会被 rename 顶替原文件；写不满抛错，由调用方走兜底。
   *  两处落盘点（本模块 writeFile / 环境页 writeFileSafe）共用 */
  static writeAll(fd: number, text: string): void {
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(text);
    let written: number = 0;
    while (written < bytes.length) {
      // writeSync 的 offset 是文件内的写入位置（官方文档的断点续传示例把每一块写在各自的 offset
      // 上；分次读写的示例不传 offset，依赖写完后文件指针前移）。这里每次都写明文件位置，两种
      // 情况下结果一致。length 从缓冲区头部算、没有"缓冲区起始下标"参数——短写后必须把未写部分
      // 切成新缓冲区（slice 复制出独立 buffer）再写，否则会把开头那段重复写到后面的位置。
      // 写完仍读回核对（见 writeFileLocked），不单靠这里的推算
      const rest: Uint8Array = bytes.slice(written);
      const n: number = fs.writeSync(fd, rest.buffer, { offset: written, length: rest.length });
      if (n <= 0) {
        throw new Error(`short write: ${written}/${bytes.length} bytes`);
      }
      written += n;
    }
  }

  /** 落盘（临时文件 + rename）。返回是否写成功——调用方据此提示失败，不能在文件没变时
   *  按成功回执。
   *  兜底不破坏原文件：临时文件写不满（磁盘满/IO 错误）时直接返回 false，不去碰原文件——
   *  "失败退直写"会先 TRUNC 原文件再写，直写再失败时 .zshrc 就成了空文件/半截文件。
   *  只有内容已在临时文件里完整落盘、单纯 rename 不被支持时才直写，
   *  且直写前记下原内容，中途失败立即写回 */
  static writeFile(path: string, content: string): boolean {
    // fs 直写（原 heredoc 方案有引号转义陷阱；保持"文件以换行收尾"的旧语义）
    const out: string = content.endsWith('\n') || content === '' ? content : content + '\n';
    return DevEnvPaths.writeFileExact(path, out);
  }

  /** 原样落盘（不补结尾换行；环境变量页用——未改动的行逐字保留，文件原本没有结尾
   *  换行也不替它加）。落盘语义与安全约束见 writeFile */
  static writeFileExact(path: string, out: string): boolean {
    // 界面进程和托盘进程共用的写点：判断"目标文件是否存在"和写入放在同一段写锁里
    const ok: boolean | null = DevEnvPaths.withLock<boolean>((): boolean => DevEnvPaths.writeFileLocked(path, out));
    return ok !== null && ok;
  }

  private static writeFileLocked(path: string, out: string): boolean {
    // 目标文件写之前是否存在——直写兜底失败时据此决定"写回原内容"还是"删掉刚建出来的文件"
    let existed: boolean = true;
    try {
      existed = fs.accessSync(path);
    } catch (_) {
      existed = true;
    }
    try {
      // 先写同目录临时文件再改名替换：直接 TRUNC 原文件时写入中途失败（磁盘满/IO
      // 错误）会把 .zshrc 留成空文件——这是迁移/回滚都要走的写点
      const tmp: string = `${path}.devbox-tmp`;
      let tmpOpened: boolean = false;
      let tmpWritten: boolean = false;
      let tmpFd: number = -1;
      try {
        const tf = fs.openSync(tmp, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
        tmpFd = tf.fd;
        tmpOpened = true;
        DevEnvPaths.writeAll(tmpFd, out);
        tmpWritten = true;
      } catch (e1) {
        console.error(`[DevEnvPaths] tmp write failed: ${e1}`);
      } finally {
        if (tmpFd >= 0) {
          try { fs.closeSync(tmpFd); } catch (e2) { }
        }
      }
      if (tmpWritten) {
        // 写后读回核对：内容与要写的逐字一致才拿它替换原文件
        let readback: string | null = null;
        try {
          readback = fs.readTextSync(tmp);
        } catch (eRb) {
          readback = null;
        }
        if (readback !== out) {
          console.error(`[DevEnvPaths] tmp readback mismatch (${readback === null ? 'unreadable' : `${readback.length}/${out.length} chars`}), original untouched`);
          tmpWritten = false;
        }
      }
      if (tmpWritten) {
        try {
          fs.renameSync(tmp, path);
          return true;
        } catch (e4) {
          console.error(`[DevEnvPaths] rename failed, fallback direct write: ${e4}`);
        }
        try { fs.unlinkSync(tmp); } catch (e6) { }
      } else {
        try { fs.unlinkSync(tmp); } catch (e3) { }
        if (tmpOpened) {
          // 临时文件写出来了但没写满（磁盘满、IO 错误）：不碰原文件
          return false;
        }
        // 临时文件建不出来（目录不允许新建文件）而原文件也不存在：没有可以恢复的底稿，不新建
        if (!existed) {
          return false;
        }
      }
      // 改走直写的两种情况：内容已在临时文件里完整落盘、只是改名替换不被支持；或者临时文件
      // 建不出来、原文件还在。直写前记下原内容，中途失败立即写回
      return DevEnvPaths.directWriteWithRestore(path, out, existed);
    } catch (e) {
      console.error(`[DevEnvPaths] write ${path} failed: ${e}`);
      return false;
    }
  }

  /** 直接改写目标文件（临时文件 + 改名走不通时的兜底）：写之前记下原内容，写完读回核对，
   *  不一致或中途失败就把原内容写回。原文件不存在时，失败后删掉这次建出来的文件 */
  private static directWriteWithRestore(path: string, out: string, existed: boolean): boolean {
    let original: string = '';
    let originalRead: boolean = false;
    try {
      original = fs.readTextSync(path);
      originalRead = true;
    } catch (e5) {
      original = '';
    }
    let fd: number = -1;
    try {
      const f = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
      fd = f.fd;
      DevEnvPaths.writeAll(fd, out);
      // 同样读回核对：不符按写失败处理（走下面的恢复分支）
      if (fs.readTextSync(path) !== out) {
        throw new Error('readback mismatch after direct write');
      }
      return true;
    } catch (e7) {
      console.error(`[DevEnvPaths] direct write failed, restoring original: ${e7}`);
      let rfd: number = -1;
      try {
        if (existed && !originalRead) {
          // 原内容在直写之前就读不出来：不能拿空串"恢复"——那会把原本有内容的文件清空
          // （改名失败、读原文件失败、直写又失败三件事同时发生时）。半截内容留在磁盘上，
          // 同目录还有备份
          console.error('[DevEnvPaths] original unreadable before the fallback write, left as is');
        } else if (existed) {
          // 原文件存在：写回原内容（原内容本来就是空文件时也要截回空——不能留下半截文件）
          const r = fs.openSync(path, fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
          rfd = r.fd;
          DevEnvPaths.writeAll(rfd, original);
        } else {
          // 原文件不存在：删掉这次失败写入建出来的文件，不然会留下 0 字节/半截的 .zshrc
          try { fs.unlinkSync(path); } catch (eU) { }
        }
      } catch (e8) {
        console.error(`[DevEnvPaths] restore original failed: ${e8}`);
      } finally {
        if (rfd >= 0) {
          try { fs.closeSync(rfd); } catch (e9) { }
        }
      }
      return false;
    } finally {
      if (fd >= 0) {
        try { fs.closeSync(fd); } catch (e10) { }
      }
    }
  }

  /** 按给定的全文改写 ~/.zshrc（先留备份）：给环境变量页在托管块之外挪动用户 PATH 行用。
   *  落盘语义与安全约束同 writeFileExact */
  static rewriteZshrc(text: string): boolean {
    DevEnvPaths.backup(ZSHRC);
    return DevEnvPaths.writeFileExact(ZSHRC, text);
  }

  /** 写前备份（配方 shell_rc 等本模块之外的写点用）：原文件存在才备份，失败不阻断 */
  static backupFile(path: string): void {
    DevEnvPaths.backup(path);
  }

  /** 迁移备份保护：ensureBrewShellenv 在清理旧姿势之前先把原貌存进 .bak-devenv，
   *  置位期间 rewriteEnvBlock 内部的 backup() 不再覆盖它（那里存到的只是清理后的中间态） */
  private static backupHeld: boolean = false;

  private static backup(path: string): void {
    if (DevEnvPaths.backupHeld) { return; }
    try {
      if (fs.accessSync(path)) {
        fs.copyFileSync(path, `${path}.bak-devenv`);
      }
    } catch (_) {
    }
  }

  /** 迁移专用的不滚动备份（.bak-devenv-migrate）：.bak-devenv 是"最近一次写入之前"的
   *  滚动备份——开关开着时下次启动就会用重写前的内容覆盖它。
   *  旧版静态配置 → eval 行的迁移只做一次，迁移前的原貌单独留一份，之后的常规重写
   *  不碰它。只在确有旧姿势残留时写 */
  private static backupMigration(path: string): void {
    try {
      if (fs.accessSync(path)) {
        fs.copyFileSync(path, `${path}.bak-devenv-migrate`);
      }
    } catch (_) {
    }
  }

  private static dirExists(path: string): boolean {
    try {
      return fs.statSync(path).isDirectory();
    } catch (_) {
      return false;
    }
  }

  // ─── zshrc 标记块读写（唯一写块入口） ─────────────────────

  /**
   * rewriteEnvBlock —— 协议核心
   *
   * 语义：
   * 1. 收编：zshrc 内所有匹配 legacyManagedLine 的目录并入
   * 2. 合并去重：Set(dirsIn ∪ 收编) − {''，'$PATH'} − exclude
   * 3. 死段过滤：$HOME/usr/local/... 段必须目录存在
   * 4. 固定序 rank 排序
   * 5. LD_LIBRARY_PATH 同步（有 lib 目录的段导出）
   * 6. 写回：块**原位重写**（块前/块后的用户行与它们的先后关系保持不变——brew 的
   *    优先序取决于块相对用户 PATH 行的位置，把块挪到文件末尾会静默翻转用户保留的
   *    优先序）；文件里没有块时才追加到末尾（先备份）
   *
   * @param dirsIn   期望目录集（相对 HOME，如 'usr/local/bin'）
   * @param exclude  强制剔除集（卸载用，收编后统一过滤——不能前置过滤！）
   * @param extraIn  调用方要求块内新增的透传行（如 brew eval 行）；与旧块
   *                 透传行合并后一起进 writeBlockWithBody
   * @param priorityIn  brew eval 行位置：1=PATH 行之后 / 0=之前 / -1=自动（默认）。
   *                 自动=旧块已有 eval 行时沿用文件里的现状，否则用本进程的偏好位。
   *                 位置是用户在任一进程（UI 主进程 / MCP 托盘进程）拨开关的结果，
   *                 重写块的进程自己的静态位可能还没水化——按它摆放会把用户刚打开的
   *                 开关悄悄改回去。只有 applyBrewPriority 传显式值。
   * @returns 是否写成功（文件存在却读不出 → 不写、返回 false）
   */
  static rewriteEnvBlock(dirsIn: string[], exclude: string[] = [], extraIn: string[] = [],
    priorityIn: number = -1): boolean {
    // 读文件、改块、写回放在同一段写锁里：两个进程同时改 ~/.zshrc 时不会互相盖掉改动
    const ok: boolean | null = DevEnvPaths.withLock<boolean>((): boolean =>
      DevEnvPaths.rewriteEnvBlockLocked(dirsIn, exclude, extraIn, priorityIn));
    return ok !== null && ok;
  }

  private static rewriteEnvBlockLocked(dirsIn: string[], exclude: string[] = [], extraIn: string[] = [],
    priorityIn: number = -1): boolean {
    const content: string | null = DevEnvPaths.readTextStrict(ZSHRC);
    if (content === null) {
      // 文件在却读不出：放弃本次重写（宁可不改，也不能拿"空"当底稿覆盖用户文件）
      return false;
    }
    if (content === '') {
      // 无文件，创建并只写新块（extraIn 一并带上——首装时 eval 行不能丢）
      const p0: number = priorityIn >= 0 ? priorityIn : (DevEnvPaths.brewPathPriority ? 1 : 0);
      const first: BlockItem[] = [];
      const pi0: BlockItem = new BlockItem();
      pi0.kind = 'path';
      pi0.fresh = true;
      pi0.dirs = DevEnvPaths.sortDirs(dirsIn);
      first.push(pi0);
      return DevEnvPaths.writeBlockWithBody(first, extraIn, DevEnvPaths.extraHasEval(extraIn), [], -1, p0, true, []);
    }
    let priority: number = priorityIn;

    const lines = content.split('\n');
    // 块范围与读侧判定同源（blockSpan）：已闭合 = 首 START 到其后的 END；
    // 缺结束标记 = START 之后连续的受管形态行（见 blockSpan）。任何 START 都把
    // 之后所有行置为"块内"的写法不可取：已闭合块后面多出一条无结束标记的 START 时，其后的用户行
    // 会被整段搬进重建的块里，而读侧把它们当块外行
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    // 块的内容按原来的先后逐项记下来（BlockItem）：透传的行原位保留，可以重建的 PATH 行记成占位，
    // 重建出来的行写回占位原来的位置。整块按固定版式重排（eval 行、PATH 行、其余行各有固定的
    // 位置）的话，用户在环境变量页排好的先后——eval 行夹在两条 PATH 行之间、自己的 PATH 行写在块里——
    // 一安装或卸载工具就被打乱
    const items: BlockItem[] = [];
    for (let i = 0; i < extraIn.length; i++) {
      DevEnvPaths.pushItem(items, extraIn[i]);
    }
    const extraIsNew: boolean = DevEnvPaths.extraHasEval(extraIn);
    // 旧块在 outputLines 里的位置：块起始标记出现处（新块写回这里）；-1 = 文件里没有块
    let blockPos: number = -1;

    // 1. 提取旧块内行 + 识别受管散行（legacyManagedLine）
    //    两源分计：块内段 vs 块外散行段——死滤只作用于前者（自愈
    //    块内死链）；后者是用户自定义段（目录可能后建），无条件保留防数据丢失
    const collected: Set<string> = new Set();
    const collectedScattered: Set<string> = new Set();
    const outputLines: string[] = [];
    // 块内非 PATH 变量行（透传保留，见 inBlock 分支注释）——已预填 extraIn
    for (let i = 0; i < lines.length; i++) {
      const line = lines[i];
      const t = line.trim();
      if (BLOCK_START_RE.test(t)) {
        // 只有块起始标记记位置；其余 START（闭合块之后多出来的、或被并入的大块里的）
        // 是协议记号，重写时清掉
        if (i === span.start) { blockPos = outputLines.length; }
        continue;
      }
      if (BLOCK_END_RE.test(t)) {
        continue; // 结束标记（块内的 + 块外多余的）都不保留，新块自带
      }
      if (DevEnvPaths.inBlockAt(span, i)) {
        // 旧块内行：PATH/LD 段由段机制重建；其余行（值型变量如 JAVA_HOME，
        // 以及块内 brew eval 行）保留透传——否则任何 PATH 段重写都会抹掉它们。
        // 只认行首 export（注释掉的 `# export PATH=…` 是用户留的备注，原样透传）
        if (t.indexOf('export PATH=') === 0) {
          if (!DevEnvPaths.isRebuildableListLine(t, false)) {
            // 混有非 DevBox 段（配方写的 $JAVA_HOME/bin、$GOPATH/bin…）或带引号：拆段重建会把
            // 认不出的段静默丢弃（拨一次 brew 优先开关，go 就从终端消失）。
            // 整行透传，只在段一级剔除本次要卸载的 DevBox 目录
            const keptLine: string | null = DevEnvPaths.stripSegmentsMatching(line,
              (s: string): boolean => DevEnvPaths.isExcludedSegment(s, exclude));
            // 目录段全被摘掉后这一行只剩 `export PATH=$PATH`：配方的目录比 <包>/current/bin 深的工具
            // （命令行工具的 hvigor / ohpm / llvm / cmake 目录）卸载后，块里就留下这么一行噪音。
            // 它不改 PATH，不保留；行尾注释是用户写的，带注释的行照旧保留
            if (keptLine !== null && DevEnvPaths.isPathSelfOnly(keptLine)) { continue; }
            DevEnvPaths.pushItem(items, keptLine ?? line);
            continue;
          }
          // 这一行自己的目录段记在占位上（写回时这一行还是这些段、还在这个位置）。缺结束标记时
          // 认领进来的 PATH 行无法确认出自 DevBox——按散行处理（段无条件保留，不过死链过滤），
          // 用户写在无结束标记的 START 后面的目录不会被静默删掉
          const own: Set<string> = new Set();
          DevEnvPaths.parsePathSegments(line, own);
          for (const d of own) {
            if (span.closed) { collected.add(d); } else { collectedScattered.add(d); }
          }
          const pi: BlockItem = new BlockItem();
          pi.kind = 'path';
          pi.dirs = Array.from(own);
          items.push(pi);
          continue;
        }
        if (t.indexOf('export LD_LIBRARY_PATH=') === 0) {
          if (!DevEnvPaths.isRebuildableListLine(t, true)) {
            // 引用了别的变量/带引号的 LD 行不是本模块重建得出来的：原样保留（同 N2）
            DevEnvPaths.pushItem(items, line);
          } else {
            const li: BlockItem = new BlockItem();
            li.kind = 'lib';
            items.push(li);
          }
          continue; // lib 段在占位原来的位置按目录重建
        }
        if (t !== '') { DevEnvPaths.pushItem(items, line); }
        continue;
      }
      // 块外：匹配受管散行（历史发布版写下的 usr/local/<x>/current/bin 或
      // .harmonybrew/bin 裸 PATH 行——后者仅迁移期还会遇到）
      if (DevEnvPaths.isManagedLine(line)) {
        DevEnvPaths.parsePathSegments(line, collectedScattered);
        continue; // 清除受管散行
      }
      // 用户自引用前置行（含 ${）跳过解析但保留
      outputLines.push(line);
    }

    // 2. 合并去重
    const merged: Set<string> = new Set();
    for (const d of dirsIn) {
      merged.add(d);
    }
    for (const d of collected) {
      merged.add(d);
    }
    for (const d of collectedScattered) {
      merged.add(d);
    }
    merged.delete('');
    merged.delete('$PATH');
    // exclude 在收编之后统一滤（红线 #5：不能前置滤——收编会加回来）；按"目录段或工具名"
    // 两种写法都认（见 isExcludedDir），在下一步筛 valid 时执行

    // 3. 死段过滤：块内来源段 + 调用方传入段统一验证 $HOME/<seg> 目录存在
    //    （到段去 bin 级）——块内不留死链（自愈历史污染段）；块外散行收编的
    //    用户自定义段（collectedScattered）无条件保留（目录可能后建——死滤会
    //    误删用户先配 PATH 后建目录的段）
    const valid: string[] = [];
    for (const d of merged) {
      if (DevEnvPaths.isExcludedDir(d, exclude)) {
        continue;
      }
      if (collectedScattered.has(d) && !collected.has(d)) {
        valid.push(d);
        continue;
      }
      const checkPath = `${HOME}/${d.replace(/\/bin$/, '')}`;
      if (DevEnvPaths.dirExists(checkPath)) {
        valid.push(d);
      }
    }

    // 4-6. 写回
    DevEnvPaths.backup(ZSHRC);
    const explicit: boolean = priority >= 0;
    if (priority < 0) {
      priority = DevEnvPaths.brewPriorityFromLines(lines);
      if (priority < 0) {
        priority = DevEnvPaths.brewPathPriority ? 1 : 0;
      }
    }
    // 块里每一条 PATH 行保留自己的目录段和先后（被卸载的、目录已不存在的段摘掉）。块外的受管
    // 散行收编进来的段原来哪一行里都没有：按 rank 排序后接到块里第一条 PATH 行的末尾（优先级
    // 最低）；块里原来没有 PATH 行时另起一行，位置按开关定
    const known: Set<string> = new Set();
    for (const it of items) {
      if (it.kind !== 'path') { continue; }
      const keptDirs: string[] = [];
      for (const d of it.dirs) {
        if (valid.indexOf(d) >= 0) { keptDirs.push(d); }
      }
      it.dirs = keptDirs;
      for (const d of keptDirs) { known.add(d); }
    }
    const fresh: string[] = [];
    for (const d of valid) {
      if (!known.has(d)) { fresh.push(d); }
    }
    const first: BlockItem | undefined = items.find((it: BlockItem): boolean => it.kind === 'path');
    if (fresh.length > 0) {
      if (first !== undefined) {
        for (const d of DevEnvPaths.sortDirs(fresh)) { first.dirs.push(d); }
      } else {
        const added: BlockItem = new BlockItem();
        added.kind = 'path';
        added.fresh = true;
        added.dirs = DevEnvPaths.sortDirs(fresh);
        items.push(added);
      }
    }
    return DevEnvPaths.writeBlockWithBody(items, extraIn, extraIsNew, outputLines, blockPos, priority, explicit,
      lines);
  }

  private static pushItem(items: BlockItem[], text: string): void {
    const it: BlockItem = new BlockItem();
    it.text = text;
    items.push(it);
  }

  private static extraHasEval(extraIn: string[]): boolean {
    return extraIn.some((l: string): boolean => isBrewEvalLine(l));
  }

  /** 一行是不是 DevBox 写进托管块的形态（官方 brew eval 行、迁移前的旧 brew 静态行、不带引号的
   *  裸值 export 行）。环境变量页据此区分"块里 DevBox 写的行"和"用户后来放进块里的行"——
   *  后者（带引号的 PATH 行等）由用户管理，不算 DevBox 托管 */
  static isDevBoxBlockLine(t: string): boolean {
    return isBlockBodyLine(t);
  }

  /** 一行是不是 DevBox 写的、可以按目录段重建的 PATH 行（不带引号，各段都是 DevBox 的目录） */
  static isDevBoxPathLine(t: string): boolean {
    return t.indexOf('export PATH=') === 0 && DevEnvPaths.isRebuildableListLine(t, false);
  }

  /** 识别受管 PATH 行（legacyManagedLine 协议）：历史发布版写在托管块之外的裸值
   *  `export PATH=…` 行。
   *  引号行排除：环境页保存的用户行一律带引号（含 $ 双引号、纯字面量单引号）——
   *  是用户主权表达（brew 优先冲突调整会把它移到块前），收编会吞掉它。
   *  历史受管散行是裸值形态，且**每一段**都是 DevBox 写的目录（isDevBoxPathSegment）
   *  或 $PATH——只要行里出现 usr/local/bin 或 .harmonybrew/bin 就整行收编的话，
   *  `export PATH=$HOME/usr/local/bin:/opt/tools/bin:$PATH` 这种用户手写的行会被整行
   *  删掉、只把 $HOME 段并回块里，/opt/tools/bin 静默丢失。
   *  有任何一段不是 DevBox 形态 = 用户行，原样保留 */
  private static isManagedLine(line: string): boolean {
    const t = line.trim();
    if (!t.startsWith('export PATH=')) {
      return false;
    }
    if (t.indexOf("'") >= 0 || t.indexOf('"') >= 0) {
      return false;
    }
    let v: string = t.substring('export PATH='.length);
    const cut: number = DevEnvPaths.commentCutIndex(v);
    if (cut >= 0) {
      v = v.substring(0, cut);
    }
    const segs: string[] = v.trim().split(':');
    let devboxSeg: boolean = false;
    for (const s of segs) {
      if (s === '$PATH' || s === '${PATH}') {
        continue;
      }
      if (!DevEnvPaths.isDevBoxPathSegment(s)) {
        return false;
      }
      devboxSeg = true;
    }
    return devboxSeg;
  }

  /** 路径段是否为 DevBox 写进 PATH 的目录：$HOME/usr/local/bin、
   *  $HOME/usr/local/<工具>/current/bin、$HOME/.harmonybrew/…（认 $HOME/、${HOME}/、~/、
   *  HOME 绝对路径四种写法，与 parsePathSegments 一致） */
  private static isDevBoxPathSegment(seg: string): boolean {
    const m: RegExpMatchArray | null = seg.trim()
      .match(/^(\$HOME|\$\{HOME\}|~|\/storage\/Users\/currentUser)\/(.+)$/);
    if (m === null) {
      return false;
    }
    const rel: string = m[2].replace(/\/+$/, '');
    return rel === 'usr/local/bin' || /^usr\/local\/[^/]+\/current\/bin$/.test(rel) ||
      /^\.harmonybrew(\/|$)/.test(rel);
  }

  /** 目录段（相对 HOME）是否在本次要剔除的范围里。exclude 里既可以是目录段本身
   *  （usr/local/x/current/bin），也可以是工具名——卸载流程传的就是名字。只按整串相等
   *  去删永远删不中，卸载后段留在块里，全靠"目录已删 → 死段过滤"碰运气 */
  private static isExcludedDir(rel: string, exclude: string[]): boolean {
    for (const e of exclude) {
      if (rel === e || rel === `usr/local/${e}/current/bin` || rel.startsWith(`usr/local/${e}/`)) {
        return true;
      }
    }
    return false;
  }

  /** PATH 行里的一个段是否在剔除范围里（$HOME/、${HOME}/、~/、HOME 绝对路径四种写法都认） */
  private static isExcludedSegment(seg: string, exclude: string[]): boolean {
    if (exclude.length === 0) { return false; }
    const m: RegExpMatchArray | null = seg.trim()
      .match(/^(\$HOME|\$\{HOME\}|~|\/storage\/Users\/currentUser)\/(.+)$/);
    if (m === null) { return false; }
    return DevEnvPaths.isExcludedDir(m[2].replace(/\/+$/, ''), exclude);
  }

  /** 块内 PATH / LD_LIBRARY_PATH 行能否由段机制拆开重建：不带引号；值里除目录段外只出现
   *  本变量的引用（PATH 行的 $PATH / ${PATH}；LD 行的 $LD_LIBRARY_PATH 及其 ${…:+…}
   *  条件展开）；目录段全部是 DevBox 写的目录（isDevBoxPathSegment）。
   *  任一段来自别处（$JAVA_HOME/bin、$GOPATH/bin、用户的绝对路径…）= 不可重建——
   *  拆段会把认不出的段静默丢弃 */
  private static isRebuildableListLine(t: string, ld: boolean): boolean {
    if (t.indexOf('"') >= 0 || t.indexOf("'") >= 0) { return false; }
    const eq: number = t.indexOf('=');
    let v: string = t.substring(eq + 1);
    const cut: number = DevEnvPaths.commentCutIndex(v);
    if (cut >= 0) { v = v.substring(0, cut); }
    const refs: RegExp = ld ? /\$\{?LD_LIBRARY_PATH(\+:[^}]*)?\}?/g : /\$\{?PATH\}?/g;
    v = v.replace(refs, '');
    const segs: string[] = v.split(':');
    for (const s of segs) {
      const x: string = s.trim();
      if (x === '') { continue; }
      if (!DevEnvPaths.isDevBoxPathSegment(x)) { return false; }
    }
    return true;
  }

  /** `export PATH=…` 行的值只剩本变量的引用（$PATH / ${PATH}，不带引号或两侧是同一种引号）、
   *  没有行尾注释：这种行不改 PATH。只用来判断摘段摘到只剩引用的行还要不要保留 */
  private static isPathSelfOnly(line: string): boolean {
    if (line.trim().indexOf('export PATH=') !== 0) { return false; }
    let v: string = line.substring(line.indexOf('=') + 1).trim();
    if (DevEnvPaths.commentCutIndex(v) >= 0) { return false; }
    if (v.length >= 2 && ((v.charAt(0) === '"' && v.charAt(v.length - 1) === '"') ||
      (v.charAt(0) === '\'' && v.charAt(v.length - 1) === '\''))) {
      v = v.substring(1, v.length - 1);
    }
    return v === '$PATH' || v === '${PATH}';
  }

  /** 从 export PATH=... 行中提取目录段（相对 HOME）。认 $HOME/<path>、
   *  ${HOME}/<path>、~/<path> 与 HOME 绝对路径四种写法（块内行只应有前两种，
   *  后两种是用户手改块后的兜底——漏认会丢段） */
  private static parsePathSegments(line: string, out: Set<string>): void {
    const re = /\$\{HOME\}\/([^\s:;'"]+)|\$HOME\/([^\s:;'"]+)|~\/([^\s:;'"]+)|\/storage\/Users\/currentUser\/([^\s:;'"]+)/g;
    let m: RegExpExecArray | null;
    while ((m = re.exec(line)) !== null) {
      const seg = m[1] || m[2] || m[3] || m[4];
      if (seg && seg !== '') {
        out.add(seg);
      }
    }
  }

  /**
   * 构建并写入完整 zshrc。items 是块的内容，按原来的先后（见 BlockItem）：
   *  · 透传的行原位保留；可以重建的 PATH 行、LD 行在各自占位原来的位置写回
   *  · brew 的 eval 行留在它原来的位置。brew shellenv 是 PATH 前置形态，谁后执行谁排最前：
   *    只有调用方显式指定落位时才挪（打开优先开关 = 1，挪到块内容的最后 = brew 最优先）
   *  · 这次新加进来的 PATH 行（块里原来没有 PATH 行）落在 eval 行之前（优先开关开）或之后；
   *    首次写入的 eval 行同样按调用方指定的落位放在块内容的最前或最后
   */
  private static writeBlockWithBody(items: BlockItem[], extraIn: string[], extraIsNew: boolean,
    restLines: string[], blockPos: number, priority: number, explicit: boolean, eolFrom: string[] = []): boolean {
    // 所有目录段（算 LD_LIBRARY_PATH 用）
    const allDirs: string[] = [];
    for (const it of items) {
      if (it.kind === 'path') {
        for (const d of it.dirs) { allDirs.push(d); }
      }
    }
    // 构建 LD_LIBRARY_PATH（有 lib 目录的段）
    const libDirs: string[] = [];
    for (const d of allDirs) {
      const libPath = d.replace(/\/bin$/, LIB_SUFFIX);
      const fullLib = `${HOME}/${libPath}`;
      if (DevEnvPaths.dirExists(fullLib)) {
        libDirs.push(`$HOME/${libPath}`);
      }
    }
    let libLine = '';
    if (libDirs.length > 0) {
      libLine = `export LD_LIBRARY_PATH=${libDirs.join(':')}\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}`;
    }

    // 一个目录段都没有时不写 PATH 行（否则会写出 `export PATH=$PATH`：只装过 PATH 行不可重建的工具——
    // go / rust / BiShengJDK / commandline-tools——卸载后块里就留下这么一行噪音）
    const pathText = (dirs: string[]): string => dirs.length > 0
      ? `export PATH=${dirs.map((d: string): string => `$HOME/${d}`).join(':')}:$PATH` : '';

    // 块里原来就有的 eval 行（调用方这次新传入的不算——它在 extraIn 的那几项里）
    let evalAt: number = -1;
    for (let i = 0; i < items.length; i++) {
      if (isBrewEvalLine(items[i].text) && !(extraIsNew && i < extraIn.length)) { evalAt = i; }
    }
    // 这次新加进来的 PATH 行：块里原来没有 PATH 行时另起一行，位置按开关（eval 行之前 = brew 优先）
    const freshAt: number = items.findIndex((it: BlockItem): boolean => it.fresh);
    if (freshAt >= 0) {
      const added: BlockItem[] = items.splice(freshAt, 1);
      if (evalAt > freshAt) { evalAt--; }
      let at: number = 0;
      if (evalAt >= 0) { at = priority === 1 ? evalAt : evalAt + 1; }
      items.splice(at, 0, added[0]);
    }
    // LD 行的占位：块里原来没有、现在有 lib 目录时，放在第一条 PATH 行之后
    if (libLine !== '' && items.findIndex((it: BlockItem): boolean => it.kind === 'lib') < 0) {
      const firstPath: number = items.findIndex((it: BlockItem): boolean => it.kind === 'path' && it.dirs.length > 0);
      const libItem: BlockItem = new BlockItem();
      libItem.kind = 'lib';
      items.splice(firstPath >= 0 ? firstPath + 1 : 0, 0, libItem);
    }
    if (evalAt >= 0 && explicit) {
      // 显式指定落位：挪到块内容的最前（0）或最后（1）
      const ev: BlockItem[] = items.splice(evalAt, 1);
      items.splice(priority === 1 ? items.length : 0, 0, ev[0]);
    } else if (extraIsNew) {
      // 这次新写入的 eval 行：按调用方指定的落位放在块内容的最前或最后
      const newAt: number = items.findIndex((it: BlockItem): boolean => isBrewEvalLine(it.text));
      if (newAt >= 0) {
        const ev: BlockItem[] = items.splice(newAt, 1);
        items.splice(priority === 1 ? items.length : 0, 0, ev[0]);
      }
    }
    const body: string[] = [];
    let libDone: boolean = false;
    for (const it of items) {
      if (it.kind === 'path') {
        const t: string = pathText(it.dirs);
        if (t !== '') { body.push(t); }
      } else if (it.kind === 'lib') {
        if (!libDone && libLine !== '') { body.push(libLine); }
        libDone = true;
      } else {
        body.push(it.text);
      }
    }
    const blockLines: string[] = [BLOCK_START, ...body, BLOCK_END];
    // 行尾的换行跟随原文件：CRLF 文件里重建出来的块各行也带 \r。不带的话，拨一次 brew 优先
    // 开关，托管块里的行就全成了 LF，和文件里其余的行不一致。
    // 块外没有非空行时（文件里只有托管块）按原文件的行判断：这种情况一律写成 LF 的话，
    // 拨一次 brew 优先开关，CRLF 文件里的托管块就变成了 LF
    const hasOutside: boolean = restLines.some((l: string) => l !== '');
    const eolLines: string[] = hasOutside ? restLines : eolFrom;
    let crlfLines: number = 0;
    let lfLines: number = 0;
    for (const l of eolLines) {
      if (l === '') { continue; }
      if (l.endsWith('\r')) { crlfLines++; } else { lfLines++; }
    }
    const cr: string = crlfLines > 0 && crlfLines >= lfLines ? '\r' : '';
    const block: string[] = blockLines.map((l: string) => l.endsWith('\r') ? l : l + cr);
    if (blockPos >= 0) {
      // 原位重写：块前/块后的行（含空行）原样保留，只换掉块本身
      const out: string[] = restLines.slice(0, blockPos)
        .concat(block, restLines.slice(blockPos));
      return DevEnvPaths.writeFile(ZSHRC, out.join('\n'));
    }
    // 文件里没有块（首次写入）：追加到文件尾，与前面内容空一行；用户文件里的空行原样保留
    const rest: string[] = [...restLines];
    while (rest.length > 0 && rest[rest.length - 1].trim() === '') { rest.pop(); }
    const body0: string = rest.join('\n');
    // 原文件最后一行后面没有换行（CRLF 文件里它也就没有 \r）：接上块之前先给它补齐
    const openEnd: boolean = restLines.length > 0 && restLines[restLines.length - 1] !== '';
    const joined: string = cr !== '' && openEnd && !body0.endsWith('\r') ? body0 + '\r' : body0;
    return DevEnvPaths.writeFile(ZSHRC, joined.trim() !== '' ? `${joined}\n${cr}\n${block.join('\n')}\n`
      : `${block.join('\n')}\n`);
  }

  // ─── 便捷操作 ─────────────────────────────────────────────

  /** stripPathLine：从块中剔除指定目录（卸载用）。dirToRemove 可以是目录段，也可以是
   *  工具名（卸载流程传的是名字）。返回是否写成功——块没清理成时调用方不能仍按
   *  "已清理"回执 */
  static stripPathLine(dirToRemove: string): boolean {
    return DevEnvPaths.rewriteEnvBlock([], [dirToRemove]);
  }

  /** 卸载收尾（最后一个版本已删）：把该工具安装配方写进托管块的行从块里摘掉——与安装时的
   *  合并（replaceMarkedBlock）互为逆操作。段机制只摘得到 PATH 行里的 DevBox 目录段；
   *  值型行（GOROOT / GOPATH / JAVA_HOME…）和引用变量的 PATH 行（$GOPATH/bin）会留在
   *  文件里指向已删除的目录。
   *  · 只摘托管块内、与配方行**逐字相同**的行（用户改写过的变体不动）
   *  · shared 里的行不动：其他仍装着的工具的配方也会写它（如 curl / git / node 共有的
   *    SSL_CERT_DIR）——卸一个不能伤另一个
   *  · 全段都是 DevBox 目录的 PATH / LD 行不在这里摘：它们已并入段机制重建的那一行，
   *    按段剔除才不会连带摘掉 $HOME/usr/local/bin 这个全局 bin 目录
   *  @returns 是否完成（文件无需改动也算；读不出/写失败 → false，文件未动） */
  static stripRecipeLines(own: string[], shared: string[] = []): boolean {
    const ok: boolean | null = DevEnvPaths.withLock<boolean>((): boolean => DevEnvPaths.stripRecipeLinesLocked(own, shared));
    return ok !== null && ok;
  }

  private static stripRecipeLinesLocked(own: string[], shared: string[] = []): boolean {
    const drop: Set<string> = new Set();
    for (const l of own) {
      const t: string = l.trim();
      if (t === '' || isBrewEvalLine(t) || shared.indexOf(t) >= 0) { continue; }
      if (t.indexOf('export PATH=') === 0 && DevEnvPaths.isRebuildableListLine(t, false)) { continue; }
      if (t.indexOf('export LD_LIBRARY_PATH=') === 0 && DevEnvPaths.isRebuildableListLine(t, true)) { continue; }
      drop.add(t);
    }
    if (drop.size === 0) { return true; }
    const content: string | null = DevEnvPaths.readTextStrict(ZSHRC);
    if (content === null) { return false; }
    const lines: string[] = content.split('\n');
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    if (span.start < 0) { return true; }
    let removed: number = 0;
    const out: string[] = [];
    for (let i = 0; i < lines.length; i++) {
      if (DevEnvPaths.inBlockAt(span, i) && drop.has(lines[i].trim())) {
        removed++;
        continue;
      }
      out.push(lines[i]);
    }
    if (removed === 0) { return true; }
    try {
      DevEnvPaths.backupFile(ZSHRC);
      // 只删行：原样落盘，不顺手补结尾换行（writeFile 会补）
      return DevEnvPaths.writeFileExact(ZSHRC, out.join('\n'));
    } catch (e) {
      return false;
    }
  }

  /** 读取当前块内所有目录（探测用，不修改） */
  static currentDirs(): string[] {
    return DevEnvPaths.currentDirsFrom(DevEnvPaths.readFile(ZSHRC));
  }

  /** 基于 zshrc 文本解析块内目录（批量探测场景传入一次读好的文本，避免重复 IO） */
  static currentDirsFrom(content: string): string[] {
    const dirs: Set<string> = new Set();
    const lines: string[] = content.split('\n');
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    for (let i = 0; i < lines.length; i++) {
      if (!DevEnvPaths.inBlockAt(span, i)) { continue; }
      if (lines[i].trim().indexOf('export PATH=') === 0) {
        DevEnvPaths.parsePathSegments(lines[i], dirs);
      }
    }
    return Array.from(dirs);
  }

  /** 托管块里的环境设置（PATH、LD_LIBRARY_PATH、brew 的 eval 行——DevBox 写的，以及用户在
   *  环境变量页的 PATH 顺序里排进块里的 PATH 行），按文件里的先后顺序合成一段可以直接放在
   *  命令前面执行的 shell。应用进程自己的 PATH 里没有 DevBox 装的工具目录，DevBox 运行命令前
   *  先执行这一段，命令就能像在新开的终端里一样按名字找到这些工具。
   *  只取托管块，不整份 source ~/.zshrc——块外的用户行可能依赖交互式终端。
   *  读不到文件、或块里没有内容时返回空串 */
  static managedEnvPrefix(): string {
    const text: string | null = DevEnvPaths.readTextStrict(ZSHRC);
    if (text === null) {
      return '';
    }
    const lines: string[] = text.split('\n');
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    const out: string[] = [];
    for (let i = 0; i < lines.length; i++) {
      if (!DevEnvPaths.inBlockAt(span, i)) {
        continue;
      }
      const line: string = lines[i].trim();
      if (line === '' || line.indexOf('#') === 0) {
        continue;
      }
      out.push(line);
    }
    if (out.length === 0) {
      return '';
    }
    // 整段包在 { …; } 2>/dev/null 里：这一段只为设置环境，它自己的报错不混进后面命令的输出。
    // 典型是 brew 本体不在时的 eval 行（官方原文 eval "$(…/brew shellenv)"）：命令替换里的程序找不到，
    // sh 把 "inaccessible or not found" 写到标准错误。重定向必须加在整段上——只加在 eval 行末尾时，
    // 重定向在命令替换之后才生效，报错照样输出：读输出的调用方分不清它和
    // 命令的输出，MCP 的 brew_list 因此把"本体不在"报成"已装"
    return `{\n${out.join('\n')}\n} 2>/dev/null\n`;
  }

  /** 托管块范围——所有"这行在不在块里"的判定共用这一个口径（读写两侧同源，否则
   *  重写时圈进块里的行和读侧认的块内行对不上）。
   *  · 已闭合：**其后首个** END 与**该 END 之前最后一个** START（之间 = 块内行）。END 取
   *    "其后首个"而不是最后一个：块之后多出的一条尾标记（用户复制粘贴、手改残留）否则
   *    会把块与它之间的用户行全圈成块内行——stripBrewEnv 会把其中用户自己写的 eval 行
   *    当 DevBox 的摘掉；START 之前孤立的尾标记不算数。START 之前
   *    多出一条游离的起始标记时同理，不能按"首个 START"圈。
   *  · 未闭合（有 START、其后没有 END——用户手删了结束标记，或旧版直写时文件被截短）：
   *    START 之后**连续**的受管形态行（isBlockBodyLine：官方 eval 行、旧 brew 静态行、
   *    DevBox 落的 JAVA_HOME、裸值 PATH/LD 行）算块内，遇到第一行别的内容为止。按
   *    "缺结束标记 = 没有块内行"处理的话，DevBox 自己写在里面的 eval 行/HOMEBREW_* 行会永久
   *    留在块外：残留统计恒为 0、得不到清理，块外 eval 行还把注册态误判成"用户自行配置"。
   *    用户行只要不像受管行（带引号、注释、空行、其他命令）就不被认领。任何一次重写
   *    都会把块补上结束标记（自愈） */
  private static blockSpan(lines: string[]): BlockSpan {
    const span: BlockSpan = { start: -1, end: -1, closed: false };
    let firstStart: number = -1;
    for (let i = 0; i < lines.length; i++) {
      if (BLOCK_START_RE.test(lines[i].trim())) {
        firstStart = i;
        break;
      }
    }
    if (firstStart < 0) {
      return span;
    }
    let end: number = -1;
    for (let i = firstStart + 1; i < lines.length; i++) {
      if (BLOCK_END_RE.test(lines[i].trim())) {
        end = i;
        break;
      }
    }
    if (end >= 0) {
      // 起点取"该 END 之前最后一个 START"：START 之前若多出一条游离的起始标记（复制
      // 粘贴/手改残留），按首个 START 算会把两条标记之间的用户行（alias、用户自己的
      // brew eval 行…）全圈进块里——重写时挪进块、卸载 brew 时被当成 DevBox 的摘掉。
      // 游离的那条在块外，重写时按协议记号清掉
      span.start = firstStart;
      for (let i = firstStart; i < end; i++) {
        if (BLOCK_START_RE.test(lines[i].trim())) {
          span.start = i;
        }
      }
      span.end = end;
      span.closed = true;
      return span;
    }
    span.start = firstStart;
    span.end = firstStart + 1;
    for (let i = firstStart + 1; i < lines.length; i++) {
      if (!isBlockBodyLine(lines[i].trim())) { break; }
      span.end = i + 1;
    }
    return span;
  }

  /** 行 i 是否在托管块内（标记行本身不算） */
  private static inBlockAt(span: BlockSpan, i: number): boolean {
    return span.start >= 0 && i > span.start && i < span.end;
  }

  /** 文件里是否有缺结束标记的托管块（自愈触发条件之一：进 brew 页/经 MCP 带参调开关
   *  即补上结束标记） */
  static hasUnclosedBlock(): boolean {
    const span: BlockSpan = DevEnvPaths.blockSpan(DevEnvPaths.readFile(ZSHRC).split('\n'));
    return span.start >= 0 && !span.closed;
  }

  /** 托管块范围（供环境变量页标记"原样透传"的行——与写块侧同一口径）。
   *  返回 [start, end, closed]：块内行 = start < i < end；无块 = [-1, -1, false] */
  static managedBlockRange(lines: string[]): number[] {
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    return [span.start, span.end, span.closed ? 1 : 0];
  }

  /** 托管块结束标记的原文。环境变量页把 ~/.zshrc 的托管块复制到别的配置文件时，源文件里的块
   *  缺结束标记的话，复制过去的那一块按闭合的写 */
  static managedBlockEndMark(): string {
    return BLOCK_END;
  }

  /** 官方 brew eval 行的识别（环境变量页的 PATH 顺序模型用）：与写块、卸载、注册态判定
   *  共用上面同一个逐字比对，那一行的文本不在别处复制 */
  static isBrewEvalLine(line: string): boolean {
    return isBrewEvalLine(line);
  }

  /** 块范围扫描（首个托管块，且块内有 brew 环境——eval 行或未迁移的旧 brew PATH 段；
   *  没有 → 空范围。只给 brewPriorityFromLines 用：块里没有 brew 环境时开关的落位判不出） */
  private static blockRange(lines: string[]): BlockSpan {
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    if (span.start < 0) {
      return { start: -1, end: -1, closed: false };
    }
    let hasBrewEnv = false;
    for (let i = span.start + 1; i < span.end; i++) {
      const t = lines[i].trim();
      // brew 的 PATH 段由块内 eval 行提供（不在 PATH 行里）——按 eval 行判在场；
      // 未迁移的存量块（块内还是旧 .harmonybrew PATH 段）同样算在场
      if (isBrewEvalLine(lines[i]) ||
        (t.indexOf('export PATH=') === 0 && t.indexOf('.harmonybrew/') >= 0)) {
        hasBrewEnv = true;
      }
    }
    if (!hasBrewEnv) {
      return { start: -1, end: -1, closed: false };
    }
    return span;
  }

  // ─── current 符号链接管理（R3） ───────────────────────────

  /** block_id 是否指 DevBox 自己的托管块（`ohpcd devenv`，或旧标记 `devbox`）——
   *  replaceMarkedBlock 据此决定合并还是整块替换，安装失败回滚据此决定要不要摘行 */
  static isManagedBlockId(blockId: string): boolean {
    return /^(ohpcd\s+devenv|devbox)$/.test(blockId.trim());
  }

  /** 配方托管块（`# >>> <block_id> >>>` … `# <<< <block_id> <<<`）的内容写入，纯函数。
   *  安装执行器 actShellRc 与切换版本 DevEnvSwitch.writeBlock 共用（两处各写一份的话，
   *  逻辑相同、缺陷也相同）。
   *  · 目标是 DevBox 自己的托管块（见 isManagedBlockId）→ **合并**，不整块替换：
   *    线上全部配方用的都是这个 block_id（协议模板即如此），整块替换等于"装一个工具，抹掉
   *    之前所有工具写进块里的环境行"——先装的 BiShengJDK 的 JAVA_HOME、python 的
   *    LD_LIBRARY_PATH 都会没，brew 的 eval 行也一起消失（注册态从 managed 变 none，新开终端
   *    找不到 brew）。合并 = 配方新行逐条并入（块里已有同内容的行不重复写——重复安装幂等），
   *    块内其余行保留在原位；brew eval 行留在它原来的位置（不按开关挪动；块里本来没有就不写）
   *  · 其他 block_id（配方自带的独立块，归该配方独占）→ 整块替换（协议原语义）
   *  · 块定位与读写两侧同源（blockSpan 的规则）：已闭合 = 其后首个 END 与该 END 之前最后一个
   *    START——游离的起始标记不把其间的用户行圈进块；缺结束标记 = START 之后连续的
   *    受管形态行（首行是 eval 行的未闭合块不能当成块外，否则 eval 行会落到新块外面，
   *    注册态被永久误判成"用户自行配置"）。块外多余的同类标记按协议记号清掉
   *  · 文件里没有块 → 末尾追加（与原内容空一行）
   *  文件原本以换行收尾的，结果仍以单个换行收尾（否则原位重写每多一次就多一个空行） */
  /** 文件是否以 CRLF 换行：按多数行判断（只看非空行），没有可判断的行按 LF */
  private static isCrlfLines(lines: string[]): boolean {
    let crlfLines: number = 0;
    let lfLines: number = 0;
    for (const l of lines) {
      if (l === '') { continue; }
      if (l.endsWith('\r')) { crlfLines++; } else { lfLines++; }
    }
    return crlfLines > 0 && crlfLines >= lfLines;
  }

  /** 新写出去的行跟随原文件的换行（CRLF 文件里带 \r）；已经带 \r 的行原样返回 */
  private static withEol(l: string, cr: string): string {
    return l.endsWith('\r') ? l : l + cr;
  }

  static replaceMarkedBlock(content: string, blockId: string, lines: string[]): string {
    // 托管块（协议规定的块名）统一写协议里的标记；其他名字的块按传入的名字生成标记
    const managed: boolean = DevEnvPaths.isManagedBlockId(blockId);
    const begin: string = managed ? BLOCK_START : `# >>> ${blockId} >>>`;
    const end: string = managed ? BLOCK_END : `# <<< ${blockId} <<<`;
    const src: string[] = content.split('\n');
    if (src.length > 0 && src[src.length - 1] === '') {
      src.pop();
    }
    // 写出的行跟随原文件的换行（CRLF 文件里新写的行也带 \r），与 rewriteEnvBlock 的写块一致
    const cr: string = DevEnvPaths.isCrlfLines(src) ? '\r' : '';
    if (managed) {
      return DevEnvPaths.mergeManagedBlock(src, begin, end, lines, cr);
    }
    let start: number = -1;
    let endAt: number = -1;
    for (let i = 0; i < src.length; i++) {
      const t: string = src[i].trim();
      if (start < 0) {
        if (t === begin) { start = i; }
      } else if (t === end) {
        endAt = i;
        break;
      }
    }
    const block: string[] = [begin].concat(lines, [end]).map((l: string): string => DevEnvPaths.withEol(l, cr));
    // 块外多余的同类标记（复制粘贴/手改残留）不保留
    const keep = (l: string): boolean => l.trim() !== begin && l.trim() !== end;
    let out: string[] = [];
    if (start < 0) {
      out = out.concat(src.filter(keep));
      if (out.length > 0 && out[out.length - 1].trim() !== '') { out.push(cr); }
      out = out.concat(block);
    } else if (endAt >= 0) {
      // 起点取该 END 之前最后一个同名 START（与托管块同规则：游离的起始标记不圈用户行）
      for (let i = start; i < endAt; i++) {
        if (src[i].trim() === begin) { start = i; }
      }
      out = out.concat(src.slice(0, start).filter(keep), block, src.slice(endAt + 1).filter(keep));
    } else {
      // 缺结束标记：起始标记换成新块，其后**连续的 export 行**（旧块体）一并换掉，再往后的行
      // 全部保留——跳过文件余下部分会把块后用户写的 alias 等行静默丢弃
      out = out.concat(src.slice(0, start).filter(keep), block);
      let i: number = start + 1;
      while (i < src.length && src[i].trim().indexOf('export ') === 0) { i++; }
      out = out.concat(src.slice(i).filter(keep));
    }
    return out.join('\n') + cr + '\n';
  }

  /** replaceMarkedBlock 的托管块分支（语义见该方法注释）。src = 去掉结尾空元素后的行数组；
   *  cr = 原文件的换行（CRLF 文件为 '\r'，LF 文件为空串）；
   *  返回整份文件内容（以单个换行收尾） */
  private static mergeManagedBlock(src: string[], begin: string, end: string, lines: string[], cr: string): string {
    const span: BlockSpan = DevEnvPaths.blockSpan(src);
    const oldBody: string[] = [];
    let hadEval: boolean = false;
    if (span.start >= 0) {
      for (let i = span.start + 1; i < span.end; i++) {
        // brew eval 行留在它原来的位置（不取出来按开关放到最前或最后）：用户在环境变量页把它
        // 挪到了哪，安装工具后还在哪
        if (isBrewEvalLine(src[i])) { hadEval = true; }
        oldBody.push(src[i]);
      }
    }
    // 旧块里的行保留在原位（先后关系不变——多行 PATH 的优先序取决于执行顺序），配方新行
    // 逐条接到后面；块里已有同内容的行不重复写（重复安装幂等）
    const present: Set<string> = new Set();
    for (const l of oldBody) { present.add(l.trim()); }
    const body: string[] = [...oldBody];
    // 配方的新行接到块内容的末尾；eval 行排在块内容最后时（brew 优先）接在它前面——新装的工具
    // 目录不排到 Homebrew 前面
    let at: number = hadEval && body.length > 0 && isBrewEvalLine(body[body.length - 1]) ? body.length - 1 : body.length;
    for (const l of lines) {
      const t: string = l.trim();
      // 配方不该写托管块标记（头尾由本函数自带）和 brew eval 行（它的位置由开关决定）
      if (t === '' || BLOCK_START_RE.test(t) || BLOCK_END_RE.test(t) || isBrewEvalLine(l)) { continue; }
      if (present.has(t)) { continue; }
      // 配方 PATH 行再按目录段判一遍：块内的 PATH 行被重写过（拨开关、卸载别的工具）之后
      // 段的排序会变，逐字比对认不出它，同一个包的目录段会被再写一行
      present.add(t);
      if (DevEnvPaths.pathSegmentsCovered(l, oldBody)) { continue; }
      body.splice(at, 0, DevEnvPaths.withEol(l, cr));
      at++;
    }
    const block: string[] = [begin].concat(body, [end]).map((l: string): string => DevEnvPaths.withEol(l, cr));
    let out: string[] = [];
    if (span.start < 0) {
      out = out.concat(src);
      if (out.length > 0 && out[out.length - 1].trim() !== '') { out.push(cr); }
      out = out.concat(block);
      return out.join('\n') + cr + '\n';
    }
    // 原位替换：块前/块后的行原样保留；块外游离的同类标记（复制粘贴/手改残留）按协议记号清掉
    for (let i = 0; i < span.start; i++) {
      const t: string = src[i].trim();
      if (!BLOCK_START_RE.test(t) && !BLOCK_END_RE.test(t)) { out.push(src[i]); }
    }
    out = out.concat(block);
    for (let i = span.end; i < src.length; i++) {
      if (span.closed && i === span.end) { continue; }
      const t: string = src[i].trim();
      if (!BLOCK_START_RE.test(t) && !BLOCK_END_RE.test(t)) { out.push(src[i]); }
    }
    return out.join('\n') + cr + '\n';
  }

  /** 配方 PATH 行是否已经在块里（不看段的先后与合并形态）。块内的 PATH 行被重写过（拨开关、
   *  卸载别的工具）之后同一个包的行可能换了排序，逐字比对会把它当成新行再写一遍。
   *  新行的每个目录段都已出现在块内某一条可重建 PATH 行里 → 算已有：这类行的各段都是 DevBox
   *  目录，卸载时按段摘（stripPathLine 只摘本工具的目录段），所以被并入的行不会随别的包
   *  卸载而丢段——只认"段集合完全相同"时，只写 usr/local/bin 的几十个包每次都会多出一行
   *  重复的 PATH 行。两行都须是不带引号、各段都是 DevBox 目录的可重建行 */
  private static pathSegmentsCovered(line: string, body: string[]): boolean {
    const t: string = line.trim();
    if (t.indexOf('export PATH=') !== 0 || !DevEnvPaths.isRebuildableListLine(t, false)) { return false; }
    const want: Set<string> = new Set();
    DevEnvPaths.parsePathSegments(line, want);
    if (want.size === 0) { return false; }
    for (const b of body) {
      const bt: string = b.trim();
      if (bt.indexOf('export PATH=') !== 0 || !DevEnvPaths.isRebuildableListLine(bt, false)) { continue; }
      const have: Set<string> = new Set();
      DevEnvPaths.parsePathSegments(b, have);
      let all: boolean = true;
      for (const s of want) {
        if (!have.has(s)) { all = false; break; }
      }
      if (all) { return true; }
    }
    return false;
  }

  /**
   * brew 环境注册（不解析不缓存 brew 值）。
   * 托管块内只放一行 eval（BREW_EVAL_LINE），值由 brew shellenv 每次开
   * shell 现算；PATH 与 HOMEBREW 系列、MANPATH、INFOPATH 全部由该行提供。
   *
   * 同时承担存量迁移（已发布版本写的是静态姿势）：块内静态 HOMEBREW 系列
   * 与 MANPATH/INFOPATH 行 + .harmonybrew PATH 段 → 一律先清再写
   * eval 行。对已是 eval 姿势的用户，清理步骤全部空操作，幂等。
   * 迁移只在 brew 已装时调用（调用方保证）——brew 已卸载的用户块内无残留。
   *
   * 返回是否完成：读不出/清理或写入失败/写完状态不自洽（回滚后）均为 false，调用方据此
   * 提示失败——清理没落盘而后续重写成功时，文件里旧静态行与 eval 行并存，不能
   * 按成功处理，否则之后每次进 brew 页都重做一遍迁移
   *
   * 不区分 brew 环境是谁注册的：托管块外的官方 eval 行（用户照官方文档
   * 自己装的 brew）同样按 DevBox 的注册处理——摘掉以后写进托管块。DevBox 只管得到托管块里
   * 的行，环境变量页的排序和「brew 优先」开关才作用得到它。块外的那一行挪进块时保持它原来
   * 的先后（原来在托管块之后 = 排在块内容的最后）
   */
  static ensureBrewShellenv(priorityIn: number = -1): boolean {
    // 读原文件、清理、写 eval 行是一串接连的写入：整体放在同一段写锁里
    const ok: boolean | null = DevEnvPaths.withLock<boolean>((): boolean => DevEnvPaths.ensureBrewShellenvLocked(priorityIn));
    return ok !== null && ok;
  }

  private static ensureBrewShellenvLocked(priorityIn: number): boolean {
    try {
      // 文件在却读不出 → 放弃（下面的"恢复原内容"会把 null 之外的任何值写回磁盘）
      const before: string | null = DevEnvPaths.readTextStrict(ZSHRC);
      if (before === null) { return false; }
      // eval 行落位：调用方显式指定（开关设置）> 块外官方 eval 行原来的位置（收进托管块时
      // 保持先后）> 摘除前文件里 eval 行的位置（文件实况优先于本进程偏好位——另一个进程
      // 拨过开关时后者是旧值）> 本进程偏好位
      let pos: number = priorityIn;
      if (pos < 0) {
        const lines0: string[] = before.split('\n');
        pos = DevEnvPaths.outsideBrewEvalPos(lines0);
        if (pos < 0) {
          pos = DevEnvPaths.brewPriorityFromLines(lines0);
        }
        if (pos < 0) { pos = DevEnvPaths.brewPathPriority ? 1 : 0; }
      }
      // 真迁移（块内有旧版静态残留）时另存一份不滚动的迁移备份——.bak-devenv 会被之后
      // 的常规重写覆盖，留不住迁移前原貌
      if (DevEnvPaths.brewLegacyResidue() > 0) {
        DevEnvPaths.backupMigration(ZSHRC);
      }
      // 迁移前原貌先落 .bak-devenv（在清理之前——清理成功而后续重写/回滚都失败时，
      // 磁盘上留下的仍是原貌而不是中间态）。先备份再置保护位：backup() 自己也看
      // 这个位，先置位的话这次备份会被它挡掉，原貌就不会落盘
      DevEnvPaths.backup(ZSHRC);
      DevEnvPaths.backupHeld = true;
      try {
        // 清旧姿势：DevBox 块内外的官方 eval 行 + 块内静态变量行 + brew PATH 段。清理没落盘
        // 就到此为止——继续写 eval 行会得到"旧静态行 + eval 行"并存的文件
        if (!DevEnvPaths.stripBrewEnv()) {
          return false;
        }
        // 写 eval 行：走 rewriteEnvBlock，透传行通道按上面定的落位（显式传位——块内的
        // eval 行刚被 stripBrewEnv 摘掉，重写时文件里已没有可参考的落位）
        const ok: boolean = DevEnvPaths.rewriteEnvBlock([], [], [BREW_EVAL_LINE], pos);
        // 回滚保护：重写失败，或写完块内没有 eval 行 / 块外仍有官方 eval 行 / 仍有旧姿势残留
        // （状态不自洽）——恢复原内容。否则可能删了旧姿势却没写上新姿势，brew 从终端消失
        if (!ok || !DevEnvPaths.blockHasBrewEval() || DevEnvPaths.outsideBrewEvalCount() > 0 ||
          DevEnvPaths.brewLegacyResidue() > 0) {
          // 原样写回（writeFileExact 不补结尾换行——回滚逐字复原）
          DevEnvPaths.writeFileExact(ZSHRC, before);
          return false;
        }
        return true;
      } finally {
        DevEnvPaths.backupHeld = false;
      }
    } catch (e) {
      console.error(`[DevEnvPaths] ensureBrewShellenv: ${e}`);
      return false;
    }
  }

  /** 托管块是否需要同步（幂等守卫的真值）：
   *  有旧姿势残留 → 要迁移；
   *  托管块外有官方 eval 行（用户自己装的 brew 环境）→ 要收进托管块；
   *  否则块内必须有 DevBox 的 eval 行，且只能有一条。
   *  块缺结束标记 → 也要走一次（重写时补上结束标记，自愈） */
  static brewEnvNeedsSync(): boolean {
    try {
      if (DevEnvPaths.brewLegacyResidue() > 0) { return true; }
      if (DevEnvPaths.outsideBrewEvalCount() > 0) { return true; }
      if (!DevEnvPaths.blockHasBrewEval()) { return true; }
      // 块内 eval 行重复（历史写入没判重留下的）：进页即去重——不然只有别的重写
      // 碰巧发生时才会顺带清掉
      if (DevEnvPaths.brewEvalLineCount() > 1) { return true; }
      return DevEnvPaths.hasUnclosedBlock();
    } catch (_) {
      return false;
    }
  }

  /** 托管块内是否有 DevBox 的 eval 行 */
  private static blockHasBrewEval(): boolean {
    const lines: string[] = DevEnvPaths.readFile(ZSHRC).split('\n');
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    for (let i = 0; i < lines.length; i++) {
      if (DevEnvPaths.inBlockAt(span, i) && isBrewEvalLine(lines[i])) { return true; }
    }
    return false;
  }

  /** brew 终端环境注册态（按 .zshrc 实况判定，不看开关值——MCP 诊断与 UI
   *  自动化的断言真值）：
   *  'managed-before'  托管块内 eval 行排在某个 PATH 行之前（文件里 Homebrew 不是最前；
   *                     它前后各有一些目录时也算这一种）
   *  'managed-after'   托管块内 eval 行排在所有 PATH 行之后（文件里 Homebrew 排在块内各目录之前）
   *  （只描述文件里的落位，不看也不代表开关：Homebrew 优先关闭时应用不挪动 eval 行，
   *    用户还可以在环境变量页里调整它的位置）
   *  'none'            托管块里没有 eval 行（块外有官方 eval 行时也算这一种：下一次同步
   *                     就把它收进托管块） */
  static brewShellenvState(): string {
    try {
      if (!DevEnvPaths.blockHasBrewEval()) { return 'none'; }
      const lines: string[] = DevEnvPaths.readFile(ZSHRC).split('\n');
      const span: BlockSpan = DevEnvPaths.blockSpan(lines);
      let evalAt: number = -1;
      let pathAfter: boolean = false;
      for (let i = 0; i < lines.length; i++) {
        if (!DevEnvPaths.inBlockAt(span, i)) { continue; }
        if (evalAt < 0 && isBrewEvalLine(lines[i])) { evalAt = i; continue; }
        if (evalAt >= 0 && lines[i].trim().indexOf('export PATH=') === 0) { pathAfter = true; }
      }
      if (evalAt < 0) { return 'none'; }
      // eval 行后面还有 PATH 行 = Homebrew 没排在块内各目录之前（它前后各有一些目录时也是）；
      // 后面没有 = 排在所有 PATH 行之后（块内一条 PATH 行都没有时同样成立）
      return pathAfter ? 'managed-before' : 'managed-after';
    } catch (_) {
      return 'none';
    }
  }

  /** 托管块内 eval 行条数（正常恒 1；0=未注册；>1=重复注册）——诊断与用例断言真值 */
  static brewEvalLineCount(): number {
    const lines: string[] = DevEnvPaths.readFile(ZSHRC).split('\n');
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    let n = 0;
    for (let i = 0; i < lines.length; i++) {
      if (DevEnvPaths.inBlockAt(span, i) && isBrewEvalLine(lines[i])) { n++; }
    }
    return n;
  }

  /** .zshrc 里出现过的 export 变量名（按文件顺序去重，最多 40 个）——只读诊断，
   *  只给名字不给值 */
  static zshrcExportNames(): string[] {
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    for (const line of DevEnvPaths.readFile(ZSHRC).split('\n')) {
      const m: RegExpMatchArray | null = line.trim().match(/^export\s+([A-Za-z_][A-Za-z0-9_]*)=/);
      if (m === null) { continue; }
      if (!seen.has(m[1])) {
        seen.add(m[1]);
        out.push(m[1]);
      }
      if (out.length >= 40) { break; }
    }
    return out;
  }

  /** 托管块内旧姿势残留行数：迁移前发布版写进块的东西——静态 HOMEBREW 前三项、
   *  MANPATH、INFOPATH 行（isLegacyBrewStaticLine 的"键 + 值"判据），以及 PATH 行里
   *  的 brew 目录段（带不带引号都算——与 stripBrewEnv 的清理范围一致，否则会
   *  出现"统计恒大于 0 却永远清不掉"的假未迁移）。存量用户装着 brew 时访问 brew
   *  页即迁移清零；恒大于 0 = 迁移没执行（诊断真值） */
  static brewLegacyResidue(): number {
    const lines: string[] = DevEnvPaths.readFile(ZSHRC).split('\n');
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    let n = 0;
    for (let i = 0; i < lines.length; i++) {
      if (!DevEnvPaths.inBlockAt(span, i)) { continue; }
      const line: string = lines[i];
      const t: string = line.trim();
      if (isLegacyBrewStaticLine(t)) {
        n++;
      } else if (t.indexOf('export PATH=') === 0 && DevEnvPaths.stripBrewPathSegments(line) !== null) {
        n++;
      }
    }
    return n;
  }

  /**
   * 从 export PATH=… 行里摘掉 brew 目录段（旧版写进 PATH 行的 $HOME/.harmonybrew/bin
   * 等）。返回摘段后的整行；没有 brew 段返回 null（调用方据此判断是否要改）。
   * - 只摘"整段就是 brew 目录"的段（isBrewPathSegment），不是"含 .harmonybrew 字样"的
   *   任意段——行尾注释里提到 .harmonybrew/ 时，按子串删段会把注释连同它前面的
   *   $PATH 一起删掉（终端会丢失系统 PATH）
   * - 行尾注释（引号外、前置空白的 #）先剥下来最后原样拼回；引号风格保留
   * - 段全部被摘掉时值回落为 $PATH：写出 `export PATH=` 会把 PATH 清空
   */
  private static stripBrewPathSegments(line: string): string | null {
    return DevEnvPaths.stripSegmentsMatching(line, (s: string): boolean => DevEnvPaths.isBrewPathSegment(s));
  }

  /** 从 `export <VAR>=…` 行里摘掉满足 drop 的目录段，其余段与值两侧的空白、引号风格、
   *  行尾注释原样保留。段全部被摘掉时值回落为 $PATH（写出 `export PATH=` 会把 PATH 清空；
   *  调用方只对 PATH 行使用）。返回摘段后的整行；没有可摘的段返回 null */
  private static stripSegmentsMatching(line: string, drop: (seg: string) => boolean): string | null {
    const eq: number = line.indexOf('=');
    if (eq < 0) { return null; }
    const head: string = line.substring(0, eq + 1);
    let v: string = line.substring(eq + 1);
    let tail: string = '';
    // 行尾注释（引号外、前置空白的 #）切点按 shell 规则识别转义（commentCutIndex）
    const cut: number = DevEnvPaths.commentCutIndex(v);
    if (cut >= 0) {
      tail = v.substring(cut);
      v = v.substring(0, cut);
    }
    // 值两侧的空白、引号风格都原样保留
    const trimmedV: string = v.trim();
    const leadWs: string = v.substring(0, v.indexOf(trimmedV));
    const trailWs: string = v.substring(leadWs.length + trimmedV.length);
    v = trimmedV;
    let quote: string = '';
    if ((v.startsWith('"') && v.endsWith('"') && v.length >= 2) ||
      (v.startsWith("'") && v.endsWith("'") && v.length >= 2)) {
      quote = v.charAt(0);
      v = v.substring(1, v.length - 1);
    }
    const segs: string[] = v.split(':');
    const kept: string[] = [];
    for (const s of segs) {
      if (!drop(s)) { kept.push(s); }
    }
    if (kept.length === segs.length) { return null; }
    let nv: string = kept.join(':');
    if (nv === '') { nv = '$PATH'; }
    if (quote !== '') { nv = quote + nv + quote; }
    return head + leadWs + nv + trailWs + tail;
  }

  /** 路径段是否为 brew 目录：$HOME/.harmonybrew/…、${HOME}/.harmonybrew/…、
   *  ~/.harmonybrew/…、/storage/Users/currentUser/.harmonybrew/…（parsePathSegments
   *  认的四种写法） */
  private static isBrewPathSegment(seg: string): boolean {
    const s: string = seg.trim().replace(/\/+$/, '');
    return /^(\$HOME|\$\{HOME\}|~|\/storage\/Users\/currentUser)\/\.harmonybrew($|\/)/.test(s);
  }

  /** 卸载/迁移：摘除 brew 环境注册（官方 eval 行 + 遗留静态变量行 + PATH 段）。
   *  不区分 eval 行是谁写进 .zshrc 的：托管块内、块外的官方 eval 行都摘（用户自己装的 brew
   *  是同一套环境；卸载 brew 之后这一行指向的程序已经不存在）。其余只动 DevBox 自己写的
   *  东西：块内按行处理（带不带引号的 PATH 行都摘 brew 段）；块外只认历史受管散行
   *  （isManagedLine：裸值形态且每一段都是 DevBox 目录的行——与 rewriteEnvBlock 的收编
   *  判据同一套），用户自己写的带引号 PATH 行、改过路径的 eval 行一律不碰；块内用户自己加的
   *  HOMEBREW_* 配置（非旧版那三项）同样保留。
   *  纯 fs 实现，与本模块其余写块路径一致；块范围按 blockSpan（缺结束标记时起始标记
   *  之后连续的受管形态行同样算块内）。
   *  返回是否完成：没有要改的行、或改动已完整落盘为 true；文件存在却读不出、写入失败
   *  为 false——调用方不能再在其结果上继续写（ensureBrewShellenv 据此中止） */
  static stripBrewEnv(): boolean {
    const ok: boolean | null = DevEnvPaths.withLock<boolean>((): boolean => DevEnvPaths.stripBrewEnvLocked());
    return ok !== null && ok;
  }

  private static stripBrewEnvLocked(): boolean {
    try {
      const content: string | null = DevEnvPaths.readTextStrict(ZSHRC);
      if (content === null) { return false; }
      if (content === '') { return true; }
      const lines: string[] = content.split('\n');
      const span: BlockSpan = DevEnvPaths.blockSpan(lines);
      const out: string[] = [];
      let changed: boolean = false;
      for (let i = 0; i < lines.length; i++) {
        const line: string = lines[i];
        const inBlock: boolean = DevEnvPaths.inBlockAt(span, i);
        const t: string = line.trim();
        if (isBrewEvalLine(line)) { changed = true; continue; }
        if (inBlock && isLegacyBrewStaticLine(t)) { changed = true; continue; }
        if (t.indexOf('export PATH=') === 0 && (inBlock || DevEnvPaths.isManagedLine(line))) {
          // 旧版写进 PATH 行的 brew 段：就地删段。不走 rewriteEnvBlock/stripPathLine——
          // 那会整块重写（带引号的用户主权行也会被收编吞掉）
          const stripped: string | null = DevEnvPaths.stripBrewPathSegments(line);
          if (stripped !== null) {
            changed = true;
            // 块内 PATH 行必须保留（块的锚行）；块外散行只剩 $PATH 则整行摘掉
            if (inBlock || stripped.substring(stripped.indexOf('=') + 1).trim() !== '$PATH') {
              out.push(stripped);
            }
            continue;
          }
        }
        out.push(line);
      }
      if (changed) {
        // 单独调用（卸载 brew）时同样先备份；由 ensureBrewShellenv 调用时保护位已置，不重复
        DevEnvPaths.backup(ZSHRC);
        return DevEnvPaths.writeFile(ZSHRC, out.join('\n'));
      }
      return true;
    } catch (e) {
      console.error(`[DevEnvPaths] stripBrewEnv: ${e}`);
      return false;
    }
  }

  /** brew 是否装在 DevBox 的安装位置（~/.harmonybrew/bin/brew）。只查文件在不在，不起进程 */
  static brewBinaryPresent(): boolean {
    try {
      return fs.accessSync(`${HOME}/.harmonybrew/bin/brew`);
    } catch (_) {
      return false;
    }
  }

  /** 托管块外、与官方命令逐字相同的 brew eval 行有几条 */
  static outsideBrewEvalCount(): number {
    const lines: string[] = DevEnvPaths.readFile(ZSHRC).split('\n');
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    let n: number = 0;
    for (let i = 0; i < lines.length; i++) {
      if (isBrewEvalLine(lines[i]) && !DevEnvPaths.inBlockAt(span, i)) { n++; }
    }
    return n;
  }

  /** 托管块外的官方 eval 行相对托管块的位置：0 = 在托管块之前，1 = 在托管块之后；
   *  没有块外的官方 eval 行、或者文件里还没有托管块时返回 -1 */
  private static outsideBrewEvalPos(lines: string[]): number {
    const span: BlockSpan = DevEnvPaths.blockSpan(lines);
    if (span.start < 0) { return -1; }
    for (let i = 0; i < lines.length; i++) {
      if (!isBrewEvalLine(lines[i]) || DevEnvPaths.inBlockAt(span, i)) { continue; }
      return i > span.end ? 1 : 0;
    }
    return -1;
  }

  /** 把 brew 环境纳入管理：brew 装在安装位置时，托管块外的官方 eval 行收进托管块，块里没有
   *  eval 行的补上一条。top = true 时 eval 行排在托管块内容的最后（Homebrew 优先）。
   *  没有需要改的、或者 brew 没装时返回 true（不改文件）；读写失败返回 false，文件保持原样 */
  static adoptBrewShellenv(top: boolean): boolean {
    if (!DevEnvPaths.brewBinaryPresent()) { return true; }
    if (DevEnvPaths.outsideBrewEvalCount() === 0 && DevEnvPaths.blockHasBrewEval()) { return true; }
    return DevEnvPaths.ensureBrewShellenv(top ? 1 : -1);
  }

  /** 创建/更新 current 相对符号链接 */
  static updateCurrentLink(toolName: string, version: string): boolean {
    const linkPath = `${HOME}/usr/local/${toolName}/current`;
    const target = version; // 相对链接（红线 #1：不用绝对路径）
    try {
      // 清旧节点（三形态兼容）：软链/文件 → unlink；实体目录（历史 cp 降级残留）→ rmdir 递归
      try {
        fs.unlinkSync(linkPath);
      } catch (_) {
      }
      try {
        execSync(`rm -rf '${linkPath}' 2>/dev/null`);
      } catch (_) {
      }
      // 主通道：file 服务（fs.symlinkSync）——可在 FUSE 用户卷建链；
      // shell ln 在该卷被拒（PolarisTerm 靠 CUSTOM_SANDBOX ACL，我们待 AGC 审批）
      fs.symlinkSync(target, linkPath);
      // fs 无 readLink API，保留 shell readlink
      const back: string = execSync(`readlink '${linkPath}' 2>/dev/null`) ?? '';
      if (back.trim() === target) {
        // 协议：活跃版本仅由 current 链接表达——清理历史注册表残留（不保留第二份记录）
        try { fs.unlinkSync(`${HOME}/usr/local/${toolName}/.devbox/${toolName}-registry.json`); } catch (_) {
        }
        return true;
      }
      console.error(`[DevEnvPaths] current 校验不符: ${back}`);
      return false;
    } catch (e) {
      console.error(`[DevEnvPaths] updateCurrentLink ${toolName} -> ${version}: ${e}`);
      return false;
    }
  }


  /** 删除 current 链接 */
  static removeCurrentLink(toolName: string): void {
    const linkPath = `${HOME}/usr/local/${toolName}/current`;
    try {
      try {
        fs.unlinkSync(linkPath);
      } catch (_) {
      }
      try {
        execSync(`rm -rf '${linkPath}' 2>/dev/null`);
      } catch (_) {
      }
      try { fs.unlinkSync(`${HOME}/usr/local/${toolName}/.devbox/${toolName}-registry.json`); } catch (_) {
      }
    } catch (_) {
    }
  }

  /** 读取 current 指向的版本（空串 = 无 current） */
  static readCurrentVersion(toolName: string): string {
    const linkPath = `${HOME}/usr/local/${toolName}/current`;
    try {
      // fs 无 readLink API，保留 shell
      return (execSync(`readlink '${linkPath}' 2>/dev/null || echo ''`) ?? '').trim();
    } catch (_) {
    }
    return '';
  }

  /** current 链接存在且指向的版本目录真实存在（= 已有有效活跃版本） */
  static hasValidCurrent(toolName: string): boolean {
    const ver: string = DevEnvPaths.readCurrentVersion(toolName);
    if (ver === '') { return false; }
    try {
      return fs.accessSync(`${HOME}/usr/local/${toolName}/${ver}`);
    } catch (_) {
      return false;
    }
  }
}
