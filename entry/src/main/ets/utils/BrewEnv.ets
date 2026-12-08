/**
 * BrewEnv —— brew 命令密封环境工厂（唯一构造点）
 *
 * 统一前缀：HOME + PATH 以系统目录打底、再 eval 官方 shellenv（防已装工具
 * 影子化——brew 自检 zsh 命中我们装的 bash → "Zsh is required"；
 * 我们装进 usr/local 的工具始终不进 PATH，brew 自己的 bin/sbin 段由 eval
 * 前置）。所有 brew 命令一律经此构造：BrewEnv.env() 之后直接写 brew，无管道保真实退出码。
 *
 * brew 的启动脚本按被调用的路径推算前缀——
 * HOMEBREW_PREFIX 是 brew 所在目录的上一级，这几个变量不接受环境里已有的值；
 * 包目录 = <仓库>/Cellar（该目录存在时），否则 <前缀>/Cellar。
 *   · 官方入口 ~/.harmonybrew/bin/brew（install.sh 建的软链）：前缀 ~/.harmonybrew，
 *     包目录 ~/.harmonybrew/Cellar——官方文档、用户终端、higet 用的都是它；
 *   · 仓库实体 ~/.harmonybrew/Homebrew/bin/brew（2.0.0 及以前的 DevBox 用的是它）：前缀成了
 *     ~/.harmonybrew/Homebrew，包装进 ~/.harmonybrew/Homebrew/Cellar。
 * 两个包目录并存时所有 brew（含用户终端）一律用后者：用户以前装的包在
 * ~/.harmonybrew/opt 里的链接指向前者，brew 校验时报 "is not a valid keg"，
 * 应用自己的包列表也只看得到后者。按 brew 源码（keg.rb 的校验：包所在目录的上上级
 * 必须是当前的包目录）推断，这个报错出现时机器上就是两个包目录并存；换成仓库实体只是让
 * brew 改用了非官方的那一个包目录，并没有合并。
 * 入口用官方的：已经分裂的机器在执行 brew 命令之前由 SPLIT_GUARD 并回。
 * 密封前缀之后写 brew，前缀是 ~/.harmonybrew、
 * 包目录 ~/.harmonybrew/Cellar，与终端一致。
 *
 * 注：trust store：不 unset XDG——app 进程被
 * hishell 注入的 XDG_CONFIG_HOME 指向本 app 沙箱（属主=app uid），brew
 * 的 trust 读写都在沙箱内自足（写路径 uid 检查通过）；~/.homebrew 旧位
 * 仅作 writeTrustFile 的双落点兜底。unset 会把 trust 钉到 FUSE 卷
 * （stat uid 恒 20001006）导致卸载触发 trust 写入时报错退出非零。
 */
export class BrewEnv {
  private static readonly HOME: string = '/storage/Users/currentUser';

  /** 官方入口：install.sh 建的软链。只用在两处——eval 行，和还不能 eval 时对 brew 的探测
   *  （是否已安装、版本号）。执行 brew 一律写 BrewEnv.env() 加裸命令 brew，不要拼这个路径 */
  static entry(): string {
    return `${BrewEnv.HOME}/.harmonybrew/bin/brew`;
  }

  /**
   * 密封环境前缀（所有 brew 命令统一使用）。
   * XDG 不钉死：hishell 注入的 XDG_CONFIG_HOME 指向
   * 本应用自己的沙箱（/data/storage/el2/base/...，每应用各自的虚拟路径，
   * 属主=本 app uid）——trust store 解析到沙箱后 brew 的**写路径** uid 检查
   * 也能通过（unset 会把 trust 钉到 ~/.homebrew 的 FUSE 卷上，stat uid
   * 恒 20001006≠app euid → 卸载路径触发 trust 写入时报 "Refusing to write
   * insecure trust store" 且退出非零）。与用户终端同构：
   * 终端 brew 的 trust 也落在终端自己沙箱——per-app 割据是平台现实。
   * writeTrustFile 预写双落点（沙箱+~/.homebrew）对齐读路径。
   */
  static env(): string {
    // HOMEBREW_NO_AUTO_UPDATE：brew install 默认触发 auto-update（git fetch
    // 整个 123MB 仓库）——app 密封环境里首次 install 会卡 10 分钟+；
    // 更新走我们的"检查更新"按钮，安装永不隐式更新
    // HOMEBREW_NO_COLOR：查询/安装输出少一层 ANSI（AnsiClean 仍兜底）。
    //
    // HOMEBREW_* 值不解析不缓存：手工拼 PREFIX/CELLAR/
    // REPOSITORY 三件套是 brew 值的一份手工副本，会随 fork 输出漂移而脱节
    // （PATH 段漏 sbin 即实例）。所以 eval 官方 shellenv——与官方文档 step 04
    // 的命令逐字相同，与终端面 .zshrc 托管块里的 eval 行同源；官方入口以后
    // 变了，这里跟着变。
    // 顺序红线：先钉死 PATH 再 eval——eval 会在钉死值前面追加 brew 的 bin/
    // sbin 段，系统工具仍先于我们装的工具（防影子化），brew 目录又完整。
    // 每条命令多一次 brew fork（shellenv），不缓存是产品决策。
    // eval 之后先过包目录归一（SPLIT_GUARD），再执行后面的 brew 命令。
    // shellenv 的标准错误丢掉：本体不在时（用户手动删了 ~/.harmonybrew），这一句会在标准错误上
    // 留一句 "sh: …/brew: inaccessible or not found"。读输出的调用方分不清它和 brew 的输出——
    // MCP 的 brew_list 因此把"本体不在"报成"已装"。丢掉之后，后面的
    // brew 命令按命令找不到处理、没有输出，调用方照旧判"未安装"
    return `export HOME='${BrewEnv.HOME}' PATH='/usr/bin:/bin' HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_COLOR=1; ` +
      `eval "$('${BrewEnv.entry()}' shellenv 2>/dev/null)"; ` +
      BrewEnv.SPLIT_GUARD;
  }

  /**
   * 包目录归一（issue #11 / #21）。仓库目录下出现包目录（<仓库>/Cellar）说明这台机器被
   * 2.0.0 及以前的 DevBox 分裂过（见类注释）：此时 eval 得到的 HOMEBREW_CELLAR 指向它，
   * 用户以前装在官方包目录里的包因此失效。每条 brew 命令执行之前先并回官方的包目录：
   *  · 官方包目录里已有同名同版本的包：<仓库>/Cellar 里那一份是重复的，删掉；
   *  · 其余的包挪到官方包目录；原先在错误前缀下链接过的，挪完后用 brew link 重新链接；
   *  · 错误前缀下指向这些包的链接已经悬空，清掉；目录搬空后删除；
   *  · 把当前环境里的包目录改成官方包目录（eval 是在并回之前算的）。
   * 没有分裂的机器只多一次目录判断。只动 <仓库>/Cellar 里的目录和错误前缀下的悬空链接；
   * 其中没有 INSTALL_RECEIPT.json 的（中断安装的残留，不是装好的包）挪到
   * <前缀>/devbox-invalid-kegs/<名>/<版本> 留底——包目录必须能搬空，否则 brew 会继续用它。
   * 并回的结果写到标准错误（只在真的动过东西时）。
   */
  private static readonly SPLIT_GUARD: string =
    'if [ -d "$HOMEBREW_REPOSITORY/Cellar" ] && [ "$HOMEBREW_REPOSITORY" != "$HOMEBREW_PREFIX" ]; then ' +
    "_W=$HOMEBREW_REPOSITORY/Cellar; _C=$HOMEBREW_PREFIX/Cellar; _R=''; _M=0; _D=0; _B=0; " +
    'for _K in "$_W"/*/*; do ' +
    '[ -d "$_K" ] || continue; _N=${_K%/*}; _N=${_N##*/}; _V=${_K##*/}; ' +
    'if [ ! -f "$_K/INSTALL_RECEIPT.json" ]; then ' +
    'if mkdir -p "$HOMEBREW_PREFIX/devbox-invalid-kegs/$_N" && mv "$_K" "$HOMEBREW_PREFIX/devbox-invalid-kegs/$_N/$_V"; ' +
    'then _B=$((_B+1)); fi; ' +
    'elif [ -e "$_C/$_N/$_V" ]; then rm -rf "$_K"; _D=$((_D+1)); ' +
    'elif mkdir -p "$_C/$_N" && mv "$_K" "$_C/$_N/$_V"; then _M=$((_M+1)); ' +
    '[ -h "$HOMEBREW_REPOSITORY/opt/$_N" ] && _R="$_R $_N"; fi; done; rmdir "$_W"/* 2>/dev/null; ' +
    'find "$HOMEBREW_REPOSITORY/opt" "$HOMEBREW_REPOSITORY/bin" "$HOMEBREW_REPOSITORY/sbin" ' +
    '"$HOMEBREW_REPOSITORY/share" "$HOMEBREW_REPOSITORY/include" "$HOMEBREW_REPOSITORY/lib" ' +
    '"$HOMEBREW_REPOSITORY/etc" "$HOMEBREW_REPOSITORY/var" -type l 2>/dev/null ' +
    '| while read -r _L; do [ -e "$_L" ] || rm -f "$_L"; done; ' +
    'rmdir "$_W" "$HOMEBREW_REPOSITORY/opt" "$HOMEBREW_REPOSITORY/sbin" "$HOMEBREW_REPOSITORY/share" ' +
    '"$HOMEBREW_REPOSITORY/include" "$HOMEBREW_REPOSITORY/lib" "$HOMEBREW_REPOSITORY/etc" ' +
    '"$HOMEBREW_REPOSITORY/var" 2>/dev/null; ' +
    'if [ ! -d "$_W" ]; then export HOMEBREW_CELLAR="$_C"; ' +
    'for _N in $_R; do [ -e "$HOMEBREW_PREFIX/opt/$_N" ] || brew link "$_N" >/dev/null 2>&1; done; fi; ' +
    'if [ "$_M" != 0 ] || [ "$_D" != 0 ] || [ "$_B" != 0 ]; then ' +
    'echo "DevBox: $_M package(s) moved from $_W to $_C, $_D duplicate(s) removed, ' +
    '$_B incomplete folder(s) kept under $HOMEBREW_PREFIX/devbox-invalid-kegs" >&2; fi; ' +
    'fi; ';

  /** 用户 HOME（trust 等全局文件定位用） */
  static home(): string {
    return BrewEnv.HOME;
  }
}
