/**
 * EnvFileModel —— shell 启动文件（~/.zshrc 等）的纯逻辑模型：解析、PATH 生效顺序、
 * PATH 排序写回、变量交换位置、引号规则。
 * 只做"文本进、文本出"：不碰文件系统、不碰界面（读写磁盘、弹窗在环境变量页）。
 *
 * PATH 的生效顺序（越靠前越优先）按 shell 语义从文件里的行推出来：
 *   · 每一行 `export PATH=a:b:$PATH` 都是把它里面的目录前置到当时的 PATH 之前；
 *   · 文件自上而下执行，后执行的行优先级更高——生效顺序是行的倒序，
 *     同一行里左边的目录优先于右边的；
 *   · brew 的 eval 行（brew shellenv 是前置形态）等价于一次前置，在列表里是固定的
 *     一行（值不可改），用户目录可以排到它前面或后面；
 *   · 列表最后固定一行 `$PATH`（打开终端时原有的部分）。
 * 固定条目（Homebrew、DevBox 工具目录、不参与排序的复杂 PATH 行）把文件分成若干
 * "分区"：用户目录排在哪两个固定条目之间，取决于它的 PATH 行在文件里的位置。
 * 排序 = 在分区之间挪目录；写回时只改写内容变了的 PATH 行，其余行逐字不变。
 */
import { DevEnvPaths } from './DevEnvPaths';

/** PATH 目录段的普通写法：没有空白、引号、反斜杠、$、反引号、括号、; | < >（$HOME / ${HOME} 先摘掉再比对） */
const PLAIN_ENTRY_RE = /^[^\s"'\\$`();|<>]*$/;

/** 原始文件中的一行（解析快照：没改动过的行写回时逐字输出） */
export class FileLine {
  text: string = '';
  lineNum: number = 0;
  isExport: boolean = false;       // DevBox 能解析、能改写的一行定义：`export NAME=值[ 行尾注释]`
  exportName: string = '';
  exportValue: string = '';
  exportComment: string = '';   // 行内注释（引号外 " #..." 段：显示/编辑剥离，保存拼回——不进值也不丢）
  exportQuote: string = '';     // 原行值外层的引号（' 或 "，裸值为空）——写回时保持字面量/展开语义用
  exportGap: string = '';       // 值与行尾注释之间的原始空白，或值后面单独的分号（改写这一行时原样拼回，不归一成一个空格）
  inManagedBlock: boolean = false;  // DevBox 托管块内（含两条标记行——保存时原样透传）
  /** 上一行的引号 / 反斜杠续行 / 命令替换到这一行还没结束：这一行不是独立的一条命令，不按定义解析 */
  continuation: boolean = false;
  spansFrom: number = -1;       // 续行：它所属的那一条命令的首行下标
  /** DevBox 不解析、只读展示的定义（lockKind 非空时 isExport 为 false） */
  lockedNames: string[] = [];   // 这一行（跨行定义时含它的续行）定义的变量
  nameExports: string[] = [];  // 这一条 export 语句里只导出名字、不赋值的变量（`export JAVA_HOME PATH=…` 的 JAVA_HOME）：不是定义，
                                // 但变量从此导出（见 markUncertainBare）
  lockKind: string = '';        // 'multi' 一行定义了多个变量 | 'complex' 赋值后面还有别的命令 | 'spans' 值跨了多行
                                // | 'bare' 只有不带 export 的赋值：不在行首的 PATH 赋值（`true; PATH="/b"`），
                                // 和文件里用 export 导出过的变量的赋值（`export V=1` 之后再写 `V=2`）
                                // | 'ansic' 值用了 $'…' 或 $"…" 的写法（DevBox 不解码）
                                // | 'append' `export NAME+=值`：接在原来的值后面的赋值，DevBox 不单独改写这一行
                                // | 'names' export 后面先写了只导出名字、不赋值的变量，后面才是赋值（`export JAVA_HOME PATH=…`）
  lockValue: string = '';       // multi / complex：这一行第一处赋值的值（这一行执行完，第一个变量就是它）
  lockQuote: string = '';       // 上面那个值在文件里的引号（' 或 "，裸值为空）
  lockValueKnown: boolean = false;  // 执行完这一行之后第一个变量的值是否确定：值跨了多行、同一行里后面又给它赋了值时不确定
  spansLines: boolean = false;  // 跨行定义的首行
  tailOwn: boolean = false;     // 这一行上记下的第一处赋值来自接到下一行的那条语句本身（`echo hi; export \` 换行 `V=2 \`），
                                // 不是写在它前面的语句的。这条语句后面再接到管道、& 时标记要记到这一行上（见 exportTailDef）
  contTail: boolean = false;    // 这一行上 export 语句的第一处赋值已经写完整，行尾的反斜杠把后面的赋值接到了下一行
                                // （`export A=1 \` 换行 `B=2`）。记在首行上、不随语句写完而清除：读到后面的续行时
                                // 靠它知道第一处的值已经记过，不覆盖它
  skelOfs: number = 0;          // 行尾反斜杠接过来的续行：这一行的骨架在拼上前面几行之后的骨架里从哪里开始（别的行是 0）
  contKind: string = '';        // 这一行以行尾反斜杠结束、不带 export 的赋值在它上面，接上下一行以后整条语句是：
                                // 'temp' 只是那一条命令自己的环境（`PATH="/b" \` 换行 `somecmd`）| 'pipe' 写在管道里 |
                                // 'bg' 放在后台执行——这些都不改变当前终端里的值。analyzePath 据此跳过行首的 PATH 赋值
  inCompound: boolean = false;  // 写在条件 / 循环 / case / 函数 / {} 组 / () 子 shell 里：先后由这段代码决定
  afterCmd: boolean = false;    // 定义跟在同一行的别的命令后面（`[[ -d $x ]] && export PATH=…`、`time export A=1`、
                                // `fi; export A=2`）：不在行首，DevBox 不单独改写这一行，只展示
  afterCmdCond: boolean = false;  // 跟在别的命令后面的定义，前面是 && 或 ||：执行与否取决于前面的命令。
                                  // time / ! / command / builtin 后面的、用 ; 和前面的命令隔开的，每次都执行
  piped: boolean = false;         // 定义写在管道里（`… | export A=1 | …`）：管道里的命令在子 shell 里执行，
                                  // 不一定影响当前的终端。放在后台执行的（行尾一个 &）
                                  // 同样算，见 bgRun
  bgRun: boolean = false;        // piped 的这一种是放在后台执行（`export V=1 &`）：后台的命令在子 shell 里执行，
                                  // 不一定影响当前的终端
  laterDefs: LaterDef[] = [];     // DevBox 不解析的定义行里，同一行后面的 export 语句（`… fi; export V=2`）和同一条
                                  // export 语句里排在后面的变量（`export A=1 B=2` 的 B）各算一处
  compoundOpen: boolean = false;  // 条件 / 循环 / 函数等代码块的起始行
  /** 只在最后一行上有意义（parse 写入）：读到文件末尾还没有结束的结构（没有闭合的代码块、没有写完的
   *  引号 / 续行 / here-document）是从哪一行开始的；文件闭合完好为 -1。见 openTail */
  openTail: number = -1;
}

/** DevBox 不解析的定义行里的一处赋值：同一行后面的 export 语句（`if true; then export V=1; fi; export V=2` 的
 *  V=2），或者同一条 export 语句里排在后面的变量（`export A=1 B=2` 的 B）。算生效值时和能解析的定义同样对待 */
export class LaterDef {
  name: string = '';
  value: string = '';         // 去掉外层引号后的值
  quote: string = '';         // 值在文件里的引号（' 或 "，裸值为空）
  valueKnown: boolean = false;  // 值读不出来（值跨了多行、用了 $'…' / $"…" 的写法、后面接着别的内容）时为 false
  alwaysRuns: boolean = false;  // 每次打开终端都会执行、并且会影响当前的终端：这一处写在文件顶层，前面不是
                                // && / || / |，也不在管道里
  tail: string = '';            // 这一处赋值的值后面的原文（去掉行尾注释、空白和重定向）：后面接着另一处赋值的
                                // （`PATH="/b" PATH="/c"`）从它接着读下一处
  piped: boolean = false;       // 这一处写在管道里（或者所在的 { … } 组放进了管道）：不一定影响当前的终端
  bgRun: boolean = false;       // 这一处放在后台执行：不一定影响当前的终端
  tailOpen: boolean = false;    // 这一处不带 export 的赋值写在一行以行尾反斜杠结束的行上（`V=2 \` 换行 …）：读取这一行时
                                // 后面还没有内容，按"语句到这里结束"算；接上下一行以后按整条语句重新看（见 parse）
  fromExport: boolean = true;   // 这一处出自一条 export 语句。不带 export 的赋值（`export V=1` 之后再写 `V=2`）记成 false：
                                // 它不会让变量成为环境变量，只改变已经导出过的变量的值
  append: boolean = false;      // 这一处是用 += 接在原来的值后面的赋值（`V+=2`）
  exportUncertain: boolean = false;  // 不带 export 的赋值，变量只在不一定执行的 export 里导出过的（`cat /dev/null | export Q=1`
                                // 之后再写 `Q=2`、写在条件里的 export 之后再写）：它不一定是给环境变量的赋值，不算进生效值
                                // （见 markUncertainBare）
}

/** PATH 生效顺序里的一个固定条目：brew 的 eval 行 / 托管块里的 PATH 行（DevBox 工具目录）/ 不参与排序的复杂 PATH 行 */
export class PathUnit {
  kind: string = '';        // 'brew' | 'devbox' | 'locked'
  line: number = -1;        // 来源行下标
  entries: string[] = [];   // devbox：行里的各个目录；locked：整行文本；brew：空
  reset: boolean = false;   // 写在文件顶层的 PATH 定义，整个值里没有引用 $PATH：它把 PATH 整个重设，
                            // 文件里排在它前面的 PATH 行（生效顺序上排在它后面的目录）都不再生效
}

/** 两个固定条目之间的区间（分区）。分区 j 在文件里位于固定条目 j-1 之后、固定条目 j 之前 */
export class PathGap {
  index: number = 0;
  home: number[] = [];      // 分区里可参与排序的用户 PATH 行下标（文件顺序，自上而下）
  insert: number = 0;       // 分区里没有可改写的 PATH 行时，新建的行插在这个下标之前
  insideBlock: boolean = false;   // 整个分区都在托管块内部（夹在块里两条 PATH 行之间）：用户的目录可以排到这里，
                                  // 但不主动往里放（添加目录、把排在 Homebrew 之前的目录挪走都只落在块外）
  aboveBrew: boolean = false;     // 生效顺序上排在 Homebrew 之前（brew 优先开启时不可用）
  belowReset: boolean = false;    // 生效顺序上排在一个重设 PATH 的定义之后（文件里在它前面）：那里的目录不生效
  insertOpen: boolean = false;    // 新建行的落点落不出去：文件末尾还在一段没有闭合的结构里，托管块缺结束标记，
                                  // 这两种情况分区里不能新建 PATH 行
  isEnabled(): boolean {
    return !this.aboveBrew && !this.belowReset;
  }
  /** 这一分区还能不能再多放一个目录：分区里有可改写的 PATH 行时直接写进那些行（不新建行）；
   *  没有时要新建一行，落点必须落得出去 */
  canCreateLine(): boolean {
    return this.home.length > 0 || !this.insertOpen;
  }
}

/** PATH 生效顺序列表里的一行 */
export class PathRow {
  kind: string = '';        // 'user' | 'devbox' | 'brew' | 'locked' | 'base'
  entry: string = '';
  line: number = -1;        // 来源行下标（base 为 -1）
  unit: number = -1;        // 固定条目在 units 里的下标（devbox / brew / locked；用户条目和 base 为 -1）
  gap: number = -1;         // user 条目所在分区
  pos: number = -1;         // user 条目在分区里的位置（生效顺序）
  violating: boolean = false;     // brew 优先开启时排在 Homebrew 之前的用户目录
  dead: boolean = false;          // 不生效：生效顺序上排在一个重设 PATH 的定义之后
  reset: boolean = false;         // 这一行是把 PATH 整个重设的定义（没有引用 $PATH）
}

/** 一份文件快照的 PATH 结构：固定条目 + 分区 + 生效顺序列表 */
export class PathModel {
  units: PathUnit[] = [];   // 固定条目（文件顺序）
  gaps: PathGap[] = [];     // 分区 0..units.length
  rows: PathRow[] = [];     // 生效顺序（自上而下 = 优先级从高到低）
  brewLine: number = -1;    // brew eval 行下标（-1 = 本文件里没有）
  brewUnit: number = -1;    // brew 在 units 里的下标（-1 = 没有）
  blockStart: number = -1;
  blockEnd: number = -1;
  blockClosed: boolean = false;
  hasBlock: boolean = false;
  brewOn: boolean = false;
  zshFile: boolean = true;  // 这份文件按不按 zsh 的启动文件分析（小写的 path= 是不是 PATH 配置）
  brewDead: boolean = false; // Homebrew 自己不生效：文件里有一行重设 PATH 的定义排在它前面（brew 优先无从谈起，见 analyzePath）
  resetLine: number = -1;   // 生效顺序上最靠前的重设 PATH 的定义行（-1 = 没有）；它后面的目录都不生效
}

/** PATH 列表里移动一行的结果：text = 新的文件全文（不能移动时为 null），reason = 不能移动的原因 */
export class PathMoveResult {
  text: string | null = null;
  reason: string = '';
}

/** 对一份快照的改动，统一由 applyWrites 渲染成文本 */
export class LineWrites {
  rewrite: Map<number, string> = new Map<number, string>();        // 行下标 → 新文本
  remove: number[] = [];                                           // 要删除的行下标
  insertAfter: Map<number, string[]> = new Map<number, string[]>(); // 行下标 → 在这一行之后插入的行（-1 = 文件开头之前）
  isEmpty(): boolean {
    return this.rewrite.size === 0 && this.remove.length === 0 && this.insertAfter.size === 0;
  }
  addInsert(after: number, line: string): void {
    const cur: string[] | undefined = this.insertAfter.get(after);
    if (cur === undefined) {
      const one: string[] = [line];
      this.insertAfter.set(after, one);
    } else {
      cur.push(line);
    }
  }
}

/** 一个变量（同名有多处定义时给出按 shell 语义算出的生效值） */
export class VarItem {
  name: string = '';
  value: string = '';           // 生效值：只看文件顶层的定义（托管块算顶层）；没有顶层定义时是最后一处定义的值。
                                // 值里写 $VAR / ${VAR} 的地方按之前的值展开；没有前一处定义时按字面保留
  valueUnknown: boolean = false;  // 生效值算不出来：有一处定义的值跨了多行（DevBox 读不出它的值），后面引用自己的定义无法展开
  lineNums: number[] = [];      // 所有定义行下标（文件顺序；含 DevBox 不解析的定义行和它们的续行）
  managedCount: number = 0;     // 其中在托管块里的行数
  lockedCount: number = 0;      // 其中 DevBox 不解析的定义行数（一行多变量 / 值跨行 / 后面还有别的命令）
  lockReason: string = '';      // 第一处不解析的定义的原因（locked 为 true 时给界面显示）
  userCount(): number {
    return this.lineNums.length - this.managedCount;
  }
  /** 这个变量的定义 DevBox 全都不解析：只读展示，不能改值、删除、排序、同步 */
  isLocked(): boolean {
    return this.lockedCount > 0 && this.lockedCount === this.lineNums.length;
  }
}

/** 变量交换位置的结果：ok 为 false 时 reason 是不能交换的原因 */
export class MoveResult {
  ok: boolean = false;
  reason: string = '';
  writes: LineWrites = new LineWrites();
}

/** 一个变量（PATH 除外）的生效顺序里的一行：值的一段 */
export class VarRow {
  text: string = '';          // shell 读到的这一段值
  line: number = -1;          // 来源行下标；-1 = 打开终端时原有的值（`$VAR`）
  managed: boolean = false;   // DevBox 写进托管块的行
  own: boolean = false;       // 自己的定义（托管块之外的行）
  part: number = 0;           // 在这一行的值里排在引用变量自己的地方（`$VAR`）之前（0）还是之后（1）
  seg: number = 0;            // 在这一部分里是第几段（从 0 数）
}

/** 一个变量的生效顺序（PATH 除外——PATH 另有一套，含 brew 的 eval 行） */
export class VarOrder {
  rows: VarRow[] = [];        // 自上而下 = 优先级从高到低
  editable: boolean = false;  // 能不能在这里添加、删除、调整顺序
  reason: string = '';        // 不能时给界面显示的原因
}

/** 一条定义的值拆开以后的样子（见 EnvFileModel.varParts） */
class VarParts {
  front: string[] = [];   // 引用变量自己的地方（`$VAR`）之前的各段（按文件里的写法）
  back: string[] = [];    // 之后的各段
  ref: string = '';       // 引用的写法；整行没有引用时为空（把变量整个重设的写法）
  ok: boolean = true;     // 写法简单，能拆
}

/** 一行扫描的结果 */
class LineScan {
  end: string = '';        // 这一行结束时还没结束的结构：'' 无；'"' '\'' 引号；'(' 命令替换；'`' 反引号；'\\' 行尾反斜杠；'{' 没有闭合的 ${…}
  skeleton: string = '';   // 这一行里引号外、注释之前的字符（引号里的内容换成空格）——按它识别关键字
  heredoc: string = '';    // 这一行开始的 here-document 的结束标记（<<标记 / <<"标记"）
  heredocTab: boolean = false;  // 结束标记写的是 <<-：正文里的制表符不算，结束标记前面可以有制表符
  // 这一行里有 here-string 的 <<<，它后面没有词就到了行尾（`cat <<<` 换行）。<<< 在骨架里是三个空格，
  // 光看骨架认不出来，所以单独记
  herestrDangling: boolean = false;
  // 这一行里有 <<，后面的词 DevBox 不当成 here-document 的结束标记（`cat <<$`、`cat <<E"O"F`）：它其实
  // 开始了一个 here-document，只是标记里有 DevBox 不展开的写法。放在文件末尾时和缺了结束标记一样
  heredocLoose: boolean = false;
  // 这一行结束时扫描器的完整状态，下一行从这里接着扫。只传"最外层没结束的是哪一种"的话，命令替换里
  // 套着的引号跨行时层数就丢了，后面的行全被当成没写完
  stDepth: number = 0;           // 还没结束的 $(…) / (…) 的层数
  stInS: boolean = false;        // 结束时在单引号里
  stInD: boolean = false;        // 结束时在双引号里
  stInBt: boolean = false;       // 结束时在反引号里
  stAnsi: boolean = false;       // 结束时在 $'…' 里（里面的反斜杠能转义下一个字符）
  stOuterD: boolean[] = [];      // 每一层 $(…) 进入之前在不在双引号里（和 scanLine 的 outerD 同序）
  stOuterBt: boolean[] = [];     // ……在不在反引号里
  stMarks: number[] = [];        // 每一层 $(…) 开始时的深度
  stLevels: boolean[] = [];      // 每一层括号是不是算术展开的里层
  stCaseIn: number[] = [];       // 每一层 $(…) / (…) 里还没有结束的 case 语句的个数
  stBrace: number = 0;           // 结束时 ${…}（参数展开）还没有闭合的层数：没闭合时它里面的内容跨到了下一行
}

/** 两种写法都有可能的 { … } 关上以后，先按 zsh 短写法处理掉的 if / 循环（见 settlePending）。按那种写法
 *  这个 if / 循环已经结束了；但 bash 的写法里条件可以接着写在后面的行上（`if { true; }` 换行 `false`
 *  换行 `then`），要到后面出现没有它可配的 then / do 才看得出来。留着这条记录，
 *  那时按它把代码块栈和这些行改回来 */
class PendingClose {
  kind: string = '';        // 那个 if / 循环的种类（if / for / while / until / select / repeat）
  from: number = -1;        // 按已经结束处理的第一行的下标：从这一行起其实写在它的条件里
  depth: number = -1;       // 它在代码块栈里的位置
  blockFrom: number = -1;   // 处理掉它之前，最外层还没有结束的代码块是从哪一行开始的
  restoredAt: number = -1;  // 改回来的那一行的下标（compoundDelta 写，parse 读）
}

/** 编辑弹窗确认时的校验结果 */
export class EditCheck {
  error: string = '';      // 不为空 = 不能确认，显示给用户的原因
  joined: string = '';     // 各段去空白、去空段后按 : 拼回的值（校验通过时）
}

export class EnvFileModel {

  // ─── 解析 ─────────────────────────────────────────────────

  static isValidVarName(name: string): boolean {
    if (name.length === 0) return false;
    const first: number = name.charCodeAt(0);
    if (!((first >= 65 && first <= 90) || (first >= 97 && first <= 122) || first === 95)) return false;
    for (let i = 0; i < name.length; i++) {
      const c: number = name.charCodeAt(i);
      if (!((c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95)) return false;
    }
    return true;
  }

  /** 把文件全文解析成行快照。空内容返回空数组（末尾的空串除外——没有内容就没有行）。
   *  只有"独立的一行 `export NAME=值[ 行尾注释]`"才是 DevBox 能改写的定义（isExport）。下面这些
   *  照原样读进来、只读展示，改写它们会把文件弄坏：
   *  · 值跨了多行（引号没闭合、命令替换没闭合、行尾反斜杠续行）——续行是定义的一部分
   *  · 一行里定义了多个变量（`export A=1 B=2`）、赋值后面还跟着别的命令（`export A=1; …`）
   *  · 上一行的引号 / 续行没结束的行——它是上一条命令的后半段，不是一条定义 */
  static parse(content: string): FileLine[] {
    const result: FileLine[] = [];
    if (!content || content.length === 0) return result;
    const lines: string[] = content.split('\n');
    // DevBox 托管块跟踪（# >>> ohpcd devenv >>> … # <<< ohpcd devenv <<<；兼容 devbox 旧标记）：
    // 块内行保存时必须原样透传——重写会套单引号使 $PATH/$HOME 不再展开（PATH 损坏）。
    // 范围与写块侧同一口径（DevEnvPaths.managedBlockRange）：整行锚定的标记——包管理页
    // "一键添加 PATH"写的 `# >>> devbox base >>>` 块是用户自己的配置，不在此列；
    // 缺结束标记时 START 之后只有连续的受管形态行算块内
    const range: number[] = DevEnvPaths.managedBlockRange(lines);
    // 文件里用 export 定义过的变量名：后面不带 export 的同名赋值（`export V=1` 之后再写 `V=2`）改变的是这个已经
    // 导出的变量的值，算它的一处定义。没有 export 过的变量（HISTSIZE 这类 shell 变量）不在此列
    const exported: string[] = EnvFileModel.exportedNames(lines);
    let carry: LineScan = new LineScan();  // 上一行结束时扫描器的状态（end 非空 = 上一行没写完）
    // 行尾是 && / || / | 的那条命令的首行：后半段在下一行，写在后半段里的定义只在条件成立时才生效，
    // 两行中间也不能插别的行
    let listFrom: number = -1;
    // 函数头所在的行（name() / function name，函数体开在后面的行上）：到函数体的 { 之间不能插别的行
    let fnFrom: number = -1;
    const blocks: string[] = [];  // 此刻还没结束的代码块，每一种记一项（栈底在前，见 compoundDelta）
    let heredoc: string = '';   // 还没读到结束标记的 here-document（它的正文不是 shell 代码）
    let heredocTab: boolean = false;  // 这个 here-document 是 <<- 开始的：结束标记前面可以有制表符
    let heredocNever: boolean = false;  // 读到了结束标记认不出来的 here-document：后面的内容到文件末尾都是它的正文
    // 读到文件末尾还没有结束的结构是从哪一行开始的：最外层没有闭合的代码块、没有写完的引号 / 续行 /
    // here-document。此时往文件末尾追加的行会落进它里面（含义跟着变），页面据此拒绝追加
    let blockFrom: number = -1;
    let fragFrom: number = -1;
    let fragOpen: boolean = false;
    // 最后一个有代码的行（here-document 的正文行、空行、只有注释的行都不算）、它的骨架和原文：判断
    // 文件末尾是不是停在缺了后半段的一行上
    let lastSkel: string = '';
    let lastRaw: string = '';
    // 上一行以行尾反斜杠结尾时，到上一行为止的骨架：这一行接在它后面才是完整的一条命令（见 parse 里的 bsJoin）
    let bsSkel: string = '';
    let lastSkelIdx: number = -1;
    let lastHerestr: boolean = false;  // 最后一个有代码的行是不是停在缺了词的 <<< 上
    let lastLoose: boolean = false;    // 最后一个有代码的行是不是开始了一个认不出结束标记的 here-document
    // 按zsh 短写法处理掉的 if / 循环（见 PendingClose）：后面出现没有它可配的 then / do 时改回来
    const ghosts: PendingClose[] = [];
    for (let i = 0; i < lines.length; i++) {
      const fl: FileLine = new FileLine();
      fl.text = lines[i];
      fl.lineNum = i;
      const trimmed: string = lines[i].trim();
      if (range[0] >= 0 && i >= range[0] && (i < range[1] || (range[2] === 1 && i === range[1]))) {
        // 块里 DevBox 写的行（含两条标记行）才算托管行。环境变量页排序时把用户自己的 PATH 行挪进了
        // 托管块（排在两个 DevBox 目录之间）：那一行仍然归用户——可以编辑、删除，同步时照常复制
        fl.inManagedBlock = i === range[0] || (range[2] === 1 && i === range[1]) ||
          DevEnvPaths.isDevBoxBlockLine(trimmed);
      }
      if (heredoc !== '' || heredocNever) {
        // here-document 的正文属于上一条命令：里面的 if / fi、引号、export 都不是代码
        fl.continuation = true;
        let s: number = result.length - 1;
        while (s >= 0 && result[s].continuation) { s--; }
        fl.spansFrom = s;
        // 结束标记按 shell 的规则比对：<<- 开始的只去掉行首的制表符；<< 开始的整行必须就是标记
        // （前后多一个空格都只是正文）。CRLF 文件里行尾的 \r 不算标记的一部分
        // 认不出结束标记时正文一直到文件末尾（heredocNever），下面比较结束标记的条件里跳过
        const body: string = lines[i].replace(/\r$/, '');
        if (!heredocNever && (heredocTab ? body.replace(/^\t+/, '') : body) === heredoc) {
          heredoc = '';
          heredocTab = false;
          // here-document 结束了。开始它的那一行如果还有没写完的命令替换（`A="$(cat <<EOF` … `)"`），
          // 那一层仍然没结束：后面的行仍是它的续行
          fragOpen = carry.end !== '';
          if (!fragOpen) { fragFrom = -1; }
        }
        fl.openTail = EnvFileModel.effCount(blocks) > 0 ? blockFrom : (listFrom >= 0 ? listFrom : (fragOpen ? fragFrom : -1));
        result.push(fl);
        continue;
      }
      // 文件第一行开头的 BOM 不是代码：进了骨架，这一行的第一个词就认不出来（`if` 成了带 BOM 的词）
      const raw: string = EnvFileModel.withoutBom(lines[i]);
      const scan: LineScan = EnvFileModel.scanLine(raw, carry);
      // 上一行有代码的行（还没换成这一行）：上一行以 && / || / | 结尾、用行尾反斜杠把后半段接到这一行时，
      // 这一行里的定义按写在条件里对待（见下面 bsJoin 的说明）
      const prevSkel: string = lastSkel;
      const prevRaw: string = lastRaw;
      // 上一行结束时扫描器的状态：行尾是反斜杠（续行）时这一行是同一条命令的后半段
      const prevEnd: string = carry.end;
      const bsJoin: boolean = prevEnd === '\\' && bsSkel.length > 0;
      if (scan.skeleton.trim() !== '') {
        lastSkel = scan.skeleton;
        lastRaw = raw;
        lastSkelIdx = i;
        lastHerestr = scan.herestrDangling;
        lastLoose = scan.heredocLoose;
      }
      fl.continuation = carry.end !== '';
      // 上一行关上了一个两种写法都有可能的 { … }：到这一行才能分辨它下面那个 if / 循环是不是已经结束了
      // （见 compoundDelta）。上一行以 && / || / | 结尾时条件还没读完，继续等（`if { true; } &&` 换行
      // `true` 换行 `then`）
      if (!fl.continuation && listFrom < 0 && scan.skeleton.trim() !== '') {
        const pendTop: string = blocks.length > 0 ? blocks[blocks.length - 1] : '';
        if (EnvFileModel.settlePending(blocks, scan.skeleton) && pendTop.endsWith('~')) {
          // 按 zsh 短写法处理掉了（这一行不是 then / do）。条件其实可以接着写在后面的行上（bash 的写法，
          // `if { true; }` 换行 `false` 换行 `then`）：记下来，后面出现没有它可配的 then / do 时改回来。
          // 直接当成已经结束的话，then 和它后面的定义会被当成文件顶层，可以删除，
          // 同步时还会被复制出去
          const g: PendingClose = new PendingClose();
          g.kind = pendTop.substring(0, pendTop.length - 2);
          g.from = i;
          g.depth = blocks.length;
          g.blockFrom = blockFrom;
          ghosts.push(g);
        }
      }
      // 真正还没结束的代码块层数（栈顶是待定的那一种时不算，见 effCount）
      const openCount: number = EnvFileModel.effCount(blocks);
      // 这一行开头的代码块栈：下面判断 `fi; export A=2` 这类写法时要用——到 export 之前，行首的那些代码块
      // 关上了没有
      const startBlocks: string[] = blocks.slice();
      // 这一行开头正等着 case 的分支标记（上一行是 `case … in`，或者以 ;; 结尾）：行首的 (…) 是分支标记
      // 外面的括号（`case "$TERM" in` 换行 `(xterm*|rxvt*) export V=1;;`），不是子 shell
      const casePattern: boolean = openCount > 0 && blocks.length > 0 && blocks[blocks.length - 1].startsWith('case') &&
        /(\bin|;{2,}[&|]*)[ \t\r]*$/.test(prevSkel.trim());
      // 上一行以 && / || / | 结尾时，这一行是那条命令的后半段：和写在条件里一样对待
      fl.inCompound = openCount > 0 || listFrom >= 0;
      if (fl.continuation) {
        // 续行属于它上面最近的一条独立命令
        let s: number = result.length - 1;
        while (s >= 0 && result[s].continuation) { s--; }
        fl.spansFrom = s;
        if (scan.end === '') {
          // 上一行没写完的部分到这一行为止，后面还有代码：代码块的括号也可能写在这里
          // （数组赋值的 ) 跟在跨行的命令替换后面）。不处理的话数组赋值永远不结束
          fl.compoundOpen = EnvFileModel.compoundDelta(scan.skeleton, blocks, false, listFrom >= 0, ghosts, i, lines);
          if (blocks.length === 0) { blockFrom = -1; }
        }
      } else {
        // 代码块的起始 / 结束只看独立行（写在续行里、引号里的 if / fi 不算）
        const before: number = blocks.length;
        fl.compoundOpen = EnvFileModel.compoundDelta(scan.skeleton, blocks, true, listFrom >= 0, ghosts, i, lines);
        if (fnFrom >= 0 && scan.skeleton.trim() !== '') {
          // 函数头后面第一行代码开了函数体：函数头（和中间的空行、注释）算函数的一部分，插行的落点
          // 跳过它们，不然新行会落在 `chpwd()` 和 `{` 之间
          if (blocks.length > before) {
            for (let k: number = fnFrom; k < i; k++) { result[k].inCompound = true; }
            fl.inCompound = true;
            result[fnFrom].compoundOpen = true;
            blockFrom = fnFrom;
          }
          fnFrom = -1;
        }
        if (EnvFileModel.isFnHeader(scan.skeleton)) { fnFrom = i; }
        if (before === 0 && blocks.length > 0) { blockFrom = i; }
        if (blocks.length === 0) { blockFrom = -1; }
      }
      // 这一行里出现了没有 if / 循环可配的 then / do（compoundDelta 刚把前面按 zsh 短写法处理掉的那一个放回了
      // 代码块栈）：从处理掉它的那一行起，这些行其实都写在它的条件里
      if (ghosts.length > 0 && ghosts[ghosts.length - 1].restoredAt === i) {
        const g: PendingClose = ghosts[ghosts.length - 1];
        ghosts.pop();
        for (let k: number = g.from; k < i; k++) { result[k].inCompound = true; }
        fl.inCompound = true;
        blockFrom = g.blockFrom;
      }
      // 这一行写完了（引号、命令替换、续行都结束）：行尾是不是 && / || / |。没写完时保持原状——
      // 它是后半段的一部分，那条命令还没有结束
      if (scan.end === '') {
        if (EnvFileModel.endsWithListOperator(scan.skeleton, raw)) {
          if (listFrom < 0) {
            listFrom = i;
            fl.compoundOpen = true;
          }
        } else if (scan.skeleton.trim() !== '') {
          // 空行、只有注释的行不是命令：那条命令还在等它的后半段，再往后的第一行代码才是
          // （`false &&` 空行 注释 `export A=1` → A 没有值）。把它当成命令已经结束，
          // 后面的定义会被当成文件顶层（可删除、可同步），新行也会被追加成它不在的那一半
          listFrom = -1;
        }
      }
      carry = scan;
      if (scan.heredoc !== '') {
        heredoc = scan.heredoc;
        heredocTab = scan.heredocTab;
      } else if (scan.heredocLoose) {
        // 认不出结束标记的 here-document（`cat <<$EOF_MARKER`）：shell 不展开结束标记里的 $，这个标记永远
        // 等不到，后面的内容到文件末尾都是它的正文（正文里看着像 export 的行都不执行）。
        // 只把它放在文件末尾时当成没写完的话，放在文件中间时正文会被当成代码——里面看着像定义的行也会被
        // 同步出去
        heredocNever = true;
      }
      const frag: boolean = carry.end !== '' || heredoc !== '' || heredocNever;
      if (frag && !fragOpen) { fragFrom = i; }
      if (!frag) { fragFrom = -1; }
      fragOpen = frag;
      fl.openTail = EnvFileModel.effCount(blocks) > 0 ? blockFrom : (listFrom >= 0 ? listFrom : (fragOpen ? fragFrom : -1));
      // 跟在别的命令后面的定义：`[[ -d $x ]] && export PATH="$x:$PATH"`、`cmd || export A=1`、`cmd; export A=1`
      // （pyenv 等工具的常见写法）。执行与否取决于前面那条命令，和写在条件里的定义一样只展示。整行不当成定义的话，
      // 变量列表里没有它，PATH 列表里也没有它，新加的目录排在它前面还是后面说不清。
      // 只认处在一条命令开头的 export（见 exportHits）：行首，; & | ( { 和 case 分支标记 )
      // 的后面，then / do / else 这些关键字、time / ! / command / builtin 的后面——`echo export A=1` 里的
      // export 只是一个词。只用一条正则找的话，行首的 then / else / do、case 分支标记后面的 export 认不出，
      // time / ! / command / builtin 开头的也不认，反倒把 `echo then export A=1` 这种当成了定义；同一行里
      // 后面的 export 语句（`export A=1; export B=2`、`… && export A=1 && export B=2`）整个漏掉，
      // 变量列表里没有后面的变量
      const hitDepths: number[] = [];
      // 上一行以行尾反斜杠结尾，把这一行接成同一条命令的后半段（`time \` 换行 `export V=2`、`[ -d x ] && \` 换行
      // `export A=1`）：两行合起来才是完整的一条命令，export 前面跟的是什么要看合起来的这一条。只把这样的行当成"上一条命令的续行"时，
      // 变量列表里没有它，PATH 列表里也没有它。前几行累积下来的骨架
      // （bsSkel）和这一行的骨架拼起来找 export；名字和值仍然从这一行的原文里读（base 是拼起来时加在前面的长度）
      const base: number = bsJoin ? bsSkel.length : 0;
      fl.skelOfs = base;
      const hitSkel: string = bsJoin ? bsSkel + scan.skeleton : scan.skeleton;
      if (bsJoin) {
        // 这条语句前几行上的不带 export 的赋值后面只跟着行尾的反斜杠（`V=2 \` 换行 …、`PATH="/b" \` 换行 …）：读取那几行
        // 时后面还没有内容，按"语句到这一行结束"算。现在接上了这一行，按整条语句重新看：后面紧跟着别的命令的，这些
        // 赋值只是那一条命令自己的环境（`V=2 \` 换行 `somecmd` 执行完 V 没有变）；整条语句放在管道里、
        // 后台执行的同理。后面是空行、注释行时语句已经结束，前几行读取时的算法就是对的，不用改
        const follow: string | null = EnvFileModel.afterAssigns(raw);
        const followTail: string = follow === null ? '' : follow.replace(/^[;)} \t]+/, '');
        const kind: string = follow === null ? 'temp' : (/^\|/.test(followTail) ? 'pipe' :
          (/^&([^&>]|$)/.test(followTail) ? 'bg' : ''));
        if (kind !== '') {
          let h: number = i - 1;
          while (h > 0 && result[h].continuation) { h--; }
          for (let k: number = h; k < i; k++) {
            result[k].contKind = kind;
            if (kind === 'temp') {
              const kept: LaterDef[] = result[k].laterDefs.filter((ld) => !ld.tailOpen);
              if (kept.length !== result[k].laterDefs.length) {
                result[k].laterDefs = kept;
                if (result[k].lockKind === 'bare') {
                  result[k].lockedNames = kept.map((ld) => ld.name);
                  if (kept.length === 0) { result[k].lockKind = ''; }
                }
              }
            } else {
              for (const ld of result[k].laterDefs) {
                if (ld.tailOpen) {
                  ld.piped = true;
                  ld.bgRun = kind === 'bg';
                  ld.alwaysRuns = false;
                }
              }
            }
          }
        }
      }
      // 这一行是上一行以 && / || / | 结尾的那条命令的后半段时，它里面的定义按写在条件里对待（见 listFrom）；
      // 反斜杠接过来的不算——合起来就是一条普通的命令
      const inList: boolean = listFrom >= 0 && !bsJoin;
      let hits: number[] = EnvFileModel.exportHits((fl.continuation && !bsJoin) ? '' : hitSkel, hitDepths,
        casePattern && !bsJoin);
      // export 这个词本身是从前面的行开始写的（`export \` 换行 `A=1`）：它是跨行的定义，由写出 export 的那一行自己处理
      if (bsJoin && hits.length > 0 && hits[0] < base) {
        // 变量名和值写在这一行的行首（`export \\` 换行 `V=3`）：整个定义记在写出 export 的那一行上，按值跨了多行的
        // 定义只读展示（写出 export 的那一行不算这个变量的定义的话，后半段 `V=3` 被单独列成
        // "跟在别的命令后面"的定义——详情里看不出这一处是从上一行开始的，列表里记下的定义行也对不上）。
        // 定义记在写出 export 的那一行上：按骨架里的位置往回找（语句接到第三行以后时，它上面一行也是续行；
        // export 这个词自己也是上一行接过来的时，那条命令的首行上并没有它——
        // 不能一律记在上一行上）
        // 写在前面的行上的 export 有好几个时（`export A=1; export \` 换行 `V=2`），只有最后一个可能是接到这一行上来的。
        // 不能拿第一个去判断：第一个后面带着完整的赋值，判断永远是"没有接过来"，接到下一行上的那个 export 漏掉了，
        // 下一行上的赋值没有记下
        let j: number = 0;
        while (j + 1 < hits.length && hits[j + 1] < base) { j++; }
        let head: number = fl.spansFrom;
        let hi: number = base;
        for (let k: number = i - 1; k >= 0 && k >= fl.spansFrom; k--) {
          if (result[k].skelOfs <= hits[j] && hits[j] < hi) { head = k; break; }
          hi = result[k].skelOfs;
        }
        // 写出 export 的那一行必须是用行尾反斜杠把这条语句接到下一行的（`export \`、`export A=1 \`、
        // `export A=1 2>/dev/null \`）：`export A=1; \` 换行 `B=2` 里分号已经结束了 export 这条语句，B=2 是另一条
        // 命令（B 没有导出），按不带 export 的赋值另外看
        const headRaw: string = EnvFileModel.withoutBom(result[head].text);
        const at: number = hits[j] - result[head].skelOfs + 6;
        if (at <= headRaw.length && EnvFileModel.exportTailOpen(headRaw.substring(at))) {
          EnvFileModel.exportTailDef(raw, hitSkel, hits[j], hitDepths[j], openCount, inList, startBlocks,
            scan.end === '' || scan.end === '\\', result[head]);
        }
        // 写在前面的行上的 export 都处理过了：这一行上自己的 export 从这里开始
        hits = hits.slice(j + 1);
        hitDepths.splice(0, j + 1);
      }
      let rest: string = '';
      // export 不在行首（后面跟着的是别的命令，或者这一行的代码块的结束：`; fi`、`;;`、`; }`）
      let notLineStart: boolean = false;
      if (!fl.continuation || bsJoin) {
        // 用反斜杠接过来的行即使以 export 开头，前面也有别的命令（合起来的那一条），不算写在行首
        if (!bsJoin && /^export[ \t]+/.test(trimmed)) {
          rest = trimmed.replace(/^export[ \t]+/, '');
          // 行首的 export 后面接着管道（`export V=1 | cat`），或者放在后台执行（`export V=1 &`）：管道里、后台的
          // 命令在子 shell 里执行，不一定影响当前的终端，和写在同一行别的命令后面的同样对待（只给不在行首的定义判断的话，
          // 行首的照样算进生效值——`export V=1 | cat` 执行完 V 没有值）
          const bgTail: boolean = !EnvFileModel.pipeAfter(rest) && EnvFileModel.bgAfter(rest);
          if (bgTail || EnvFileModel.pipeAfter(rest)) {
            fl.piped = true;
            fl.bgRun = bgTail;
            fl.afterCmd = true;
            fl.inCompound = true;
          }
        } else if (hits.length > 0) {
          // 第一处 export 不在这一行上（`export A=1; \` 换行 `export B=2`：分号已经结束了前一条语句，这一行上是
          // 新的一条）：它在拼起来的骨架里的位置落不到这一行的原文上，从这一行的开头取（按骨架里的位置取的话，取出来
          // 的是错位的文字，这一行上的 export 整个漏掉）
          rest = raw.substring(Math.max(0, hits[0] - base) + 6).replace(/^[ \t]+/, '').replace(/\r$/, '');
          notLineStart = true;
          // 不在文件顶层的定义分两种，提示里说的不一样：写在条件 / 循环 / case / 函数里的（块开在前面的行上，
          // 或者开在这一行里：`if true; then export A=1; fi`、`f() { export A=1; }`、`xterm*) export TERM=…;;`），
          // 和跟在同一行别的命令后面的（`cmd && export A=1`、`time export A=1`、`! export A=1`）。只看
          // export 是不是不在行首的话，前一种也会被算成"跟在别的命令后面"
          // 这一行开头还在代码块里时，要看 export 之前那些代码块关上了没有：`fi; export V=2`、
          // `done; export V=2`、`esac; export V=2`、`}; export V=2` 写在结束关键字的后面，是文件顶层的定义，
          // 每次都执行。只看这一行的开头在不在代码块里的话，这样的定义会被算成写在代码块里，生效值里没有它
          // （`export V=0` … `fi; export V=2`：DevBox 显示 0，shell 里是 2）。按 export 之前的这一段重放
          // 一遍代码块栈（用行首那份的副本），栈空了才是顶层的定义。hitDepths 记的是这一行里到 export 为止
          // 净开了几个代码块（行首开着的代码块关在这里的算负数），加上行首开着的个数就是这一处的层数
          let closedBefore: boolean = false;
          if (!inList && openCount + hitDepths[0] === 0) {
            closedBefore = hitDepths[0] >= 0 ||
              EnvFileModel.topLevelAt(hitSkel.substring(0, hits[0]), startBlocks);
          }
          if (closedBefore) {
            fl.afterCmd = true;
          } else if (openCount > 0 || listFrom >= 0 || hitDepths[0] > 0) {
            fl.inCompound = true;
          } else {
            fl.afterCmd = true;
          }
          if (fl.afterCmd || fl.inCompound) {
            const before: string = EnvFileModel.stripPrefixWords(hitSkel.substring(0, hits[0]));
            // 前面是 && / || 的，执行与否取决于前面的命令；time / ! / command / builtin 后面的、用 ; 和前面的
            // 命令隔开的、写在结束关键字（fi / done / esac / }）后面的，每次都执行
            // 前面是 { …; } 组的（`cmd && { export A=1; }`、`{ export A=1; }`）：{ 不是条件，去掉以后再看
            // （{ …; } 组在当前 shell 里执行，见 commandStarts）。写在 ( … ) 里的也一样要看 ( 的前面：
            // `cat /dev/null | (export V=2)` 是写在管道后面的子 shell 里，只按"写在代码块里"处理的话，
            // 页面上没有写成管道里的标记，也没有 zsh 和 bash 差别的说明
            const nb: string = before.replace(/[{(][ \t\r]*$/, '').replace(/[ \t\r]+$/, '');
            // 写在管道里的定义（`… | export A=1 | …`，`time export A=1 | cat` 执行完 A 没有值）：
            // 管道里的命令在子 shell 里执行，不一定影响当前的终端，和不一定执行的同样对待。
            // 写在 { …; } 组里、组的后面接着管道或者单个 & 的（`{ export V=9; } | cat`、`{ export V=9; } &`）也是：
            // 整组在子 shell 里执行。只看 export 自己后面接的是什么的话，这样的定义会算进生效值
            // （见 groupTailKind）
            // 管道和 export 之间隔着 time / command / builtin 的也算写在管道里（`cat /dev/null | time export V=2`，
            // V 没有值）；组的前面是管道的（`cat /dev/null | { export V=2; }`）只按"写在代码块里"处理的话，
            // 值就会算进生效值、页面上也没有写成管道里的标记（见 stripPrefixWords）
            const pipeBefore: boolean = /(^|[^|])\|&?$/.test(nb);
            const pipeAfter: boolean = EnvFileModel.pipeAfter(rest);
            const groupTail: string = EnvFileModel.groupTailKind(hitSkel, hits[0]);
            const bgRun: boolean = !pipeBefore && !pipeAfter && (groupTail === '&' || EnvFileModel.bgAfter(rest));
            fl.piped = pipeBefore || pipeAfter || groupTail !== '' || bgRun;
            fl.bgRun = bgRun;
            // 前面是管道的不算"执行与否取决于前面的命令"（不然 `cat /dev/null | { export V=2; }` 两种都算）
            fl.afterCmdCond = /(&&|\|\|)$/.test(nb);
          }
        }
      }
      // 同一行里后面的 export 语句定义的变量
      const later: string[] = [];
      for (let h: number = 1; h < hits.length; h++) {
        const tail: string = hitSkel.substring(hits[h] + 6).replace(/^[ \t]+/, '');
        let e: number = 0;
        while (e < tail.length && /[A-Za-z0-9_]/.test(tail.charAt(e))) { e++; }
        // `export V+=2` 是接在原来的值后面的写法，和 `export V=2` 一样是后面的 export 语句里的一处定义
        const pe: number = tail.charAt(e) === '+' && tail.charAt(e + 1) === '=' ? 1 : 0;
        if (e > 0 && tail.charAt(e + pe) === '=' && EnvFileModel.isValidVarName(tail.substring(0, e)) &&
          later.indexOf(tail.substring(0, e)) < 0) {
          later.push(tail.substring(0, e));
        }
        // 后面的这一处也是一处定义：算生效值要知道它的值、是不是每次都执行（`… fi; export V=2` 的 V=2 每次
        // 都执行，`… && export V=2` 的不一定）。只记下变量名时，值一律算"读不出来"。
        // 同一条语句里一处接一处连写的赋值（`export PATH="/b" PATH="/c"`）各算一处：只看 export 后面的第一处时，
        // 它后面还有一处赋值时连第一处的值也读不出来——两处 PATH 赋值都没算进去，重设 PATH 的行没判出来
        // 。这一行以行尾反斜杠结束时它上面的赋值是完整的（后面的赋值在下一行）
        const lds: LaterDef[] = EnvFileModel.laterDefs(raw, hitSkel, hits[h] - base, hitDepths[h], openCount,
          inList, startBlocks, scan.end === '' || scan.end === '\\', base, 6);
        for (const ld of lds) { fl.laterDefs.push(ld); }
      }
      // 不带 export 的 PATH 赋值不在行首（`true; PATH="/b"`、`time PATH="/b"`）：只认行首的话，
      // 这样的行整个不在 PATH 的分析里——它前面的目录照样显示成生效，新目录也写进了不生效的位置。行首的那种
      // 由 analyzePath 自己看；赋值后面紧跟着别的命令的只是那一条命令的环境，不算（见 assignIsTemp）。
      // 另外记下文件里用 export 定义过的变量的不带 export 的赋值（`export V=1` 之后再写 `V=2`）：
      // 变量已经导出了，这样的赋值改变的是它在终端里的值，不记下时变量列表里就没有它，显示的还是 export 那一处的值
      if (!fl.continuation || bsJoin) {
        const bareDepths: number[] = [];
        const bareStarts: number[] = EnvFileModel.commandStarts(hitSkel, bareDepths, casePattern && !bsJoin);
        for (let b: number = 0; b < bareStarts.length; b++) {
          const bp: number = bareStarts[b];
          // 这一处是 `V+=2` 的写法（接在原来的值后面的赋值，变量已经用 export 导出过）
          let plusEq: boolean = false;
          if (bp === 0 || !/^(PATH|path)=/.test(hitSkel.substring(bp, bp + 5))) {
            // 不是"不在行首的不带 export 的 PATH 赋值"：看是不是别的变量的。行首的 PATH 赋值由 analyzePath 自己看；
            // 别的变量只有文件里用 export 定义过的才算（exported），没有 export 过的是 shell 变量，不是环境变量
            let ne: number = bp;
            while (ne < hitSkel.length && /[A-Za-z0-9_]/.test(hitSkel.charAt(ne))) { ne++; }
            const bn: string = hitSkel.substring(bp, ne);
            plusEq = hitSkel.charAt(ne) === '+' && hitSkel.charAt(ne + 1) === '=';
            if (bn === 'PATH' || bn === 'path') {
              // `PATH+="/zzz"`（行首的、不在行首的都算）接在原来的值后面，不会重设 PATH：记成 PATH 的一处赋值，
              // 这一行在 PATH 的顺序里是固定条目，不然这一行整个不在 PATH 的分析里。
              // 不带 += 的 PATH 赋值不在这里记（`PATH="/b"` 由 analyzePath 那边看）
              if (!plusEq) { continue; }
            } else if ((hitSkel.charAt(ne) !== '=' && !plusEq) || exported.indexOf(bn) < 0) { continue; }
          }
          const brt: string = raw.substring(bp - base).replace(/\r$/, '');
          const bnorm: string = plusEq ? brt.replace('+=', '=') : brt;
          if (!/^[A-Za-z_][A-Za-z0-9_]*=/.test(bnorm) || EnvFileModel.assignIsTemp(bnorm)) { continue; }
          const bds: LaterDef[] = EnvFileModel.laterDefs(raw, hitSkel, bp - base, bareDepths[b], openCount, inList,
            startBlocks, scan.end === '' || scan.end === '\\', base, 0);
          if (bds.length === 0) { continue; }
          for (const bd of bds) {
            // 这一行以行尾反斜杠结束时，这一处赋值后面接的是什么要等到下一行（见下面读取续行时的处理）
            if (scan.end === '\\') { bd.tailOpen = true; }
            // 同一条命令里排在后面的赋值（`V=2 A=1`）：变量没有用 export 导出过的只是 shell 变量，不在列表里（A 没有导出）。
            // 不能只看第一处的变量
            if (bd.name !== 'PATH' && bd.name !== 'path' && exported.indexOf(bd.name) < 0) { continue; }
            bd.fromExport = false;
            fl.laterDefs.push(bd);
            if (fl.lockedNames.indexOf(bd.name) < 0) { fl.lockedNames.push(bd.name); }
          }
          if (fl.lockKind === '') { fl.lockKind = 'bare'; }
        }
      }
      // `export JAVA_HOME PATH="$PATH:$JAVA_HOME/bin"`：export 后面先写了只导出名字、不赋值的变量，后面才是赋值。
      // 把 `JAVA_HOME PATH` 整个当成变量名的话，这一行认不出：它不在变量列表里，PATH 在这一行上的定义丢了
      // （生效顺序里看不到 $JAVA_HOME/bin）。只导出名字的那些不是定义；后面的赋值按 `export PATH=…` 同样读，
      // 这一行只读展示（lockKind 记成 names）
      if (rest !== '') {
        const leadNames: string[] = [];
        for (let guard: number = 0; guard < 64; guard++) {
          const lead: string = rest.replace(/^[ \t]+/, '');
          const nx: string = EnvFileModel.nameAfterExport(lead);
          const after: string = nx === '' ? '' : lead.substring(nx.length);
          if (nx === '' || !EnvFileModel.isValidVarName(nx) || (after.charAt(0) !== ' ' && after.charAt(0) !== '\t')) { break; }
          leadNames.push(nx);
          rest = after.replace(/^[ \t]+/, '');
        }
        if (leadNames.length > 0 && /^[ \t]*[A-Za-z_][A-Za-z0-9_]*\+?=/.test(rest)) { fl.nameExports = leadNames; }
      }
      if (rest !== '') {
        const eqIdx: number = rest.indexOf('=');
        if (eqIdx > 0) {
          // 名字和 = 之间不能有空白：`export A =1` 在 shell 里是语法错误，
          // 不是给 A 赋值
          const name: string = rest.substring(0, eqIdx);
          if (EnvFileModel.isValidVarName(name)) {
            if (fl.afterCmd) { fl.inCompound = true; }
            // 行内注释剥离：第一个"引号外且前置空白"的 #（shell 注释语义；引号内 # 是值一部分
            // 不剥——显示/编辑用干净值，注释独立存 fl.exportComment，保存时拼回不丢）。
            // 切点按 shell 规则识别转义引号（DevEnvPaths.commentCutIndex）。切点在**未 trim**
            // 的值文本上找：`export X= #注释` 里 # 前面那个空白就是注释的界定——先 trim 再找，
            // 注释会被当成值（显示值 #注释，一改一存写成 '#注释'，空变量变成注释文字）
            const rawVal: string = rest.substring(eqIdx + 1);
            const cut: number = DevEnvPaths.commentCutIndex(rawVal);
            const valPart: string = cut >= 0 ? rawVal.substring(0, cut) : rawVal;
            const comment: string = cut >= 0 ? rawVal.substring(cut).trim() : '';
            let val: string = valPart.trim();
            // 这个变量的值到哪里结束。后面还有内容时，要么是同一行里的其他变量
            // （`export A=1 B=2`），要么是别的命令（`export A=1; …`）——都不是 DevBox 能单独
            // 改写的那一种行。值用 $'…' 写的也算：里面的转义 DevBox 不解码，读出来的只是原文
            const vend: number = EnvFileModel.valueEnd(valPart);
            const extra: string[] = [];
            const extraDefs: LaterDef[] = [];
            // 值用了 $'…'（ANSI-C 引号）或 $"…"（本地化字符串）的写法：里面的转义和展开规则 DevBox 不解码，
            // 读出来的只是原文。只认写在开头的 $'…' 时，夹在中间的、用 $"…" 写的都会被当成普通的值，
            // 显示出来的文字带着 $ 和引号里的原文，和 shell 实际读到的值对不上（`$"HOME/bin"`
            // 的值是 HOME/bin，列表里显示成 $HOME/bin）。这种定义整个只读展示
            // 只看第一处赋值的值（看 export 后面的整段原文的话，同一行里后面的变量用了 $"…" 的写法时，
            // `export A=1; export B="${x:-$"y"}"` 的 A 也被说成"值用了 $'…' 的写法"）
            const specialQuote: boolean = val.startsWith("$'") ||
              EnvFileModel.hasSpecialQuote(valPart.substring(0, vend).trim());
            let complex: boolean = specialQuote;
            let more: string = valPart.substring(vend).trim();
            // 值后面先连着同一条 export 里的其他赋值，再是以分号 / 管道和行尾反斜杠、或者不带赋值的 export 结尾
            // （`export A=1 B=2; export \` 换行 `C=3`、`export A=1 B=2; \` 换行 `C=3`）：先把开头的赋值取出来，剩下的
            // 结尾再按下面几种情况判断。直接按结尾处理的话，开头的赋值会丢：B 不在变量列表里，A 的值也读不出来
            // （A、B 都导出了）
            let leadMore: string = more;
            while (leadMore !== '') {
              const le: number = EnvFileModel.valueEnd(leadMore);
              const lt: string = leadMore.substring(0, le);
              if (!EnvFileModel.isAssign(lt)) { break; }
              const lrest: string = leadMore.substring(le).trim();
              const ltail: boolean = /^[;&|]+[ \t]*\\$/.test(lrest) ||
                (hits.length >= 2 && scan.end === '\\' &&
                  EnvFileModel.exportTailOpen(raw.substring(Math.max(0, hits[hits.length - 1] - base) + 6)));
              if (!ltail) { break; }
              extra.push(EnvFileModel.assignName(lt));
              const lxd: LaterDef | null = EnvFileModel.assignDef(EnvFileModel.assignName(lt),
                lt.substring(lt.indexOf('=') + 1), EnvFileModel.alwaysRuns(fl), scan.end === '' || scan.end === '\\');
              if (lxd !== null) {
                // `V+=2`：接在原来的值后面的写法
                if (EnvFileModel.isAppendAssign(lt)) { lxd.append = true; }
                extraDefs.push(lxd);
              }
              leadMore = lrest;
            }
            more = leadMore;
            // 值后面是分隔符（; & |）：分隔符已经结束了这一处赋值，后面的内容接到下一行也和它无关
            // （`export A=1; V+=2 \` 换行 `B=3`，A 是 1）。这一行的值能读出来
            const sepAfter: boolean = /^[;&|]/.test(more);
            // 这一行最后的一个 export 后面没有赋值、直接以行尾反斜杠结束（`export A=1; export \` 换行 `V=2`、
            // `time export A=1; export \` 换行 `export V=2`）：它是接到下一行上的另一条语句，这一行上第一处赋值的值
            // 是完整的。当成"值后面接着 DevBox 不解析的内容"（后面以反斜杠结尾）或者按值跨了多行处理的话，第一处的值
            // 读不出来，下一行上的赋值还会把它覆盖
            const tailOpenLast: boolean = hits.length >= 2 && scan.end === '\\' &&
              EnvFileModel.exportTailOpen(raw.substring(Math.max(0, hits[hits.length - 1] - base) + 6));
            // 值后面只剩行尾的反斜杠：这条 export 语句还没有写完，后面的赋值写在下一行（`export A=1 \` 换行 `B=2`）。
            // 当成"定义后面还接着别的命令"的话：写在别的命令后面时这一处的值读不出来，写在行首时按值跨了多行处理；
            // 下一行上的赋值另算一处时，还会把这里第一处的值覆盖成那一处的
            let contTail: boolean = false;
            // 值后面是分号（或者 && / || / |）再接行尾的反斜杠（`export A=1; \` 换行 `B=2`）：分隔符已经结束了这一处赋值，
            // 值是完整的；反斜杠接过去的是另一条命令（A=1 导出了，B=2 没有导出）。当成"值后面
            // 接着 DevBox 不解析的内容"的话，值会显示成读不出来
            let sepCont: boolean = false;
            // 值后面只有一个分号（`export A=1;`、`export A=1; # 注释`、`export A=1;# 注释`）：分号后面没有
            // 别的命令，这一行只有这一个定义，可以改写。分号留在 exportGap 里，改写时原样拼回
            const semiTail: boolean = more === ';';
            if (semiTail) {
              more = '';
              val = valPart.substring(0, vend).trim();
            } else if (more === '\\') {
              contTail = true;
              more = '';
              val = valPart.substring(0, vend).trim();
            } else if (/^[;&|]+[ \t]*\\$/.test(more)) {
              sepCont = true;
              complex = true;
              more = '';
              val = valPart.substring(0, vend).trim();
            } else if (tailOpenLast) {
              complex = true;
              more = '';
              val = valPart.substring(0, vend).trim();
            } else if (notLineStart && !EnvFileModel.isAssign(more)) {
              // 不在行首的定义：值后面接着的是别的命令或者这一行代码块的结束（`; fi`、`;;`、`; }`）。这条定义
              // 只展示，它们不算"同一行里还有别的内容"。值后面紧跟着的是另一个变量时（`cmd && export A=1 B=2`）
              // 不在这里丢掉：B 也要出现在变量列表里
              more = '';
              val = valPart.substring(0, vend).trim();
            }
            while (more !== '') {
              if (more === '\\' || EnvFileModel.afterRedirects(more) === '\\') {
                contTail = true;
                break;
              }
              const e2: number = EnvFileModel.valueEnd(more);
              const token: string = more.substring(0, e2);
              if (!EnvFileModel.isAssign(token)) {
                complex = true;
                break;
              }
              extra.push(EnvFileModel.assignName(token));
              // 同一条 export 语句里排在后面的变量也是一处定义（`export A=1 B=2` 的 B=2）。
              // 它排在同一行后面的 export 语句的前面，所以放在列表最前面。这一行以行尾反斜杠结束时它的值是完整的
              const xd: LaterDef | null = EnvFileModel.assignDef(EnvFileModel.assignName(token),
                token.substring(token.indexOf('=') + 1), EnvFileModel.alwaysRuns(fl), scan.end === '' || scan.end === '\\');
              if (xd !== null) {
                // `V+=2`：接在原来的值后面的写法
                if (EnvFileModel.isAppendAssign(token)) { xd.append = true; }
                extraDefs.push(xd);
              }
              more = more.substring(e2).trim();
            }
            // 同一条 export 语句里排在后面的变量排在同一行后面的 export 语句的前面
            fl.laterDefs = extraDefs.concat(fl.laterDefs);
            // 同一行后面还有别的 export 语句时，这一行不是"只有这一个定义"的行：和后面接着别的命令同样处理
            if (complex || extra.length > 0 || later.length > 0 || contTail || fl.nameExports.length > 0) {
              // 只导出名字的变量后面才是赋值的（`export JAVA_HOME PATH=…`）：后面没有别的命令和赋值、值也在这一行结束的，原因按它自己的说
              fl.lockKind = specialQuote ? 'ansic' : ((complex || later.length > 0) ? 'complex' :
                ((fl.nameExports.length > 0 && scan.end === '') ? 'names' : (extra.length > 0 ? 'multi' : 'spans')));
              // 第一处赋值的变量排在这一行定义的变量的最前面（后面好几处按 lockedNames[0] 认第一处）。同一行里
              // 不带 export 的赋值在上面已经先记进来了（`export A=1; V=2`）：第一处排在它后面的话，第一处的值会算到
              // 那个变量上，第一处的变量自己反而没有值、显示成 $变量
              if (fl.lockedNames.indexOf(name) < 0) { fl.lockedNames.unshift(name); }
              for (const n2 of extra) { fl.lockedNames.push(n2); }
              for (const n3 of later) {
                if (fl.lockedNames.indexOf(n3) < 0) { fl.lockedNames.push(n3); }
              }
              // 第一处赋值的值：算这个变量的生效值时用得上（`export A=2 B=9` 执行完 A 就是 2）。
              // 同一行里后面又给这个变量赋了值、或者后面的内容里还有赋值的写法时，只看第一处
              // 不对——记成"不确定"
              let firstVal: string = valPart.substring(0, vend).trim();
              const lq: string = EnvFileModel.wholeQuoted(firstVal);
              if (lq !== '') {
                fl.lockQuote = lq;
                firstVal = firstVal.substring(1, firstVal.length - 1);
                if (lq === "'") { firstVal = firstVal.replace(/'\\''/g, "'"); }
              }
              fl.lockValue = firstVal;
              // 值用 $'…' / $"…" 写的：lockValue 只是原文（转义没有解码），不能当作"这个变量的值"。
              // 行尾反斜杠接到下一行的（contTail、sepCont）、这一行最后是不带赋值的 export（tailOpenLast）：这一行上的
              // 第一处赋值是完整的，值能确定
              fl.lockValueKnown = (scan.end === '' || contTail || sepCont || tailOpenLast || sepAfter) && extra.indexOf(name) < 0 &&
                later.indexOf(name) < 0 && !EnvFileModel.hasSpecialQuote(firstVal) &&
                // 后面的内容里再给这个变量赋值时才不确定；给别的变量赋值的不影响
                !(complex && EnvFileModel.assignsNameIn(more, name));
              if (contTail) {
                fl.spansLines = true;
                fl.contTail = true;
              }
            } else {
              // 整个值被一对引号包住才算带引号的值（见 wholeQuoted）。`'a'"b"'c'` 这种首尾都是单引号、
              // 中间还接着别的引号的，是几段引号拼起来的：当成"整个值都是字面量"的话，读到的值带着
              // 引号字符（显示成 a'"b"'c，shell 里的值是 abc），改写时又按字面量重新加引号
              // 。按不带引号的写法处理：显示时按 shell 的规则还原，改写受裸值规则保护
              const q: string = EnvFileModel.wholeQuoted(val);
              if (q !== '') {
                fl.exportQuote = q;
                val = val.substring(1, val.length - 1);
                // 单引号里的 `'\''` 只是"单引号字符"的转义写法，读入还原成 '（与写回的
                // "'\\''" 互逆——不还原的话原样确认一次保存就多出一层转义）。双引号的
                // 文本原样保留：它本身就是 shell 双引号语言的写法（\$ 字面量 $、$VAR
                // 展开），quoteExportValue 按同一语言写回，读入→保存往返不变
                if (q === "'") {
                  val = val.replace(/'\\''/g, "'");
                }
              }
              fl.isExport = true;
              fl.exportName = name;
              fl.exportValue = val;
              fl.exportComment = comment;
              fl.exportGap = cut >= 0 ? valPart.substring(vend, cut) : (semiTail ? valPart.substring(vend) : '');
              if (scan.end !== '') {
                // 值没有在这一行结束：引号 / 命令替换没闭合，或行尾反斜杠续行——后面的续行
                // 是这个定义的一部分，单独改写这一行会把定义截断
                fl.isExport = false;
                fl.spansLines = true;
                fl.lockKind = 'spans';
                // 第一处赋值的变量排在最前面（同上）
                if (fl.lockedNames.indexOf(name) < 0) { fl.lockedNames.unshift(name); }
              }
            }
          } else if (name.length > 1 && name.charAt(name.length - 1) === '+' &&
            EnvFileModel.isValidVarName(name.substring(0, name.length - 1))) {
            // `export V+=2`：接在原来的值后面的赋值（`export V=1` 之后再写 `export V+=2`，V 是 12）。
            // 不记下这一处的话，变量列表里没有它，显示的还是原来的值。DevBox 不单独改写这一行
            // 跟在同一行别的命令后面的，前面是 && / || 时不一定执行（`true && export V+=2`，和 `true && export V=2`
            // 同样不算进生效值）。这一支没有走上面给定义打标记的地方（inCompound），不能直接用 alwaysRuns
            const runsHere: boolean = !fl.piped && !fl.inCompound && !(fl.afterCmd && fl.afterCmdCond);
            const ald: LaterDef | null = EnvFileModel.assignDef(name.substring(0, name.length - 1),
              rest.substring(eqIdx + 1), runsHere, scan.end === '' || scan.end === '\\');
            if (ald !== null) {
              ald.append = true;
              ald.piped = fl.piped;
              ald.bgRun = fl.bgRun;
              fl.laterDefs.push(ald);
              fl.lockedNames.push(ald.name);
              fl.lockKind = 'append';
              // 同一条语句里排在后面的赋值（`export V+=x V+=y`，`export V=1` 之后 V 是 1xy）：只读第一处的话，
              // 后面几处会丢
              let am: string = ald.tail.trim();
              for (let guard: number = 0; am !== '' && guard < 64; guard++) {
                const ae: number = EnvFileModel.valueEnd(am);
                const at: string = am.substring(0, ae);
                if (!EnvFileModel.isAssign(at)) { break; }
                const axd: LaterDef | null = EnvFileModel.assignDef(EnvFileModel.assignName(at), at.substring(at.indexOf('=') + 1),
                  runsHere, scan.end === '' || scan.end === '\\');
                if (axd === null) { break; }
                if (EnvFileModel.isAppendAssign(at)) { axd.append = true; }
                axd.piped = fl.piped;
                axd.bgRun = fl.bgRun;
                fl.laterDefs.push(axd);
                if (fl.lockedNames.indexOf(axd.name) < 0) { fl.lockedNames.push(axd.name); }
                am = axd.tail.trim();
              }
              // 同一行后面的 export 语句定义的变量（`export V+=2; export A=1`，A 导出了、值是 1）：
              // 它们记在下面"同一行里后面的 export 语句"里，变量名也要记下，不然变量列表里没有这个变量
              for (const n3 of later) {
                if (fl.lockedNames.indexOf(n3) < 0) { fl.lockedNames.push(n3); }
              }
            }
          }
        }
      }
      // 行尾反斜杠续行：记住到这一行为止的骨架，下一行接在它后面才是完整的一条命令（放在处理完这一行的
      // 定义之后——上面找 export 时用的还是上一行留下的那一份）
      if (scan.end === '\\') {
        bsSkel = bsJoin ? bsSkel + scan.skeleton : scan.skeleton;
      } else {
        bsSkel = '';
      }
      result.push(fl);
    }
    // 文件停在一条用行尾反斜杠接到下一行的语句上（最后一行以反斜杠结尾）：bash 当作脚本直接执行时这条语句
    // 照样执行（`echo hi \` 后面就是文件末尾，照样输出 hi）；被别的脚本 source、后面紧跟着还有一条命令时，反斜杠会把
    // 下一条命令接到这条语句上来。两种情况 DevBox 分不出来，按"语句是完整的"算。设备上的 zsh
    // 怎么处理还不清楚
    // 文件停在一个没写完的函数头上（`chpwd()` 后面还没有 {）：函数体还没写，往文件末尾追加的行会成为
    // 函数体的第一行。和其他没写完的结构同样对待
    if (fnFrom >= 0) {
      for (let k: number = fnFrom; k < result.length; k++) {
        if (result[k].openTail < 0) { result[k].openTail = fnFrom; }
      }
    } else if (lastSkelIdx >= 0 && result[lastSkelIdx].openTail < 0 &&
      (EnvFileModel.danglingTail(lastSkel, lastRaw) || lastHerestr || lastLoose)) {
      // 缺了后半段的行后面的空行、注释行也算这一段：DevBox 的新行追加在文件末尾，
      // 照样落在它的后半段里
      for (let k: number = lastSkelIdx; k < result.length; k++) {
        if (result[k].openTail < 0) { result[k].openTail = lastSkelIdx; }
      }
    }
    // 内容以换行结尾时 split 出来的最后一个空串不是文件里的行：它沿用真正最后一行的状态
    if (lines.length >= 2 && lines[lines.length - 1] === '') {
      result[result.length - 1].openTail = result[result.length - 2].openTail;
    }
    EnvFileModel.markUncertainBare(result);
    return result;
  }

  /** 不带 export 的赋值（`export V=1` 之后再写 `V=2`）只改变已经导出的变量的值。变量只在不一定执行的 export 里导出过的
   *  （写在管道里、放在后台执行、写在条件里、跟在 && / || 后面、写在 ( … ) 里；`cat /dev/null | export Q=1`
   *  之后再写 `Q=2`，Q 没有导出），这样的赋值不一定是给环境变量的：不算每次都会执行的定义，列表里的说明也不说
   *  "变量已经用 export 导出过"。文件里另有每次都会执行、会影响当前终端的
   *  export（包括只写了 `export Q` 的一行；`Q=2` 写在它前面也算——Q 原来的值从此导出）时，这样的赋值改变的就是环境变量
   *  的值，照常算。PATH 不在此列：它本来就导出着，不带 export 的赋值照样改变它的值 */
  private static markUncertainBare(lines: FileLine[]): void {
    // 先收下不带 export 的赋值里出现过的变量名
    const bareNames: string[] = [];
    for (const fl of lines) {
      for (const ld of fl.laterDefs) {
        if (!ld.fromExport && ld.name !== 'PATH' && ld.name !== 'path' && bareNames.indexOf(ld.name) < 0) {
          bareNames.push(ld.name);
        }
      }
    }
    if (bareNames.length === 0) { return; }
    // 每次打开终端都会执行、会影响当前终端的 export 语句导出的变量
    const exported: string[] = [];
    const addName = (nm: string): void => {
      if (exported.indexOf(nm) < 0) { exported.push(nm); }
    };
    for (const fl of lines) {
      if (fl.isExport) {
        if (EnvFileModel.alwaysRuns(fl)) { addName(fl.exportName); }
        continue;
      }
      if (fl.lockKind === '') {
        // 只写了 `export Q` 的一行（没有赋值）：Q 原来的值从此导出
        if (EnvFileModel.alwaysRuns(fl)) {
          for (const bn of bareNames) {
            if (EnvFileModel.nameOnlyExport(fl.text, bn)) { addName(bn); }
          }
        }
        continue;
      }
      // 不解析的定义行：第一处赋值出自 export 语句的（不带 export 的赋值开头的那种除外）
      if (fl.lockKind !== 'bare' && fl.lockedNames.length > 0 && EnvFileModel.alwaysRuns(fl)) { addName(fl.lockedNames[0]); }
      // `export JAVA_HOME PATH=…`：只导出名字的变量也从此导出
      if (fl.lockKind === 'names' && EnvFileModel.alwaysRuns(fl)) {
        for (const nx of fl.nameExports) { addName(nx); }
      }
      for (const ld of fl.laterDefs) {
        if (ld.fromExport && ld.alwaysRuns && !ld.piped && !ld.bgRun) { addName(ld.name); }
      }
    }
    for (const fl of lines) {
      for (const ld of fl.laterDefs) {
        if (!ld.fromExport && ld.name !== 'PATH' && ld.name !== 'path' && exported.indexOf(ld.name) < 0) {
          ld.exportUncertain = true;
          ld.alwaysRuns = false;
        }
      }
    }
  }

  /** 值是不是整个被一对引号包住：是就返回那种引号（' 或 "），否则返回 ''。只看首尾两个字符不够：
   *  `'a'"b"'c'` 首尾都是单引号，其实是三段拼起来的（值是 abc，不是带引号的字面量）。单引号里没有
   *  转义，第一个 ' 就是结束；双引号里的 \x 是转义，收尾的 " 必须正好在最后一个字符上。
   *  命令替换 $(…) 和反引号里面的引号属于那段代码，不是外层双引号的结束：`"$( echo ")" )"`、
   *  ``"`echo "x"`"`` 整个是一段双引号里的命令替换（哪些字符属于代码按 codeMask 认） */
  private static wholeQuoted(val: string): string {
    if (val.length < 2) { return ''; }
    const q: string = val.charAt(0);
    if (q === "'") { return val.indexOf("'", 1) === val.length - 1 ? "'" : ''; }
    if (q === '"') {
      const mask: number[] = EnvFileModel.codeMask(val, '"');
      for (let i: number = 1; i < val.length; i++) {
        if ((mask[i] & 1) === 1 || (mask[i] & 2) === 2) { continue; }
        if (val.charAt(i) === '"') { return i === val.length - 1 ? '"' : ''; }
      }
    }
    return '';
  }

  /** 一行（骨架 + 原文）是不是缺了后半段：重定向的操作符后面没有文件名（`echo hi >`、单独的 `cat <<`）、
   *  单独的 else / elif … / function / then / do / in / coproc、没有 ]] 的 [[。这样的行放在文件末尾时，
   *  后面追加的行会被 shell 当成它的后半段。
   *  操作符后面有没有词要看原文：引号里的内容在骨架里是空白，`echo done > "$f"`、`cat < "$f"` 的骨架
   *  和缺了文件名的写法一样，只看骨架会把它们误判成没写完，这样的文件不能新增变量。
   *  操作符紧贴着前面的词时也是操作符（`cat<<`、`cat<`、`echo hi>`、`ls>>`、`echo hi>#c`）：shell 把
   *  没加引号的 < > 永远当作操作符，前面的词到它为止。要求操作符前面是空白或 ; & | 的话，这些写法放在
   *  文件末尾时会被当成已经写完，新加的行被接成它的文件名 */
  private static danglingTail(skeleton: string, raw: string): boolean {
    const s: string = skeleton.trim();
    if (s === '') { return false; }
    if (/^(else|elif[ \t]+[^;&|]*|function|function[ \t]+[A-Za-z_][A-Za-z0-9_:#-]*|then|do|in|coproc)$/.test(s) ||
      /[ \t]function[ \t]*$/.test(s) || (/\[\[/.test(s) && !/\]\]/.test(s))) {
      return true;
    }
    if (!/([0-9]*>{1,2}|[0-9]*<{1,3}|[0-9]*<<-|[0-9]*<&|[0-9]*>&|&>{1,2}|<>)$/.test(s)) {
      return false;
    }
    return EnvFileModel.tailIsBlank(skeleton, raw, s.length);
  }

  /** skeleton 里以 at（不含）结尾的操作符后面还有没有词，要看原文：引号里的词、转义的字符、命令替换在
   *  骨架里都是空白。骨架到注释为止，所以注释不算词（`echo hi > # c` 仍然缺文件名）。
   *  at 是按去掉两头空白的骨架算出来的下标 */
  private static tailIsBlank(skeleton: string, raw: string, at: number): boolean {
    const from: number = skeleton.length - skeleton.replace(/^[ \t\r]+/, '').length + at;
    return raw.substring(from, skeleton.length).trim() === '';
  }

  /** 读到文件末尾还没有结束的结构（没有闭合的 if / for / while / case / 函数，没有写完的引号、
   *  行尾反斜杠、here-document）是从哪一行开始的（下标，从 0 数）；文件闭合完好返回 -1。
   *  这时在文件末尾追加的行会落进那段结构里：写在没闭合的 if 里就成了有条件的定义，
   *  接在没写完的引号后面就成了上一个值的一部分——DevBox 不往这样的文件末尾追加行 */
  static openTail(lines: FileLine[]): number {
    if (lines.length === 0) { return -1; }
    return lines[lines.length - 1].openTail;
  }

  /** 从 s 起第一个写在文件顶层的行的下标：跳过还在条件 / 循环 / 函数里的行（含结束它的 fi / done）
   *  和上一条命令的续行。返回 lines.length 表示一直到文件末尾都没出去 */
  private static topLevelAfter(lines: FileLine[], s: number): number {
    let i: number = s;
    while (i < lines.length && (lines[i].inCompound || lines[i].continuation)) { i++; }
    return i;
  }

  /** 不晚于 s 的最后一个位置，插在这里不落进条件 / 循环 / 函数，也不拆开多行命令：
   *  s 落在一段代码块里时退到它的起始行之前 */
  private static topLevelBefore(lines: FileLine[], s: number): number {
    let i: number = s;
    while (i > 0 && (lines[i].continuation || lines[i - 1].inCompound || lines[i - 1].continuation ||
      lines[i - 1].compoundOpen)) { i--; }
    return i;
  }

  /** line 里从 p 开始是不是关键字 word（后面是空白或者分隔符 ; & | ( )），而且它在一条命令的开头：
   *  前面（跳过空白）是行首，或者 ; & | ( { 、反引号 中的一个。用在命令替换里认 case / esac——写在参数
   *  位置的同名单词（`$(echo case x)`）不算 */
  private static wordAt(line: string, p: number, word: string): boolean {
    if (!line.startsWith(word, p)) { return false; }
    const after: string = p + word.length < line.length ? line.charAt(p + word.length) : ' ';
    if (!/[ \t;&|()]/.test(after)) { return false; }
    let q: number = p - 1;
    while (q >= 0 && (line.charAt(q) === ' ' || line.charAt(q) === '\t')) { q--; }
    return q < 0 || /[;&|({`]/.test(line.charAt(q));
  }

  /** 一行（骨架）里处在一条命令开头的 export：返回每个 export 在骨架里的起始位置（从左到右），
   *  depths 里跟着记下每个 export 所在的位置外面套着几层这一行自己开的代码块（if / for / case / 函数 / 花括号组 /
   *  子 shell），什么位置算一条命令的开头见 commandStarts */
  private static exportHits(skeleton: string, depths: number[], casePattern: boolean = false): number[] {
    const out: number[] = [];
    const all: number[] = [];
    const starts: number[] = EnvFileModel.commandStarts(skeleton, all, casePattern);
    for (let k: number = 0; k < starts.length; k++) {
      const p: number = starts[k];
      if (skeleton.startsWith('export', p) &&
        (p + 6 >= skeleton.length || /[ \t\r;&|(){}]/.test(skeleton.charAt(p + 6)))) {
        out.push(p);
        depths.push(all[k]);
      }
    }
    return out;
  }

  /** 这一行的骨架写到 prefix（到某一处赋值之前的部分）为止，行首还开着的代码块是不是都关上了：
   *  `fi; export V=2`、`}; export V=2` 的后一处写在了文件顶层。按 prefix 把代码块栈重放一遍（用行首那一份的
   *  副本），栈空了才算 */
  private static topLevelAt(prefix: string, startBlocks: string[]): boolean {
    const sim: string[] = startBlocks.slice();
    const noGhosts: PendingClose[] = [];
    EnvFileModel.compoundDelta(prefix, sim, true, false, noGhosts, -1);
    return EnvFileModel.effCount(sim) === 0;
  }

  /** 文件里用 export 定义过的变量名：后面不带 export 的同名赋值（`export V=1` 之后再写 `V=2`，
   *  V 的值变成 2）改变的是这个已经导出的变量的值，算它的一处定义。没有 export 过的变量
   *  （HISTSIZE 这类 shell 变量）不在此列：给它们赋值不影响终端的环境。写在条件里、不解析的行里、值跨了多行的
   *  export 都算；export 这个词写在上一行行尾的（`export \` 换行 `V=3`）看两行合起来的骨架。只认处在一条命令
   *  开头的 export（见 exportHits）：`echo export V=1` 里的 export 只是一个词。
   *  这里只看文件里有没有 export 过；这个 export 是不是每次都会执行，读完整个文件以后再单独看（见 markUncertainBare） */
  private static exportedNames(lines: string[]): string[] {
    const out: string[] = [];
    let bsSkel: string = '';
    // 用行尾反斜杠接到下一行的那条 export 语句：写出 export 的那一行的原文、export 在其中的位置
    let bsRaw: string = '';
    let bsAt: number = -1;
    // 和 parse 一样跟着扫描器的状态走：上一行没写完的引号 / 命令替换的续行、here-document 的正文都不是代码。
    // 每一行单独扫描的话，here-document 正文里的 `export Q=1` 也会算成定义，后面不带 export 的 `Q=2` 跟着列进
    // 变量列表（Q 没有导出）
    let carry: LineScan = new LineScan();
    let heredoc: string = '';
    let heredocTab: boolean = false;
    let heredocNever: boolean = false;
    for (const line of lines) {
      if (heredoc !== '' || heredocNever) {
        const body: string = line.replace(/\r$/, '');
        if (!heredocNever && (heredocTab ? body.replace(/^\t+/, '') : body) === heredoc) {
          heredoc = '';
          heredocTab = false;
        }
        continue;
      }
      const scan: LineScan = EnvFileModel.scanLine(EnvFileModel.withoutBom(line), carry);
      carry = scan;
      if (scan.heredoc !== '') {
        heredoc = scan.heredoc;
        heredocTab = scan.heredocTab;
      } else if (scan.heredocLoose) {
        heredocNever = true;
      }
      const base: number = bsSkel.length;
      const skel: string = bsSkel === '' ? scan.skeleton : bsSkel + scan.skeleton;
      const depths: number[] = [];
      const hits: number[] = EnvFileModel.exportHits(skel, depths);
      const text: string = line.replace(/\r$/, '');
      for (const p of hits) {
        if (p >= base) {
          // export 写在这一行上：变量名也从这一行读
          if (scan.end === '\\' && p + 6 <= text.length) {
            bsRaw = text;
            bsAt = p - base;
          }
          const nm: string = EnvFileModel.nameAfterExport(text.substring(p - base + 6));
          if (EnvFileModel.isValidVarName(nm) && out.indexOf(nm) < 0) { out.push(nm); }
          continue;
        }
        // export 这个词是前面的行写下的：写出 export 的那一行必须是用行尾反斜杠把这条语句接到这一行的
        // （`export \` 换行 `V=3`）；`export A=1; \` 换行 `B=2` 里 B=2 是另一条命令，没有导出
        if (bsAt < 0 || bsAt + 6 > bsRaw.length || !EnvFileModel.exportTailOpen(bsRaw.substring(bsAt + 6))) { continue; }
        const nm2: string = EnvFileModel.nameAfterExport(text);
        if (EnvFileModel.isValidVarName(nm2) && out.indexOf(nm2) < 0) { out.push(nm2); }
      }
      if (scan.end === '\\') {
        bsSkel = skel;
      } else {
        bsSkel = '';
        bsAt = -1;
      }
    }
    return out;
  }

  /** export 这个词后面（原文）紧跟的变量名：跳过空白，读到不是变量名字符为止。后面不是变量名的返回 '' */
  private static nameAfterExport(t: string): string {
    let s: number = 0;
    while (s < t.length && (t.charAt(s) === ' ' || t.charAt(s) === '\t')) { s++; }
    let e: number = s;
    while (e < t.length && /[A-Za-z0-9_]/.test(t.charAt(e))) { e++; }
    return t.substring(s, e);
  }

  /** DevBox 不解析的定义行里，从某一处 export 语句（hits 里的第 hit 处——它在这一行骨架里的位置，skel 是拼上前面
   *  几行之后的骨架、base 是加在前面的长度；它外面套着这一行自己开的 depth 层代码块，行首还开着的代码块有
   *  openCount 个）开始的一条语句里的各处赋值：export 后面的第一处，和同一条语句里一处接一处连写的
   *  （`export PATH="/b" PATH="/c"`，执行完 PATH 是 /c）。按先后次序返回；第一处不是赋值时
   *  返回空数组。kw：从这一处到变量名之间隔着的字数（export 后面是 6，不带 export 的赋值是 0）。
   *  这一处是 `NAME+=值` 的写法时（`export V+=2`、不带 export 的 `V+=2`、同一条语句里排在后面的 `A=1 V+=2`）：
   *  按 `NAME=值` 同样的办法读，读出来的第一处记成"接在原来的值后面" */
  private static laterDefs(raw: string, skel: string, hit: number, depth: number, openCount: number,
    inList: boolean, startBlocks: string[], lineClosed: boolean, base: number, kw: number): LaterDef[] {
    const tail: string = skel.substring(base + hit + kw).replace(/^[ \t]+/, '');
    let e: number = 0;
    while (e < tail.length && /[A-Za-z0-9_]/.test(tail.charAt(e))) { e++; }
    const nm: string = tail.substring(0, e);
    const rt: string = raw.substring(hit + kw).replace(/^[ \t]+/, '').replace(/\r$/, '');
    const plus: boolean = tail.charAt(e) === '+' && tail.charAt(e + 1) === '=';
    // 名字和 = 之间不能有空白（同文件顶层的定义）
    if (e === 0 || tail.charAt(e + (plus ? 1 : 0)) !== '=' || !EnvFileModel.isValidVarName(nm) ||
      !rt.startsWith(nm + (plus ? '+=' : '='))) { return []; }
    // `NAME+=值` 按 `NAME=值` 读：值的部分完全一样，后面的管道、&、别的命令也照常看
    const art: string = plus ? nm + '=' + rt.substring(nm.length + 2) : rt;
    // 这一处写不在文件顶层：层数（行首开着的 + 这一行里净开的）为 0，并且行首开着的都已在它前面关上
    const prefix: string = skel.substring(0, base + hit);
    let top: boolean = false;
    if (!inList && openCount + depth === 0) { top = depth >= 0 || EnvFileModel.topLevelAt(prefix, startBlocks); }
    // 这一处前面的部分（去掉空白；紧挨着的 time / command / builtin 和它们的选项、前面是 { …; } 组的 { 去掉以后再看）
    const before: string = EnvFileModel.stripPrefixWords(prefix.replace(/[ \t\r]+$/, ''))
      .replace(/\{[ \t\r]*$/, '').replace(/[ \t\r]+$/, '');
    // 前面是 && / || / | 的，执行与否取决于前面的命令；写在管道里的（后面接着 |）、放在后台执行的（后面接着单个的 &）
    // 不一定影响当前的终端；写在 { … } 组里、组的后面接着管道或者 & 的也是（整组在子 shell 里执行）
    const piped: boolean = /(^|[^|])\|&?$/.test(before) || EnvFileModel.pipeAfter(art) ||
      EnvFileModel.groupTailKind(skel, base + hit) !== '';
    const bgRun: boolean = !piped && EnvFileModel.bgAfter(art);
    const always: boolean = top && !/(&&|\|\||\|)$/.test(before) && !piped && !bgRun;
    const out: LaterDef[] = EnvFileModel.assignChain(art, always, lineClosed);
    for (const ld of out) {
      ld.piped = piped;
      ld.bgRun = bgRun;
    }
    if (plus && out.length > 0) { out[0].append = true; }
    return out;
  }

  /** 从变量名开始的一段原文里一处接一处连写的赋值（`PATH="/b" PATH="/c"`，接在上一行行尾反斜杠后面的
   *  `B=2 C=3`）：各算一处，按先后次序返回。第一处不是赋值时返回空数组 */
  private static assignChain(text: string, always: boolean, lineClosed: boolean): LaterDef[] {
    const out: LaterDef[] = [];
    let t: string = text;
    for (let guard: number = 0; guard < 64; guard++) {
      const eq: number = t.indexOf('=');
      if (eq <= 0 || !EnvFileModel.isAssign(t)) { break; }
      // 排在后面的 `V+=2`（`export A=1 V+=2`、`export V+=x V+=y`）同样一处接一处地算（`export V=1`
      // 之后再写 `export V+=x V+=y`，V 是 1xy）
      const ap: boolean = EnvFileModel.isAppendAssign(t);
      const ld: LaterDef | null = EnvFileModel.assignDef(EnvFileModel.assignName(t), t.substring(eq + 1), always, lineClosed);
      if (ld === null) { break; }
      if (ap) { ld.append = true; }
      out.push(ld);
      t = ld.tail;
      if (t === '') { break; }
    }
    return out;
  }

  /** text 从 from 起是不是一个重定向的操作符（`>`、`>>`、`>|`、`<`、`<>`、`<<`、`<<-`、`<<<`、`<&`、`>&`，
   *  前面可以带文件描述符的数字 `2>`、`2>&1`；`&>`、`&>>` 是不带数字的写法）：是就返回操作符的长度，不是返回 0。
   *  `&` 后面不是 > 的是放在后台执行的 &，不是重定向 */
  private static redirLen(text: string, from: number): number {
    let p: number = from;
    while (p < text.length && /[0-9]/.test(text.charAt(p))) { p++; }
    if (text.startsWith('&>', p)) { return p === from ? p + 2 - from : 0; }
    if (text.startsWith('<<<', p) || text.startsWith('<<-', p)) { return p + 3 - from; }
    if (text.startsWith('<<', p) || text.startsWith('<>', p) || text.startsWith('<&', p) || text.startsWith('>>', p) ||
      text.startsWith('>&', p) || text.startsWith('>|', p)) { return p + 2 - from; }
    if (p < text.length && (text.charAt(p) === '>' || text.charAt(p) === '<')) { return p + 1 - from; }
    return 0;
  }

  /** rawTail（原文）是不是以一处重定向开头：是就返回它的目标（文件名 / 文件描述符 / here-document 的结束标记，
   *  按值的办法读，带引号的文件名算一个词）之后的原文；不是重定向返回 null。操作符后面没有目标时返回 '' */
  private static afterRedirection(rawTail: string): string | null {
    const len: number = EnvFileModel.redirLen(rawTail, 0);
    if (len === 0) { return null; }
    let p: number = len;
    while (p < rawTail.length && (rawTail.charAt(p) === ' ' || rawTail.charAt(p) === '\t')) { p++; }
    const target: string = rawTail.substring(p);
    if (target === '') { return ''; }
    const te: number = EnvFileModel.valueEnd(target);
    if (te <= 0) { return ''; }
    return target.substring(te);
  }

  /** rawTail 开头的空白和一处接一处连写的重定向之后还剩什么（`2>/dev/null | cat` 的 `| cat`、`&>` 后面的 ''） */
  private static afterRedirects(rawTail: string): string {
    let rest: string = rawTail;
    for (let guard: number = 0; guard < 16; guard++) {
      let p: number = 0;
      while (p < rest.length && (rest.charAt(p) === ' ' || rest.charAt(p) === '\t')) { p++; }
      rest = rest.substring(p);
      const next: string | null = EnvFileModel.afterRedirection(rest);
      if (next === null) { break; }
      rest = next;
    }
    return rest;
  }

  /** 赋值的原文（从变量名开始，`NAME=值 …`）里，一处接一处连写的赋值之后还剩什么：'' 后面没有别的词
   *  （值和行尾之间只有空白、注释、重定向的也算）；别的返回值是剩下部分的原文（`; export PATH`、`| cat`、`&`，
   *  由调用方看它的开头）；null = 赋值后面紧跟着别的词，是那一条命令自己的环境（`PATH="/b" somecmd`，
   *  执行完 PATH 没有变），不是给当前终端的赋值。
   *  赋值和管道 / 后台执行的 & 之间隔着重定向的写法（`export V=9 2>/dev/null | cat`、`export V=9 >/dev/null &`），
   *  把重定向当成"别的词"的话：要么整条算成那一条命令自己的环境，要么算不出后面接着的管道和 &，值照样算进
   *  生效值（执行完 V 没有值） */
  private static afterAssigns(rawTail: string): string | null {
    const cut: number = DevEnvPaths.commentCutIndex(rawTail);
    let rest: string = (cut >= 0 ? rawTail.substring(0, cut) : rawTail).replace(/\r$/, '');
    for (let guard: number = 0; guard < 64; guard++) {
      rest = EnvFileModel.afterRedirects(rest);
      if (rest === '') { return ''; }
      // 值后面只剩行尾的反斜杠（`V=2 \` 换行 …）：语句接到下一行，这一行上后面有没有别的命令还不知道，按"后面没有
      // 别的词"返回；接上下一行以后再按整条语句重新看（见 parse 里对续行的处理）。当成"别的词"的话，整条算成
      // 那一条命令自己的环境：`V=2 \` 后面是一个空行时 V 的值照样改变，变量列表里却没有它，
      // PATH 的重设也漏判
      if (rest === '\\') { return ''; }
      if (/^[;&|)}]/.test(rest)) { return rest; }
      if (!EnvFileModel.isAssign(rest)) { return null; }
      const after: string = rest.substring(rest.indexOf('=') + 1);
      // 数组赋值（zsh 的 `path=(…)`）的值读不出来：按不是临时赋值处理
      if (after.charAt(0) === '(') { return ''; }
      const e: number = EnvFileModel.valueEnd(after);
      if (e <= 0) { return ''; }
      rest = after.substring(e);
    }
    return '';
  }

  /** export 语句（或者一处赋值）的后面是放在后台执行的 &（不是 &&，也不是重定向 &> / &>>）：后台的命令在子 shell 里
   *  执行，不一定影响当前的终端（`export V=1 &` 执行完 V 没有值）。rawTail 是它后面的原文 */
  private static bgAfter(rawTail: string): boolean {
    const r: string | null = EnvFileModel.afterAssigns(rawTail);
    return r !== null && /^&([^&>]|$)/.test(r);
  }

  /** 骨架 skel 里从 j 起跳过空白和重定向之后的位置：引号里的目标在骨架里是空白，目标读到下一个空白或者
   *  分隔符为止 */
  private static afterSkelRedirs(skel: string, j: number): number {
    let p: number = j;
    for (let guard: number = 0; guard < 16; guard++) {
      while (p < skel.length && /[ \t\r]/.test(skel.charAt(p))) { p++; }
      const len: number = EnvFileModel.redirLen(skel, p);
      if (len === 0) { break; }
      let q: number = p + len;
      while (q < skel.length && !/[ \t\r|&;)]/.test(skel.charAt(q))) { q++; }
      p = q;
    }
    return p;
  }

  /** skel（这一行的骨架，或者拼上前面几行之后的骨架）里把 hit（一处 export 的位置）包在最里面的 { … } 组，在
   *  这一行上闭合之后接着的是管道（`{ export V=9; } | cat`）还是放在后台执行的 &（`{ export V=9; } &`）：
   *  返回 '|' 或 '&'。hit 不在 { … } 组里面、组在这一行上没有闭合、闭合后面是别的（或者什么都没有）的返回 ''。
   *  { … } 组在当前 shell 里执行，但整组放进管道或者后台时是在子 shell 里执行的，里面的定义不一定影响当前的
   *  终端（执行完 V 没有值）。只看 export 自己后面接的是什么的话，这样的定义会算进生效值
   *  。{ 和 } 只有自己是一个词时才是代码块的括号（见 commandStarts） */
  private static groupTailKind(skel: string, hit: number): string {
    let depth: number = 0;
    let prev: string = '';
    let i: number = 0;
    while (i < hit && i < skel.length) {
      const c: string = skel.charAt(i);
      if (c === '{') {
        if (i + 1 >= skel.length || /[ \t\r}]/.test(skel.charAt(i + 1))) { depth++; }
      } else if (c === '}' && depth > 0) {
        if (prev !== '' && /[ \t\r;{]/.test(prev)) { depth--; }
      }
      prev = c;
      i++;
    }
    if (depth <= 0) { return ''; }
    while (i < skel.length) {
      const c: string = skel.charAt(i);
      if (c === '}') {
        if (prev !== '' && /[ \t\r;{]/.test(prev)) {
          depth--;
          if (depth === 0) {
            const after: string = skel.substring(EnvFileModel.afterSkelRedirs(skel, i + 1));
            if (/^\|&?([^|]|$)/.test(after)) { return '|'; }
            if (/^&([^&>]|$)/.test(after)) { return '&'; }
            return '';
          }
        }
      } else if (c === '{') {
        if (i + 1 >= skel.length || /[ \t\r}]/.test(skel.charAt(i + 1))) { depth++; }
      }
      prev = c;
      i++;
    }
    return '';
  }

  /** 一行只有赋值、后面紧跟着别的命令时（`PATH="/b" somecmd`、`PATH="/b" X=1 cmd`），这些赋值只是那一条命令自己的
   *  环境，执行完当前终端里什么都没变。t 是从变量名开始的原文 */
  private static assignIsTemp(t: string): boolean {
    if (!/^[A-Za-z_][A-Za-z0-9_]*=/.test(t)) { return false; }
    return EnvFileModel.afterAssigns(t) === null;
  }

  /** 文本 text 里有没有给变量 name 赋值的写法（`NAME=`，前面不是变量名里的字符） */
  private static assignsNameIn(text: string, name: string): boolean {
    let p: number = 0;
    for (let guard: number = 0; guard < 256; guard++) {
      const k: number = text.indexOf(name + '=', p);
      if (k < 0) { return false; }
      if (k === 0 || !/[A-Za-z0-9_]/.test(text.charAt(k - 1))) { return true; }
      p = k + 1;
    }
    return false;
  }

  /** export 前面的那一段代码（已经去掉了行尾的 export），去掉紧挨着 export 的 time / command / builtin 和它们的选项
   *  （`cat /dev/null | time -p export V=2`）：这些词不改变它前面的管道和条件（这一句执行完 V 没有值，
   *  和不写 time 一样）。停在别的词上：`echo time && export A=1` 去掉 && 以后是 echo time，不往前去 */
  private static stripPrefixWords(t: string): string {
    let s: string = t.replace(/[ \t\r]+$/, '');
    for (let n: number = 0; n < 8; n++) {
      const sp: number = Math.max(s.lastIndexOf(' '), s.lastIndexOf('\t'));
      const word: string = s.substring(sp + 1);
      if (word === 'time' || word === 'command' || word === 'builtin' || /^-[A-Za-z]+$/.test(word)) {
        s = s.substring(0, sp + 1).replace(/[ \t\r]+$/, '');
      } else {
        break;
      }
    }
    return s;
  }

  /** 写出 export 的那一行上、export 这个词后面的原文（t）是不是把这条语句用行尾反斜杠接到了下一行：export 后面
   *  可以带着几处赋值和重定向（`export \`、`export A=1 \`、`export A=1 2>/dev/null \`、`export A=1 B=2 \`）。
   *  export 和行尾之间是别的命令的（`export A=1; \`、`export A=1 && \`、`export A=1 | cat \`）：分号、&&、管道
   *  已经结束了 export 这条语句，下一行是另一条命令（下一行上的赋值没有导出） */
  private static exportTailOpen(t: string): boolean {
    let rest: string = t;
    for (let guard: number = 0; guard < 16; guard++) {
      rest = EnvFileModel.afterRedirects(rest).replace(/^[ \t]+/, '');
      if (!EnvFileModel.isAssign(rest)) { break; }
      const lds: LaterDef[] = EnvFileModel.assignChain(rest, true, true);
      if (lds.length === 0) { break; }
      rest = lds[lds.length - 1].tail;
    }
    return rest.replace(/^[ \t]+/, '') === '\\';
  }

  /** export 这个词写在上一行的行尾（`export \` 换行 `V=3`、`export A=1 \` 换行 `B=2 C=3`）、后面的赋值写在这一行的
   *  跨行定义：整个定义记在写出 export 的那一行（prev）上，按值跨了多行的定义只读展示。哪一行都不算的话，变量列表里
   *  没有它。续行可以缩进（`export \` 换行 `   GOPATH=…`，只认顶着行首写的时，
   *  缩进的续行会整个漏掉）；同一行上可以有好几处赋值（不能只认第一处）；上一行上 export 后面自己带着第一处赋值时
   *  （`export A=1 \` 换行 `B=2`），不能把 A 的值覆盖成 B 的；这条语句不一定执行时（`false && export \` 换行
   *  `V=2`，V 的值不变）、写在管道里、放在后台执行时不算每次都执行。
   *  语句接到第三行以后时，第二个续行上的赋值不能把第一处的值覆盖（`export \` 换行 `EDITOR=vim \` 换行
   *  `VISUAL="$EDITOR"`，不然 EDITOR 显示成 $EDITOR）；上一行上别的语句的定义已经记在第一处时（`export A=1; export \` 换行
   *  `V=2`）也不能覆盖；续行上没有赋值、只有管道或者放在后台执行的 & 的（`export V=9 \` 换行 `2>/dev/null | cat`）
   *  也要看，不然这条语句被算成每次都执行（V 没有变）；export 和管道之间隔着 time / command / builtin
   *  的（`cat /dev/null | time export \` 换行 `V=2`）要认出前面是管道。
   *  skel / hit / depth：两行合起来的骨架、export 在其中的位置、它外面套着这一行自己开的几层代码块 */
  private static exportTailDef(raw: string, skel: string, hit: number, depth: number, openCount: number, inList: boolean,
    startBlocks: string[], lineClosed: boolean, prev: FileLine): void {
    const rt: string = raw.replace(/\r$/, '').replace(/^[ \t]+/, '');
    const prefix: string = skel.substring(0, hit);
    // export 这个词前面的部分（去掉行尾的 export 和它前面的空白；紧挨着的 time / command / builtin 和它们的选项；
    // 前面是 { …; } 组的去掉 { 以后再看）
    const before: string = EnvFileModel.stripPrefixWords(prefix.replace(/[ \t\r]+$/, '').replace(/export$/, ''))
      .replace(/\{[ \t\r]*$/, '').replace(/[ \t\r]+$/, '');
    // export 这个词前面就是管道的（`cat /dev/null | export \` 换行 `V=2`、`cat /dev/null | time export \` 换行 `V=2`）
    const pipeBefore: boolean = /(^|[^|])\|&?$/.test(before);
    // 这个 export 的前面是分号、&& / || 或者放在后台执行的 &（`export V=1; export \`、`export A=1 && export \` 换行 `V=2`）：
    // 接到下一行上的是另一条语句，上一行上已经记下的定义不属于它。这条语句后面接的管道、&，和前面是 && / || 的
    // 标记，都记在整行上是不对的：`export V=1; export \` 换行 `V=2 | cat` 的生效值会显示成 2（shell 里是 1），
    // `export A=1 && export \` 换行 `V=2` 的 A=1 也会被当成不一定执行。前面是管道的（`cat /dev/null | export \`）整条管道
    // 都在子 shell 里执行，不算这种情况；上一行上记下的第一处赋值就是这条语句自己的（`echo hi; export \` 换行
    // `V=2 \`、换行 `&`）时标记照记
    const earlierStmt: boolean = /(;|&&|\|\||&)$/.test(before);
    const foreign: boolean = earlierStmt && prev.lockKind !== '' && !prev.tailOwn;
    let top: boolean = false;
    if (!inList && openCount + depth === 0) { top = depth >= 0 || EnvFileModel.topLevelAt(prefix, startBlocks); }
    if (!EnvFileModel.isAssign(rt)) {
      // 续行上没有赋值，只有重定向和管道、或者放在后台执行的 &（`export V=9 \` 换行 `2>/dev/null | cat`、换行 `&`）：
      // 整条 export 语句写在管道里、放在后台执行，不一定影响当前的终端（执行完 V 没有变）。续行上
      // 没有赋值时也要看，不然这条语句被算成每次都执行。后面是别的命令的（`&& export V=3`）是另一条
      // 语句，由这一行自己按普通的定义处理
      const tail: string | null = EnvFileModel.afterAssigns(rt);
      const pipeTail: boolean = (tail !== null && /^\|&?([^|]|$)/.test(tail)) ||
        EnvFileModel.groupTailKind(skel, hit) !== '';
      const bgTail: boolean = !pipeTail && tail !== null && /^&([^&>]|$)/.test(tail);
      if (pipeBefore || pipeTail || bgTail) {
        // 上一行上记下的定义属于前面的语句时（见 foreign），标记不记到那一行上。这条语句自己的各处赋值（前面续行上
        // 记下的 tailOpen 的那些）不用在这里改：parse 读取这一行时已经按整条语句重新标过（见 parse 里对续行的处理）
        if (!foreign) {
          prev.piped = true;
          prev.bgRun = prev.bgRun || bgTail;
        }
      }
      // `export A=1; export \` 换行 `export V=2`：合起来是 `export export V=2`，第二个 export 只是 export 的一个参数
      // （bash 报它不是有效的标识符，V=2 照样导出）。去掉这个多余的 export，按赋值读，不然这一行上的赋值
      // 会漏掉
      if (/^export[ \t]/.test(rt)) {
        EnvFileModel.exportTailDef(rt.substring(6), skel, hit, depth, openCount, inList, startBlocks, lineClosed, prev);
      }
      return;
    }
    // 这一行上赋值后面接着管道或者 & 的（`export V=9 \` 换行 `V=2 | cat`）、写在 { … } 组里而组后面接着管道或者 & 的：
    // 不一定影响当前的终端
    const pipeTail: boolean = EnvFileModel.pipeAfter(rt) || EnvFileModel.groupTailKind(skel, hit) !== '';
    // 放在后台执行的 & 后面不再接别的（`V=2 &`；`V=2 &` 后面再接管道的不算后台）
    const bgTail: boolean = !pipeTail && EnvFileModel.bgAfter(rt);
    // 这条语句自己是不是写在管道里、放在后台执行、前面是 && / ||
    const stmCond: boolean = /(&&|\|\|)$/.test(before);
    // 管道和后台执行的标记会留在首行上，这条语句后面的续行上再有管道时不能把它冲掉：只往里添，不覆盖。
    // 上一行上记下的定义属于前面的语句时（见 foreign）不往上一行上记，只记在这条语句自己的各处赋值上
    if (!foreign) {
      prev.piped = prev.piped || pipeBefore || pipeTail || bgTail;
      prev.bgRun = prev.bgRun || bgTail;
      prev.afterCmdCond = stmCond;
    }
    const stmPiped: boolean = foreign ? (pipeBefore || pipeTail || bgTail) : prev.piped;
    const stmBg: boolean = foreign ? bgTail : prev.bgRun;
    const always: boolean = top && !stmCond && !stmPiped && !stmBg;
    const chain: LaterDef[] = EnvFileModel.assignChain(rt, always, lineClosed);
    if (chain.length === 0) { return; }
    prev.spansLines = true;
    // 这条语句的第一处赋值记在上一行上要趁现在：上一行上 export 后面没有别的赋值（`export \` 换行 `V=3`、换行
    // `EDITOR=vim \` 换行 `VISUAL="$EDITOR"`），也还没有记下过别的定义。记过以后不能再记——语句接到第三行以后、
    // 上一行上别的语句的定义已经记在第一处（`export A=1; export \` 换行 `V=2`、`V=5; export \` 换行 `A=1`）、第一处
    // 赋值写在上一行上（`export A=1 \` 换行 `B=2`，contTail）时都是：每一个续行都当成第一处的话，前面记下的值会被
    // 覆盖。记没记过看 lockKind 是不是还空着（contTail 的行 lockKind 也不空），所以要在下面给它
    // 赋值之前判断。第一处赋值记在上一行上（lockValue）而不是续行的各处里：列表里算生效值、判断前面的定义能不能
    // 改写，都按"这一行的第一处赋值"看它引用没引用变量自己（`export X=$X:1` 之后 `export \` 换行 `X=$X:2`，前面
    // 那一行可以改）
    const fresh: boolean = prev.lockKind === '';
    if (prev.lockKind === '') { prev.lockKind = 'spans'; }
    let from: number = 0;
    if (fresh && chain[0].append) {
      // 第一处就是 `V+=2` 的写法（`export` 这个词后面是行尾反斜杠、下一行开始写 `V+=2`）：没有会覆盖前面定义的
      // 第一处，这一处接在原来的值后面（和写在行首的 `export V+=2` 同样处理）。把它当成第一处的值的话，`export V=1`
      // 之后这样写的 V 会显示成 2（shell 里是 12）
      const first: LaterDef = chain[0];
      first.piped = stmPiped;
      first.bgRun = stmBg;
      first.tailOpen = true;
      prev.laterDefs.push(first);
      prev.lockKind = 'append';
      prev.lockedNames.push(first.name);
      from = 1;
    } else if (fresh) {
      const first: LaterDef = chain[0];
      prev.lockValue = first.value;
      prev.lockQuote = first.quote;
      prev.lockValueKnown = first.valueKnown;
      prev.tailOwn = true;
      if (prev.lockedNames.indexOf(first.name) < 0) { prev.lockedNames.push(first.name); }
      from = 1;
    }
    // 第一处以外的赋值各算一处（同一行上的 `A=1 B=2`、上一个续行上的 `export A=1 \` 换行 `B=2`）。语句接到第三行时
    // （`export A=1 \` 换行 `B=2 \` 换行 `C=3`）同样：首行上的第一处赋值始终是 A 的
    for (; from < chain.length; from++) {
      const ld: LaterDef = chain[from];
      ld.piped = stmPiped;
      ld.bgRun = stmBg;
      // 这条语句后面还有续行：续行上再出现管道、放在后台执行的 & 时，这一处也要跟着改（见 parse 里读取续行时的处理）
      ld.tailOpen = true;
      prev.laterDefs.push(ld);
      if (prev.lockedNames.indexOf(ld.name) < 0) { prev.lockedNames.push(ld.name); }
    }
    // 前面续行上记下的各处赋值（tailOpen）不用在这里改：parse 读取这一行时已经按整条语句重新标过
    if (top) {
      // 写在文件顶层（前面最多只有 time 这样的命令）：和跟在别的命令后面的定义同样对待——跟在别的命令后面的
      // 同时记成"不在文件顶层"，算生效值时才会看它前面是不是 && / ||（见 alwaysRuns；这里把它改回"在文件顶层"的话，
      // `false && export \` 换行 `V=2` 会被算成每次都执行）
      prev.afterCmd = prefix.trim() !== '';
      if (prev.afterCmd) { prev.inCompound = true; }
    }
  }

  /** zsh 的 `repeat 次数`，后面只有次数这一个词，并且下一行代码以 do 开头：循环体写在后面的行上
   *  （`repeat 3` 换行 `do` … 换行 `done`），和 for / while 一样等着 do。次数后面跟着别的词的是简单形式
   *  （`repeat 3 cmd`，只是一条命令，不是代码块）；下一行不是 do 的也不算——不然文件里会留下一个等不到 done 的
   *  代码块（zsh 写法）。c 是 repeat 所在的词法单元，k 是 repeat 在它里面的词序号：
   *  次数和 repeat 通常在同一个词法单元里（commandTokens 按空白切词是在单元内部进行的） */
  private static repeatAwaitDo(toks: string[], c: number, k: number, lines: string[], i: number): boolean {
    let words: number = 0;
    const here: string[] = toks[c].split(/[ \t\r\f\v]+/);
    for (let q: number = k + 1; q < here.length; q++) {
      if (here[q] !== '') { words++; }
    }
    for (let q: number = c + 1; q < toks.length; q++) {
      const parts: string[] = toks[q].split(/[ \t\r\f\v]+/);
      for (const x of parts) {
        if (x !== '') { words++; }
      }
    }
    if (words !== 1) { return false; }
    return i >= 0 && EnvFileModel.nextCodeIsDo(lines, i);
  }

  /** 第 i 行（从 0 数）后面的第一行代码（跳过空行和注释行）是不是以 do 开头 */
  private static nextCodeIsDo(lines: string[], i: number): boolean {
    for (let j: number = i + 1; j < lines.length; j++) {
      const t: string = lines[j].replace(/\r$/, '').trim();
      if (t === '' || t.startsWith('#')) { continue; }
      const sk: string = EnvFileModel.scanLine(EnvFileModel.withoutBom(lines[j]), new LineScan()).skeleton.trim();
      return /^do([ \t\r\f\v;]|$)/.test(sk);
    }
    return false;
  }

  /** DevBox 不解析的定义行里，同一行后面的 PATH 赋值（`true && export PATH="/a:$PATH"; export PATH="/b"` 的
   *  PATH="/b"、不带 export 的 `time PATH="/b"`）有没有每次都会执行、并且不引用 $PATH 的：有，这一行执行完 PATH 就
   *  被重设了。只看第一处定义时，第一处不一定执行（前面是 && / ||、写在条件里、写在管道里）就整行不判，排在它
   *  前面的目录照样显示成生效，新目录也加到了不生效的位置 */
  private static laterPathReset(fl: FileLine, zshFile: boolean): boolean {
    for (const ld of fl.laterDefs) {
      if (ld.name !== 'PATH' && !(zshFile && ld.name === 'path')) { continue; }
      // 接在原来的值后面的赋值（`PATH+=:/x`）不会重设 PATH
      if (ld.append) { continue; }
      if (ld.alwaysRuns && ld.valueKnown && !EnvFileModel.selfReferences(ld.value, 'PATH', ld.quote)) { return true; }
    }
    return false;
  }

  /** export 语句的后面紧接着管道的 |（不是 ||）：rawTail 是 export 后面的原文（`V=2 | cat`、`A=1 B=2 | cat`、
   *  `"a b"| cat`，赋值和管道之间也可以隔着重定向，见 afterAssigns）。管道里的命令在子 shell 里执行，
   *  这条定义不一定影响当前的终端 */
  private static pipeAfter(rawTail: string): boolean {
    const rest: string | null = EnvFileModel.afterAssigns(rawTail);
    return rest !== null && /^\|&?([^|]|$)/.test(rest);
  }

  /** 从变量名开始的一段原文是不是一处赋值（`NAME=值`，或者接在原来的值后面的 `NAME+=值`） */
  private static isAssign(token: string): boolean {
    return /^[A-Za-z_][A-Za-z0-9_]*\+?=/.test(token);
  }

  /** 赋值 `NAME=值` / `NAME+=值` 的变量名；不是赋值的写法时返回 '' */
  private static assignName(token: string): string {
    if (!EnvFileModel.isAssign(token)) { return ''; }
    const eq: number = token.indexOf('=');
    return token.charAt(eq - 1) === '+' ? token.substring(0, eq - 1) : token.substring(0, eq);
  }

  /** 这一处赋值是不是接在原来的值后面的 `NAME+=值` */
  private static isAppendAssign(token: string): boolean {
    return /^[A-Za-z_][A-Za-z0-9_]*\+=/.test(token);
  }

  /** DevBox 不解析的定义行里的一处赋值（LaterDef）：值按第一处赋值的办法读——去行尾注释、去外层的引号。
   *  值后面接着的不是分隔符（; & | ) }）或者另一处赋值的内容、值跨了多行、用了 $'…' / $"…" 的写法时值读不出来。
   *  值和后面的内容之间隔着的重定向不影响（`V=9 2>/dev/null`、`V=9 >/dev/null &`） */
  private static assignDef(name: string, rawValue: string, always: boolean, lineClosed: boolean): LaterDef | null {
    if (!EnvFileModel.isValidVarName(name)) { return null; }
    const ld: LaterDef = new LaterDef();
    ld.name = name;
    ld.alwaysRuns = always;
    const cut: number = DevEnvPaths.commentCutIndex(rawValue);
    const valPart: string = cut >= 0 ? rawValue.substring(0, cut) : rawValue;
    const vend: number = EnvFileModel.valueEnd(valPart);
    let val: string = valPart.substring(0, vend).trim();
    // 值后面的原文：去掉了空白和重定向。后面接着另一处赋值的（`PATH="/b" PATH="/c"`）由 assignChain 接着读
    const rest: string = EnvFileModel.afterRedirects(valPart.substring(vend));
    ld.tail = rest;
    // 值后面只剩这条语句接到下一行的反斜杠时（续行上的赋值，`B=2 \` 换行 `C=3`），这一处的值是完整的
    // 值后面还有分隔符或者另一处赋值的（`V=2; export A="x` 换行 `y"` 的 V=2）：这一处的值已经完整，和这一行后面
    // 的内容有没有写完无关（V 是 2）
    ld.valueKnown = ((lineClosed && (rest === '' || rest === '\\')) || /^[;&|)}]/.test(rest) ||
      EnvFileModel.isAssign(rest)) && !EnvFileModel.hasSpecialQuote(val);
    const q: string = EnvFileModel.wholeQuoted(val);
    if (q !== '') {
      ld.quote = q;
      val = val.substring(1, val.length - 1);
      if (q === "'") { val = val.replace(/'\\''/g, "'"); }
    }
    ld.value = val;
    return ld;
  }

  /** 一行（骨架）里每一条简单命令开始的位置：它的第一个词在骨架里的下标（`export PATH=…` 给出 export 的
   *  位置，`X=1 export A=1` 给出 X=1 和 export 两处）。depths 和返回的位置一一对应：这个位置外面套着几层
   *  这一行自己开的代码块（if / for / while / until / case / select 到 fi / done / esac，function 或 f() 的函数体和
   *  花括号组 { … }，圆括号的子 shell ( … )）。
   *  一条命令的开头是：行首；; & | ( { 的后面；case 分支标记 ) 的后面（和 ( 配对的括号不算：`f() { … }`、
   *  `( export A=1 )`）；关键字 then / do / else / if / elif / while / until / time / command / builtin / ! 的后面
   *  （这些关键字自己也得在一条命令的开头；time 的选项 -p 跳过）；命令前面的变量赋值（`X=1 export A=1`）的后面。
   *  写在参数位置的 export 只是一个词（`echo export A=1`、`echo then export A=1`，都不定义变量）。
   *  `time -p export A=1`、`! export A=1`、`! time export A=1`、`command export A=1`、
   *  `builtin export A=1` 都定义了 A；`exec export A=1` 报错（找不到 export 命令），exec 不在此列。
   *  骨架里引号里的内容、转义的字符、命令替换 $(…) 都是空白，注释不在骨架里，所以字符串里的 export 不会被认出来。
   *  case 语句的分支标记可以带一层括号（`case "$TERM" in (xterm*) export V=1;;`、分支写在下一行时行首的
   *  `(xterm*|rxvt*) export V=1;;`）：括号不是子 shell，它后面的 export 照常是分支里的命令。把这对括号当成
   *  子 shell 的话，里面的定义认不出来，变量列表里没有它。casePattern：这一行的开头正等着分支标记
   *  （上一行是 `case … in` 或者以 ;; 结尾）；写在这一行里的 case 语句由下面的 caseKw / patNext 认 */
  private static commandStarts(skeleton: string, depths: number[], casePattern: boolean = false): number[] {
    const out: number[] = [];
    let depth: number = 0;       // 还没有配对的 ( 的个数
    let blk: number = 0;         // 这一行里还没有结束的代码块的层数
    let start: boolean = true;   // 下一个词是不是在一条命令的开头
    let i: number = 0;
    // 这一行里读到过 case 关键字（到 esac 为止）；patNext：下一个词是分支标记（或者它外面括号的 (）；
    // semi：连续读到的 ; 的个数（;; 结束一个分支，后面又是分支标记）
    let caseKw: boolean = false;
    let patNext: boolean = false;
    let semi: number = 0;
    let fnBody: boolean = false;  // 下一个单独成词的 { 是函数体（`name() {`、`function name {`、`coproc … {`）
    let fnKw: boolean = false;    // 读到了 function / coproc 关键字，后面的名字（或者 { 本身）还没有出现
    const braces: boolean[] = []; // 单独成词的 { 是不是函数体（和它的 } 配对）
    if (casePattern) {
      let k0: number = 0;
      while (k0 < skeleton.length && (skeleton.charAt(k0) === ' ' || skeleton.charAt(k0) === '\t')) { k0++; }
      if (skeleton.charAt(k0) === '(') {
        const close0: number = skeleton.indexOf(')', k0 + 1);
        i = close0 < 0 ? skeleton.length : close0 + 1;
      }
    }
    while (i < skeleton.length) {
      const ch: string = skeleton.charAt(i);
      if (ch === ' ' || ch === '\t' || ch === '\r') { i++; continue; }
      if (ch !== ';') { semi = 0; }
      if (ch === '$' && skeleton.charAt(i + 1) === '{') {
        // ${…} 参数展开到和它配对的 } 为止：里面的 ; ( ) 不是 shell 的语法。没有闭合时后面的内容都属于它
        let d: number = 0;
        let k: number = i + 2;
        let closed: boolean = false;
        while (k < skeleton.length) {
          if (skeleton.charAt(k) === '$' && skeleton.charAt(k + 1) === '{') { d++; k += 2; continue; }
          if (skeleton.charAt(k) === '}') {
            if (d === 0) { k++; closed = true; break; }
            d--;
          }
          k++;
        }
        if (!closed) { break; }
        i = k;
        continue;
      }
      if (ch === '(') {
        if (depth === 0 && patNext) {
          // 分支标记外面的括号：到和它配对的 ) 为止（分支标记里不能有没加引号的 )），后面是分支里的命令
          const close: number = skeleton.indexOf(')', i + 1);
          i = close < 0 ? skeleton.length : close + 1;
          patNext = false;
          start = true;
          continue;
        }
        depth++; blk++; start = true; i++; continue;
      }
      if (ch === ')') {
        if (depth > 0) {
          depth--;
          blk--;
        } else {
          // 没有配对的 ( 的 ) 是 case 分支的标记：后面是一条命令的开头
          start = true;
        }
        if (depth === 0) { patNext = false; }
        i++; continue;
      }
      if (ch === ';' || ch === '&' || ch === '|') {
        start = true;
        if (ch === ';') {
          semi++;
          if (caseKw && depth === 0 && semi >= 2) { patNext = true; }
        }
        i++; continue;
      }
      if (ch === '{' || ch === '}') {
        // 单独成一个词的 { } 是花括号组 / 函数体的开始和结束；紧贴着别的字符的（{a,b}）只是词的一部分
        const nx: string = i + 1 < skeleton.length ? skeleton.charAt(i + 1) : ' ';
        const pv: string = i > 0 ? skeleton.charAt(i - 1) : ' ';
        if (ch === '{' && !/[ \t\r}]/.test(nx)) { i++; continue; }
        if (ch === '}' && !/[ \t\r;{}]/.test(pv)) { i++; continue; }
        if (ch === '{') {
          // 函数体的 { 算一层代码块：里面的定义只在调用函数时赋值。别的 { 是 { …; } 组（`{ export V=1; }`、
          // `time { export V=1; }`），在当前 shell 里执行，里面的定义和写在文件顶层的一样，不能一律算作
          // 代码块，不然这一行里的定义不算生效值，重设 PATH 的也看不出来
          if (fnBody || fnKw) {
            blk++;
            braces.push(true);
          } else {
            braces.push(false);
          }
          fnBody = false;
          fnKw = false;
          start = true;
        } else {
          if (braces.length === 0 || braces.pop() === true) { blk--; }
          start = false;
        }
        i++; continue;
      }
      let j: number = i + 1;
      while (j < skeleton.length && !/[ \t\r;&|(){}]/.test(skeleton.charAt(j))) { j++; }
      const word: string = skeleton.substring(i, j);
      // case 的 in：后面的词是分支标记（写在这一行里时 casePattern 用不上，由 caseKw 认）
      if (caseKw && depth === 0 && word === 'in') { patNext = true; i = j; continue; }
      // 函数头：`name()`（括号前面可以有空白）、`function name`、`coproc name`。后面的 { 是函数体（见上）
      let k3: number = j;
      while (k3 < skeleton.length && (skeleton.charAt(k3) === ' ' || skeleton.charAt(k3) === '\t')) { k3++; }
      if (word === 'function' || word === 'coproc') {
        fnKw = true;
      } else if (skeleton.startsWith('()', k3) || fnKw) {
        fnBody = true;
        fnKw = false;
      }
      if (start) {
        if (word === '!' || word === 'then' || word === 'do' || word === 'else' || word === 'if' || word === 'elif' ||
          word === 'while' || word === 'until' || word === 'time' || word === 'command' || word === 'builtin') {
          if (word === 'if' || word === 'elif' || word === 'while' || word === 'until') { blk++; }
          if (word === 'time') {
            let k: number = j;
            while (k < skeleton.length && (skeleton.charAt(k) === ' ' || skeleton.charAt(k) === '\t')) { k++; }
            if (skeleton.startsWith('-p', k) && (k + 2 >= skeleton.length || /[ \t(]/.test(skeleton.charAt(k + 2)))) { j = k + 2; }
          }
          start = true;
        } else if (word === 'for' || word === 'case' || word === 'select') {
          // 它们后面的词是参数（变量名、取值列表），到 ; 或者分支标记后面才是命令
          blk++;
          start = false;
          if (word === 'case') { caseKw = true; patNext = false; }
        } else if (word === 'fi' || word === 'done' || word === 'esac') {
          blk--;
          start = false;
          if (word === 'esac') { caseKw = false; patNext = false; }
        } else if (depth === 0 && /^[A-Za-z_][A-Za-z0-9_]*=/.test(word)) {
          // 命令前面的变量赋值：后面才是命令（它自己也是一条命令开始的位置）
          out.push(i);
          depths.push(blk);
          start = true;
        } else {
          out.push(i);
          depths.push(blk);
          start = false;
        }
      }
      i = j;
    }
    return out;
  }

  /** text 的 from 起后面（同一行、同一条命令里）下一处 PATH 赋值（`PATH=值`、`PATH+=值`）从哪里开始；找不到
   *  返回 -1。中间隔着别的变量的赋值的（`A=1 PATH=…`）跳过它的值接着找；碰到不是赋值的词就停 */
  private static nextPathAssign(text: string, from: number): number {
    let k2: number = from;
    for (let guard: number = 0; guard < 64; guard++) {
      while (k2 < text.length && (text.charAt(k2) === ' ' || text.charAt(k2) === '\t')) { k2++; }
      let n2: number = k2;
      while (n2 < text.length && /[A-Za-z0-9_]/.test(text.charAt(n2))) { n2++; }
      if (n2 === k2) { return -1; }
      // `NAME+=值` 也是一处赋值
      const plus2: boolean = text.charAt(n2) === '+' && text.charAt(n2 + 1) === '=';
      if (text.charAt(n2) !== '=' && !plus2) { return -1; }
      if (text.startsWith('PATH=', k2) || text.startsWith('PATH+=', k2)) { return k2; }
      // 别的变量的赋值：跳过它的值，接着看后面的词
      const v2: string = text.substring(n2 + (plus2 ? 2 : 1));
      k2 = n2 + (plus2 ? 2 : 1) + EnvFileModel.valueEnd(v2);
    }
    return -1;
  }

  /** DevBox 不解析的 PATH 行里，每一条命令的最后一处 PATH 赋值是不是都引用了 $PATH：`export PATH="/a:$PATH" && export
   *  PATH="/b"`、`export PATH="/b"; export PATH="/a:$PATH"`、`export A=1 && export PATH="/b"`——只要有一条命令的没有
   *  引用，这一行执行完 PATH 就被重设了（打开终端时原有的 PATH 已经不在了）。同一条命令里一处接一处连写的多处 PATH
   *  赋值按最后一处算（见下面）。看整行原文里有没有 $PATH 是不够的：
   *  前面那一处带了 $PATH，后面重设的那一处就看不出来，排在它前面的目录照样显示成生效、新目录也加到了不生效的
   *  位置。只认一条命令开头的 PATH 赋值和它紧跟在 export 后面的那种：引号里的、命令替换里的、
   *  写在参数位置的 PATH=（`echo PATH=/b`）都不算。一处赋值都找不到时看整条定义的原文 */
  private static pathKeptByEveryAssign(text: string): boolean {
    const nl: number = text.indexOf('\n');
    const first: string = EnvFileModel.withoutBom(nl >= 0 ? text.substring(0, nl) : text);
    // 下标都按去掉 BOM 的文字算，取词时也要用同一份文字（取词用的是带 BOM 的原文的话，第一行的
    // export 取出来会带着 BOM、认不出是 export，落到"看整条定义的原文"上——带 BOM 的
    // `export PATH="/a:$PATH" PATH="/b"` 就不会判成重设）
    text = nl >= 0 ? first + text.substring(nl) : first;
    const depthsOut: number[] = [];
    const starts: number[] = EnvFileModel.commandStarts(EnvFileModel.scanLine(first, new LineScan()).skeleton, depthsOut);
    let found: boolean = false;
    let kept: boolean = true;
    for (const p of starts) {
      let e: number = p;
      while (e < text.length && !/[ \t\r\n;&|(){}]/.test(text.charAt(e))) { e++; }
      const word: string = text.substring(p, e);
      let at: number = -1;   // PATH=… 从哪里开始
      if (word === 'export') {
        let k: number = e;
        while (k < text.length && (text.charAt(k) === ' ' || text.charAt(k) === '\t')) { k++; }
        // export 后面紧跟着的 PATH 赋值，或者同一条命令里隔着别的变量的赋值排在后面的（`export A=1 PATH+=…`）
        at = text.startsWith('PATH=', k) ? k : EnvFileModel.nextPathAssign(text, k);
      } else if (word.startsWith('PATH=') || word.startsWith('PATH+=')) {
        at = p;
      }
      if (at < 0) { continue; }
      // 从这一处赋值起，同一条命令里后面紧跟着的赋值也逐处看。只看 export 后面的第一处时，
      // `export PATH="/a:$PATH" PATH="/b"` 里后面重设 PATH 的那一处看不出来，
      // 添加的目录写进了不生效的位置
      let atN: number = at;
      let lastKept: boolean = true;
      for (let guard: number = 0; guard < 64; guard++) {
        // `PATH+=…` 接在原来的值后面，不会重设 PATH（`export PATH="/a:$PATH"` 之后再写
        // `export A=1; PATH+="/zzz"`，/a 照样在 PATH 里）
        const plusAt: boolean = text.startsWith('PATH+=', atN);
        const rest: string = text.substring(atN + 5 + (plusAt ? 1 : 0));
        const vend: number = EnvFileModel.valueEnd(rest);
        found = true;
        // 同一条命令里一处接一处连写的多处 PATH 赋值，按最后一处算：每一处里的 $PATH 展开的都是这条命令执行
        // 之前的 PATH，然后按先后次序赋值，前面的都被后面的盖住了（`export PATH="/b" PATH="/c:$PATH"`
        // 执行完 PATH 是 /c:原来的；`export PATH="/b:$PATH" PATH="/c"` 是 /c）。不能因为有一处
        // 没有引用 $PATH 就算重设
        lastKept = EnvFileModel.selfReferences(rest.substring(0, vend), 'PATH', '');
        if (plusAt) { lastKept = true; }
        // 这一处赋值的值之后，隔着空白，后面的词是不是另一处赋值（`PATH="/b"`、`B=1 PATH="/b"`）
        const next: number = EnvFileModel.nextPathAssign(text, atN + 5 + (plusAt ? 1 : 0) + vend);
        if (next < 0) { break; }
        atN = next;
      }
      kept = kept && lastKept;
    }
    if (!found) { return EnvFileModel.selfReferences(text, 'PATH', ''); }
    return kept;
  }

  /** 此刻是不是在算术展开 $(( … )) 的里层 */
  private static inArith(levels: boolean[]): boolean {
    return levels.length > 0 && levels[levels.length - 1] === true;
  }

  /** skeleton（一行的骨架）是不是一个函数头：`name()`、`function name`、`function name()`，后面没有别的内容。
   *  函数体写在下一行时这一行自己不开代码块。
   *  括号前面可以有空白（`chpwd ()`、`chpwd<Tab>()`，都是函数定义）。只认括号紧贴名字的
   *  写法的话，带空格的函数头认不出来，新加的行落在它和下一行的 { 之间，保存出的文件语法错误 */
  private static isFnHeader(skeleton: string): boolean {
    const s: string = skeleton.trim();
    return /^function[ \t]+[A-Za-z_][A-Za-z0-9_:#-]*$/.test(s) ||
      /^(function[ \t]+)?[A-Za-z_][A-Za-z0-9_:#-]*[ \t]*\([ \t]*\)$/.test(s);
  }

  /** 一行写完以后，行尾是不是 && / || / | / |&：命令还没完，后半段在下一行。
   *  操作符后面还有词的不算——带引号的、转义的命令在骨架里是空白
   *  （nvm 官方片段的 `… && \. "$NVM_DIR/nvm.sh"`，当成命令没写完的话：后面的定义算在条件里，
   *  不能删除、不能同步，文件停在这一行时也不能新增变量） */
  private static endsWithListOperator(skeleton: string, raw: string): boolean {
    const s: string = skeleton.trim();
    if (!/(^|[^&|])(\&\&|\|\||\|&?)[ \t\r]*$/.test(s)) { return false; }
    return EnvFileModel.tailIsBlank(skeleton, raw, s.replace(/[ \t\r]+$/, '').length);
  }

  /** 扫描一行：结束时还没结束的结构，以及引号外、注释之前的字符（关键字识别用）。
   *  start 是上一行结束时扫描器的状态（上一行的 LineScan；文件第一行传入一个新建的 LineScan） */
  private static scanLine(line: string, start: LineScan): LineScan {
    const r: LineScan = new LineScan();
    let inS: boolean = start.stInS;
    let inD: boolean = start.stInD;
    let inBt: boolean = start.stInBt;
    let ansi: boolean = start.stAnsi;
    let depth: number = start.stDepth;
    let loneBackslash: boolean = false;
    // 进入 $(…) 之前的引号状态：命令替换里面的引号从零开始算（`"$( echo ")" )`），
    // 和它配对的 ) 出现时恢复外面的。按层保存，$(…) 里还可以再套 $(…)
    const outerD: boolean[] = start.stOuterD.slice();
    const outerBt: boolean[] = start.stOuterBt.slice();
    // 每一层 $(…) 开始时的深度：) 把深度减回"这个数减一"时这一层命令替换才结束、才恢复外面的引号状态
    const marks: number[] = start.stMarks.slice();
    // 每一层括号是不是算术展开 $(( … )) 的里层：算术展开里的 << 是移位，不是 here-document 的开始
    const levels: boolean[] = start.stLevels.slice();
    // 每一层 $(…) / (…) 里还没有结束的 case 语句有几个（和 levels 同序）：case 的分支标记 ) 不结束命令替换
    const caseIn: number[] = start.stCaseIn.slice();
    const skel: string[] = [];
    // 最近一个 here-string 操作符（<<<）在行里的位置：这一行扫完时看它后面的原文里有没有词
    // （引号里的内容在骨架里是空格，`cat <<< "a b"` 的骨架和 `cat <<<` 的一样，所以不看骨架）
    let herestrAt: number = -1;
    // ${…} 参数展开没有闭合的层数：它里面的 # 不是注释（`${#X}`、`${X#前缀}`、`${X:-a|#b}`）。
    // 上一行没有闭合的带到这一行（`export A=${x` 换行 `:-y}`）：shell 把这两行读成同一个词
    // （语法检查通过，执行时报告 bad substitution），第二行不是独立的命令
    let braceD: number = start.stBrace;
    for (let ci: number = 0; ci < line.length; ci++) {
      const ch: string = line.charAt(ci);
      if (!inS && !inD && !inBt && !EnvFileModel.inArith(levels) && ch === '<' && line.charAt(ci + 1) === '<') {
        if (line.charAt(ci + 2) === '<') {
          // here-string（<<< word）不是 here-document，整段跳过。只跳过第一个 < 的话，从第二个 < 起又会被
          // 当成 here-document 的开始，后面的行全成了它的正文
          herestrAt = ci;
          for (let q3: number = ci; q3 < ci + 3; q3++) { skel.push(' '); }
          ci += 2;
          continue;
        }
        // here-document 的开始：<< 之后可以有空白，再是可选的 -（后面也可以有空白）和结束标记
        // （<<EOF、<< EOF、<<- EOF、<<'EOF'、<<-"EOF"）。<<< 是 here-string，不算。标记外面那对引号只是标记的写法，不是字符串的开头——
        // 整段跳过，不进入引号状态。认不出 here-document 时它的正文会被当成代码：正文里的 if / fi、
        // 引号、export 都会算错
        let k: number = ci + 2;
        // <<- 的 - 紧贴 <<；- 和标记之间可以有空白（`<<- EOF`，bash 里可用）。`<< -EOF`（- 前面有空白）
        // 不是 <<-，结束标记就是 -EOF；把它当成 <<- 的话，后面的正文认不出结束标记，
        // 整个文件被当成没写完
        let tab: boolean = line.charAt(k) === '-';
        if (tab) { k++; }
        while (k < line.length && (line.charAt(k) === ' ' || line.charAt(k) === '\t')) { k++; }
        // << 紧贴着 # 时（cat <<#c）：# 是注释的开始，不是结束标记的第一个字符（这一行是语法错误）。
        // 不按 here-document 处理，这一行就是缺了后半段的命令
        if (line.charAt(k) !== '#' && line.charAt(k) !== '<' && line.charAt(k) !== '=') {
          // 结束标记是一个词：没加引号的部分到空白或 shell 的特殊字符为止，里面可以有 - . + / , = 等
          // （`<<EOF-1`、`<<a/b`，bash 里可用）；引号里的部分、反斜杠后面的
          // 那一个字符原样算进标记（<<'EOF'、<<E"O"F、<<\EOF、<<-\EOF）。不认反斜杠的写法时，
          // `cat <<\EOF` 的正文会被当成代码。标记里有 DevBox 不展开的写法（$、反引号、
          // 行尾的反斜杠、没有闭合的引号）时不算 here-document
          const parts: string[] = [];
          let whole: boolean = true;
          while (k < line.length) {
            const hc: string = line.charAt(k);
            if (/[ \t\r;&|<>()]/.test(hc)) { break; }
            if (hc === '$' || hc === '`') { whole = false; break; }
            if (hc === "'" || hc === '"') {
              const close: number = line.indexOf(hc, k + 1);
              if (close < 0) { whole = false; break; }
              parts.push(line.substring(k + 1, close));
              k = close + 1;
              continue;
            }
            if (hc === '\\') {
              if (k + 1 >= line.length) { whole = false; break; }
              parts.push(line.charAt(k + 1));
              k += 2;
              continue;
            }
            parts.push(hc);
            k++;
          }
          if (whole && parts.length > 0) {
            r.heredoc = parts.join('');
            r.heredocTab = tab;
            for (let q2: number = ci; q2 < k; q2++) { skel.push(' '); }
            ci = k - 1;
            continue;
          }
          // << 后面有词、只是标记里有 DevBox 不展开的写法（`cat <<$`）：
          // 它照样开始了一个 here-document
          if (line.substring(ci + 2).trim() !== '') { r.heredocLoose = true; }
        }
      }
      if (!inS && ch === '\\') {
        // 单引号外（含双引号里）的 \x：下一个字符只是普通字符；行尾单独一个反斜杠 = 续行
        skel.push(' ');
        if (ci + 1 < line.length) {
          skel.push(' ');
        } else {
          loneBackslash = true;
        }
        ci++;
        continue;
      }
      if (inS && ansi && ch === '\\' && ci + 1 < line.length) {
        // $'…' 里的反斜杠转义下一个字符（$'it\'s' 中间的 ' 不是字符串的结束）
        skel.push(' ');
        skel.push(' ');
        ci++;
        continue;
      }
      if (ch === "'" && !inD) {
        inS = !inS;
        if (!inS) { ansi = false; }
        skel.push(' ');
        continue;
      }
      if (ch === '"' && !inS) {
        inD = !inD;
        skel.push(' ');
        continue;
      }
      if (!inS && !inD && !inBt && ch === '$' && line.charAt(ci + 1) === "'") {
        // $'…'（ANSI-C 引号）：按单引号算，只是里面的反斜杠能转义下一个字符
        inS = true;
        ansi = true;
        skel.push(' ');
        skel.push(' ');
        ci++;
        continue;
      }
      // $[…]（旧写法的算术展开）到和它配对的 ] 为止整段不进骨架：里面的 << 是移位，不是 here-document
      // 的开始（`export B=$[1<<2]`，B=4）。命令替换里的也一样
      // （`export B=$(echo $[1<<2])`，只认顶层时，命令替换里的 << 被当成 here-document 的开始，
      // 后面的行全成了它的正文）。同一行里没有配对的 ] 时按原样处理
      // 命令替换里的 case / esac 关键字：记下这一层里 case 语句的个数（见上面 ) 的规则）。case 只在一条
      // 命令的开头才算（命令替换的开始，或者 ; & | ( { 的后面），写在参数位置的同名单词不算
      if (!inS && !inD && !inBt && depth > 0 && !EnvFileModel.inArith(levels) && ch === 'c' &&
        EnvFileModel.wordAt(line, ci, 'case')) {
        caseIn[caseIn.length - 1] = caseIn[caseIn.length - 1] + 1;
        for (let q5: number = ci; q5 < ci + 4; q5++) { skel.push(' '); }
        ci += 3;
        continue;
      }
      if (!inS && !inD && !inBt && depth > 0 && ch === 'e' && caseIn[caseIn.length - 1] > 0 &&
        EnvFileModel.wordAt(line, ci, 'esac')) {
        caseIn[caseIn.length - 1] = caseIn[caseIn.length - 1] - 1;
        for (let q6: number = ci; q6 < ci + 4; q6++) { skel.push(' '); }
        ci += 3;
        continue;
      }
      if (!inS && !inD && !inBt && !EnvFileModel.inArith(levels) && ch === '$' &&
        line.charAt(ci + 1) === '[') {
        let nest: number = 0;
        let j: number = ci + 1;
        while (j < line.length) {
          if (line.charAt(j) === '[') { nest++; } else if (line.charAt(j) === ']') {
            nest--;
            if (nest === 0) { j++; break; }
          }
          j++;
        }
        if (nest === 0) {
          for (let q4: number = ci; q4 < j; q4++) { skel.push(' '); }
          ci = j - 1;
          continue;
        }
      }
      if (!inS && ch === '$' && line.charAt(ci + 1) === '(') {
        // $(…) 是命令替换，整段不进骨架；$((…)) 是算术展开，两个括号一起记
        outerD.push(inD);
        outerBt.push(inBt);
        depth++;
        marks.push(depth);
        inD = false;
        inBt = false;
        levels.push(false);
        caseIn.push(0);
        // 骨架和原文逐字符对齐（原文的一个字符对应骨架的一个字符）：判断"操作符后面还有没有词"时，
        // 是按骨架里的位置到原文里去找的。$( 两个字符要各占一个位置：只占一个的话，它后面的内容都往前错了一位，
        // `… "$(…)" && # 注释` 被读成操作符后面还有词，这一行就不算没写完，
        // 新加的行被接成了 && 的后半段
        skel.push(' ');
        skel.push(' ');
        ci++;
        if (line.charAt(ci + 1) === '(') {
          levels.push(true);
          caseIn.push(0);
          depth++;
          skel.push(' ');
          ci++;
        }
        continue;
      }
      if (!inS && !inD && !inBt && ch === '(' && line.charAt(ci + 1) === '(') {
        // (( … ))（前面没有 $）是算术命令，和 $(( … )) 一样两个括号一起记：里面的 << 是移位，
        // 不是 here-document 的开始。子 shell 套子 shell 中间一定有空白（`( ( … ) )`）
        outerD.push(inD);
        outerBt.push(inBt);
        depth += 2;
        marks.push(depth - 1);
        levels.push(false);
        levels.push(true);
        caseIn.push(0);
        caseIn.push(0);
        skel.push(' ');
        skel.push(' ');
        ci++;
        continue;
      }
      if (!inS && !inD && !inBt && depth > 0 && ch === '(') {
        // 命令替换里的括号成对记账：$((…)) 的算术展开前后各两层、里面还可以再套 (…)。
        // 少记一个开括号，收尾多出来的 ) 就会留在骨架里，被当成代码块的结束标记。
        // 套在算术展开里面的括号仍然在算术展开里（$(( (1<<2) )) 的 << 也是移位）
        depth++;
        levels.push(EnvFileModel.inArith(levels));
        caseIn.push(0);
        skel.push(' ');
        continue;
      }
      if (!inS && !inD && !inBt && depth > 0 && ch === ')' && caseIn[caseIn.length - 1] > 0) {
        // 命令替换里 case 语句的分支标记（`$(case x in x) echo y;; esac)` 里 x 后面那个 )）不是命令替换的
        // 结束——bash 读到这里知道自己在 case 里。把它当成命令替换的结束的话，后面的内容就被当成代码，显示的值
        // 到 x) 为止
        skel.push(' ');
        continue;
      }
      if (!inS && !inD && !inBt && depth > 0 && ch === ')') {
        depth--;
        if (levels.length > 0) { levels.pop(); }
        if (caseIn.length > 0) { caseIn.pop(); }
        // 这一层命令替换结束了：恢复进入它之前的引号状态。$((…)) 的算术展开多占一层深度，
        // 它前面那个 ) 只是关掉算术展开——这时就恢复成"在双引号里"的话，后面那个 ) 不再被当作
        // 命令替换的结束，`export A="$((1+2))"` 会让整个文件都被当成没写完
        if (marks.length > 0 && marks[marks.length - 1] === depth + 1) {
          marks.pop();
          inD = EnvFileModel.popFlag(outerD);
          inBt = EnvFileModel.popFlag(outerBt);
        }
        skel.push(' ');
        continue;
      }
      if (!inS && ch === '`') {
        inBt = !inBt;
        skel.push(' ');
        continue;
      }
      if (depth === 0 && !inS && !inD && !inBt && ch === '$' && line.charAt(ci + 1) === '{') {
        // ${…} 参数展开的开始：到和它配对的 } 之前，# 不是注释。不把 ${…} 当成一个整体时，`${x:-a|#b}` 里 # 前面是 |，被当成
        // 了行尾注释，骨架在 | 后面就断了，那个没有配对的 { 被当成代码块的开始，这一行后面的内容都算
        // 写在代码块里
        braceD++;
        skel.push(ch);
        ci++;
        skel.push(line.charAt(ci));
        continue;
      }
      if (depth === 0 && !inS && !inD && !inBt && ch === '}' && braceD > 0) {
        braceD--;
        skel.push(ch);
        continue;
      }
      // 注释：引号外、前面是空白（或行首）或者 ; & | > < 的 # 到行尾——里面的引号、反斜杠都不算数。
      // 紧跟在 ; 后面的 # 也是注释（`export A=1;# it's`）；重定向操作符后面的 # 也一样
      // （`echo hi >#c`、`cat <#c`：操作符后面是一个新的词，bash 把以 # 开头的词连同它后面的内容当注释，
      // 这一行就成了缺文件名的重定向——整份文件语法错误）。贴着别的字符的 #
      // 是词的一部分（`$#`、`a#b`、`X=#c`、命令替换后面的 `)#c`）
      if (!inS && !inD && !inBt && depth === 0 && braceD === 0 && ch === '#' &&
        (ci === 0 || /[ \t;&|<>]/.test(line.charAt(ci - 1)))) {
        break;
      }
      skel.push(inS || inD || inBt || depth > 0 ? ' ' : ch);
    }
    r.skeleton = skel.join('');
    r.stDepth = depth;
    r.stInS = inS;
    r.stInD = inD;
    r.stInBt = inBt;
    r.stAnsi = ansi;
    r.stOuterD = outerD;
    r.stOuterBt = outerBt;
    r.stMarks = marks;
    r.stLevels = levels;
    r.stCaseIn = caseIn;
    r.stBrace = braceD;
    if (inS) {
      r.end = "'";
    } else if (inD) {
      r.end = '"';
    } else if (depth > 0) {
      r.end = '(';
    } else if (inBt) {
      r.end = '`';
    } else if (loneBackslash) {
      r.end = '\\';
    } else if (braceD > 0) {
      r.end = '{';
    }
    // here-string 的 <<< 后面没有词就到了行尾：bash 报语法错误；缺的这个词要是由后面的行补上，那一行就
    // 不是代码了。这一行自己没写完（引号、命令替换跨行）时不算，由续行规则处理
    // <<< 后面只有空白（或空白后的注释）就是缺了词；紧贴 <<< 的 # 也是注释（`cat <<<#c`，和重定向
    // 操作符后面一样，是语法错误）
    const herestrTail: string = herestrAt >= 0 ? line.substring(herestrAt + 3) : '';
    r.herestrDangling = herestrAt >= 0 && r.end === '' &&
      (/^[ \t\r]*$/.test(herestrTail) || /^[ \t\r]*#/.test(herestrTail));
    return r;
  }

  /** 一行里的各个"词"和它们之间的分隔符：偶数下标是词连着空白的一段，奇数下标是分隔符。
   *  引号里、命令替换里的内容在骨架里已经是空白。分隔符有：
   *  · ; & | 以及它们连在一起的组合（&& || ;; |&）
   *  · 单个的 ( ) { }——贴着别的字符时也单独算（`--opt=abc))` 的后一个 ) 是数组的结束、`name(){` 的
   *    () 和 { 是函数定义；它们粘在词里时认不出来，数组赋值跨行之后代码块的栈就再也回不去）
   *  · <( >(（进程替换）和 ()（函数定义的括号）这两种两个字符的写法 */
  private static commandTokens(skeleton: string): string[] {
    const toks: string[] = [];
    let word: string = '';
    for (let ci: number = 0; ci < skeleton.length; ci++) {
      const ch: string = skeleton.charAt(ci);
      const nx: string = ci + 1 < skeleton.length ? skeleton.charAt(ci + 1) : '';
      // =( 只在 = 是一个词的开头时算 zsh 的进程替换（`=( cmd )`）；数组赋值 name=( 的 = 前面有名字，
      // 不在这里拆开，( 留给下面单独成词
      if (((ch === '<' || ch === '>') && nx === '(') ||
        (ch === '=' && nx === '(' && (word === '' || /[ \t]$/.test(word))) || (ch === '(' && nx === ')')) {
        toks.push(word);
        toks.push(ch + nx);
        word = '';
        ci++;
        continue;
      }
      // 函数定义的括号中间有空白时（`chpwd ( ) {`），( 和 ) 各自算子 shell 的开、闭括号，配对抵消、
      // 不影响代码块的层数；
      // 这样的函数头由 isFnHeader 识别
      // ${…}（参数展开）的花括号不是代码块的括号：从 ${ 起到和它配对的 } 为止留在词里。它们各自
      // 单独成词的话，多行 if / for 的条件里带不带引号的 ${…} 时，这个 { 被当成 zsh `if 条件 {` 写法的开始，
      // 整个代码块被提前结束，里面的定义被当成写在文件顶层
      if (ch === '{' && word.length > 0 && word.charAt(word.length - 1) === '$') {
        let nest: number = 1;
        let j: number = ci + 1;
        while (j < skeleton.length && nest > 0) {
          if (skeleton.charAt(j) === '{') { nest++; } else if (skeleton.charAt(j) === '}') { nest--; }
          j++;
        }
        word += skeleton.substring(ci, j);
        ci = j - 1;
        continue;
      }
      if (/[(){}]/.test(ch)) {
        toks.push(word);
        toks.push(ch);
        word = '';
        continue;
      }
      if (/[;&|]/.test(ch)) {
        let run: string = ch;
        while (ci + 1 < skeleton.length && /[;&|]/.test(skeleton.charAt(ci + 1))) {
          ci++;
          run += skeleton.charAt(ci);
        }
        toks.push(word);
        toks.push(run);
        word = '';
        continue;
      }
      word += ch;
    }
    toks.push(word);
    return toks;
  }

  /** w 是不是结束 top 这种代码块的标记。结束标记只结束和它配对的那一种：
   *  fi 结束 if，done 结束 for / while / until / select / repeat，esac 结束 case，zsh 的 end 结束 foreach */
  private static closesKind(w: string, top: string): boolean {
    if (w === 'fi') { return top.startsWith('if'); }
    if (w === 'done') { return /^(for|while|until|select|repeat)/.test(top); }
    if (w === 'esac') { return top === 'case'; }
    return w === 'end' && top === 'foreach';
  }

  /** 分隔符位置 c 上的 { 前面是不是词的边界：贴着前面的字符的 { 是词的一部分（花括号展开 {1..3}、{a,b}、
   *  嵌套的 {{a,b},c} 的后一个 {；`echo {{a,b},c}` 输出 a b c、`for i in {a,b}{` 展开成
   *  a{ b{ 两个词，都不是代码块）。前面紧挨着另一个分隔符时，那个分隔符是 ; & | 的才算（`if … &&{`），
   *  是别的字符不算（`name(){` 的 { 前面是 )，走的是函数头的判断） */
  private static braceWordStart(toks: string[], c: number): boolean {
    if (c > 1) {
      if (toks[c - 1] === '') {
        return /[;&|]/.test(toks[c - 2]);
      }
      return /[ \t]$/.test(toks[c - 1]);
    }
    return true;
  }

  /** 分隔符位置 c 上的 { 后面是不是词的边界：后面是行尾、空白，或者 ( <( >( =(（`{ ( … ); }`，bash
   *  里可用）。贴着后面的字符的不算（花括号展开 {1..3}、{a,b}、嵌套的 {{a,b},c}）。词法器在相邻的
   *  两个分隔符之间补一个空词，不能只看紧跟的那一个词是不是空的 */
  private static braceWordEnd(toks: string[], c: number): boolean {
    let n: number = c + 1;
    while (n < toks.length && toks[n] === '') { n++; }
    if (n >= toks.length || /^[ \t\r\f\v]/.test(toks[n])) { return true; }
    return n % 2 === 1 && (toks[n] === '(' || toks[n] === '<(' || toks[n] === '>(' || toks[n] === '=(' ||
      toks[n] === '()');
  }

  /** 分隔符位置 c 上的 { 是不是一个独立的词：前后都是词的边界。只看后面的话，贴着前一个字符的 { 会被当成
   *  zsh `for … {` 写法的开始 */
  private static braceStandalone(toks: string[], c: number): boolean {
    return EnvFileModel.braceWordStart(toks, c) && EnvFileModel.braceWordEnd(toks, c);
  }

  /** 分隔符位置 c 上的 { 前面最近的一个非空词法单元是不是 ; & | 的组合（`&& {`、`; {`）。
   *  空词和只有空白的词（操作符和 { 之间的空白）都跳过 */
  private static afterListOperator(toks: string[], c: number): boolean {
    let p: number = c - 1;
    while (p >= 0 && toks[p].trim() === '') { p--; }
    return p >= 0 && p % 2 === 1 && /^[;&|]+$/.test(toks[p]);
  }

  /** 一行（独立行的骨架）对代码块栈的影响，直接记在 blocks 上（栈底在前）。每一项是一种代码块：
   *  `{` 是 { … } 组或函数体，用 } 结束；`(` 是子 shell、`if ( … )`、多行的数组赋值 name=( … )，
   *  用 ) 结束；`case` 用 esac 结束；`foreach` 用 end 结束；`if?`、`for?`、`while?`、`until?`、
   *  `select?`、`repeat?` 是刚读到关键字、还没读到 then / do 的 if / 循环，读到之后变成带 ! 的那一种，
   *  用 fi / done 结束；`{a` 是直接跟在条件后面的 {，两种写法都有可能：zsh 用 { 代替 then / do 的写法
   *  （它关上时这个 if / 循环一起结束），或者只是条件里的 { … } 组、then / do 写在下一行——关上时先记成
   *  待定（带 ~），由后面第一行代码分辨（见 settlePending）；`{g` 是条件里跟在 ; & | 后面的 { … } 组
   *  （操作符写在上一行行尾时 { 在下一行的开头，也算），它关上了 if / 循环还在等 then / do）。
   *  关键字只在"一条命令的开头"才算数：行首、分隔符（; & |）之后、then / do / else 之后。所以
   *  `[ -f x ] && {` 里的 { 和 `select …; do`、zsh 的 `repeat …; do`、`foreach … end` 都能认出来；
   *  写在参数位置、case 分支里的同名词不算。写在一行里的自己抵消（`if …; then …; fi`）。函数的 { 在
   *  下一行时由那一行自己计一层；函数头那一行算不算函数的一部分由 parse 决定（见 parse 里的 fnFrom）。
   *  配不上对的 ) 和 }（case 分支的 `x )`、`a | b )`、`echo }`、`<( ls )`）不结束任何代码块——
   *  把后面的内容继续按"写在代码块里"处理（只读、不追加），也不把条件里的定义当成顶层 */
  private static compoundDelta(skeleton: string, blocks: string[], lineStartsCommand: boolean,
    inList: boolean = false, ghosts: PendingClose[] = [], lineIdx: number = -1, lines: string[] = []): boolean {
    let pushed: boolean = false;     // 这一行开始了代码块（一行写完的 if 也是开始行）
    // 下一个词是一条命令的开头。续行在上一行没写完的部分之后还有代码时传 false：这一行的开头
    // 在一条命令的中间，行首的词不是关键字
    let cmdPos: boolean = lineStartsCommand;
    let sepCmd: boolean = false;     // 刚读到的分隔符（括号类）自己是不是在一条命令的开头
    let fnHeader: boolean = false;   // 读到了 function / coproc 关键字或 ()，函数体的 { / ( 还没出现
    let fnKw: boolean = false;       // 读到了 function / coproc 关键字，后面的名字还没读到
    const toks: string[] = EnvFileModel.commandTokens(skeleton);
    let hasDo: boolean = false;     // zsh 的 repeat 有 do … done 的写法才算代码块（简单形式只是一条命令）
    for (let c: number = 0; c < toks.length; c += 2) {
      if (toks[c].split(/[ \t\r\f\v]+/).indexOf('do') >= 0) { hasDo = true; }
    }
    // zsh 还有一种写法：`if 条件 { … }`、`for … { … }`，用 { 代替 then / do。写在 if / 循环后面的 {
    // 可能是它，也可能只是条件里的 { … } 组（`if … && { … }; then`）。关上这个 { 时记下它下面那一层
    // 的下标：同一行里 } 后面接着 then / do 的是条件里的组，否则那个 { 就是 zsh 写法的开始，
    // } 已经把这个 if / 循环一起结束了
    let maybe: number = -1;
    // 这一行的第一个词法单元（行首的 { 之前只有词法器补的空词）
    let firstTok: number = -1;
    for (let q: number = 0; q < toks.length; q++) {
      if (toks[q] !== '') { firstTok = q; break; }
    }
    for (let c: number = 0; c < toks.length; c++) {
      if (c % 2 === 1) {
        // 分隔符之后是一条命令的开头。; & | 的组合只当分隔符；单个的 ( ) { } 和 <( >( =( ()
        // 是分隔符位置上的"词"，按下面的规则处理。这个分隔符自己在不在一条命令的开头先记下来：
        // { 和 } 是保留字，只有在一条命令的开头才是代码块的括号；写在参数位置的是普通的词
        // （`echo {}`、`echo }`、`for i in {a,b}{`）
        sepCmd = cmdPos;
        cmdPos = true;
        if (!/[(){}]/.test(toks[c])) { continue; }
      }
      const ws: string[] = c % 2 === 1 ? [toks[c]] : toks[c].split(/[ \t\r\f\v]+/);
      for (let k: number = 0; k < ws.length; k++) {
        const w: string = ws[k];
        if (w === '') { continue; }
        const top: string = blocks.length > 0 ? blocks[blocks.length - 1] : '';
        if (w === 'function' && cmdPos) { fnHeader = true; fnKw = true; cmdPos = false; continue; }
        // coproc NAME { … } / coproc NAME ( … ) / coproc { … }：名字可以有、也可以没有（bash 里可用）。
        // 和 function 同样处理：名字不算一条命令，后面的 { ( if for … 才是函数体的开始
        if (w === 'coproc' && cmdPos) { fnHeader = true; fnKw = true; cmdPos = false; continue; }
        if (w === '()') { fnHeader = true; continue; }
        // 贴着后面字符的 { 是词的一部分（花括号展开 `{1..3}`、`{a,b}`、嵌套的 `{{a,b},c}`），不是 zsh 写法
        // 的开始（不然 `for i in {1..3}` 的循环会被提前结束；`for i in
        // {{a,b},c}` 里相邻的两个 { 中间被词法器补了一个空词，前一个 { 被当成独立的词，循环被提前结束）。
        // 独立的词 = 后面是行尾、空白，或者 (
        if (w === '{' && top.endsWith('?') && EnvFileModel.braceStandalone(toks, c)) {
          // 前面是 ; & | 的 { 是条件里的 { … } 组（`if … && {`），后面还有 then / do。操作符写在上一行的
          // 行尾时，这个 { 在这一行的开头（`if … &&` 换行 `{`，bash 里可用）：parse 把"上一行还没读完的
          // 命令列表"传进来（inList）。前面直接是条件的词的 { 两种写法都有可能：zsh 用 { 代替 then / do，
          // 或者只是条件里的 { … } 组、then / do 写在下一行（`if { false; }` 换行 `then`）——要到 } 关上
          // 以后才分得清，先记成带 a 的那一种（一律当成 zsh 写法的话，} 关上时这个 if /
          // 循环就结束了，then 后面的定义被当成文件顶层）
          blocks.push((EnvFileModel.afterListOperator(toks, c) || (inList && c === firstTok)) ? '{g' : '{a');
          pushed = true;
          cmdPos = true;
          continue;
        }
        // { 是保留字，只有在一条命令的开头、并且自己是一个独立的词时才是代码块的开始。写在参数位置的是
        // 花括号展开（`echo {{a,b},c}`、`for i in {a,b}{`），贴着后面字符的也是（命令开头的 `{{a,b},c}`）。
        // 前面不用看：这里 { 的前面只能是行首或别的分隔符，函数体的 { 前面是 ()（走 fnHeader）
        if (w === '{' && (sepCmd || fnHeader) && EnvFileModel.braceWordEnd(toks, c)) {
          blocks.push('{');
          pushed = true;
          fnHeader = false;
          cmdPos = true;
          continue;
        }
        if (fnHeader && w === '(') {
          // 函数体写在子 shell 里（`name() ( … )`、`function name ( … )`，bash 里可用）：函数体到 ) 结束。
          // 函数头后面的词一律跳过的话，这种函数体里的定义会被当成文件顶层，可以删除、改写、同步出去——
          // 删掉以后文件语法错误
          blocks.push('(');
          pushed = true;
          fnHeader = false;
          fnKw = false;
          cmdPos = true;
          continue;
        }
        // function / coproc 后面的名字不是一条命令，名字后面的词才在一条命令的开头（`coproc NAME if …`）。
        // () 后面的词照常处理：函数体可以是 { … }、( … )，也可以是 if / for / while / case 等复合命令
        // （`name() if …; then …; fi`，bash 里可用）
        if (fnHeader && fnKw) { fnKw = false; cmdPos = true; continue; }
        if (w === '<(' || w === '>(' || w === '=(') {
          // 进程替换 <( … ) / >( … )（zsh 还有 =( … )）的开括号和它的 ) 成对记账，不算代码块的开始——
          // 不然子 shell 里的 `cat <( ls )` 会把这一层代码块提前关掉，后面的定义被当成写在文件顶层
          blocks.push('(');
          cmdPos = true;
          continue;
        }
        if (w === '(') {
          // 子 shell（独立的词 (）、if ( … )、[[ ( … )]]、多行的数组赋值 name=( … )：
          // 赋值的 ( 也是分隔符位置上单独的一个词（见 commandTokens）
          blocks.push('(');
          pushed = true;
          cmdPos = true;
          continue;
        }
        if (w === ')') {
          if (top === '(') { blocks.pop(); }
          // 其余的 ) 不结束任何代码块：case 分支的 `x )`、`a | b )`、`<( ls )` 里多出来的那个。
          // 它后面的词是一条命令的开头（case 分支里的命令）
          cmdPos = true;
          continue;
        }
        if (w === '}') {
          // } 是保留字，只有在一条命令的开头（行首、; & | 之后、别的括号之后）才是代码块的结束标记。
          // 写在参数位置的是普通的词：函数体里的 `echo }`、`echo ${x:-}}` 不结束函数体（
          //  后面的定义只在调用函数时才赋值）。读到 } 就结束代码块的话，后面的定义会被当成文件顶层，
          //  可以删除、同步。它后面的词仍在参数位置（`echo } }` 的第二个 } 是参数，
          //  不是命令的开头——这里要把 cmdPos 改回去，不然第二个 } 会结束函数体、`echo } {` 的 { 会开
          //  代码块）
          if (!sepCmd) { cmdPos = false; continue; }
          if (top === '{a') {
            // 两种写法都有可能的 { … } 关上了。同一行里 } 后面接着 then / do 的是条件里的组（下面的
            // then / do 会把 maybe 清掉）；否则先不动它下面那个 if / 循环，记成"待定"（见函数末尾）
            blocks.pop();
            maybe = blocks.length - 1;
          } else if (top === '{g' || top === '{') {
            // 条件里的 { … } 组关上了：then / do 可以写在后面的行上（`if … && {` 换行 … 换行 `}` 换行
            // `then`，bash 里可用），这个 if / 循环还在等它，不能在这里结束——在这里结束的话，后面的行都会被当成
            // 写在文件顶层，删除里面的定义、同步都会弄坏文件
            blocks.pop();
          }
          // 配不上对的 }（`echo }`）不结束代码块
          cmdPos = true;
          continue;
        }
        if (w === 'then' || w === 'do') {
          if (cmdPos) {
            maybe = -1;
            // 条件里参数位置上的 {（`if echo { x }; then`、`while echo { x }; do`，bash 里可用）：} 也是
            // 参数，这个 { 等不到配对的 }。then / do 出现说明它只是条件里的一个词，不是 zsh 短写法的开始
            // （不然它一直开着，后面的定义全被当成写在代码块里，文件末尾算"没写完"）
            let top2: string = top.endsWith('~') ? top.substring(0, top.length - 1) : top;
            if (top === '{a' && blocks.length >= 2 && blocks[blocks.length - 2].endsWith('?')) {
              blocks.pop();
              top2 = blocks[blocks.length - 1];
            }
            // 上一行的 { … } 关上时记成待定的 if / 循环，then / do 写在这一行后面的词里（`if { true; } &&`
            // 换行 `false; then`）：也是 bash 的写法，去掉待定的记号
            if (top2.endsWith('?') && (w === 'then') === top2.startsWith('if')) {
              blocks[blocks.length - 1] = top2.substring(0, top2.length - 1) + '!';
            } else if (w === 'then' && top.startsWith('if') && top.endsWith('e')) {
              // elif 的 then 写在下一行（见下面 elif 的处理）：不去配前面留下的记录
              blocks[blocks.length - 1] = top.substring(0, top.length - 1);
            } else if (ghosts.length > 0 && ghosts[ghosts.length - 1].depth <= blocks.length &&
              !EnvFileModel.inCaseSince(blocks, ghosts[ghosts.length - 1].depth)) {
              // 没有 if / 循环可配的 then / do。前面有按 zsh 短写法处理掉的 if / 循环时，它其实没有结束：
              // 条件接着写在后面的行上，这个 then / do 是它的。把它放回代码块栈，条件就读完了。
              // 放回之前先处理完这一行里 then 前面的词，它们也写在条件里。
              // case 语句里的 then / do 是分支的写法（`case $x in (then) …`），不算：从放回的位置到栈顶
              // 之间有 case 语句就不放回（`case $x in` 换行 `(do) …` 的 do 前面多一层括号）
              const g: PendingClose = ghosts[ghosts.length - 1];
              blocks.splice(g.depth, 0, g.kind + '!');
              g.restoredAt = lineIdx;
            }
          }
          continue;
        }
        if (w === 'elif' && cmdPos && top.startsWith('if')) {
          // elif 的 then 可以和它不写在同一行（`elif 条件` 换行 `then`，bash 里可用）。到那一行时
          // 栈顶是这个已经读过 then 的 if，光看栈分不清它的 then 是 elif 的、还是前面按 zsh 短写法处理掉的
          // if 又接上了条件：先在这里记一下（不记的话，zsh 的 `if 条件 { … }` 写在前面、后面再出现
          // `elif …; then` 时，那一行会被误当成后一种，代码块栈多出一层，后面的定义全被当成写在 if 里）。
          // 只在已经读过 then 的 if 上记：zsh 短写法 `if 条件 { … } elif 条件 { … }` 没有 then，它的 elif 后面
          // 还要开一个新的 { … }，记了 e 就开不出来了
          if (top.indexOf('!') < 0) { continue; }
          if (!top.endsWith('e')) { blocks[blocks.length - 1] = top + 'e'; }
          continue;
        }
        if (w === 'then' || w === 'do' || w === 'else' || w === 'elif' || w === '!' || w === 'time') { continue; }
        if (!cmdPos) { continue; }
        if (w === 'if' || w === 'for' || w === 'while' || w === 'until' || w === 'case' || w === 'select' ||
          w === 'foreach' || (w === 'repeat' && (hasDo || EnvFileModel.repeatAwaitDo(toks, c, k, lines, lineIdx)))) {
          blocks.push(w === 'case' || w === 'foreach' ? w : w + '?');
          pushed = true;
          cmdPos = false;
          // 函数体是这个复合命令：后面参数位置上的 { 不再因为"跟在函数头后面"被当成代码块
          // （`foo() if echo { x }; then …`，{ x } 是 echo 的参数，bash 里可用）
          fnHeader = false;
          continue;
        }
        if (EnvFileModel.closesKind(w, top)) {
          blocks.pop();
          cmdPos = true;
          continue;
        }
        // 其余的词都是命令或它的参数：后面的词不在一条命令的开头（函数头的 name() 里 () 是单独的词，见上）。
        // bash 的函数体只能是复合命令（`foo() echo a` 是语法错误）：普通词跟在函数头后面
        // 说明文件本来就写坏了，不再把它后面的 { 当成函数体
        cmdPos = false;
        fnHeader = false;
      }
    }
    // } 后面没有 then / do：它下面的 if / 循环记成待定（带 ~）。可能是 zsh 用 { 代替 then / do 的写法，
    // 这个 if / 循环已经随 } 结束了；也可能 then / do 写在下一行（`if { false; }` 换行 `then`，bash 里
    // 可用）。两种写法到这里还分不清，由后面第一行代码的第一个词来分辨（settlePending；
    // 在这里直接把它结束掉的话，then 后面的定义会被当成文件顶层，可以删除，同步时还会被复制出去）
    if (maybe >= 0 && blocks.length === maybe + 1 && blocks[maybe].endsWith('?')) {
      blocks[maybe] = blocks[maybe] + '~';
    }
    return pushed;
  }

  /** 两种写法都有可能的 { … } 关上以后（见 compoundDelta 末尾）记成待定的 if / 循环，由后面第一行代码
   *  来分辨（skeleton 是这一行的骨架）：第一个词是 then / do 的是条件里的 { … } 组，这个 if / 循环接着等
   *  它后面的内容，去掉待定的记号；是别的词说明那个 { 是 zsh 用 { 代替 then / do 的写法，这个 if / 循环
   *  已经随 } 结束了，把它去掉，这一行是它后面的内容。返回 true 表示是后一种（去掉了一个待定的） */
  private static settlePending(blocks: string[], skeleton: string): boolean {
    if (blocks.length === 0 || !blocks[blocks.length - 1].endsWith('~')) { return false; }
    const toks: string[] = EnvFileModel.commandTokens(skeleton);
    const first: string = toks.length > 0 ? toks[0].trim().split(/[ \t\r\f\v]+/)[0] : '';
    const top: string = blocks[blocks.length - 1];
    if ((first === 'then' && top.startsWith('if')) || (first === 'do' && !top.startsWith('if'))) {
      blocks[blocks.length - 1] = top.substring(0, top.length - 1);
      return false;
    }
    // zsh 短写法的 if 在 } 的下一行接 elif / else（`}` 换行 `elif 条件 {`）：这个 if 还没结束，接着读它的分支
    // （在这里把它结束掉的话，elif / else 分支里的定义会被当成文件顶层，可以删除、同步）
    if (top.startsWith('if') && (first === 'elif' || first === 'else')) {
      blocks[blocks.length - 1] = top.substring(0, top.length - 1);
      return false;
    }
    blocks.pop();
    return true;
  }

  /** 代码块栈从第 depth 层起到栈顶之间有没有 case 语句：它的分支里出现的 then / do（`case $x in` 换行
   *  `(do) …`）是分支的写法，不是前面按 zsh 短写法处理掉的 if / 循环接上了条件 */
  private static inCaseSince(blocks: string[], depth: number): boolean {
    for (let k: number = depth; k < blocks.length; k++) {
      if (blocks[k].startsWith('case')) { return true; }
    }
    return false;
  }

  /** 代码块栈里真正还没结束的层数：栈顶是待定的那一种（带 ~，见 settlePending）时不算——它可能已经随 }
   *  结束了（zsh 的写法）。文件停在那一行时按已经结束处理 */
  private static effCount(blocks: string[]): number {
    return blocks.length > 0 && blocks[blocks.length - 1].endsWith('~') ? blocks.length - 1 : blocks.length;
  }

  /** 赋值的值在文本 v 里到哪里结束（返回值 = 值最后一个字符之后的位置）：裸值到第一个没被
   *  引号 / 命令替换包住的空白为止；带引号的值到收尾引号之后。引号外的 ; & | 是命令分隔符，
   *  值到它前面为止（`export A=1;` 的值是 1，后面的 ; 是另一条命令的开始）。
   *  命令替换里的括号成对记账、引号从零开始算，算术展开 $((…)) 的两个括号一起记 */
  private static valueEnd(v: string): number {
    let inS: boolean = false;
    let inD: boolean = false;
    let depth: number = 0;
    let inBt: boolean = false;
    // 每一层 $(…) 开始时的深度和进入它之前的引号状态：命令替换里面的引号从零开始算
    // （`"$( echo ")" )"` 中间那个 ) 在引号里，不是命令替换的结束）
    const marks: number[] = [];
    const outerD: boolean[] = [];
    const outerBt: boolean[] = [];
    const caseIn: number[] = [];  // 每一层 $(…) 里还没有结束的 case 语句的个数（和 scanLine 的同名字段同义）
    let ansi: boolean = false;    // 在 $'…' 里：反斜杠转义下一个字符
    let i: number = 0;
    while (i < v.length) {
      const ch: string = v.charAt(i);
      if (inS && ansi && ch === '\\' && i + 1 < v.length) { i += 2; continue; }
      if (!inS && ch === '\\') { i += 2; continue; }
      if (ch === "'" && !inD) {
        inS = !inS;
        if (!inS) { ansi = false; }
        i++;
        continue;
      }
      if (ch === '"' && !inS) { inD = !inD; i++; continue; }
      if (!inS && !inD && ch === '$' && v.charAt(i + 1) === "'") {
        inS = true;
        ansi = true;
        i += 2;
        continue;
      }
      if (!inS && !inD && !inBt && ch === '$' && v.charAt(i + 1) === '{') {
        // ${…}（参数展开）到和它配对的 } 为止是一个整体：里面的空白和 ; & | 不是值的结束
        // （`export A=${x:-a|#b}`，值是 a|#b）
        let brace: number = 1;
        let j3: number = i + 2;
        let bS: boolean = false;
        let bD: boolean = false;
        while (j3 < v.length) {
          const bc: string = v.charAt(j3);
          if (bc === '\\' && !bS) { j3 += 2; continue; }
          if (bc === "'" && !bD) { bS = !bS; } else if (bc === '"' && !bS) { bD = !bD; } else if (!bS && !bD) {
            if (bc === '{') { brace++; } else if (bc === '}') {
              brace--;
              if (brace === 0) { j3++; break; }
            }
          }
          j3++;
        }
        if (brace === 0) { i = j3; continue; }
      }
      if (!inS && ch === '$' && v.charAt(i + 1) === '[') {
        // $[…]（旧写法的算术展开）到和它配对的 ] 为止是一个整体：里面的空白和 ; & | 不是值的结束
        // （`export B=$[ 1 << 2 ]`、`export B=$[1&1]`，值是 4 和 1。值读到第一个空白或者
        // & 就结束的话，这一行就会被当成"后面还跟着别的命令"，显示的值只有 $[）
        let bracket: number = 0;
        let j2: number = i + 1;
        while (j2 < v.length) {
          if (v.charAt(j2) === '[') { bracket++; } else if (v.charAt(j2) === ']') {
            bracket--;
            if (bracket === 0) { j2++; break; }
          }
          j2++;
        }
        if (bracket === 0) { i = j2; continue; }
      }
      if (!inS && !inD && !inBt && depth > 0 && v.charAt(i) === 'c' && EnvFileModel.wordAt(v, i, 'case')) {
        caseIn[caseIn.length - 1] = caseIn[caseIn.length - 1] + 1;
        i += 4;
        continue;
      }
      if (!inS && !inD && !inBt && depth > 0 && v.charAt(i) === 'e' && caseIn[caseIn.length - 1] > 0 &&
        EnvFileModel.wordAt(v, i, 'esac')) {
        caseIn[caseIn.length - 1] = caseIn[caseIn.length - 1] - 1;
        i += 4;
        continue;
      }
      if (!inS && ch === '$' && v.charAt(i + 1) === '(') {
        // $((…)) 是算术展开，两个括号一起记
        marks.push(depth + 1);
        outerD.push(inD);
        outerBt.push(inBt);
        caseIn.push(0);
        depth++;
        i += 2;
        inD = false;
        inBt = false;
        if (v.charAt(i) === '(') { depth++; caseIn.push(0); i++; }
        continue;
      }
      if (!inS && !inD && !inBt && depth > 0 && ch === '(') { depth++; caseIn.push(0); i++; continue; }
      if (!inS && !inD && !inBt && depth > 0 && ch === ')' && caseIn[caseIn.length - 1] > 0) {
        // case 语句的分支标记不是命令替换的结束（见 scanLine 里的说明）
        i++;
        continue;
      }
      if (!inS && !inD && !inBt && depth > 0 && ch === ')') {
        depth--;
        if (caseIn.length > 0) { caseIn.pop(); }
        if (marks.length > 0 && marks[marks.length - 1] === depth + 1) {
          marks.pop();
          inD = EnvFileModel.popFlag(outerD);
          inBt = EnvFileModel.popFlag(outerBt);
        }
        i++;
        continue;
      }
      if (!inS && ch === '`') { inBt = !inBt; i++; continue; }
      if (!inS && !inD && !inBt && depth === 0 &&
        (ch === ' ' || ch === '\t' || ch === ';' || ch === '&' || ch === '|')) { break; }
      i++;
    }
    return i;
  }

  /** 快照拼回全文（没改动过的行逐字不变） */
  static textOf(lines: FileLine[]): string {
    const out: string[] = [];
    for (const fl of lines) {
      out.push(fl.text);
    }
    return out.join('\n');
  }

  // ─── 引号规则（改写行 / 新增行 / 同步共用） ─────────────────────────

  /** 单引号字面量写法：值里每个 ' 写成 '\'' */
  static quoteLiteral(v: string): string {
    return `'${v.replace(/'/g, "'\\''")}'`;
  }

  /** value 是变量值在文件里的写法（去掉外层引号），quote 是它的外层引号（'' 不带引号，'"' 双引号）。
   *  给出其中每个字符属于哪一部分，返回和 value 等长的表：
   *  · 最低位为 1：属于"另一段代码"——命令替换 $(…) / $((…) 的括号里面，或者反引号里面。双引号里的
   *    反引号同样是命令替换。代码里的引号、括号按它自己的规则配对：引号从零开始算，case 语句分支标记
   *    的 ) 不结束命令替换，反引号里的引号在反引号里配对。
   *  · 第二位为 1：被前面的反斜杠转义的字符（它不是任何一种写法的开始）。
   *  · 第三位为 1：代码段里的单引号里面（那里是字面量，不展开变量）。
   *  显示生效值和改写行都用这张表。两处各自数括号、不认 case 时，`"$(case x in x) echo "a;b";; esac)"`
   *  在分支标记 x) 处就会被当成命令替换结束了，后面的双引号显示时被当成写法去掉，写回时被转义成 \"，
   *  值从 a;b 变成 "a */
  static codeMask(value: string, quote: string, ticks: boolean = true): number[] {
    const mask: number[] = [];
    const kinds: string[] = [];      // 还没结束的代码段，一层一项：'s' 命令替换 $(…)，'p' 代码里的 ( … )，'b' 反引号
    const savedD: boolean[] = [];    // 进入每一层之前在不在双引号里（这一层结束时恢复）
    const caseIn: number[] = [];     // 每一层里还没有结束的 case 语句的个数
    let inS: boolean = false;
    let inD: boolean = quote === '"';
    let ansi: boolean = false;       // 在 $'…' 里：反斜杠转义下一个字符
    for (let i: number = 0; i < value.length; i++) {
      const ch: string = value.charAt(i);
      const inside: boolean = kinds.length > 0;
      mask.push(inside ? (inS ? 5 : 1) : 0);
      if (inS) {
        // 单引号里都是字面量
        if (ch === '\\' && ansi && i + 1 < value.length) { mask.push(inside ? 5 : 0); i++; continue; }
        if (ch === "'") { inS = false; ansi = false; }
        continue;
      }
      if (ch === '\\' && i + 1 < value.length) {
        mask.push((inside ? 1 : 0) + 2);
        i++;
        continue;
      }
      if (ch === "'" && !inD) { inS = true; continue; }
      if (ch === '"' && !inS) { inD = !inD; continue; }
      if (!inS && !inD && ch === '$' && value.charAt(i + 1) === "'") {
        inS = true;
        ansi = true;
        // 跳过的那个引号也要在表里占一位：少了它，后面每个字符的标记都错前一位
        mask.push(inside ? 5 : 0);
        i++;
        continue;
      }
      // ticks 为 false 时反引号不算命令替换的开始（原行里的反引号都是转义过的字面量，改写时见 quoteExportValue）
      if (ticks && !inS && ch === '`') {
        // 反引号：在反引号里面（引号外面）的是这一段代码的结束，外面的是开始
        mask[mask.length - 1] = 1;
        if (kinds.length > 0 && kinds[kinds.length - 1] === 'b') {
          kinds.pop();
          caseIn.pop();
          inD = EnvFileModel.popFlag(savedD);
        } else {
          kinds.push('b');
          savedD.push(inD);
          caseIn.push(0);
          inD = false;
        }
        continue;
      }
      if (!inS && ch === '$' && value.charAt(i + 1) === '(') {
        mask[mask.length - 1] = 1;
        kinds.push('s');
        savedD.push(inD);
        caseIn.push(0);
        inD = false;
        i++;
        mask.push(1);
        if (value.charAt(i + 1) === '(') { kinds.push('s'); savedD.push(false); caseIn.push(0); i++; mask.push(1); }
        continue;
      }
      if (!inside || inD) { continue; }
      if (ch === 'c' && EnvFileModel.wordAt(value, i, 'case')) {
        caseIn[caseIn.length - 1]++;
        for (let k: number = 0; k < 3; k++) { mask.push(1); }
        i += 3;
        continue;
      }
      if (ch === 'e' && caseIn[caseIn.length - 1] > 0 && EnvFileModel.wordAt(value, i, 'esac')) {
        caseIn[caseIn.length - 1]--;
        for (let k: number = 0; k < 3; k++) { mask.push(1); }
        i += 3;
        continue;
      }
      if (ch === '(') { kinds.push('p'); savedD.push(inD); caseIn.push(0); continue; }
      if (ch === ')') {
        if (caseIn[caseIn.length - 1] > 0) { continue; }
        kinds.pop();
        caseIn.pop();
        inD = EnvFileModel.popFlag(savedD);
      }
    }
    return mask;
  }

  /**
   * DevBox 写入的值统一加引号：值含 $ → 双引号保展开（$PATH/$HOME 被单引号冻结 = PATH 全损），
   * 内嵌 " 转义为 \"；纯字面量 → 单引号（反引号、\、! 全按字面量，不执行不展开），内嵌 '
   * 按 POSIX 写成 '\''。不沿用原行引号风格——原行是单引号而用户这次新输入了 $HOME/$PATH 时，
   * 沿用会把引用冻结成字面量。
   * ⚠ 单引号转义字面量必须为 "'\\''"（求值 = '\'' 四字符）——写成 "'\''" 求值只剩
   *   三个单引号字符（丢反斜杠），含引号值即损坏 .zshrc
   * 双引号模式的文本按 shell 双引号语言原样写：$VAR/${VAR} 展开、`\$` 是字面量 $、
   * `\\` 是一个反斜杠、`\x`（x 不是 $ ` " \）原样保留——与文件里、编辑框里看到的是
   * 同一套写法，读入不改写、保存不动它，读入→保存往返恒等。DevBox 只转义"裸的"
   * 反引号与双引号：前者在双引号里是命令替换，后者会提前结束字符串。
   * orig（被改写行的原貌，同步时是源行）非空且原行是单引号、原值就含 $：用户原本写的是
   * 字面量 $ 文本（如 `export T='$(echo x)'`）——编辑/同步后保持单引号字面量。
   * orig 非空且原行是双引号：仍按双引号写（即使新值不含 $）——值文本一直是双引号语言
   * 的写法（`\"` 是转义的双引号），改用单引号会让这些反斜杠变成字面量。
   * 命令替换 $(…) 和算术展开 $((…)) 里的内容是另一段代码，原样写：中间的引号、反斜杠、反引号
   * 属于那段代码，转义成 \" 的话 shell 读到的是一个引号字符，值就变了。
   * 反引号同样按代码原样写（把双引号里的反引号转义成 \` 的话，命令替换就成了字面量）。
   * 哪些字符属于代码按 codeMask 认（命令替换里的 case 语句也算对）。
   * 原行不带引号、值里写着反引号（`export A=`echo hi``）：它的意思是命令替换，也按双引号写。
   * 转义了的反引号（`"a\`b"`）是字面量，不算命令替换：改写时照样转义着写。只看值里有没有反引号
   * 字符的话，字面量的反引号会被原样写出去，变成命令替换。
   * 新写的值（orig 为空）里有反引号仍然是字面量，按单引号写 */
  static quoteExportValue(v: string, orig: FileLine | null = null): string {
    if (orig !== null && orig.exportQuote === "'" && orig.exportValue.includes('$')) {
      return EnvFileModel.quoteLiteral(v);
    }
    const tickCode: boolean = orig !== null && orig.exportQuote !== "'" && EnvFileModel.hasCodeTick(orig.exportValue);
    if (v.includes('$') || tickCode || (orig !== null && orig.exportQuote === '"')) {
      let d: string = '';
      // 原行里的反引号都是转义过的字面量时，编辑框里的反引号（显示的是 shell 读到的值，转义已经去掉）
      // 也都是字面量：不把它们当成命令替换，下面逐个转义着写回去
      const mask: number[] = EnvFileModel.codeMask(v, orig !== null && orig.exportQuote === '"' ? '"' : '', tickCode);
      for (let i: number = 0; i < v.length; i++) {
        const ch: string = v.charAt(i);
        if ((mask[i] & 1) === 1) {
          d += ch;
          continue;
        }
        if (ch === '\\' && i + 1 < v.length) { d += ch + v.charAt(i + 1); i++; continue; }
        if (ch === '\\') { d += '\\\\'; continue; } // 末尾孤立反斜杠：原样写会转义掉收尾引号
        if (ch === '`') { d += '\\`'; continue; }
        if (ch === '"') { d += '\\"'; continue; }
        d += ch;
      }
      return `"${d}"`;
    }
    return EnvFileModel.quoteLiteral(v);
  }

  /** 值里有没有没被反斜杠转义的反引号（命令替换的开始）。转义了的 `\`` 是字面量 */
  private static hasCodeTick(v: string): boolean {
    for (let i: number = 0; i < v.length; i++) {
      const ch: string = v.charAt(i);
      if (ch === '\\') { i++; continue; }
      if (ch === '`') { return true; }
    }
    return false;
  }

  /** 值的写法里有没有 $'…'（ANSI-C 引号）或 $"…"（本地化字符串）：不在双引号里、不属于命令替换的 $
   *  后面紧跟 ' 或 "。双引号里的 $" 是普通字符 $ 加上收尾的引号，命令替换里的写法属于那段代码，都不算。
   *  ${…} 里面的引号从零开始算（shell 的规则）：双引号里的 `"${x:-$"y"}"`、`"${x:-$'y'}"` 也是这两种写法。
   *  只认开头的 $'…' 时，夹在中间的、用 $"…" 写的都会被当成普通的值，显示出来的文字带着 $ 和引号里的原文，
   *  和 shell 实际读到的值对不上（`$"HOME/bin"` 的值是 HOME/bin，列表里显示成 $HOME/bin）。
   *  认不出双引号里 ${…} 里面的写法时，`export A="${x:-$"y"}"` 会被当成能改写的变量，生效值显示成
   *  ${x:-$y}（shell 里是 y），保留弹窗里的文字再添一个字母保存后就成了引用变量 y */
  private static hasSpecialQuote(v: string): boolean {
    const mask: number[] = EnvFileModel.codeMask(v, '');
    let inS: boolean = false;
    let inD: boolean = false;
    // 进入每一层 ${…} 之前的引号状态（这一层的 } 出现时恢复）
    const braceD: boolean[] = [];
    const braceS: boolean[] = [];
    for (let i: number = 0; i < v.length; i++) {
      const ch: string = v.charAt(i);
      if (inS) {
        if (ch === "'") { inS = false; }
        continue;
      }
      if ((mask[i] & 1) === 1 || (mask[i] & 2) === 2) { continue; }
      if (ch === '$' && v.charAt(i + 1) === '{') {
        braceD.push(inD);
        braceS.push(inS);
        inD = false;
        i++;
        continue;
      }
      if (ch === '}' && braceD.length > 0) {
        inD = EnvFileModel.popFlag(braceD);
        inS = EnvFileModel.popFlag(braceS);
        continue;
      }
      if (ch === '$' && !inD) {
        const nx: string = i + 1 < v.length ? v.charAt(i + 1) : '';
        if (nx === "'" || nx === '"') { return true; }
        continue;
      }
      if (ch === "'" && !inD) { inS = true; continue; }
      if (ch === '"') { inD = !inD; }
    }
    return false;
  }

  /** 值里有没有"写法上是字面量的 $"：单引号里的 $，或者前面加了反斜杠的 \$（quote 是这个值在文件里的
   *  引号，含义同 resolveSelfRef；单引号的值整个是字面量）。编辑弹窗里显示的是 shell 读到的值，这样的
   *  $ 在里面和变量引用长得一样，按弹窗里的文字改写后它就成了变量引用（
   *  `export A="\$HOME/bin"` 改一次，值就从字面量 $HOME/bin 变成主目录展开的结果）。
   *  第三种字面量：后面没有跟着展开写法的 $——变量名、${、$(、$[ 和特殊参数
   *  （$# $? $! $@ $* $$ $- $数字）之外，$ 就是一个普通字符：`"$"HOME/bin` 里收尾引号前面的 $、`"x$"`
   *  末尾的 $ 都是。不改文字直接确认不会写文件，改一个字符再确认，$ 就和后面的字母连成了变量引用
   *  （`export A="$"HOME/bin` 的值是 $HOME/bin，改成 "$HOME/binZ" 后变成了主目录的路径）。
   *  不在双引号里的 $'…' / $"…" 是另一种引号的开始，不是字面量。
   *  哪些字符属于"另一段代码"按 codeMask 认：命令替换里的 $ 是那段代码的写法，改写时原样
   *  写回，不算字面量（不然 `"$(echo $'x')"`、`"$(echo $"x")"` 也会被拦下）；${…} 里面的引号从零开始算
   *  （双引号里的 `"${x:-$'y'}"`，值是 y）；$$ 是进程号，两个 $ 要一起跳过（不然
   *  `"$$"` 的第二个 $ 会被当成"后面没有跟变量名"的字面量） */
  static hasLiteralDollar(value: string, quote: string): boolean {
    if (quote === "'") { return value.includes('$'); }
    const mask: number[] = EnvFileModel.codeMask(value, quote);
    let inS: boolean = false;
    let inD: boolean = quote === '"';
    // 进入每一层 ${…} 之前的引号状态（这一层的 } 出现时恢复）
    const savedS: boolean[] = [];
    const savedD: boolean[] = [];
    for (let i: number = 0; i < value.length; i++) {
      const ch: string = value.charAt(i);
      if ((mask[i] & 1) === 1) { continue; }
      if (inS) {
        if (ch === "'") { inS = false; } else if (ch === '$') { return true; }
        continue;
      }
      if (ch === '\\' && i + 1 < value.length) {
        if (value.charAt(i + 1) === '$') { return true; }
        i++;
        continue;
      }
      if (ch === '$' && value.charAt(i + 1) === '{') {
        savedS.push(inS);
        savedD.push(inD);
        inS = false;
        inD = false;
        i++;
        continue;
      }
      if (ch === '}' && savedD.length > 0) {
        inS = EnvFileModel.popFlag(savedS);
        inD = EnvFileModel.popFlag(savedD);
        continue;
      }
      if (ch === '$') {
        const nx: string = i + 1 < value.length ? value.charAt(i + 1) : '';
        if (nx === "'" || nx === '"') {
          if (inD) { return true; }
          inS = nx === "'";
          inD = nx === '"';
          i++;
          continue;
        }
        if (nx === '') { return true; }
        if (!EnvFileModel.isNameChar(nx.charCodeAt(0)) && '{(['.indexOf(nx) < 0) {
          if ('#?!@*$-'.indexOf(nx) >= 0 || (nx.charCodeAt(0) >= 48 && nx.charCodeAt(0) <= 57)) {
            // 特殊参数（$# $? $! $@ $* $$ $- $数字）：$$ 的后一个 $ 不再单独看
            i++;
            continue;
          }
          return true;
        }
        continue;
      }
      if (ch === "'" && !inD) { inS = true; continue; }
      if (ch === '"') { inD = !inD; }
    }
    return false;
  }

  /** 双引号里的转义有没有 DevBox 改写时对不上写法的：\\ 后面紧跟着 $ ` " \ 之一（shell 读到的是一个
   *  反斜杠加一个特殊字符，编辑框里的文字反着写回去会变成别的意思）；转义的反引号和没转义的反引号
   *  同时出现（前者是字面量、后者是命令替换，改写时只能按其中一种写） */
  static hasAmbiguousEscape(value: string, quote: string): boolean {
    if (quote !== '"') { return false; }
    let ticks: number = 0;
    let escTicks: number = 0;
    for (let i: number = 0; i < value.length; i++) {
      const ch: string = value.charAt(i);
      if (ch === '\\') {
        const nx: string = i + 1 < value.length ? value.charAt(i + 1) : '';
        if (nx === '\\' && i + 2 < value.length && '$`"\\'.indexOf(value.charAt(i + 2)) >= 0) { return true; }
        if (nx === '`') { escTicks++; }
        i++;
        continue;
      }
      if (ch === '`') { ticks++; }
    }
    return ticks > 0 && escTicks > 0;
  }

  /** 被改动条目的 export 行：值统一经 quoteExportValue 加引号；行尾注释拼回（注释前的空白
   *  按原行原样保留——注释没改，它前面的间隔也不动） */
  static formatExport(name: string, v: string, fl: FileLine): string {
    return `export ${name}=${EnvFileModel.quoteExportValue(v, fl)}${fl.exportGap !== '' ? fl.exportGap + fl.exportComment : (fl.exportComment !== '' ? ' ' + fl.exportComment : '')}`;
  }

  // ─── 变量列表 ─────────────────────────────────────────────

  /** 字母、数字、下划线 */
  private static isNameChar(c: number): boolean {
    return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95;
  }

  /** 把 value 里引用变量自己的地方换成 existingValue，其余字符按 shell 的规则还原转义（结果就是
   *  shell 读到的值，用来显示生效值）。引用的写法是 `$VAR` / `${VAR}`，
   *  后面紧跟字母、数字、下划线的 `$VARx` 是别的变量；单引号里的、前面加了反斜杠的 `\$VAR` 是
   *  字面量，不算引用（shell 的规则）。quote 是这个值在文件里的引号：'' 不带引号，'"' 双引号——
   *  双引号里的单引号是普通字符；"'" 单引号——整个值都是字面量，原样返回。
   *  只扫 value 一遍，换进去的内容不再参与匹配：existingValue 是这个变量更早的值，里面可能还带着
   *  `${VAR}`（代表更早的值），回扫就会一遍遍展开、永不结束。
   *  返回的是 shell 读到的值：引号字符不保留（引号里的内容原样保留）；命令替换 $(…) 和反引号里的
   *  内容是另一段代码，原样保留（只展开其中对变量自己的引用） */
  static resolveSelfRef(value: string, varName: string, existingValue: string, quote: string = ''): string {
    if (quote === "'") { return value; }
    const braced: string = '${' + varName + '}';
    const simple: string = '$' + varName;
    // 值里的哪些字符属于另一段代码（命令替换 / 反引号），见 codeMask
    const mask: number[] = EnvFileModel.codeMask(value, quote);
    let out: string = '';
    let inS: boolean = false;
    let inD: boolean = quote === '"';
    let i: number = 0;
    while (i < value.length) {
      const ch: string = value.charAt(i);
      const subst: boolean = (mask[i] & 1) === 1;
      const escaped: boolean = (mask[i] & 2) === 2;
      // 代码段里的单引号里面是字面量，不展开变量自己的引用
      const literal: boolean = (mask[i] & 4) === 4;
      if (inS) {
        // 单引号里都是字面量；收尾的 ' 只是语法，不属于值
        if (ch === "'") { inS = false; } else { out += ch; }
        i++;
        continue;
      }
      if (!escaped && !literal && ch === '$' && value.indexOf(braced, i) === i) {
        // 没有前一处定义时 existingValue 是 `$VAR`（打开终端时原有的值，按字面保留）。后面紧跟着字母、
        // 数字、下划线时直接接上去会被读成另一个变量名（`export A=${A}x` 显示成 $Ax），保持加花括号的
        // 写法
        const nx: string = value.charAt(i + braced.length);
        if (nx !== '' && EnvFileModel.isNameChar(nx.charCodeAt(0)) && /^\$[A-Za-z_][A-Za-z0-9_]*$/.test(existingValue)) {
          out += '${' + existingValue.substring(1) + '}';
        } else {
          out += existingValue;
        }
        i += braced.length;
        continue;
      }
      if (!escaped && !literal && ch === '$' && value.indexOf(simple, i) === i) {
        const after: number = i + simple.length;
        if (after >= value.length || !EnvFileModel.isNameChar(value.charCodeAt(after))) {
          out += existingValue;
          i = after;
          continue;
        }
      }
      if (subst) {
        // 命令替换 / 反引号里是另一段 shell 代码，DevBox 不推算它的输出：这一段原样显示——引号、反斜杠、
        // 反引号都保留。把里面的引号也当成写法去掉的话，`"$( echo ")" )"` 会显示成 $( echo ) )，
        // 在编辑弹窗里原样确认一次，文件里的引号就丢了
        out += ch;
        i++;
        continue;
      }
      // 引号是写法，不是值的一部分：`"$A"$A` 的值是两段展开结果接起来（shell 里没有引号字符）。
      // 把引号原样留在结果里的话，`export A="$A"$A` 会显示成 "1"1，和 shell 实际的 11 不一致
      if (ch === "'" && !inD) { inS = true; i++; continue; }
      if (ch === '"' && !inD) { inD = true; i++; continue; }
      if (ch === '"') { inD = false; i++; continue; }
      if (ch === '\\') {
        // 引号外的反斜杠转义按 shell 的规则还原，生效值显示的是 shell 读到的字符：双引号里只认
        // \$ ` " \ 四种（其余原样保留，如 \n）；引号外 \x 都是 x。所以 \$VAR 显示成 $VAR，不会被展开
        const nx: string = i + 1 < value.length ? value.charAt(i + 1) : '';
        if (nx === '$' || nx === '`' || nx === '"' || nx === '\\' || !inD) {
          out += (nx === '' ? '\\' : nx);
        } else {
          out += '\\' + nx;
        }
        i += 2;
        continue;
      }
      out += ch;
      i++;
    }
    return out;
  }

  /** 值里有没有引用变量 varName 自己（$VAR / ${VAR}；哪些写法算引用、quote 的含义都与 resolveSelfRef 相同）。
   *  带修饰的 ${VAR:-…} / ${VAR:=…} / ${VAR:起点} 展开时同样带着变量原来的值，也算引用（`export PATH="/x:${PATH:-/d}"`
   *  是前置，不是重设）；${VAR:+…} / ${VAR+…} 的展开结果里没有变量原来的值，不算 */
  static selfReferences(value: string, varName: string, quote: string = ''): boolean {
    if (EnvFileModel.resolveSelfRef(value, varName, '\u0000', quote).includes('\u0000')) { return true; }
    const braced: string = '${' + varName;
    const mask: number[] = EnvFileModel.codeMask(value, quote);
    let inS: boolean = false;
    for (let i: number = 0; i < value.length; i++) {
      const ch: string = value.charAt(i);
      if (inS) {
        if (ch === "'") { inS = false; }
        continue;
      }
      if ((mask[i] & 1) === 1 || (mask[i] & 2) === 2) { continue; }
      if (ch === "'" && quote !== '"') { inS = true; continue; }
      if (ch === '$' && value.indexOf(braced, i) === i) {
        const p: number = i + braced.length;
        const nx: string = p < value.length ? value.charAt(p) : '';
        if (nx !== '' && !EnvFileModel.isNameChar(nx.charCodeAt(0)) && nx !== '+' && !(nx === ':' && value.charAt(p + 1) === '+')) {
          return true;
        }
      }
    }
    return false;
  }

  /** 编辑弹窗点确认时的校验（新增变量 / 改值共用）。通过返回 ''，否则返回给用户看的原因；
   *  通过时 joined 是各段去空白、去空段后按 : 拼回的值 */
  /** allowEmpty：编辑一个值本来就是空的变量时允许一个值都不填。不允许的话，这种变量在弹窗里只改名字也会被
   *  "至少填写一个值" 拦下，不改文字直接确认也关不了弹窗。新增时、或者原来的值不为空时不允许 */
  static validateEdit(name: string, values: string[], isAddMode: boolean, origName: string, existingNames: string, allowEmpty: boolean = false): EditCheck {
    const r: EditCheck = new EditCheck();
    if (name.length === 0) {
      r.error = '变量名不能为空';
      return r;
    }
    if (!EnvFileModel.isValidVarName(name)) {
      r.error = '变量名格式不合法（字母数字下划线）';
      return r;
    }
    // 新增撞名、或编辑时改名成另一个已有变量名 → 拒绝（existingNames 含条目自己
    // 现在的名字，所以编辑模式只在名字变了时查）
    if (isAddMode || name !== origName) {
      for (const n of existingNames.split(',')) {
        if (n === name) {
          r.error = '变量名已存在';
          return r;
        }
      }
    }
    const vals: string[] = [];
    for (const v of values) {
      const t: string = v.trim();
      if (t !== '') { vals.push(t); }
    }
    if (vals.length === 0) {
      // 新增变量总是要有值：allowEmpty 只对"编辑一个值本来就是空的变量"有意义
      if (!allowEmpty || isAddMode) {
        r.error = '至少填写一个值';
        return r;
      }
      r.joined = '';
      return r;
    }
    r.joined = vals.join(':');
    return r;
  }

  /** 这一行里的定义是不是每次打开终端都会执行：不在条件 / 循环 / 函数 / 子 shell 里；或者虽然跟在同一行
   *  别的命令后面，但前面不是 && / || / |（`time export A=1`、`! export A=1`、`cmd; export A=1`、
   *  `fi; export A=2`）。写在条件里的、跟在 && / || / | 后面的，执行与否要看运行时的情况，不算。
   *  算生效值、判断 PATH 是不是被重设时用（跟在别的命令后面的一律不算的话，
   *  `export V=0` … `fi; export V=2` 的生效值会显示成 0）。写在管道里、放在后台执行的不算（见 piped / bgRun） */
  static alwaysRuns(fl: FileLine): boolean {
    // 写在管道里、放在后台执行的都不算（行首的 export 后面接着管道的也是）
    return !fl.piped && (!fl.inCompound || (fl.afterCmd && !fl.afterCmdCond));
  }

  /** 文件里的变量（文件顺序），每个给出按 shell 语义推算的生效值：
   *  · 生效值只看每次都会执行的顶层定义（托管块算顶层；跟在同一行别的命令后面、但前面不是 && / || / | 的
   *    也算，见 alwaysRuns）：后一处替换前一处，值里写 $VAR / ${VAR} 的地方
   *    按前一处的值展开（`A=1` 再 `A=$A:2` 的生效值是 `1:2`）。单引号里的、`\$VAR` 是字面量，不展开。
   *    没有前一处定义时 $VAR 代表打开终端时原有的值，按字面保留（`export PATH="$HOME/bin:$PATH"`）
   *  · 纯自引用行（export PATH=$PATH / ${PATH}，托管块无静态目录时的锚行）对值零贡献
   *  · 写在条件 / 循环 / 函数里的定义只在没有顶层定义时才用来显示（取最后一处的值）
   *  · DevBox 不解析的定义行也各算一项：一行多变量、后面还有别的命令的，取第一处赋值的值（执行完
   *    这一行它就是这个值）；值跨多行的读不出值——这个变量的生效值就算不出来了（valueUnknown），
   *    后面引用自己的定义无从展开。locked 标成只读：界面上能看到这个变量，但不能在页面里改写它 */
  static listVariables(lines: FileLine[]): VarItem[] {
    const result: VarItem[] = [];
    // 生效值的推算分两条线，下标与 result 一一对应：只看顶层定义的那一条、看全部定义的那一条
    const topVal: string[] = [];
    const topKnown: boolean[] = [];
    const topDefs: number[] = [];
    const anyVal: string[] = [];
    const anyKnown: boolean[] = [];
    const find = (nm: string): number => {
      for (let i: number = 0; i < result.length; i++) {
        if (result[i].name === nm) { return i; }
      }
      return -1;
    };
    const add = (nm: string): number => {
      const v: VarItem = new VarItem();
      v.name = nm;
      result.push(v);
      // 没有前一处定义：$VAR 就是打开终端时原有的值
      topVal.push('$' + nm);
      topKnown.push(true);
      topDefs.push(0);
      anyVal.push('$' + nm);
      anyKnown.push(true);
      return result.length - 1;
    };
    // 一处新定义 val 作用在此前的值 cur 上之后的结果见 foldValue。append：这一处是 `V+=2`，接在此前的值后面
    const apply = (idx: number, val: string, quote: string, valKnown: boolean, top: boolean, append: boolean = false): void => {
      const nm: string = result[idx].name;
      if (append) {
        // 接在原来的值后面（`export V=1` 之后再写 `V+=2` 是 12，`V+=$V:z` 是 11:z）。值读不出来、或者
        // 要引用变量自己而此前的值已经不确定的，结果也不确定
        if (top) { topDefs[idx]++; }
        const joined = (cur: string, curKnown: boolean): string[] => {
          if (cur === '$' + nm) { return ['', '0']; }
          const f: string[] = EnvFileModel.foldValue(nm, cur, curKnown, val, quote, valKnown);
          return f[1] === '1' ? [cur + f[0], '1'] : ['', '0'];
        };
        const a2: string[] = joined(anyVal[idx], anyKnown[idx]);
        anyVal[idx] = a2[0];
        anyKnown[idx] = a2[1] === '1';
        if (top) {
          const t2: string[] = joined(topVal[idx], topKnown[idx]);
          topVal[idx] = t2[0];
          topKnown[idx] = t2[1] === '1';
        }
        return;
      }
      // 单引号里的 $VAR 是字面量（`export A=1` 之后再 `export A='$A'`，值就是 $A 这两个字符），不是引用自己
      const pure: boolean = quote !== "'" && (val === '$' + nm || val === '${' + nm + '}');
      if (top) { topDefs[idx]++; }
      if (pure) { return; }
      const any: string[] = EnvFileModel.foldValue(nm, anyVal[idx], anyKnown[idx], val, quote, valKnown);
      anyVal[idx] = any[0];
      anyKnown[idx] = any[1] === '1';
      if (top) {
        const t: string[] = EnvFileModel.foldValue(nm, topVal[idx], topKnown[idx], val, quote, valKnown);
        topVal[idx] = t[0];
        topKnown[idx] = t[1] === '1';
      }
    };
    for (const fl of lines) {
      if (fl.isExport) {
        let idx: number = find(fl.exportName);
        if (idx < 0) { idx = add(fl.exportName); }
        apply(idx, fl.exportValue, fl.exportQuote, true, EnvFileModel.alwaysRuns(fl));
        if (fl.inManagedBlock) { result[idx].managedCount++; }
        result[idx].lineNums.push(fl.lineNum);
        // 同一行里、这条 export 前面还有不带 export 的赋值（`V=2; export A=1`，V 是 2）：它记在这一行
        // 不带 export 的赋值里，按下面的办法算到变量上。处理完 export 就换下一行的话，这一处赋值就丢了（显示的还是原来的值）
        if (fl.lockKind === '' || fl.lockedNames.length === 0) { continue; }
      }
      // DevBox 不解析的定义：按它的变量名各记一处（同名的正常定义已经有了就并进去）
      let names: string[] = [];
      if (fl.lockKind !== '') {
        names = fl.lockedNames;
      } else if (fl.continuation && fl.spansFrom >= 0 && lines[fl.spansFrom].spansLines) {
        names = lines[fl.spansFrom].lockedNames;
      }
      for (let k: number = 0; k < names.length; k++) {
        let idx: number = find(names[k]);
        if (idx < 0) { idx = add(names[k]); }
        const it: VarItem = result[idx];
        if (it.lockReason === '' && fl.lockKind !== '') {
          // 同一行里排在后面的变量：它自己的值用了 $'…' / $"…" 的写法时，原因按它自己的说
          // （`export A=1; export B="${x:-$"y"}"`：A 是"定义后面还接着别的命令"，B 是"值用了 $'…' 的写法"）
          // 这一行是不是从赋值本身开始写的（不带 export 的赋值写在行首，前面没有别的命令；
          // `V+=2` 的写法也算）
          let why: string = EnvFileModel.lockText(fl.lockKind,
            /^[ \t]*[A-Za-z_][A-Za-z0-9_]*\+?=/.test(fl.text));
          // `export V+=2; export A=1`：同一行后面的 export 语句定义的变量不是 += 的赋值，原因不按 += 的说
          if (fl.lockKind === 'append' && k > 0) { why = EnvFileModel.lockText('complex', false); }
          // `JAVA_HOME=/x; export JAVA_HOME PATH=…`：PATH 后面（这里是前面）那个变量是不带 export 的赋值，原因按它自己的说
          if (fl.lockKind === 'names' && k > 0) {
            why = EnvFileModel.lockText('bare', /^[ \t]*[A-Za-z_][A-Za-z0-9_]*\+?=/.test(fl.text));
          }
          // 写在管道里、放在后台执行的定义：原因按它自己的说。一律说成"定义后面还接着别的命令"的话，就和跟在别的命令
          // 后面、但每次都会执行的混在一起。不带 export 的赋值（`echo x | V=2`）看它自己的记录
          let pipedD: boolean = fl.piped;
          let bgD: boolean = fl.bgRun;
          if (!pipedD && fl.lockKind === 'bare') {
            for (const ld0 of fl.laterDefs) {
              if (ld0.name === names[k]) { pipedD = ld0.piped; bgD = ld0.bgRun; break; }
            }
          }
          // 不带 export 的赋值、变量只在不一定执行的 export 里导出过的（见 markUncertainBare）
          let unsure: boolean = false;
          if (!pipedD && fl.lockKind === 'bare') {
            for (const ld0 of fl.laterDefs) {
              if (ld0.name === names[k]) { unsure = ld0.exportUncertain; break; }
            }
          }
          if (unsure) {
            why = '是不带 export 的赋值（变量只在不一定执行的 export 里导出过，不一定是环境变量）';
          } else if (pipedD) {
            why = bgD ? '放在后台执行，不一定影响当前的终端' : '写在管道里，不一定影响当前的终端';
          } else if (k > 0) {
            for (const ld0 of fl.laterDefs) {
              if (ld0.name !== names[k]) { continue; }
              if (!ld0.valueKnown && EnvFileModel.hasSpecialQuote(ld0.value)) { why = EnvFileModel.lockText('ansic'); }
              break;
            }
          }
          it.lockReason = why;
        }
        // 定义行和它的续行都算"不解析的行"：只读的判定要能把它们和能改写的用户行区分开
        it.lockedCount++;
        it.lineNums.push(fl.lineNum);
        // `export V+=2` 没有会覆盖前面定义的第一处（它记在 laterDefs 里，接在原来的值后面）
        if (fl.lockKind !== '' && k === 0 && fl.lockKind !== 'bare' && fl.lockKind !== 'append') {
          // 这一行执行完，第一个变量就是第一处赋值的值
          apply(idx, fl.lockValue, fl.lockQuote, fl.lockValueKnown, EnvFileModel.alwaysRuns(fl));
        }
      }
      // 同一行里后面的 export 语句、同一条 export 语句里排在后面的变量、不带 export 的赋值和 `V+=2`：按先后依次作用
      // （`… fi; export V=2` 的 V=2 每次都执行，接在它前面的定义后面）
      for (const ld of fl.laterDefs) {
        const idx2: number = find(ld.name);
        if (idx2 >= 0) { apply(idx2, ld.value, ld.quote, ld.valueKnown, ld.alwaysRuns, ld.append); }
      }
    }
    for (let i: number = 0; i < result.length; i++) {
      if (topDefs[i] > 0) {
        result[i].value = topVal[i];
        result[i].valueUnknown = !topKnown[i];
      } else {
        result[i].value = anyVal[i];
        result[i].valueUnknown = !anyKnown[i];
      }
    }
    return result;
  }

  /** 一处新定义 val 作用在此前的值 cur 上之后的结果：[值, 是否确定]。读不出值的定义、或者要引用
   *  自己而此前的值已经不确定的定义，都让结果变成不确定 */
  private static foldValue(nm: string, cur: string, curKnown: boolean, val: string, quote: string, valKnown: boolean): string[] {
    if (!valKnown) { return ['', '0']; }
    if (!curKnown && EnvFileModel.selfReferences(val, nm, quote)) { return ['', '0']; }
    return [EnvFileModel.resolveSelfRef(val, nm, cur, quote), '1'];
  }

  /** 只按文件顶层的用户定义（托管块之外、不在条件 / 循环 / 函数里的 export 行）依次作用得出的值，
   *  也就是编辑弹窗的起始值。保存时改写的是第一处用户定义、其余用户定义并入它，写完后变量的值就是
   *  弹窗里的值，所以起点必须是"这些定义合起来的结果"：EDITOR=vi 之后再写 EDITOR=nano，起点是
   *  nano，不是把两行原样拼成 vi:nano。托管块里的定义和写在条件里的定义不算在内（它们不改写）。
   *  一处顶层用户定义都没有时返回 null */
  static userValue(lines: FileLine[], name: string): string | null {
    let cur: string = '$' + name;
    let seen: boolean = false;
    for (const fl of lines) {
      if (!fl.isExport || fl.inManagedBlock || fl.inCompound || fl.exportName !== name) { continue; }
      seen = true;
      const r: string[] = EnvFileModel.foldValue(name, cur, true, fl.exportValue, fl.exportQuote, true);
      cur = r[0];
    }
    return seen ? cur : null;
  }

  /** 变量的用户定义能不能用"改写第一处、其余并入它"的办法改。返回 '' 表示可以，否则返回不能改的
   *  原因（给界面显示）。没有用户定义时也返回 ''，那种情况由调用方按别的规则判断。
   *  · 靠后的一处用户定义引用了变量自己：改写第一处、删掉后面的，等于把它的自引用按现在的值展开
   *    写死，它原来跟着的那处定义以后变了，它也不再跟着
   *  · 用户定义的后面还有托管块里的定义，并且那处定义不引用变量自己：后定义的覆盖先定义的，
   *    改前面这一处不会生效（托管块里的定义引用了变量自己的不算，比如
   *    LD_LIBRARY_PATH=…${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}，前面用户行的值仍然接在后面）
   *  · 用户定义的后面还有 DevBox 不解析的顶层定义（`export X=2 OTHER=1`、值跨多行的、后面还接着
   *    别的命令的）：它同样覆盖前面的定义，而且 DevBox 改不了它
   *  · 值里有空段（`a::b`、`a:`、`:a`）：编辑弹窗按 : 分段、不保留空段，改了其中一段其余的空段就没了。
   *    PATH / MANPATH 里的空段是有意义的（当前目录 / 默认路径），不能悄悄删掉
   *  · 值里有写法上是字面量的 $（单引号里的、前面加了反斜杠的 \$），而改写后不能保持字面量：编辑弹窗里
   *    显示的是 shell 读到的值，这样的 $ 和变量引用长得一样，按弹窗里的文字写回去就成了变量引用
   *    （`export A="\$HOME/bin"` 改一次就成了主目录的路径）。第一处定义是单引号、
   *    原值里有 $ 时改写后仍是单引号的字面量，可以改；但后面的定义里就不能再出现变量引用
   *  · 双引号里的转义反斜杠后面紧跟着 $ ` " \ 之一，或者转义的反引号和没转义的同时出现：编辑弹窗里的
   *    文字反着写回文件时会变成别的意思
   *  · 用户定义的后面还有一处跟在同一行别的命令后面、每次都会执行的定义（`time export A=2`、`fi; export A=2`）：
   *    它覆盖前面的定义，DevBox 又不改写那一行 */
  static editBlocker(lines: FileLine[], name: string): string {
    const user: FileLine[] = [];
    for (const fl of lines) {
      if (fl.isExport && !fl.inManagedBlock && !fl.inCompound && fl.exportName === name) { user.push(fl); }
    }
    if (user.length === 0) { return ''; }
    for (const fl of user) {
      if (EnvFileModel.hasEmptySegment(fl.exportValue)) {
        return `「${name}」的值里有空段（开头、结尾或中间连续的 :）。DevBox 的多行编辑不保留空段，在这里改写会改变它的含义，请直接编辑文件`;
      }
    }
    // 编辑弹窗的起始值是 shell 读到的值：写法上是字面量的 $（单引号里的、前面加反斜杠的 \$）在里面和
    // 变量引用长得一样，改写后就成了引用。第一处定义是单引号、值里有 $ 时，改写后
    // 整个值仍是单引号的字面量，不受影响；但靠后的定义里就不能再有变量引用（合并成一处后会变成
    // 字面量）。别的情况都不改写
    const literalFirst: boolean = user[0].exportQuote === "'" && user[0].exportValue.includes('$');
    for (let i: number = 0; i < user.length; i++) {
      const fl: FileLine = user[i];
      if (EnvFileModel.hasAmbiguousEscape(fl.exportValue, fl.exportQuote)) {
        return `「${name}」的定义里有 DevBox 改写后对不上原意的转义写法（双引号里反斜杠后面紧跟着 $、" 或反引号，或者转义的反引号和没转义的反引号同时出现）。请直接编辑文件`;
      }
      const literal: boolean = EnvFileModel.hasLiteralDollar(fl.exportValue, fl.exportQuote);
      if (i === 0) {
        if (literal && !literalFirst) {
          return `「${name}」的值里有按字面量写的 $（放在单引号里，写成 \\$，或者后面没有跟变量名）。编辑框里的文字和文件里的写法对不上，在这里改写会改变它的含义。请直接编辑文件`;
        }
      } else if (literal || (literalFirst && fl.exportQuote !== "'" && fl.exportValue.includes('$'))) {
        return `「${name}」在文件里有 ${user.length} 处定义，其中一处按字面量写了 $（放在单引号里，写成 \\$，或者后面没有跟变量名）。合并成一处后它的含义会变，请直接编辑文件`;
      }
    }
    for (let i: number = 1; i < user.length; i++) {
      if (EnvFileModel.selfReferences(user[i].exportValue, name, user[i].exportQuote)) {
        return `「${name}」在文件里有 ${user.length} 处定义，靠后的一处引用了它自己。在这里改写会改变最终结果，请直接编辑文件`;
      }
    }
    for (const fl of lines) {
      if (!fl.isExport || !fl.inManagedBlock || fl.exportName !== name || fl.lineNum <= user[0].lineNum) { continue; }
      if (EnvFileModel.selfReferences(fl.exportValue, name, fl.exportQuote)) { continue; }
      return `「${name}」后面第 ${fl.lineNum + 1} 行还有 DevBox 写入的定义，改前面这一处不会生效。要换值请删除自己的定义，再用「新增自己的定义」追加一条，或者直接编辑文件`;
    }
    for (const fl of lines) {
      if (fl.lockKind === '' || fl.inManagedBlock || fl.inCompound || fl.lineNum <= user[0].lineNum) { continue; }
      const pos: number = fl.lockedNames.indexOf(name);
      if (pos < 0) { continue; }
      // 这一行上这个变量的赋值不一定执行、写在管道里、放在后台执行的：它不影响终端里的值，改前面这一处仍然生效
      // （`export \` 换行 `V=2 | cat`）。仍然说"改前面这一处不会生效"的话，就和同一个页面上"执行了也不影响终端"
      // 的说法对不上
      // 不带 export 的赋值（`export V=1` 之后再写 `V=2`、`echo hi; V=2`、`V+=2`）不会让变量成为环境变量（见 lockedDefRuns），
      // 但变量已经导出了，它照样改变终端里的值：改前面这一处不会生效。不拦这样的行的话，改完以后终端里还是原来的值
      if (fl.lockKind === 'bare') {
        let bareLd: LaterDef | null = null;
        for (const ld of fl.laterDefs) {
          if (ld.name === name && !ld.fromExport && ld.alwaysRuns && !ld.piped && !ld.bgRun && !ld.exportUncertain) {
            bareLd = ld;
            break;
          }
        }
        if (bareLd === null) { continue; }
        // 这一处引用了变量自己（`V=$V:2`）、或者是 `V+=2`：前面用户行的值仍然接在后面，可以改（同上面不解析的定义）
        if (bareLd.append || (bareLd.valueKnown && EnvFileModel.selfReferences(bareLd.value, name, bareLd.quote))) { continue; }
        return `「${name}」后面第 ${fl.lineNum + 1} 行还有一处每次都会执行的不带 export 的赋值，改前面这一处不会生效。请直接编辑文件，或者用「新增自己的定义」在它后面追加一条`;
      }
      if (!EnvFileModel.lockedDefRuns(fl, name)) { continue; }
      // 这一行里第一处赋值就是这个变量的、并且引用了变量自己：前面用户行的值仍然接在后面，可以改
      if (pos === 0 && fl.lockValueKnown && EnvFileModel.selfReferences(fl.lockValue, name, fl.lockQuote)) { continue; }
      // 这样的行 DevBox 也不能单独删改（删除时同样拦下，见页面的 confirmDelete），
      // 所以不建议"删除自己的定义"
      return `「${name}」后面第 ${fl.lineNum + 1} 行还有一处 DevBox 不解析的定义，改前面这一处不会生效。这一处 DevBox 也不能单独删改，请直接编辑文件，或者用「新增自己的定义」在它后面追加一条`;
    }
    // 用户定义的后面还有一处跟在同一行别的命令后面、每次都会执行的定义（`time export A=2`、`cmd; export A=2`、
    // `fi; export A=2`）：它同样覆盖前面的定义，DevBox 又不改写那一行——改前面这一处不会生效。
    // 前面是 && / || / | 的那一处不一定执行，改写前面的定义仍然有意义，不在此列
    for (const fl of lines) {
      if (!fl.isExport || fl.inManagedBlock || !fl.afterCmd || fl.afterCmdCond || fl.piped || fl.exportName !== name ||
        fl.lineNum <= user[0].lineNum) { continue; }
      return `「${name}」后面第 ${fl.lineNum + 1} 行还有一处每次都会执行的定义（和别的命令写在同一行），改前面这一处不会生效。请直接编辑文件，或者用「新增自己的定义」在它后面追加一条`;
    }
    // DevBox 不解析的行里每次都会执行的定义同样算：跟在别的命令后面的（`time export A=2 B=1`），和写在条件里的
    // 那一行的末尾接在了文件顶层（`if true; then export A=1; fi; export A=2` 的 A=2）。第一处赋值是这个变量的、
    // 并且引用了变量自己时，前面用户行的值仍然接在后面，可以改（同上面不解析的定义）
    for (const fl of lines) {
      if (fl.lockKind === '' || fl.inManagedBlock || !fl.inCompound || fl.lineNum <= user[0].lineNum) { continue; }
      if (fl.afterCmd && !fl.afterCmdCond && !fl.piped && fl.lockedNames.indexOf(name) === 0) {
        if (fl.lockValueKnown && EnvFileModel.selfReferences(fl.lockValue, name, fl.lockQuote)) { continue; }
        return `「${name}」后面第 ${fl.lineNum + 1} 行还有一处每次都会执行的定义（和别的命令写在同一行），改前面这一处不会生效。请直接编辑文件，或者用「新增自己的定义」在它后面追加一条`;
      }
      for (const ld of fl.laterDefs) {
        if (ld.name !== name || !ld.alwaysRuns) { continue; }
        if (ld.valueKnown && EnvFileModel.selfReferences(ld.value, name, ld.quote)) { continue; }
        return `「${name}」后面第 ${fl.lineNum + 1} 行里还有一处每次都会执行的定义，改前面这一处不会生效。请直接编辑文件，或者用「新增自己的定义」在它后面追加一条`;
      }
    }
    return '';
  }

  /** DevBox 不解析的定义行（fl）上，名为 name 的赋值有没有每次打开终端都会执行、并且会影响当前终端的
   *  （不在管道里、不放在后台执行）。
   *  删掉其余的定义以后这个变量还有没有值、改前面的定义会不会生效，都要看它 */
  /** DevBox 不解析的定义行里，有没有一处定义变量 name 的、每次打开终端都会执行并且会影响当前终端的（写在文件
   *  顶层、前面不是 && / || / |、不在管道里、不放在后台执行）。不带 export 的赋值（`export V=1` 之后再写 `V=2`）
   *  不算——它自己不会让变量成为环境变量，删掉其余的 export 以后这个变量就没有了。
   *  PATH 除外：它本来就导出着，不带 export 的赋值照样改变它的值 */
  static lockedDefRuns(fl: FileLine, name: string): boolean {
    if (fl.inManagedBlock) { return false; }
    if (fl.lockKind !== 'bare' && fl.lockedNames.length > 0 && fl.lockedNames[0] === name) {
      if (!fl.piped && !fl.bgRun && EnvFileModel.alwaysRuns(fl)) { return true; }
    }
    for (const ld of fl.laterDefs) {
      if (ld.name === name && ld.alwaysRuns && !ld.piped && !ld.bgRun && (ld.fromExport || name === 'PATH')) { return true; }
    }
    return false;
  }

  /** 变量在 DevBox 不解析的定义里，有没有一处删掉其余的定义以后仍然会让它有值的（每次打开终端都会执行、
   *  并且会影响当前终端，见 lockedDefRuns）。`export V=1` 加上 `export V=2 | cat` 没有：
   *  删掉第一行以后 V 没有值。
   *  `export V=1` 加上 `V=2` 也没有：不带 export 的赋值不会让变量成为环境变量 */
  static lockedDefKeepsValue(lines: FileLine[], name: string): boolean {
    // 文件里另有只写了 `export V` 的一行、并且有一处每次都会执行的不带 export 的赋值（`export V=1`、`V=2`、`export V`）：
    // 删掉能删的那一行以后 V=2 照样导出（值是 2）。只写 export 的那一行没有赋值、不算定义，算生效值时也
    // 看不到它，所以在这里单独看
    let bareRuns: boolean = false;
    let nameOnly: boolean = false;
    for (const fl of lines) {
      if (!fl.isExport && (fl.lockKind === '' || fl.lockKind === 'names') && EnvFileModel.alwaysRuns(fl) &&
        EnvFileModel.nameOnlyExport(fl.text, name)) {
        nameOnly = true;
      }
      if (fl.lockKind !== '' && fl.lockedNames.indexOf(name) >= 0) {
        if (EnvFileModel.lockedDefRuns(fl, name)) { return true; }
        for (const ld of fl.laterDefs) {
          if (ld.name === name && !ld.fromExport && ld.alwaysRuns && !ld.piped && !ld.bgRun) { bareRuns = true; }
        }
      }
    }
    return bareRuns && nameOnly;
  }

  /** 变量在 DevBox 不解析的定义里只有不带 export 的赋值（`export V=1` 之后再写 `V=2`）：删掉其余的 export 以后，
   *  这些赋值不会让这个变量成为环境变量。DevBox 不解析的定义里没有它的、或者有别的种类的（写在管道里的 export、
   *  值跨了多行的 export）返回 false。PATH 不在此列（它本来就导出着） */
  static onlyBareDefs(lines: FileLine[], name: string): boolean {
    if (name === 'PATH') { return false; }
    let seen: boolean = false;
    for (const fl of lines) {
      // 只写了 `export V`、没有赋值的一行让变量成为环境变量（值是它原来的）：有它时删掉其余的定义以后变量照样导出着
      if (!fl.isExport && (fl.lockKind === '' || fl.lockKind === 'names') && EnvFileModel.nameOnlyExport(fl.text, name)) { return false; }
      if (fl.lockKind === '' || fl.inManagedBlock || fl.lockedNames.indexOf(name) < 0) { continue; }
      if (fl.lockKind !== 'bare') { return false; }
      for (const ld of fl.laterDefs) {
        if (ld.name !== name) { continue; }
        if (ld.fromExport) { return false; }
        seen = true;
      }
    }
    return seen;
  }

  /** 一行是不是只写了一个不带赋值的 export（`export V`、`export V # 注释`、`export V; echo hi`） */
  private static nameOnlyExport(text: string, name: string): boolean {
    const t: string = EnvFileModel.withoutBom(text).trim();
    if (!t.startsWith('export ' + name) && !t.startsWith('export\t' + name)) { return false; }
    const after: string = t.substring(7 + name.length);
    return after === '' || after.startsWith('#') || /^[ \t;]/.test(after);
  }

  /** 值按 : 分段后有没有空段（`a::b`、`a:`、`:a`）。分段规则同 splitValues：引号里、${…} / $(…) 里的冒号
   *  不算分隔符；含反斜杠转义的值分不了段，按没有空段算 */
  static hasEmptySegment(v: string): boolean {
    if (v === '' || v.indexOf(':') < 0) { return false; }
    for (const s of EnvFileModel.splitValues(v)) {
      if (s.trim() === '') { return true; }
    }
    return false;
  }

  /** 定义不解析的原因（给界面显示）：kind 是解析时记下的类别。lineStart：这一行是从赋值本身开始写的
   *  （不带 export 的赋值写在行首：`export V=1` 之后再写 `V=2`，变量已经导出过） */
  static lockText(kind: string, lineStart: boolean = false): string {
    if (kind === 'multi') { return '一行里定义了多个变量'; }
    if (kind === 'complex') { return '定义后面还接着别的命令'; }
    if (kind === 'spans') { return '值跨了多行'; }
    if (kind === 'ansic') { return "值用了 $'…' 或 $\"…\" 的写法，DevBox 不解码"; }
    if (kind === 'bare') {
      return lineStart ? '是不带 export 的赋值（变量已经用 export 导出过）' : '是不带 export 的赋值，前面还有别的命令';
    }
    if (kind === 'append') { return '是用 += 接在原来的值后面的赋值'; }
    if (kind === 'names') { return 'export 后面先写了别的变量名（只导出、不赋值），后面才是这一处赋值'; }
    return '';
  }

  /** 生效值算不出来的原因（给界面显示）：这个变量读不出值的定义各是哪一种——值跨了多行、值用了 $'…' / $"…" 的
   *  写法、定义后面还接着别的命令（或者写在管道里） */
  static unknownReasons(lines: FileLine[], name: string): string[] {
    const out: string[] = [];
    let spans: number = 0;
    let ansic: number = 0;
    let other: number = 0;
    for (const fl of lines) {
      if (fl.lockKind === '' || fl.inManagedBlock) { continue; }
      if (fl.spansLines && fl.lockedNames.indexOf(name) >= 0) { spans++; }
      // `export V+=2`（append）没有"第一处赋值"，它的值记在 laterDefs 里
      if (!fl.lockValueKnown && fl.lockKind !== 'append' && fl.lockedNames.length > 0 && fl.lockedNames[0] === name) {
        if (EnvFileModel.hasSpecialQuote(fl.lockValue) || fl.lockKind === 'ansic') {
          ansic++;
        } else if (!fl.spansLines && fl.lockKind !== 'bare') {
          other++;
        }
      }
      for (const ld of fl.laterDefs) {
        if (ld.name !== name || ld.valueKnown) { continue; }
        if (EnvFileModel.hasSpecialQuote(ld.value)) { ansic++; } else { other++; }
      }
    }
    if (spans > 0) { out.push('值跨了多行'); }
    if (ansic > 0) { out.push("值用了 $'…' 或 $\"…\" 的写法（DevBox 不解码）"); }
    if (other > 0) { out.push('后面还接着别的命令，或者写在管道里'); }
    if (out.length === 0) { out.push('值跨了多行'); }
    return out;
  }

  /** 变量在详情里列出的全部行（文件顺序）：能解析的定义行、DevBox 不解析的定义行、跨行定义的续行 */
  static linesOfName(lines: FileLine[], name: string): FileLine[] {
    const out: FileLine[] = [];
    const spansFrom: number[] = [];
    for (const fl of lines) {
      if (fl.isExport && fl.exportName === name) {
        out.push(fl);
        continue; }
      // 同一行里、这条 export 前面的不带 export 的赋值（`V=2; export A=1` 的 V=2）
      if (fl.isExport && fl.lockedNames.indexOf(name) >= 0) { out.push(fl); continue; }
      if (fl.lockKind !== '' && fl.lockedNames.indexOf(name) >= 0) {
        out.push(fl);
        if (fl.spansLines) { spansFrom.push(fl.lineNum); }
        continue;
      }
      if (fl.continuation && spansFrom.indexOf(fl.spansFrom) >= 0) { out.push(fl); }
    }
    return out;
  }

  /** 把值按 : 拆成一段一段（引号内、${…} / $(…) 内的冒号不拆）；含反斜杠转义的值不拆 */
  static splitValues(v: string): string[] {
    if (v.length === 0) { return ['']; }
    if (v.indexOf('\\') >= 0) { return [v]; }
    const out: string[] = [];
    let cur: string = '';
    let inS: boolean = false;
    let inD: boolean = false;
    let depth: number = 0;
    for (let i = 0; i < v.length; i++) {
      const ch: string = v.charAt(i);
      if (ch === "'" && !inD) { inS = !inS; cur += ch; continue; }
      if (ch === '"' && !inS) { inD = !inD; cur += ch; continue; }
      if (!inS && ch === '$' && i + 1 < v.length && (v.charAt(i + 1) === '{' || v.charAt(i + 1) === '(')) {
        depth++;
        cur += ch;
        continue;
      }
      if (!inS && depth > 0 && (ch === '}' || ch === ')')) { depth--; cur += ch; continue; }
      if (!inS && !inD && depth === 0 && ch === ':') { out.push(cur); cur = ''; continue; }
      cur += ch;
    }
    out.push(cur);
    return out;
  }

  // ─── 变量交换位置 ─────────────────────────────────────────

  /** 定义行 d 的"一组"的起始行：紧贴在它上面的连续注释行跟着变量一起走 */
  private static groupStart(lines: FileLine[], d: number): number {
    let a: number = d;
    while (a - 1 >= 0) {
      const t: string = lines[a - 1].text.trim();
      // 托管块的标记行、用户自己的 `# >>> devbox base >>>` 之类的块标记不是注释，不跟着走；
      // 上一条命令的续行、文件第一行的 shebang 也不是这个变量的注释
      if (!t.startsWith('#') || lines[a - 1].inManagedBlock || /^#\s*(>>>|<<<)/.test(t) ||
        lines[a - 1].continuation || /^#!/.test(t)) {
        break;
      }
      a--;
    }
    return a;
  }

  /**
   * 把用户变量 name 和相邻的用户变量交换位置（up = 往文件上方）。只交换同一侧（托管块之前 /
   * 之后）的变量，也不跨过条件 / 循环 / 函数代码块和别的命令的续行；PATH 的顺序走 PATH 排序；
   * 多处定义的变量不参与。写在代码块里的变量先后由那段代码决定，不能调整。
   * 返回对快照的改动（writes）——由页面应用到快照上，保存时随其余改动一起写回
   */
  static moveVariable(lines: FileLine[], name: string, up: boolean): MoveResult {
    const r: MoveResult = new MoveResult();
    if (name === 'PATH') {
      r.reason = 'PATH 的顺序请在 PATH 排序里调整';
      return r;
    }
    let d: number = -1;
    let managed: number = 0;
    let compound: number = 0;
    let afterCmd: number = 0;
    let locked: number = 0;
    for (const fl of lines) {
      if (fl.lockKind !== '' && fl.lockedNames.indexOf(name) >= 0) {
        // DevBox 不解析的行跟在别的命令后面（`time export V=2 B=1`）：和能解析的同类定义同样处理
        if (fl.afterCmd) { afterCmd++; } else { locked++; }
      }
      if (!fl.isExport || fl.exportName !== name) { continue; }
      if (fl.inManagedBlock) { managed++; continue; }
      if (fl.inCompound) {
        if (fl.afterCmd) { afterCmd++; } else { compound++; }
        continue;
      }
      if (d >= 0) {
        r.reason = `「${name}」有多处定义，暂不支持排序`;
        return r;
      }
      d = fl.lineNum;
    }
    // 自己的定义之外还有写在条件 / 循环 / 函数里的、或者跟在别的命令后面写的定义：先后由那段代码决定，
    // 两个方向都不调整。不能只在遇到相邻的这种行时才停下来、提示"已经是这一侧最后面的变量"：它后面明明还有
    // 别的变量；而这种行写在前面时下移又能成功
    if (d >= 0 && (compound > 0 || afterCmd > 0)) {
      const what: string = compound > 0 && afterCmd > 0 ? '写在条件 / 循环 / 函数里的定义和跟在别的命令后面写的定义'
        : (afterCmd > 0 ? '跟在别的命令后面写的定义' : '写在条件 / 循环 / 函数里的定义');
      r.reason = `「${name}」除了自己的定义，还有${what}，先后由那段代码决定，不能调整顺序`;
      return r;
    }
    // 自己的定义之外还有 DevBox 不解析的顶层定义（`export A=1; export V=2`、`time export V=2 B=1`、值跨了多行的）：
    // 先后由那一行决定，调换以后变量的值就变了。不能只在没有自己的定义时才拦：不然排序按钮照常可用，上移 / 下移
    // 以后变量在 shell 里的值和页面上显示的对不上
    if (d >= 0 && locked > 0) {
      r.reason = `「${name}」除了自己的定义，还有 DevBox 不解析的定义（一行里定义了多个变量，后面还接着别的命令，` +
        '值跨了多行，或者是不带 export 的赋值），先后不能调整';
      return r;
    }
    if (d < 0) {
      if (compound > 0) {
        r.reason = `「${name}」写在条件 / 循环 / 函数里，先后由这段代码决定，不能调整顺序`;
      } else if (locked > 0 && managed === 0) {
        r.reason = `「${name}」的定义里有 DevBox 不解析的写法（一行里定义了多个变量，或值跨了多行），不能调整顺序`;
      } else {
        r.reason = managed > 0 ? 'DevBox 写入的变量不能调整顺序；要改值请添加自己的定义' : `没有找到变量「${name}」`;
      }
      return r;
    }
    if (managed > 0) {
      r.reason = `「${name}」在托管块内外都有定义，暂不支持排序`;
      return r;
    }
    const n: number = lines.length;
    const step: number = up ? -1 : 1;
    let e: number = -1;
    for (let i = d + step; i >= 0 && i < n; i += step) {
      // 走到托管块、条件 / 循环 / 函数代码块、别的命令的续行为止：另一边的变量和它不在
      // 同一段顶层代码里，先后不能由这里调换
      if (lines[i].inManagedBlock || lines[i].inCompound || lines[i].compoundOpen || lines[i].continuation) { break; }
      if (lines[i].isExport && lines[i].exportName !== 'PATH') { e = i; break; }
    }
    if (e < 0) {
      r.reason = up ? `「${name}」已经是这一侧最靠前的变量` : `「${name}」已经是这一侧最后面的变量`;
      return r;
    }
    const a: number = EnvFileModel.groupStart(lines, d);
    const c: number = EnvFileModel.groupStart(lines, e);
    const moved: string[] = [];
    for (let i = a; i <= d; i++) { moved.push(lines[i].text); }
    const other: string[] = [];
    for (let i = c; i <= e; i++) { other.push(lines[i].text); }
    // 两组原地对调（组之间的空行等留在原位）：一组放在另一组原来紧邻的前一行之后
    for (let i = a; i <= d; i++) { r.writes.remove.push(i); }
    for (let i = c; i <= e; i++) { r.writes.remove.push(i); }
    for (const t of moved) { r.writes.addInsert(c - 1, t); }
    for (const t of other) { r.writes.addInsert(a - 1, t); }
    r.ok = true;
    return r;
  }

  /** 文件用的换行：按多数行判断（空行不数）。CRLF 行不少于 LF 行、且至少有一行时算 CRLF。
   *  保存（applyWrites）和同步追加用同一条规则 */
  static fileEol(lines: string[]): string {
    let crlfLines: number = 0;
    let lfLines: number = 0;
    for (const t of lines) {
      if (t === '') { continue; }
      if (t.endsWith('\r')) { crlfLines++; } else { lfLines++; }
    }
    return crlfLines > 0 && crlfLines >= lfLines ? '\r\n' : '\n';
  }

  /** 取出栈顶的引号状态（栈是空的算不在引号里）。数组的 pop() 在类型上可能返回 undefined，
   *  不能直接赋给 boolean（ArkTS 编译报错），所以统一从这里取 */
  static popFlag(stack: boolean[]): boolean {
    if (stack.length === 0) { return false; }
    return stack.pop() === true;
  }

  /** 去掉文字开头的 BOM。BOM 只属于文件，不属于某一行的文字：第一行被挪到别处、改写，
   *  或者它的定义被复制到另一个文件时，不能把它带过去 */
  static withoutBom(t: string): string {
    return t.length > 0 && t.charCodeAt(0) === 0xFEFF ? t.substring(1) : t;
  }

  /** 把改动渲染成文件全文。换行风格和文件开头的 BOM 跟随原文件：改写的行、新建的行、挪动位置的行
   *  都按原文件的换行写（CRLF 文件里不混进 LF 行，挪动的行也不会带上原来的 \r 写出 \r\r\n）；
   *  没有改动的行逐字不变；BOM 只写在文件开头一次——第一行被改写、被挪走或在它前面插入新行时，
   *  文件开头仍然有且只有一个 BOM。原文件最后一行后面没有换行时，写回后它仍然不带换行——
   *  除非在它后面又接了新行，这时补上换行再接 */
  static applyWrites(lines: FileLine[], w: LineWrites): string {
    const eolLines: string[] = [];
    for (const fl of lines) { eolLines.push(fl.text); }
    const crlf: boolean = EnvFileModel.fileEol(eolLines) === '\r\n';
    const bom: boolean = lines.length > 0 && lines[0].text.length > 0 && lines[0].text.charCodeAt(0) === 0xFEFF;
    const tail: string = crlf ? '\r' : '';
    // 新写入的行文本统一成原文件的换行：去掉随行带来的 \r，再补上本文件的
    const norm = (t: string): string => {
      const body: string = t.endsWith('\r') ? t.substring(0, t.length - 1) : t;
      return body + (body === '' ? '' : tail);
    };
    const out: string[] = [];
    const n: number = lines.length;
    const lastNoEol: boolean = n > 0 && lines[n - 1].text !== '' && !lines[n - 1].text.endsWith('\r');
    for (let i = 0; i <= n; i++) {
      const key: number = i - 1;
      const ins: string[] | undefined = w.insertAfter.get(key);
      const insReal: boolean = ins !== undefined && ins.some((t: string) => t.replace(/\r$/, '') !== '');
      // 接在原文件最后一行（原本没有换行）后面：先给那一行补上换行，新行才不会和它连成一行
      if (insReal && crlf && key === n - 1 && w.remove.indexOf(n - 1) < 0 && lines[n - 1].text !== '' &&
        !lines[n - 1].text.endsWith('\r') && out.length > 0 && !out[out.length - 1].endsWith('\r')) {
        out[out.length - 1] = out[out.length - 1] + '\r';
      }
      if (ins !== undefined) {
        // 挪动位置的原行带着第一行的 BOM 时同样去掉（BOM 只在最后加回文件开头一次）
        for (const t of ins) { out.push(EnvFileModel.withoutBom(norm(t))); }
      }
      if (i === n) { break; }
      if (w.remove.indexOf(i) >= 0) { continue; }
      const rw: string | undefined = w.rewrite.get(i);
      // 第一行的文字带着文件的 BOM：它被挪到别处、改写时，BOM 不能跟着走（只在最后加回文件开头一次）
      out.push(EnvFileModel.withoutBom(rw !== undefined ? norm(rw) : lines[i].text));
    }
    // 原文件最后一行后面没有换行、写回后它仍是最后一行：这一行不带换行符
    if (crlf && lastNoEol && out.length > 0 && out[out.length - 1].endsWith('\r')) {
      out[out.length - 1] = out[out.length - 1].substring(0, out[out.length - 1].length - 1);
    }
    if (bom && out.length > 0 && (out[0].length === 0 || out[0].charCodeAt(0) !== 0xFEFF)) {
      out[0] = '\uFEFF' + out[0];
    }
    return out.join('\n');
  }

  // ─── PATH 生效顺序 ─────────────────────────────────────────

  /** 目录段可以原样写在 PATH 行里：除了 $HOME / ${HOME}（主目录）之外没有变量引用，
   *  也不含空白、引号、反斜杠、反引号、括号、; | < >。`~` 只能单独一个或后面紧跟 /
   *  （`~用户名/…` 只在不带引号的写法里展开——挪进带引号的行含义会变，这一种按锁定行处理） */
  private static isPlainEntry(seg: string): boolean {
    if (seg.length === 0) { return false; }
    const rest: string = seg.split('${HOME}').join('').split('$HOME').join('');
    if (!PLAIN_ENTRY_RE.test(rest)) { return false; }
    return !/~([^/]|$)/.test(rest);
  }

  /**
   * 可参与排序的用户 PATH 行：`export PATH=目录:目录:$PATH`（裸值或双引号写法；目录里只有
   * 普通字符，可以用 $HOME 表示主目录）。返回行里的目录（左边的优先）；不是这种形态返回
   * null——原样展示、不参与排序：追加式 `PATH=$PATH:x`、带 $(...) / 其他 ${...}、
   * 含转义或空格的目录、单引号写法（'$PATH' 不展开）
   */
  static pathEntries(fl: FileLine): string[] | null {
    if (!fl.isExport || fl.exportName !== 'PATH' || fl.exportQuote === "'") { return null; }
    const v: string = fl.exportValue;
    let head: string = '';
    if (v === '$PATH' || v === '${PATH}') {
      head = '';
    } else if (v.endsWith(':$PATH')) {
      head = v.substring(0, v.length - 6);
    } else if (v.endsWith(':${PATH}')) {
      head = v.substring(0, v.length - 8);
    } else {
      return null;
    }
    const out: string[] = [];
    if (head === '') { return out; }
    for (const seg of head.split(':')) {
      if (!EnvFileModel.isPlainEntry(seg)) { return null; }
      out.push(seg);
    }
    return out;
  }

  /** 托管块里 PATH 行的目录段（宽松解析：行是 DevBox 写的，形态由 DevBox 负责） */
  /** 托管块里 DevBox 按清单写进去的其他工具目录行：命令行工具的 hvigor / ohpm / node / llvm / cmake
   *  目录都在 ~/usr/local 之下的深层位置。它们和 usr/local/bin 那几行一样由安装、卸载维护，只能调整顺序。
   *  不认这几行的话，它们会被当成用户自己的目录，行上摆着删除按钮。
   *  认的是形态：不带引号的
   *  裸值行、没写在条件或循环里、每一个目录段都在 ~/usr/local 之下（环境变量页保存的用户行一律带引号） */
  static isDevBoxToolLine(fl: FileLine): boolean {
    const t: string = fl.text.trim();
    if (fl.inCompound || t.indexOf('export PATH=') !== 0 || t.indexOf('"') >= 0 || t.indexOf("'") >= 0) {
      return false;
    }
    let v: string = t.substring('export PATH='.length);
    const cut: number = DevEnvPaths.commentCutIndex(v);
    if (cut >= 0) { v = v.substring(0, cut); }
    v = v.replace(/\$\{?PATH\}?/g, '');
    const segs: string[] = v.split(':');
    for (const s of segs) {
      if (s.trim() === '') { continue; }
      if (!/^(\$HOME|\$\{HOME\}|~|\/storage\/Users\/currentUser)\/usr\/local\/[^/\s]+/.test(s.trim())) { return false; }
    }
    return true;
  }

  private static blockPathEntries(fl: FileLine): string[] {
    const out: string[] = [];
    for (const seg of fl.exportValue.split(':')) {
      if (seg === '$PATH' || seg === '${PATH}' || seg === '') { continue; }
      out.push(seg);
    }
    return out;
  }

  /** "插在第 s 行之前"这个位置是否落在托管块内部 */
  private static slotInBlock(m: PathModel, s: number): boolean {
    if (!m.hasBlock) { return false; }
    return s >= m.blockStart + 1 && (m.blockClosed ? s <= m.blockEnd : s < m.blockEnd);
  }

  /** 最后一个非空行的下标 + 1（文件末尾追加的位置，结尾换行之前） */
  static contentEnd(lines: FileLine[]): number {
    let e: number = lines.length;
    while (e > 0 && lines[e - 1].text === '') { e--; }
    return e;
  }

  /** ~/.zshrc 里 Homebrew 的 eval 行是不是排在重设 PATH 的定义前面（文件里在它前面有一行把 PATH 整个
   *  重设了）：Homebrew 自己的目录也被重设掉了，"Homebrew 优先"开着也无从谈起。是这种情况时返回那一行的
   *  下标；不是、或者文件读不出时返回 -1。环境变量页和 brew 页的开关提示都用它 */
  static brewDeadResetLine(): number {
    try {
      const m: PathModel = EnvFileModel.analyzePath(EnvFileModel.parse(DevEnvPaths.zshrcText()), true);
      return m.brewDead ? m.resetLine : -1;
    } catch (_) {
      return -1;
    }
  }

  /** 开关打开、但 ~/.zshrc 里 Homebrew 排在重设 PATH 的第 line + 1 行前面时的提示（两页共用同一段文字） */
  static brewDeadText(line: number): string {
    return `brew 优先暂不生效：~/.zshrc 第 ${line + 1} 行重设了 PATH，brew 排在它前面。` +
      `请把第 ${line + 1} 行移到文件更靠前的位置，或在它的值里引用 $PATH`;
  }

  /** 第 i 行起的这一条定义的原文（值跨多行时含它的续行），行尾注释按 shell 的规则切掉 */
  private static definitionText(lines: FileLine[], i: number): string {
    const cut: number = DevEnvPaths.commentCutIndex(lines[i].text);
    let raw: string = cut >= 0 ? lines[i].text.substring(0, cut) : lines[i].text;
    for (let k: number = i + 1; k < lines.length && lines[k].continuation && lines[k].spansFrom === i; k++) {
      raw += '\n' + lines[k].text;
    }
    return raw;
  }

  /** 分析一份快照的 PATH 结构：固定条目、分区、生效顺序列表。
   *  zshFile：这份文件是不是 zsh 的启动文件（~/.zshrc 等）。小写的 `path=…` 只有在 zsh 里才和 PATH 绑定
   *  （数组），bash 文件里它是和 PATH 无关的普通变量 */
  static analyzePath(lines: FileLine[], brewOn: boolean, zshFile: boolean = true): PathModel {
    const m: PathModel = new PathModel();
    m.brewOn = brewOn;
    m.zshFile = zshFile;
    const texts: string[] = [];
    for (const fl of lines) { texts.push(fl.text); }
    const range: number[] = DevEnvPaths.managedBlockRange(texts);
    m.hasBlock = range[0] >= 0;
    m.blockStart = range[0];
    m.blockEnd = range[1];
    m.blockClosed = range[2] === 1;
    const n: number = lines.length;
    const homes: number[][] = [];
    for (let i = 0; i < n; i++) {
      const fl: FileLine = lines[i];
      const t: string = fl.text.trim();
      // 别的命令的续行不是一条 PATH 配置（例外：上一行以行尾反斜杠接到这一行的定义，见 parse 里的 bsJoin）
      if (fl.continuation && !fl.isExport) { continue; }
      const inside: boolean = m.hasBlock && i > m.blockStart && i < m.blockEnd;
      const isEval: boolean = DevEnvPaths.isBrewEvalLine(fl.text);
      if (isEval) {
        const u: PathUnit = new PathUnit();
        u.line = i;
        if (m.brewLine < 0) {
          // 第一条 eval 行就是 Homebrew 条目（块内的是 DevBox 写的，块外的是用户按官方文档自己加的）
          u.kind = 'brew';
          m.brewLine = i;
          m.brewUnit = m.units.length;
        } else {
          u.kind = 'locked';
          u.entries = [t];
        }
        m.units.push(u);
        continue;
      }
      if (inside) {
        // DevBox 写进托管块的 PATH 行 = DevBox 工具目录（由安装、卸载维护；值不能改，先后可以调整）
        if (fl.isExport && fl.exportName === 'PATH' &&
          (DevEnvPaths.isDevBoxPathLine(t) || EnvFileModel.isDevBoxToolLine(fl))) {
          const u: PathUnit = new PathUnit();
          u.kind = 'devbox';
          u.line = i;
          u.entries = EnvFileModel.blockPathEntries(fl);
          m.units.push(u);
        } else if (fl.isExport && fl.exportName === 'PATH' && !fl.inCompound && EnvFileModel.pathEntries(fl) !== null) {
          // 用户自己的 PATH 行排在了托管块里（在 PATH 列表里调整顺序时挪进来的，夹在两条 DevBox 的
          // PATH 行之间）：和块外的用户行一样参与排序
          while (homes.length <= m.units.length) { homes.push([]); }
          homes[m.units.length].push(i);
        } else if (/^(PATH|path)=/.test(t)) {
          const u: PathUnit = new PathUnit();
          u.kind = 'locked';
          u.line = i;
          u.entries = [t];
          m.units.push(u);
        }
        continue;
      }
      const isPathLine: boolean = (fl.isExport && fl.exportName === 'PATH') ||
        (fl.lockKind !== '' && fl.lockedNames.indexOf('PATH') >= 0) ||
        (zshFile && fl.lockKind === 'bare' && fl.lockedNames.indexOf('path') >= 0) || /^(PATH|path)=/.test(t);
      if (isPathLine && (fl.inCompound || fl.lockKind !== '')) {
        // 写在条件 / 循环 / 函数里的 PATH 行、DevBox 不解析的 PATH 行（值跨多行、同一行里
        // 还有别的变量或命令）：挪动它的目录会改变这段代码的意思——原样显示为锁定条目
        const u: PathUnit = new PathUnit();
        u.kind = 'locked';
        u.line = i;
        u.entries = [t];
        // 写在文件顶层的这些行照样会把 PATH 整个重设（`export PATH="/a" B=1`、`export PATH="/a"; echo hi`、
        // 值跨了多行的）：第一处赋值的值里没有引用 $PATH 时同样按重设处理。只判断能解析的行的话，
        // 这些行排在文件后面时，排在它前面的目录照样显示成生效、新目录也被写进那些行，保存后并不起作用。
        // 同一条 export 里连写的多处 PATH 赋值按最后一处算（`export PATH="/b" PATH="/c:$PATH"` 不是
        // 重设，`export PATH="/b:$PATH" PATH="/c"` 是）：每一处里的 $PATH 展开的都是这条命令执行以前的 PATH，前面的都被
        // 后面的盖住了。逐条命令看最后一个 PATH 赋值有没有引用 $PATH（见 pathKeptByEveryAssign；
        // 只看整条定义的原文里有没有 $PATH 的话，同一行里后面那一处重设的就看不出来）
        // 跟在同一行别的命令后面、但每次都会执行的（`time export PATH="/b"`、`cmd; export PATH="/b"`、
        // `fi; export PATH="/b"`）同样会把 PATH 重设。跟在别的命令后面的一律不判的话，排在它前面的目录
        // 会照样显示成生效，新目录也会被加到不生效的位置。前面是 && / || / | 的要不要重设
        // 取决于前面那条命令，不判
        const always: boolean = EnvFileModel.alwaysRuns(fl);
        // 只有不带 export 的 PATH 赋值的行（`true; PATH="/b"`、`time PATH="/b"`）和 `export PATH+=…`：没有会重设 PATH 的
        // "第一处定义"，逐处看
        const bareOnly: boolean = fl.lockKind === 'bare' || fl.lockKind === 'append';
        let refsPath: boolean = true;
        if (always && !bareOnly) {
          refsPath = EnvFileModel.pathKeptByEveryAssign(EnvFileModel.definitionText(lines, i));
        }
        // 这一行第一处定义不一定执行时（前面是 && / ||、写在条件里、写在管道里），同一行后面每次都会执行的 PATH 赋值
        // 照样会把 PATH 重设（`true && export PATH="/a:$PATH"; export PATH="/b"`）
        u.reset = (always && !bareOnly && !refsPath) || EnvFileModel.laterPathReset(fl, zshFile);
        m.units.push(u);
        continue;
      }
      if (fl.isExport && fl.exportName === 'PATH') {
        const e: string[] | null = EnvFileModel.pathEntries(fl);
        if (e !== null) {
          while (homes.length <= m.units.length) { homes.push([]); }
          homes[m.units.length].push(i);
          continue;
        }
        const u: PathUnit = new PathUnit();
        u.kind = 'locked';
        u.line = i;
        u.entries = [t];
        // 整个值里没有引用 $PATH 的定义把 PATH 重设了（`export PATH="/a:/b"`、`export PATH=":/a"`、
        // 单引号里的 '$PATH' 是字面量）：文件里排在它前面的 PATH 行都不再生效。只把它当成一条
        // 不参与排序的固定行时，排在它前面的分区照常可以添加目录——新行会被写进不生效的位置，提示"已保存"
        // 却不起作用
        u.reset = !EnvFileModel.selfReferences(fl.exportValue, 'PATH', fl.exportQuote);
        m.units.push(u);
        continue;
      }
      if (/^(PATH|path)=/.test(t)) {
        // 不带 export 的赋值行（zsh 的 `PATH=/x:$PATH` + `export PATH` 两行式等价于一次前置）。
        // 小写的 path 只有在 zsh 里才和 PATH 绑定（数组）：bash 文件里它是和 PATH 无关的普通变量，
        // 不是 PATH 配置（如 `.bashrc` 里的 `path=.:/opt/lib`）
        const lower: boolean = t.charAt(0) === 'p';
        if (lower && !zshFile) { continue; }
        // 赋值后面紧跟着别的命令（`PATH="/b" somecmd`）：只是那一条命令的环境，不改变当前终端的 PATH，也不是
        // PATH 配置。把它当成重设 PATH 的话，排在它前面的目录会显示成不生效，新目录也会另起一行
        if (EnvFileModel.assignIsTemp(t)) { continue; }
        // 写在管道里、放在后台执行的（`PATH="/b" 2>/dev/null | cat`，PATH 没有变）：同样不改变
        // 当前终端的 PATH，也不是 PATH 配置（只看赋值后面有没有别的命令时，隔着重定向的管道和
        // 后台执行认不出来，这样的行会被当成重设 PATH）
        if (EnvFileModel.pipeAfter(t) || EnvFileModel.bgAfter(t)) { continue; }
        // 这一行以行尾反斜杠结束、接上下一行以后整条语句只是某一条命令自己的环境，或者放在管道里、后台执行的
        // （`PATH="/b" \` 换行 `somecmd`；见 contKind）
        if (fl.contKind !== '') { continue; }
        const u: PathUnit = new PathUnit();
        u.kind = 'locked';
        u.line = i;
        u.entries = [t];
        const mm: RegExpMatchArray | null = t.match(/^(PATH|path)=(.*)$/);
        if (mm !== null && !fl.inCompound) {
          const raw: string = mm[2].trim();
          const aq: string = EnvFileModel.wholeQuoted(raw);
          const inner: string = aq !== '' ? raw.substring(1, raw.length - 1) : raw;
          // zsh 的 `path=(~/bin $path)` 引用的是小写的 $path，同样是前置写法，不是重设（zsh 语义）
          u.reset = !EnvFileModel.selfReferences(inner, lower ? 'path' : 'PATH', aq) &&
            !EnvFileModel.selfReferences(inner, 'PATH', aq);
        }
        m.units.push(u);
      }
    }
    const uCount: number = m.units.length;
    // 文件里最后一处重设 PATH 的定义说了算：它前面的定义（包括更早的重设）都不生效
    let resetAt: number = -1;
    for (let j: number = 0; j < uCount; j++) {
      if (m.units[j].reset) { m.resetLine = m.units[j].line; resetAt = j; }
    }
    // Homebrew 的 eval 行排在重设 PATH 的定义之前（文件里在它前面）时，Homebrew 自己的目录也被重设掉了：
    // "Homebrew 优先"在生效顺序上无从谈起。开关照常记着，但这份文件里不再按它限制分区，也不把目录标成
    // "排在 Homebrew 之前"（不然横幅写着有几项排在 Homebrew 之前、按钮却提示没有这样的目录，
    // 开关的提示还说 brew 已经优先）
    m.brewDead = m.brewUnit >= 0 && resetAt > m.brewUnit;
    for (let j: number = 0; j <= uCount; j++) {
      const g: PathGap = new PathGap();
      g.index = j;
      g.home = j < homes.length ? homes[j] : [];
      const lo: number = j > 0 ? m.units[j - 1].line : -1;
      const hi: number = j < uCount ? m.units[j].line : n;
      g.insideBlock = m.hasBlock && lo >= m.blockStart && hi <= m.blockEnd;
      // 生效顺序是文件顺序的倒序：文件里排在 eval 行之后的分区，在列表里排在 Homebrew 之前
      g.aboveBrew = brewOn && m.brewUnit >= 0 && !m.brewDead && j > m.brewUnit;
      // 文件里排在重设 PATH 的定义之前的分区：那里的目录不生效，也不往里放新的目录
      g.belowReset = resetAt >= 0 && j <= resetAt;
      if (g.insideBlock) {
        // 托管块内部的分区：排序时用户的目录可以挪到这里。要新建行时紧挨着分区下面那条固定行
        // （文件里排在它后面）；块缺结束标记时往里插行会改变块体被认领的范围，不写
        g.insert = m.blockClosed ? m.units[j - 1].line + 1 : -1;
        g.insertOpen = !m.blockClosed;
        m.gaps.push(g);
        continue;
      }
      // 没有可改写的 PATH 行时新建行的落点：紧挨相邻的固定条目（托管块内部的落点挪到块外）。
      // 固定条目自己写在条件 / 循环 / 函数里时，紧挨它的位置还在那段代码里——新建的 PATH 行
      // 落进去就成了有条件的定义，和列表里显示的顺序对不上：落到那段代码的外面。落点必须还在
      // 这个分区的文件区间里（上一个固定条目之后、下一个固定条目之前）：向后找越过了下一个
      // 固定条目时改为向前找；两头都落不出去（夹在同一个代码块里的两个固定条目之间）时这一
      // 分区不能新建行——宁可不放，也不把行写到别的分区里去
      if (j > 0) {
        const lo: number = m.units[j - 1].line;
        let s: number = lo + 1;
        if (EnvFileModel.slotInBlock(m, s)) { s = m.blockEnd + (m.blockClosed ? 1 : 0); }
        const hi: number = j < uCount ? m.units[j].line : n;
        let p: number = EnvFileModel.topLevelAfter(lines, s);
        if (EnvFileModel.slotInBlock(m, p) && m.blockClosed) {
          // 向后找跳过了托管块的开始标记（它自己是上一行的续行），落进了块里：改从块后面找
          p = EnvFileModel.topLevelAfter(lines, m.blockEnd + 1);
        }
        if (j < uCount && (p > hi || EnvFileModel.slotInBlock(m, p))) {
          p = -1;
          const b: number = EnvFileModel.topLevelBefore(lines, hi);
          if (b > lo && !EnvFileModel.slotInBlock(m, b)) { p = b; }
        }
        if (EnvFileModel.slotInBlock(m, p)) { p = -1; }
        g.insert = p;
        // 向后一直到文件末尾都没离开那段代码、或者要接在文件最后一行后面而文件末尾还有没写完的
        // 结构：这一分区不能新建行（接在没有换行的最后一行后面由 applyWrites 负责补换行）
        g.insertOpen = p < 0 || (p >= lines.length && (s < lines.length || EnvFileModel.openTail(lines) >= 0));
      } else if (uCount > 0) {
        let s: number = m.units[0].line;
        if (EnvFileModel.slotInBlock(m, s)) { s = m.blockStart; }
        g.insert = EnvFileModel.topLevelBefore(lines, s);
      } else {
        // 文件里没有任何固定条目时新建的行追加在末尾，末尾还在没写完的结构里不能新建
        g.insert = EnvFileModel.contentEnd(lines);
        g.insertOpen = EnvFileModel.openTail(lines) >= 0;
      }
      m.gaps.push(g);
    }
    // 生效顺序列表：自上而下 = 文件顺序的倒序（同一行里左边的目录优先）。重设 PATH 的定义之后
    // （它前面的行、$PATH）都不生效，标成 dead
    let dead: boolean = false;
    const emitGap = (gi: number): void => {
      const g: PathGap = m.gaps[gi];
      const list: number[] = g.home;
      let pos: number = 0;
      for (let k = list.length - 1; k >= 0; k--) {
        const e: string[] | null = EnvFileModel.pathEntries(lines[list[k]]);
        if (e === null) { continue; }
        for (const s of e) {
          const row: PathRow = new PathRow();
          row.kind = 'user';
          row.entry = s;
          row.line = list[k];
          row.gap = gi;
          row.pos = pos;
          row.violating = g.aboveBrew;
          row.dead = dead;
          pos++;
          m.rows.push(row);
        }
      }
    };
    const emitUnit = (ui: number): void => {
      const u: PathUnit = m.units[ui];
      if (u.kind === 'brew') {
        const row: PathRow = new PathRow();
        row.kind = 'brew';
        row.entry = lines[u.line].text.trim();
        row.line = u.line;
        row.unit = ui;
        row.dead = dead;
        m.rows.push(row);
        return;
      }
      for (const s of u.entries) {
        const row: PathRow = new PathRow();
        row.kind = u.kind;
        row.entry = s;
        row.line = u.line;
        row.unit = ui;
        row.dead = dead;
        row.reset = u.reset;
        m.rows.push(row);
      }
    };
    for (let j = uCount; j >= 1; j--) {
      emitGap(j);
      emitUnit(j - 1);
      if (m.units[j - 1].reset) { dead = true; }
    }
    emitGap(0);
    const base: PathRow = new PathRow();
    base.kind = 'base';
    base.entry = '$PATH';
    base.dead = dead;
    m.rows.push(base);
    return m;
  }

  /** 每个分区里的用户目录（生效顺序）——排序操作的输入和输出；没有用户目录的分区是空数组 */
  static editsFrom(lines: FileLine[], m: PathModel): string[][] {
    const out: string[][] = [];
    for (const g of m.gaps) {
      const list: string[] = [];
      for (let k = g.home.length - 1; k >= 0; k--) {
        const e: string[] | null = EnvFileModel.pathEntries(lines[g.home[k]]);
        if (e === null) { continue; }
        for (const s of e) { list.push(s); }
      }
      out.push(list);
    }
    return out;
  }

  /** 目录条目是否可以写入 PATH 行：可以返回 ''，否则返回原因 */
  static validateEntry(entry: string): string {
    const e: string = entry.trim();
    if (e.length === 0) { return '目录不能为空'; }
    if (e.indexOf(':') >= 0) { return '一个条目只能写一个目录（不能含冒号）'; }
    if (/[\s"'\\`;,|<>()]/.test(e)) { return '目录里不能含空白、引号、反斜杠，或 ; | < > ( ) 这些字符'; }
    const rest: string = e.split('${HOME}').join('').split('$HOME').join('');
    if (rest.indexOf('$') >= 0) { return '目录里只能用 $HOME 表示主目录，其他变量引用暂不支持'; }
    if (e.startsWith('~') && e !== '~' && e.charAt(1) !== '/') { return '~ 后面只能紧跟 /（如 ~/bin），或改用 $HOME'; }
    return '';
  }

  /** 双引号里 ~ 不展开：写成 $HOME */
  private static tildeToHome(e: string): string {
    if (e === '~') { return '$HOME'; }
    if (e.startsWith('~/')) { return '$HOME' + e.substring(1); }
    return e;
  }

  /** 新建一行 PATH 行：一律双引号写法（DevBox 写入的值统一加引号） */
  private static createdLine(entries: string[]): string {
    const parts: string[] = [];
    for (const e of entries) { parts.push(EnvFileModel.tildeToHome(e)); }
    const value: string = (parts.length > 0 ? parts.join(':') + ':' : '') + '$PATH';
    return `export PATH="${value}"`;
  }

  /** 改写已有的 PATH 行：保持这一行原来的写法（裸值 / 双引号）、行尾注释和注释前的间隔 */
  private static rewrittenLine(fl: FileLine, entries: string[]): string {
    const suffix: string = fl.exportValue.endsWith('${PATH}') ? '${PATH}' : '$PATH';
    const parts: string[] = [];
    for (const e of entries) {
      parts.push(fl.exportQuote === '"' ? EnvFileModel.tildeToHome(e) : e);
    }
    const value: string = (parts.length > 0 ? parts.join(':') + ':' : '') + suffix;
    const body: string = fl.exportQuote === '"' ? `export PATH="${value}"` : `export PATH=${value}`;
    return body + (fl.exportGap !== '' ? fl.exportGap + fl.exportComment : (fl.exportComment !== '' ? ' ' + fl.exportComment : ''));
  }

  private static sameList(a: string[], b: string[]): boolean {
    if (a.length !== b.length) { return false; }
    for (let i = 0; i < a.length; i++) {
      if (a[i] !== b[i]) { return false; }
    }
    return true;
  }

  /**
   * 一个分区的写法：把这一分区每条原有 PATH 行的新目录（assign[i]，对应 home[i]）落回它自己那一行。
   * 新旧目录相同的行逐字保留；不同的就地改写（保持这一行原来的写法和行尾注释）；没有目录
   * 可放的行删除；分区里原来没有可排序的行、现在有了目录时新建一行（插在 insert 之前）。
   * 原有行的先后位置不动——文件里的行序决定生效顺序，行一挪优先级就变了
   */
  private static planGap(lines: FileLine[], homes: number[], assign: string[][], insert: number, w: LineWrites,
    moved: number[]): void {
    if (homes.length === 0) {
      if (assign.length === 0 || assign[0].length === 0) { return; }
      w.addInsert(insert - 1, EnvFileModel.createdLine(assign[0]));
      return;
    }
    for (let i = 0; i < homes.length; i++) {
      if (moved.indexOf(homes[i]) >= 0) {
        // 整行挪到别的分区去了（planPathWrites 已把原文插到新位置）：这里只从原位置摘掉
        w.remove.push(homes[i]);
        continue;
      }
      const e: string[] | null = EnvFileModel.pathEntries(lines[homes[i]]);
      let own: string[] = [];
      if (e !== null) { own = e; }
      const want: string[] = i < assign.length ? assign[i] : [];
      if (EnvFileModel.sameList(want, own)) { continue; }
      if (want.length === 0) {
        w.remove.push(homes[i]);
        continue;
      }
      w.rewrite.set(homes[i], EnvFileModel.rewrittenLine(lines[homes[i]], want));
    }
  }

  /**
   * 把排序结果写成对快照的改动。只动内容变了的分区里的 PATH 行。不可用的分区（brew 优先开启时
   * Homebrew 之前）只接受"删掉目录"这一种改动：删除、挪走的目录从它原来的
   * 行里摘掉（不摘的话，挪到别处的目录在文件里会出现两次）；挪进来的目录、分区之内的对调
   * 不落盘——这一分区不可用的原因（排在 Homebrew 之前 / 会被 DevBox 重写托管块冲掉）还在。
   * 一个分区里的目录整行挪到另一个没有可改写 PATH 行的分区时（那里的目录要新建行才放得下），
   * 原来那一行连同紧贴在它上面的注释行原文挪过去，不新建行：写法、行尾注释都留着
   */
  static planPathWrites(lines: FileLine[], m: PathModel, edits: string[][]): LineWrites {
    const w: LineWrites = new LineWrites();
    const plans: string[][][] = [];
    for (const g of m.gaps) {
      if (g.index >= edits.length || (g.home.length === 0 && (!g.isEnabled() || g.insertOpen))) {
        // 没有可改写 PATH 行的不可用分区不落盘；新行落不出去的分区同样不新建行
        // （放目录的入口已经挡住，这里是最后一道）
        plans.push([]);
        continue;
      }
      // 分区里的目录按生效顺序存放（第一个最优先）。落回文件时按原有各行原来的目录数分配：
      // 生效顺序上最靠前的目录属于最后执行的那一行（文件里最靠下的），依次往上
      let flat: string[] = edits[g.index];
      if (!g.isEnabled()) {
        const ownAll: string[] = [];
        for (const h of g.home) {
          const oe: string[] | null = EnvFileModel.pathEntries(lines[h]);
          if (oe === null) { continue; }
          for (const s of oe) { ownAll.push(s); }
        }
        const kept: string[] = [];
        for (const s of flat) {
          if (ownAll.indexOf(s) >= 0) { kept.push(s); }
        }
        flat = kept;
      }
      const assign: string[][] = [];
      for (let i = 0; i < g.home.length; i++) { assign.push([]); }
      let idx: number = 0;
      for (let i = g.home.length - 1; i >= 0; i--) {
        const own: string[] | null = EnvFileModel.pathEntries(lines[g.home[i]]);
        const size: number = own === null ? 0 : own.length;
        const take: number = Math.min(size, flat.length - idx);
        assign[i] = flat.slice(idx, idx + take);
        idx += take;
      }
      if (g.home.length === 0) {
        if (idx < flat.length) { assign.push(flat.slice(idx)); }
      } else {
        // 原有的行装不下的目录接在文件里最上面那一行的末尾（它们优先级最低）
        while (idx < flat.length) { assign[0].push(flat[idx]); idx++; }
      }
      plans.push(assign);
    }
    // 目录全部挪走的行：它整行的目录就是要放进别的分区的新行里的目录时，整行原文挪过去
    const emptied: number[] = [];
    for (const g of m.gaps) {
      const assign: string[][] = plans[g.index];
      for (let i = 0; i < g.home.length; i++) {
        const own: string[] | null = EnvFileModel.pathEntries(lines[g.home[i]]);
        if (i < assign.length && assign[i].length === 0 && own !== null && own.length > 0) { emptied.push(g.home[i]); }
      }
    }
    const moved: number[] = [];
    for (const g of m.gaps) {
      let assign: string[][] = plans[g.index];
      if (g.home.length === 0 && assign.length > 0) {
        for (const h of emptied) {
          const own: string[] | null = EnvFileModel.pathEntries(lines[h]);
          if (moved.indexOf(h) < 0 && own !== null && EnvFileModel.sameList(own, assign[0])) {
            const top: number = EnvFileModel.groupStart(lines, h);
            for (let i = top; i <= h; i++) { w.addInsert(g.insert - 1, lines[i].text); }
            for (let i = top; i < h; i++) { w.remove.push(i); }   // 注释行跟着走，原位置不再留一份
            moved.push(h);
            assign = [];
            break;
          }
        }
      }
      EnvFileModel.planGap(lines, g.home, assign, g.insert, w, moved);
    }
    return w;
  }

  /** 把排序结果渲染成新的文件全文；没有变化返回 null */
  static renderPathEdits(lines: FileLine[], m: PathModel, edits: string[][]): string | null {
    const w: LineWrites = EnvFileModel.planPathWrites(lines, m, edits);
    if (w.isEmpty()) { return null; }
    return EnvFileModel.applyWrites(lines, w);
  }

  // ─── PATH 排序操作（都只改 edits，不动文件） ───────────────────────

  /** 把目录加到用户目录的最后（优先级最低的可用位置）。分区里没有可改写的 PATH 行、又没有
   *  能落新行的位置（文件末尾还在没写完的结构里）时，这一分区放不了目录 */
  static appendEntry(m: PathModel, edits: string[][], entry: string): boolean {
    // 只找托管块外面的分区：新加的目录排在块外可用位置的最后，不主动写进托管块
    for (const g of m.gaps) {
      if (g.insideBlock || !g.isEnabled() || !g.canCreateLine()) { continue; }
      edits[g.index].push(entry);
      return true;
    }
    return false;
  }

  /** 删除一个用户目录 */
  static removeEntry(edits: string[][], gap: number, pos: number): boolean {
    const list: string[] = edits[gap];
    if (list === undefined || pos < 0 || pos >= list.length) { return false; }
    list.splice(pos, 1);
    return true;
  }

  /** 上移 / 下移一位：分区之内和相邻的目录对调；已经在分区边上时跨过相邻的固定条目，
   *  落到下一个可用分区的边上（中间隔着不可用分区的，一并跨过去）。没有可去的位置返回 false */
  static moveEntry(m: PathModel, edits: string[][], gap: number, pos: number, up: boolean): boolean {
    const list: string[] = edits[gap];
    if (list === undefined || pos < 0 || pos >= list.length) { return false; }
    if (m.gaps[gap].isEnabled()) {
      const t: number = up ? pos - 1 : pos + 1;
      if (t >= 0 && t < list.length) {
        const tmp: string = list[t];
        list[t] = list[pos];
        list[pos] = tmp;
        return true;
      }
    }
    return EnvFileModel.jumpEntry(m, edits, gap, pos, up);
  }

  /** 跨过固定条目：把目录挪到相邻固定条目另一侧的可用分区（不做分区之内的对调） */
  static jumpEntry(m: PathModel, edits: string[][], gap: number, pos: number, up: boolean): boolean {
    const list: string[] = edits[gap];
    if (list === undefined || pos < 0 || pos >= list.length) { return false; }
    const entry: string = list[pos];
    // 生效顺序上，分区 gap 的上方是分区 gap+1（中间隔着固定条目 gap），下方是分区 gap-1
    let j: number = up ? gap + 1 : gap - 1;
    while (j >= 0 && j < m.gaps.length) {
      if (m.gaps[j].isEnabled() && m.gaps[j].canCreateLine()) {
        list.splice(pos, 1);
        if (up) {
          edits[j].push(entry);
        } else {
          edits[j].unshift(entry);
        }
        return true;
      }
      j = up ? j + 1 : j - 1;
    }
    return false;
  }

  /** brew 优先开启时，把排在 Homebrew 之前的用户 PATH 行整行挪到它后面：行里的目录、写法、
   *  行尾注释、紧贴在它上面的注释行都原样保留，只换位置。落点是 Homebrew 之后第一个可用分区里
   *  最后执行的位置（紧挨该分区下方的固定条目之前，在托管块里就挪到块之前），所以挪过去的目录
   *  在这一分区里最优先，它们之间的先后不变。返回对快照的改动（没有要挪的行时为空） */
  static relocateViolations(lines: FileLine[], m: PathModel): LineWrites {
    const w: LineWrites = new LineWrites();
    if (m.brewUnit < 0) { return w; }
    // 从最靠近 Homebrew 的分区往上处理：靠上的分区整行插在同一落点，在文件里排在后面 = 更优先
    for (let j = m.brewUnit + 1; j < m.gaps.length; j++) {
      const g: PathGap = m.gaps[j];
      if (!g.aboveBrew || g.home.length === 0) { continue; }
      let t: number = j - 1;
      // 落点只找托管块外面的分区（挪到块之前）
      while (t >= 0 && (!m.gaps[t].isEnabled() || m.gaps[t].insideBlock)) { t--; }
      if (t < 0) { continue; }
      let slot: number = m.units[t].line;
      if (EnvFileModel.slotInBlock(m, slot)) { slot = m.blockStart; }
      // 固定条目写在条件 / 循环 / 函数里时，挪到它前面要落到那段代码之外
      slot = EnvFileModel.topLevelBefore(lines, slot);
      for (const h of g.home) {
        const a: number = EnvFileModel.groupStart(lines, h);
        for (let i = a; i <= h; i++) {
          w.remove.push(i);
          w.addInsert(slot - 1, lines[i].text);
        }
      }
    }
    return w;
  }

  /** 有排在 Homebrew 之前、却挪不过去的 PATH 行：Homebrew 之后没有可以放的分区
   *  （都在条件 / 循环 / 函数里，或者都在托管块里面） */
  static relocationBlocked(lines: FileLine[], m: PathModel): boolean {
    if (m.brewUnit < 0) { return false; }
    for (let j = m.brewUnit + 1; j < m.gaps.length; j++) {
      const g: PathGap = m.gaps[j];
      if (!g.aboveBrew || g.home.length === 0) { continue; }
      let t: number = j - 1;
      while (t >= 0 && (!m.gaps[t].isEnabled() || m.gaps[t].insideBlock)) { t--; }
      if (t < 0) { return true; }
    }
    return false;
  }

  /** 把「挪到 Homebrew 之后」渲染成新的文件全文；没有要挪的行返回 null */
  static renderRelocation(lines: FileLine[], m: PathModel): string | null {
    const w: LineWrites = EnvFileModel.relocateViolations(lines, m);
    if (w.isEmpty()) { return null; }
    return EnvFileModel.applyWrites(lines, w);
  }

  /** brew 优先打开后的收尾（环境变量页、brew 页、MCP 工具、启动时共用）：
   *  1) brew 已装、终端环境却还没登记在托管块里（没有 eval 行，或者官方 eval 行写在托管块
   *     外——用户自己装的 brew）：先收进托管块，eval 行排在块内容的最后；
   *  2) 托管块里的 brew eval 行挪到块内容的最后（= Homebrew 排在块里所有目录之前）；
   *  3) 仍排在 Homebrew 之前的用户 PATH 行整行挪到它后面（落到托管块之前）。
   *  没装 Homebrew 时第 1、2 步不写文件。返回 false = 读取或写入失败 */
  static applyBrewTop(): boolean {
    if (!DevEnvPaths.zshrcReadable()) { return false; }
    if (!DevEnvPaths.adoptBrewShellenv(true)) { return false; }
    const state: string = DevEnvPaths.brewShellenvState();
    if (state === 'managed-before' || state === 'managed-after') {
      if (!DevEnvPaths.applyBrewPriority(true)) { return false; }
    }
    const lines: FileLine[] = EnvFileModel.parse(DevEnvPaths.zshrcText());
    const m: PathModel = EnvFileModel.analyzePath(lines, true);
    const text: string | null = EnvFileModel.renderRelocation(lines, m);
    if (text === null) { return true; }
    return DevEnvPaths.rewriteZshrc(text);
  }

  // ─── PATH 列表里移动一行（用户目录、DevBox 目录、Homebrew） ──────────────

  /** 第 i 行是不是在托管块里（两条标记行之间） */
  private static lineInBlock(m: PathModel, i: number): boolean {
    return m.hasBlock && i > m.blockStart && (m.blockClosed ? i < m.blockEnd : i <= m.blockEnd);
  }

  /** 一条 DevBox 的 PATH 行里，某个目录是第几个（从上往下数） */
  private static entryIndex(m: PathModel, row: PathRow): number {
    return m.units[row.unit].entries.indexOf(row.entry);
  }

  /** DevBox 的 PATH 行按给定的目录段写出来，写法不变（裸值、以 $PATH 结尾）；行尾注释留在原行上 */
  private static devboxLineText(fl: FileLine, segs: string[], comment: boolean): string {
    const body: string = `export PATH=${segs.join(':')}:$PATH`;
    if (!comment || fl.exportComment === '') { return body; }
    return body + (fl.exportGap !== '' ? fl.exportGap + fl.exportComment : ' ' + fl.exportComment);
  }

  /** 把一条 DevBox 的 PATH 行拆成两行：排在最前面的 top 个目录另起一行，写在原行后面（文件里
   *  靠后 = 生效顺序靠前），其余的留在原行。两行之间空出来的位置就是这两部分目录之间的生效顺序，
   *  别的条目可以排到这里。目录还是那些，只是分在两行 */
  private static splitUnitLine(w: LineWrites, m: PathModel, lines: FileLine[], unit: number, top: number): void {
    const u: PathUnit = m.units[unit];
    if (top <= 0 || top >= u.entries.length) { return; }
    const fl: FileLine = lines[u.line];
    w.rewrite.set(u.line, EnvFileModel.devboxLineText(fl, u.entries.slice(top), true));
    w.addInsert(u.line, EnvFileModel.devboxLineText(fl, u.entries.slice(0, top), false));
  }

  /** 在列表里找 kind + entry 的那一行（有几条时取离 fromIdx 最近的） */
  private static findRow(m: PathModel, kind: string, entry: string, fromIdx: number): PathRow | null {
    let best: PathRow | null = null;
    let bestDist: number = -1;
    for (let i = 0; i < m.rows.length; i++) {
      const r: PathRow = m.rows[i];
      if (r.kind !== kind || r.entry !== entry) { continue; }
      const d: number = Math.abs(i - fromIdx);
      if (best === null || d < bestDist) { best = r; bestDist = d; }
    }
    return best;
  }

  /**
   * PATH 列表里的一行上移 / 下移一位。用户目录、DevBox 目录、Homebrew 都能移动，值都不变：
   *  · 用户目录：在分区内对调，或者跨过相邻的条目挪到它另一侧的分区（moveEntry）。相邻的是 DevBox
   *    目录、而它所在的 PATH 行里还有别的目录时，先把那一行从这个目录处拆成两行，用户目录排到两行之间
   *  · DevBox 目录：同一行里的两个目录对调（写回这一行）；两条 DevBox 的 PATH 行互换位置时直接挪行；
   *    和 Homebrew 互换位置时，先把它所在的 PATH 行从这个目录处拆开，再把 brew 的 eval 行挪到两行之间
   *  · Homebrew：挪的是 eval 行本身。它和用户目录互换位置时挪的是那一行用户目录（可以落进托管块，
   *    夹在块里的 PATH 行之间）；和 DevBox 目录互换位置时挪的是 eval 行，DevBox 那一行从该目录旁边
   *    拆成两行，eval 行放到两行之间
   *  每次只和相邻的一行互换位置，不管相邻的 DevBox 目录所在的 PATH 行里有几个目录
   *  brew 优先开启时，Homebrew 固定排在最前，任何条目都不能排到它前面。
   *  返回新的文件全文；不能移动时 text 为 null、reason 说明原因
   */
  static movePathRow(lines: FileLine[], m: PathModel, row: PathRow, up: boolean): PathMoveResult {
    const res: PathMoveResult = new PathMoveResult();
    const idx: number = m.rows.indexOf(row);
    if (idx < 0) { res.reason = '列表已更新，请重试'; return res; }
    const to: number = up ? idx - 1 : idx + 1;
    if (to < 0 || to >= m.rows.length || m.rows[to].kind === 'base') {
      res.reason = up ? '已经在最前面' : '已经在最后面';
      return res;
    }
    const nb: PathRow = m.rows[to];
    if (m.brewOn && (row.kind === 'brew' || (up && nb.kind === 'brew'))) {
      res.reason = 'brew 优先已开启，它固定排在最前';
      return res;
    }
    if (row.kind === 'locked') { res.reason = '这一行的写法不能调整顺序'; return res; }
    if (nb.kind === 'locked' && row.kind !== 'user') { res.reason = '相邻的一行不能调整顺序'; return res; }
    const w: LineWrites = new LineWrites();
    // 下一步：jump = 挪一个用户目录（jumpUp 是它移动的方向）；
    // cross = 把 brew 的 eval 行挪到某一条 DevBox 的 PATH 行旁边：crossLine 是那一行的下标（拆分前的原行，
    // 拆分后下标不变），crossSide 是 eval 行的去向（-1 = 这一行之前，0 = 这一行之后、且在拆行时新拆出的
    // 那一行之前（新拆出的行紧跟在原行后面，所以这就是两行之间），1 = 这一行之后）
    let jumpEntry: string = '';
    let jumpUp: boolean = false;
    let crossLine: number = -1;
    let crossSide: number = 0;
    // 相邻的两行里哪个是用户目录、哪个是 DevBox 目录（用户按的是哪一行、往哪个方向，处理方式相同）
    const uRow: PathRow | null = row.kind === 'user' ? row : (nb.kind === 'user' ? nb : null);
    const dRow: PathRow | null = row.kind === 'devbox' ? row : (nb.kind === 'devbox' ? nb : null);
    if (row.kind === 'devbox' && nb.kind === 'devbox' && nb.unit === row.unit) {
      // 同一行里的两个目录对调
      const u: PathUnit = m.units[row.unit];
      const k: number = EnvFileModel.entryIndex(m, row);
      const q: number = EnvFileModel.entryIndex(m, nb);
      const segs: string[] = u.entries.slice();
      segs[k] = u.entries[q];
      segs[q] = u.entries[k];
      w.rewrite.set(u.line, EnvFileModel.devboxLineText(lines[u.line], segs, true));
    } else if (row.kind === 'devbox' && nb.kind === 'devbox') {
      // 两条 DevBox 的 PATH 行互换位置：挪的是用户按的那一行
      const a: number = m.units[row.unit].line;
      const d: number = m.units[nb.unit].line;
      w.remove.push(a);
      w.addInsert(up ? d : d - 1, lines[a].text);
    } else if (uRow !== null && dRow !== null) {
      // 用户目录和 DevBox 目录互换位置：挪的是用户目录（uUp 是它移动的方向）。DevBox 那一行里还有别的
      // 目录时，先从这个目录旁边拆成两行，用户目录排到两行之间
      const uUp: boolean = row.kind === 'user' ? up : !up;
      const k: number = EnvFileModel.entryIndex(m, dRow);
      EnvFileModel.splitUnitLine(w, m, lines, dRow.unit, uUp ? k : k + 1);
      jumpEntry = uRow.entry;
      jumpUp = uUp;
    } else if (uRow !== null) {
      // 用户目录和 Homebrew（或者不能调整顺序的行）互换位置：挪的是用户目录
      jumpEntry = uRow.entry;
      jumpUp = row.kind === 'user' ? up : !up;
    } else if (dRow !== null) {
      // DevBox 目录和 Homebrew 互换位置：挪的是 eval 行。Homebrew 在列表里下移一位 = 文件里挪到这一行之前，
      // 上移一位 = 挪到这一行之后。这一行里还有别的目录时（Homebrew 要排到同一行的两个目录之间），先从
      // 这个目录旁边拆成两行，eval 行放到两行之间
      const brewDown: boolean = row.kind === 'brew' ? !up : up;
      const k: number = EnvFileModel.entryIndex(m, dRow);
      const n: number = m.units[dRow.unit].entries.length;
      const split: boolean = n > 1 && (brewDown ? k === 0 : k === n - 1);
      if (split) { EnvFileModel.splitUnitLine(w, m, lines, dRow.unit, brewDown ? 1 : n - 1); }
      crossLine = m.units[dRow.unit].line;
      crossSide = split ? 0 : (brewDown ? -1 : 1);
    }
    // 拆行之后行号变了：按改动后的全文重新分析，再做第二步
    let work: FileLine[] = lines;
    let wm: PathModel = m;
    if (!w.isEmpty()) {
      work = EnvFileModel.parse(EnvFileModel.applyWrites(lines, w));
      wm = EnvFileModel.analyzePath(work, m.brewOn, m.zshFile);
    }
    if (jumpEntry !== '') {
      const jr: PathRow | null = EnvFileModel.findRow(wm, 'user', jumpEntry, to);
      if (jr === null) { res.reason = '列表已更新，请重试'; return res; }
      const edits: string[][] = EnvFileModel.editsFrom(work, wm);
      if (!EnvFileModel.moveEntry(wm, edits, jr.gap, jr.pos, jumpUp)) {
        res.reason = jumpUp ? '上面没有可以放置的位置' : '下面没有可以放置的位置';
        return res;
      }
      const t: string | null = EnvFileModel.renderPathEdits(work, wm, edits);
      if (t === null) { res.reason = '位置没有变化'; return res; }
      res.text = t;
      return res;
    }
    if (crossLine >= 0) {
      let br: PathRow | null = null;
      for (const r of wm.rows) {
        if (r.kind === 'brew') { br = r; }
      }
      if (br === null) { res.reason = '列表已更新，请重试'; return res; }
      const e: number = wm.units[br.unit].line;
      if (EnvFileModel.lineInBlock(wm, e) !== EnvFileModel.lineInBlock(wm, crossLine)) {
        res.reason = 'brew 的配置在 DevBox 托管块之外，不能和 DevBox 目录互换位置';
        return res;
      }
      const w2: LineWrites = new LineWrites();
      w2.remove.push(e);
      w2.addInsert(crossSide < 0 ? crossLine - 1 : crossLine, work[e].text);
      if (w.isEmpty() && e === crossLine + crossSide) { res.reason = '位置没有变化'; return res; }
      res.text = EnvFileModel.applyWrites(work, w2);
      return res;
    }
    if (w.isEmpty()) { res.reason = '位置没有变化'; return res; }
    res.text = EnvFileModel.applyWrites(lines, w);
    return res;
  }

  // ─── 变量的值顺序（PATH 以外的变量；界面和 PATH 的生效顺序是同一个规格） ───────────

  /** 这一行是不是简单的一条定义：`export NAME=值`，写在文件顶层、每次打开终端都会执行，后面没有
   *  接着别的赋值或命令。生效顺序只按这样的定义推算，有一处不是的，这个变量在这里只展示 */
  private static plainDefLine(fl: FileLine, name: string): boolean {
    return fl.isExport && fl.exportName === name && fl.lockKind === '' && !fl.inCompound && !fl.afterCmd &&
      !fl.piped && !fl.bgRun && !fl.spansLines && !fl.continuation && fl.laterDefs.length === 0;
  }

  /** 把一条定义的值拆成引用变量自己的地方（`$VAR` / `${VAR}`）之前、之后的两部分，各段按文件里的写法。
   *  整个值里没有引用时，这一处定义把变量整个重设（front 是它的全部各段，ref 为空）。引用的写法带修饰
   *  （`${VAR:-…}`）、命令替换里有冒号、同一行里引用的写法前后不一致时 ok 为 false（不拆） */
  private static varParts(fl: FileLine, name: string): VarParts {
    const p: VarParts = new VarParts();
    const v: string = fl.exportValue;
    const raw: string[] = ['', ''];
    const none: string[] = [];
    if (fl.exportQuote === "'") {
      // 单引号里都是字面量：没有引用
      raw[0] = v;
    } else {
      const braced: string = '${' + name + '}';
      const simple: string = '$' + name;
      const mask: number[] = EnvFileModel.codeMask(v, fl.exportQuote);
      let cur: number = 0;
      let start: number = 0;
      let inS: boolean = false;
      let inD: boolean = fl.exportQuote === '"';
      let i: number = 0;
      while (i < v.length) {
        const ch: string = v.charAt(i);
        if ((mask[i] & 1) === 1) {
          // 命令替换 / 反引号里的冒号不是分段的地方
          if (ch === ':') { p.ok = false; }
          i++;
          continue;
        }
        if ((mask[i] & 2) === 2) { i += 2; continue; }
        if ((mask[i] & 4) === 4) { i++; continue; }
        if (inS) {
          if (ch === "'") { inS = false; }
          i++;
          continue;
        }
        if (ch === "'" && !inD) { inS = true; i++; continue; }
        if (ch === '"') { inD = !inD; i++; continue; }
        if (ch === '$') {
          let len: number = 0;
          if (v.indexOf(braced, i) === i) {
            len = braced.length;
          } else if (v.indexOf(simple, i) === i &&
            (i + simple.length >= v.length || !EnvFileModel.isNameChar(v.charCodeAt(i + simple.length)))) {
            len = simple.length;
          } else if (v.indexOf('${' + name, i) === i) {
            p.ok = false;
          }
          if (len > 0) {
            raw[cur] = v.substring(start, i);
            if (p.ref === '') {
              p.ref = v.substring(i, i + len);
            } else if (p.ref !== v.substring(i, i + len)) {
              p.ok = false;
            }
            cur = 1;
            start = i + len;
            i += len;
            continue;
          }
        }
        i++;
      }
      raw[cur] = v.substring(start);
      // 引用变量自己的地方（`a:$VAR`、`$VAR:b`）紧挨着的那个冒号是它和前后两部分的分隔，不属于任何一段
      if (p.ref !== '') {
        if (raw[0] === ':') {
          raw[0] = '';
        } else if (raw[0].length > 1 && raw[0].endsWith(':') && !raw[0].endsWith('::')) {
          raw[0] = raw[0].substring(0, raw[0].length - 1);
        } else if (raw[0] !== '' && !raw[0].endsWith(':')) {
          // 引用和前面的文字连在一起（`a$VAR`）：原来的第一段和它拼成一段，分不开
          p.ok = false;
        }
        if (raw[1] === ':') {
          raw[1] = '';
        } else if (raw[1].length > 1 && raw[1].startsWith(':') && !raw[1].startsWith('::')) {
          raw[1] = raw[1].substring(1);
        } else if (raw[1] !== '' && !raw[1].startsWith(':')) {
          p.ok = false;
        }
      }
    }
    p.front = raw[0] === '' ? none : EnvFileModel.splitValues(raw[0]);
    p.back = raw[1] === '' ? none : EnvFileModel.splitValues(raw[1]);
    return p;
  }

  private static varRowOf(fl: FileLine, name: string, raw: string, part: number, seg: number): VarRow {
    const r: VarRow = new VarRow();
    r.text = EnvFileModel.resolveSelfRef(raw, name, '$' + name, fl.exportQuote);
    r.line = fl.lineNum;
    r.managed = fl.inManagedBlock;
    r.own = !fl.inManagedBlock;
    r.part = part;
    r.seg = seg;
    return r;
  }

  /** 按 shell 的语义推算变量 name 的生效顺序：定义按文件顺序依次作用，值里引用变量自己的地方
   *  （`$VAR` / `${VAR}`）换成此前的顺序，没有引用的定义把变量整个重设。自上而下 = 优先级从高到低。
   *  有一处定义不是简单的一条定义、或者写法复杂时返回 null */
  private static varRowsRaw(lines: FileLine[], name: string): VarRow[] | null {
    const base: VarRow = new VarRow();
    base.text = '$' + name;
    let cur: VarRow[] = [base];
    for (const fl of EnvFileModel.linesOfName(lines, name)) {
      if (!EnvFileModel.plainDefLine(fl, name)) { return null; }
      const parts: VarParts = EnvFileModel.varParts(fl, name);
      if (!parts.ok) { return null; }
      const front: VarRow[] = [];
      for (let k: number = 0; k < parts.front.length; k++) {
        front.push(EnvFileModel.varRowOf(fl, name, parts.front[k], 0, k));
      }
      const back: VarRow[] = [];
      for (let k: number = 0; k < parts.back.length; k++) {
        back.push(EnvFileModel.varRowOf(fl, name, parts.back[k], 1, k));
      }
      if (parts.ref === '') {
        cur = front;
      } else {
        cur = front.concat(cur).concat(back);
      }
    }
    return cur;
  }

  private static varTexts(rows: VarRow[]): string[] {
    const out: string[] = [];
    for (const r of rows) { out.push(r.text); }
    return out;
  }

  private static sameTexts(a: string[], b: string[]): boolean {
    if (a.length !== b.length) { return false; }
    for (let i: number = 0; i < a.length; i++) {
      if (a[i] !== b[i]) { return false; }
    }
    return true;
  }

  /** 自己的定义行能不能由 DevBox 改写（从中删掉一段、往里加一段）。返回 '' 表示可以，否则是原因 */
  private static ownLineIssue(fl: FileLine): string {
    const v: string = fl.exportValue;
    const at: string = `第 ${fl.lineNum + 1} 行`;
    if (fl.exportQuote === '' && v.indexOf('~') >= 0) { return `${at}不带引号，其中的 ~ 改写后不会展开`; }
    if (v.indexOf('\\') >= 0) { return `${at}的值里有反斜杠转义`; }
    if (EnvFileModel.hasLiteralDollar(v, fl.exportQuote)) { return `${at}的值里有按字面量写的 $`; }
    if (EnvFileModel.hasAmbiguousEscape(v, fl.exportQuote)) { return `${at}的值里有改写后对不上原意的转义写法`; }
    if (EnvFileModel.hasEmptySegment(v)) { return `${at}的值里有空段`; }
    return '';
  }

  /** 不带引号的写法能不能原样保持含义（改写时 DevBox 会加引号：`~`、`\ `、引号在引号里含义会变） */
  private static plainBareValue(v: string): boolean {
    return /^[A-Za-z0-9_\/:.\-+$(){}=@%,#]*$/.test(v);
  }

  /**
   * 变量 name 的生效顺序（界面用）。每一处定义都必须是简单的一条定义，并且推算出来的顺序和变量列表里
   * 的生效值一致，自己的定义行都要能改写——满足时 editable 为 true，可以在这里添加、删除、调整顺序；
   * 否则只展示（rows 按生效值一段一行），reason 说明原因
   */
  static analyzeVar(lines: FileLine[], name: string, item: VarItem): VarOrder {
    const o: VarOrder = new VarOrder();
    const complex: string = `「${name}」的定义里有 DevBox 不能单独改写的写法（写在条件 / 循环 / 函数里、和别的命令写在同一行，` +
      '或者引用自己的写法带修饰）。这里只展示生效值，不能调整顺序；要换值请新增一条自己的定义，或直接编辑文件';
    const showValue = (): void => {
      o.rows = [];
      if (!item.valueUnknown) {
        for (const s of EnvFileModel.splitValues(item.value)) {
          const r: VarRow = new VarRow();
          r.text = s;
          o.rows.push(r);
        }
      }
    };
    if (item.isLocked()) {
      o.reason = complex;
      showValue();
      return o;
    }
    const rows: VarRow[] | null = EnvFileModel.varRowsRaw(lines, name);
    if (rows === null) {
      o.reason = complex;
      showValue();
      return o;
    }
    if (item.valueUnknown) {
      o.reason = '这个变量的生效值算不出来，下面按文件顺序列出每一处定义';
      return o;
    }
    // 和变量列表里的生效值对账：对不上说明有这里没算到的写法，不改写
    if (!EnvFileModel.sameTexts(EnvFileModel.varTexts(rows), EnvFileModel.splitValues(item.value))) {
      o.reason = complex;
      showValue();
      return o;
    }
    for (const r of rows) {
      if (r.text === '') {
        o.rows = rows;
        o.reason = `「${name}」的值里有空段（开头、结尾或中间连续的 :），在这里增删会改变它的含义。请直接编辑文件`;
        return o;
      }
    }
    const seen: number[] = [];
    for (const r of rows) {
      if (!r.own || seen.indexOf(r.line) >= 0) { continue; }
      seen.push(r.line);
      const issue: string = EnvFileModel.ownLineIssue(lines[r.line]);
      if (issue !== '') {
        o.rows = rows;
        o.reason = `${issue}，在这个变量里添加、删除、调整顺序会改变它的含义。请直接编辑文件`;
        return o;
      }
    }
    o.rows = rows;
    o.editable = true;
    return o;
  }

  /** 按各段写出这一行的定义：各段之间用 : 连接，引用变量自己的地方照原来的写法放在两部分之间。
   *  引号写法、行尾注释跟着原行走。原行不带引号、而新值加引号后会变含义时写不了（返回 null） */
  private static rebuildLine(fl: FileLine, name: string, ref: string, front: string[], back: string[]): string | null {
    let raw: string = front.join(':');
    if (ref !== '') {
      raw += (front.length > 0 ? ':' : '') + ref + (back.length > 0 ? ':' : '') + back.join(':');
    }
    const shell: string = EnvFileModel.resolveSelfRef(raw, name, '$' + name, fl.exportQuote);
    if (fl.exportQuote === '' && !EnvFileModel.plainBareValue(shell)) { return null; }
    return EnvFileModel.formatExport(name, shell, fl);
  }

  /** 把一段值写进第 li 行的定义：part 0 = 引用变量自己的地方之前，1 = 之后；at 是在这一部分里的位置 */
  private static lineWithSegment(lines: FileLine[], li: number, name: string, part: number, at: number,
    seg: string): string | null {
    const fl: FileLine = lines[li];
    const parts: VarParts = EnvFileModel.varParts(fl, name);
    if (!parts.ok) { return null; }
    const front: string[] = parts.front.slice();
    const back: string[] = parts.back.slice();
    if (part === 0) {
      front.splice(at, 0, seg);
    } else {
      back.splice(at, 0, seg);
    }
    return EnvFileModel.rebuildLine(fl, name, parts.ref, front, back);
  }

  /** 从 row 所在的定义里去掉这一段。去掉以后这一行只剩引用变量自己的地方时整行删除。
   *  返回 false = 这一段是这处定义里唯一的内容，去掉就没有值了 */
  private static dropSegment(lines: FileLine[], row: VarRow, name: string, w: LineWrites): boolean {
    const fl: FileLine = lines[row.line];
    const parts: VarParts = EnvFileModel.varParts(fl, name);
    const front: string[] = parts.front.slice();
    const back: string[] = parts.back.slice();
    if (row.part === 0) {
      front.splice(row.seg, 1);
    } else {
      back.splice(row.seg, 1);
    }
    if (parts.ref === '') {
      if (front.length === 0) { return false; }
    } else if (front.length === 0 && back.length === 0) {
      w.remove.push(row.line);
      return true;
    }
    const t: string | null = EnvFileModel.rebuildLine(fl, name, parts.ref, front, back);
    if (t === null) { return false; }
    w.rewrite.set(row.line, t);
    return true;
  }

  /** 新建一行自己的定义：prefix = 值排在引用变量自己的地方之前（最优先的位置） */
  private static newValueLine(name: string, value: string, prefix: boolean): string {
    const v: string = prefix ? EnvFileModel.tildeToHome(value) + ':$' + name : '$' + name + ':' + EnvFileModel.tildeToHome(value);
    return `export ${name}=${EnvFileModel.quoteExportValue(v)}`;
  }

  /**
   * 把值 text 插到生效顺序的第 at 个位置上。先试相邻的值所在的行，再试自己的其余定义行，最后新建一行
   * （排在托管块之前、之后，或文件末尾）。每一种写法都重新推算一遍顺序，和要的结果一致才采用
   */
  private static insertValue(lines: FileLine[], name: string, text: string, at: number): string | null {
    const cur: VarRow[] | null = EnvFileModel.varRowsRaw(lines, name);
    if (cur === null) { return null; }
    const want: string[] = [];
    for (let i: number = 0; i < cur.length; i++) {
      if (i === at) { want.push(text); }
      want.push(cur[i].text);
    }
    if (at >= cur.length) { want.push(text); }
    // [行下标, 部分, 位置]：已有的行
    const cands: number[][] = [];
    if (at < cur.length && cur[at].own) { cands.push([cur[at].line, cur[at].part, cur[at].seg]); }
    if (at > 0 && cur[at - 1].own) { cands.push([cur[at - 1].line, cur[at - 1].part, cur[at - 1].seg + 1]); }
    for (let li: number = 0; li < lines.length; li++) {
      if (lines[li].inManagedBlock || !EnvFileModel.plainDefLine(lines[li], name)) { continue; }
      const parts: VarParts = EnvFileModel.varParts(lines[li], name);
      cands.push([li, 0, 0]);
      cands.push([li, 1, parts.back.length]);
    }
    for (const c of cands) {
      const t: string | null = EnvFileModel.lineWithSegment(lines, c[0], name, c[1], c[2], EnvFileModel.tildeToHome(text));
      if (t === null) { continue; }
      const w: LineWrites = new LineWrites();
      w.rewrite.set(c[0], t);
      const got: VarRow[] | null = EnvFileModel.varRowsRaw(EnvFileModel.parse(EnvFileModel.applyWrites(lines, w)), name);
      if (got !== null && EnvFileModel.sameTexts(EnvFileModel.varTexts(got), want)) {
        return EnvFileModel.applyWrites(lines, w);
      }
    }
    // 新建一行：[插入位置（插在这个下标之前）, 是不是排在引用之前]
    const texts: string[] = [];
    for (const fl of lines) { texts.push(fl.text); }
    const range: number[] = DevEnvPaths.managedBlockRange(texts);
    const tailOk: boolean = EnvFileModel.openTail(lines) < 0;
    const slots: number[][] = [];
    if (range[0] >= 0) {
      slots.push([EnvFileModel.topLevelBefore(lines, range[0]), 1]);
      if (range[2] === 1) {
        const after: number = EnvFileModel.topLevelAfter(lines, range[1] + 1);
        slots.push([after, 1]);
        slots.push([after, 0]);
      }
    }
    if (tailOk) {
      slots.push([EnvFileModel.contentEnd(lines), 1]);
      slots.push([EnvFileModel.contentEnd(lines), 0]);
    }
    for (const s of slots) {
      const w: LineWrites = new LineWrites();
      w.addInsert(s[0] - 1, EnvFileModel.newValueLine(name, text, s[1] === 1));
      if (lines.length === 0) { w.addInsert(-1, ''); }
      const got: VarRow[] | null = EnvFileModel.varRowsRaw(EnvFileModel.parse(EnvFileModel.applyWrites(lines, w)), name);
      if (got !== null && EnvFileModel.sameTexts(EnvFileModel.varTexts(got), want)) {
        return EnvFileModel.applyWrites(lines, w);
      }
    }
    return null;
  }

  /** 新添加的值能不能写进定义（给界面显示的原因；'' 表示可以） */
  static validateValue(value: string): string {
    const e: string = value.trim();
    if (e.length === 0) { return '值不能为空'; }
    if (e.indexOf(':') >= 0) { return '一次只能添加一个值（不能含冒号）'; }
    if (/[\s"'\\`;,|<>()]/.test(e)) { return '值里不能含空白、引号、反斜杠，或 ; | < > ( ) 这些字符'; }
    const rest: string = e.split('${HOME}').join('').split('$HOME').join('');
    if (rest.indexOf('$') >= 0) { return '值里只能用 $HOME 表示主目录，其他变量引用请直接编辑文件'; }
    if (e.startsWith('~') && e !== '~' && e.charAt(1) !== '/') { return '~ 后面只能紧跟 /（如 ~/bin），或改用 $HOME'; }
    return '';
  }

  /** 给变量 name 添加一个值：排在自己的值的最后（优先级最低的位置），再用上移调整。
   *  返回新的文件全文；不能添加时 text 为 null、reason 说明原因 */
  static addVarValue(lines: FileLine[], name: string, value: string): PathMoveResult {
    const res: PathMoveResult = new PathMoveResult();
    const rows: VarRow[] | null = EnvFileModel.varRowsRaw(lines, name);
    if (rows === null) {
      res.reason = '这个变量的定义不能在这里改写，请直接编辑文件';
      return res;
    }
    let at: number = -1;
    for (let i: number = 0; i < rows.length; i++) {
      if (rows[i].own) { at = i + 1; }
    }
    if (at < 0) {
      // 没有自己的值：排在 DevBox 写入的值之后、打开终端时原有的值之前
      at = rows.length;
      for (let i: number = 0; i < rows.length; i++) {
        if (rows[i].line < 0) { at = i; break; }
      }
    }
    const text: string | null = EnvFileModel.insertValue(lines, name, value.trim(), at);
    if (text === null) {
      res.reason = EnvFileModel.openTail(lines) >= 0 ? '文件末尾有没写完的内容，新值放不进去。请先在文件里把它补全' :
        '这个文件里没有可以添加值的位置';
      return res;
    }
    res.text = text;
    return res;
  }

  /** 删除变量 name 生效顺序里的第 idx 个值（只能删自己的） */
  static removeVarRow(lines: FileLine[], name: string, idx: number): PathMoveResult {
    const res: PathMoveResult = new PathMoveResult();
    const rows: VarRow[] | null = EnvFileModel.varRowsRaw(lines, name);
    if (rows === null || idx < 0 || idx >= rows.length) {
      res.reason = '列表已更新，请重试';
      return res;
    }
    const row: VarRow = rows[idx];
    if (!row.own) {
      res.reason = row.managed ? 'DevBox 写入的值不能删除；不需要时请卸载对应的工具' : '打开终端时原有的值不能在这里删除';
      return res;
    }
    const w: LineWrites = new LineWrites();
    if (!EnvFileModel.dropSegment(lines, row, name, w)) {
      res.reason = `这是「${name}」唯一的一处值。要去掉这个变量，请用下面的「删除」`;
      return res;
    }
    const text: string = EnvFileModel.applyWrites(lines, w);
    const want: string[] = [];
    for (let i: number = 0; i < rows.length; i++) {
      if (i !== idx) { want.push(rows[i].text); }
    }
    const got: VarRow[] | null = EnvFileModel.varRowsRaw(EnvFileModel.parse(text), name);
    if (got === null || !EnvFileModel.sameTexts(EnvFileModel.varTexts(got), want)) {
      res.reason = '列表已更新，请重试';
      return res;
    }
    res.text = text;
    return res;
  }

  /**
   * 变量 name 生效顺序里的第 idx 个值上移 / 下移一位，和相邻的值互换位置。值都不改：两个值里有一个是
   * 自己的，就挪它（从它所在的行里摘掉，放到另一侧）；两个都是 DevBox 写入的，对调它们所在的行
   * （见 swapManagedLines）；和打开终端时原有的值相邻、或者中间没有自己的值时，DevBox 写入的值不能调换
   */
  static moveVarRow(lines: FileLine[], name: string, idx: number, up: boolean): PathMoveResult {
    const res: PathMoveResult = new PathMoveResult();
    const rows: VarRow[] | null = EnvFileModel.varRowsRaw(lines, name);
    if (rows === null || idx < 0 || idx >= rows.length) {
      res.reason = '列表已更新，请重试';
      return res;
    }
    const to: number = up ? idx - 1 : idx + 1;
    if (to < 0 || to >= rows.length) {
      res.reason = up ? '已经在最前面' : '已经在最后面';
      return res;
    }
    const row: VarRow = rows[idx];
    const nb: VarRow = rows[to];
    if (row.managed && nb.managed) {
      return EnvFileModel.swapManagedLines(lines, name, rows, idx, to);
    }
    const u: VarRow = row.own ? row : nb;
    if (!u.own) {
      res.reason = 'DevBox 写入的值只和相邻的自己的值互换位置';
      return res;
    }
    const uUp: boolean = (u === row) ? up : !up;
    const atU: number = u === row ? idx : to;
    const w: LineWrites = new LineWrites();
    if (!EnvFileModel.dropSegment(lines, u, name, w)) {
      res.reason = '列表已更新，请重试';
      return res;
    }
    const work: FileLine[] = EnvFileModel.parse(EnvFileModel.applyWrites(lines, w));
    // 对账：摘掉这个值以后的顺序 = 原来的顺序去掉它
    const want: string[] = [];
    for (let i: number = 0; i < rows.length; i++) {
      if (i !== atU) { want.push(rows[i].text); }
    }
    const rest: VarRow[] | null = EnvFileModel.varRowsRaw(work, name);
    if (rest === null || !EnvFileModel.sameTexts(EnvFileModel.varTexts(rest), want)) {
      res.reason = '列表已更新，请重试';
      return res;
    }
    // 没挪动的那一个值现在排在第 atS 个（挪动的值摘掉以后）
    const other: number = (u === row) ? to : idx;
    const atS: number = atU < other ? other - 1 : other;
    const text: string | null = EnvFileModel.placeMoved(work, name, u, rest, atS, uUp);
    if (text === null) {
      res.reason = '这个值挪不到那个位置（相邻的定义 DevBox 不能改写，或者文件末尾有没写完的内容）。请直接编辑文件';
      return res;
    }
    res.text = text;
    return res;
  }

  /** 把挪动的值 u 放回文件：放在第 atS 个值的另一侧（up = 挪到它前面）。紧挨着的位置写不出来时
   *  （夹在两行 DevBox 写入的值之间），往同一个方向接着找，中间越过的只能都是 DevBox 写入的值。
   *  每一种写法都由 insertValue 重新推算核对过 */
  private static placeMoved(work: FileLine[], name: string, u: VarRow, rest: VarRow[], atS: number, up: boolean): string | null {
    let at: number = up ? atS : atS + 1;
    for (;;) {
      if (at < 0 || at > rest.length) { return null; }
      const text: string | null = EnvFileModel.insertValue(work, name, u.text, at);
      if (text !== null) { return text; }
      // 再往外一个位置：要越过的那一个值（rest 里的下标）必须是 DevBox 写入的
      const passed: number = up ? at : at - 1;
      if (passed < 0 || passed >= rest.length || !rest[passed].managed) { return null; }
      at = up ? at - 1 : at + 1;
    }
  }

  /** 生效顺序里相邻的两个 DevBox 写入的值（第 idx 个和第 to 个）互换位置。它们各在一行定义里时对调这两行：
   *  行的原文不改，DevBox 安装、卸载工具时合并托管块按整行原文认得它们，不会重复写，先后也保持。
   *  写在同一行里的、对调后别的值的先后跟着变了的，不能调换 */
  private static swapManagedLines(lines: FileLine[], name: string, rows: VarRow[], idx: number, to: number): PathMoveResult {
    const res: PathMoveResult = new PathMoveResult();
    const row: VarRow = rows[idx];
    const nb: VarRow = rows[to];
    const no: string = '这两个值不能在这里调换（写在同一处定义里，或对调后会改变其他值的先后）';
    if (row.line === nb.line) {
      res.reason = '这两个值写在 DevBox 的同一处定义里，由对应的工具一起维护，不能在这里调换';
      return res;
    }
    const w: LineWrites = new LineWrites();
    w.rewrite.set(row.line, lines[nb.line].text);
    w.rewrite.set(nb.line, lines[row.line].text);
    const text: string = EnvFileModel.applyWrites(lines, w);
    // 对账：对调两行以后的顺序 = 原来的顺序里只把这两个值对调
    const want: string[] = [];
    for (let i: number = 0; i < rows.length; i++) {
      want.push(i === idx ? rows[to].text : (i === to ? rows[idx].text : rows[i].text));
    }
    const got: VarRow[] | null = EnvFileModel.varRowsRaw(EnvFileModel.parse(text), name);
    if (got === null || !EnvFileModel.sameTexts(EnvFileModel.varTexts(got), want)) {
      res.reason = no;
      return res;
    }
    res.text = text;
    return res;
  }
}
