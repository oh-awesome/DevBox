"""
case_brew_evalenv.py —— brew 终端环境注册生命周期 E2E（eval 行：迁移 / 手动配置 / 卸载）

覆盖"托管块内只放官方 eval 行"设计：
  E1 存量迁移：旧版发布的静态姿势（HOMEBREW_* / MANPATH / INFOPATH 行 + .harmonybrew
     PATH 段）→ 进入 brew 页 → 全部清掉、块内恰好 1 条 eval 行、块外用户内容保留；
     块内用户自己加的 HOMEBREW_* 配置（非旧版那三项）迁移不误删
  E2 手动配置：用户已照官方文档把 eval 行写在托管块外 → 进 brew 页收进托管块
     （不区分是谁装的 brew；eval 行原来在块前的落在块首）；开关开启时 eval 行排到 PATH 行之后
  E2d 停在 brew 页时 ~/.zshrc 在终端里被改：页面自动同步（2.0.1 的页面自动更新），不用重新进页
  E2b 手动配置 + 旧版残留：进 brew 页同样清掉块内旧姿势，块外的 eval 行收进托管块
  E2c 块外 eval 行 + 块内重复 eval 行：进 brew 页去重，只在块内留一条
  E3 卸载摘净：块内 DevBox 的 eval 行被摘除（full：E3b 先验证"brew 被手动删除后
     进 brew 页自动摘掉悬空行"——改名藏起本体前后都不停在 brew 页，E3 再走 UI 卸载）
  E4 装完即注册：MCP brew_install 装完 → 不进应用也已写入 eval 行（安装期间不在 brew 页）
  E5 包管理页写的 `devbox base` 块不被当成托管块（标记整行锚定）：块在前时注册态按
     真正的托管块判、同步后 base 块的标记与内容原样保留
  E6 缺结束标记的托管块自愈：START 之后连续的受管行被认领（旧静态行计入残留并迁移清掉），
     进 brew 页后补上结束标记，其后的用户行留在外面
  E7 游离起始标记：真块之前多一条 START 时，两条标记之间的用户行不被圈进块——注册态
     按真块判；用户自己的 eval 行收进真正的托管块，alias 原地不动

操作：.zshrc 夹具经真实终端铺入（core/terminal.py——该文件在 FUSE 用户卷，hdc shell
不可见）；迁移/卸载/安装走 UI 与 MCP；断言全部走 MCP get_env_info 真值：
  brewShellenv / brewEvalLines / brewLegacy / zshrcVars

⚠ 本用例会反复改写设备上真实的 ~/.zshrc，full 模式还会让 HarmonyBrew"消失"再回来。
默认 SKIP；按需开启：
    DEVBOX_BREW_EVALENV=1      跑 E1 + E2 系列 + E5–E7（.zshrc 结束后从备份还原）
    DEVBOX_BREW_EVALENV=full   再加 E3 + E4（走网络重装一次 brew，数分钟）

结束时还原（finally，失败也走）。会让应用改写 ~/.zshrc 托管块的步骤都排在"从备份还原文件"之前，
留在设备上的才是用户文件的原貌（先还原文件、后拨开关的话，刚还原好的文件又会被改写）：
  ① full 模式：brew 本体目录装回原目录  ② 本体不在而运行前在：经 MCP 装回
  ③ PATH 优先开关：运行前是"已开启"的，拨回去
  ④ ~/.zshrc ← 运行前的备份 ~/.zshrc.devtest-bak-<时刻>（**无条件**：备份就是用户文件的原貌），逐字节核对
  · 还原后与运行前的注册态核对一致，备份文件才删除；不一致/核对不了就留在设备上并在
    报告里给出手工命令——它是用户文件的原貌，不能在"还没确认还原成功"时删掉
  · 应用自己的备份文件（.zshrc.bak-devenv / .zshrc.bak-devenv-migrate）运行前先挪到
    *.devtest-pre-<时刻>，结束时挪回——用例产生的中间态备份不留在设备上
  · full 模式下 brew 本体目录只是改名藏起来（~/.harmonybrew.devtest-<时刻>），不删：结束时装回
    原目录（连同用户已装的包）。改名三次核对都没生效（brew 还在）则 E3b 判 FAIL 并立即中止——
    后面的 UI 卸载只会卸掉本用例在 E4 里装回来的那一份，绝不以用户的 brew 为对象

备份/挪开的文件/藏起来的目录都带本轮启动时刻的后缀：上一轮中断留下的文件不会被这一轮
覆盖。上一轮若在 full 模式中途被杀，设备上可能留有 ~/.harmonybrew.devtest-<时刻>
（**那是用户的 brew 本体和已装的包**）——先手工 mv 回 ~/.harmonybrew 再跑本用例。

前置：HarmonyBrew 本体已装 + MCP 开关开 + HiShell 终端已登录 + 装过 DevBox 的任一工具
（夹具的托管块里有一行 ~/usr/local/bin，见 REAL_PATH）。

铺夹具之前先冷启应用、停在总览页（cold_start）：HarmonyBrew 页在应用里活着的时候，终端里一改
~/.zshrc，页面几秒内就会自动同步 brew 环境，"进页之前"的状态就测不到（E2d 专门测这个自动同步）。

用法：python cases/case_brew_evalenv.py [workdir]
"""

import sys, os, time, re, json, datetime, traceback
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from core.device import Device
from core import dump, terminal
from core.mcp import McpClient

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PKG = 'com.develop.opensource.devbox'
MODE = os.environ.get('DEVBOX_BREW_EVALENV', '').lower()
FIRST_RUN_OK = (1855, 1228)     # 首启提示「知道了」按钮中心（蓝底——主题无关）
FIRST_RUN_NEVER = (1240, 1228)  # 「不再提示」复选框
SUBTITLE_USER = '已自行配置 brew 环境，此开关不生效'
# 每轮唯一后缀（见文件下方 TAG 的说明）；备份文件名在 TAG 之后定义
BACKUP_BAK = '~/.zshrc.bak-devenv'      # DevBox 重写托管块前落的滚动备份（被测对象）
BACKUP_MIGRATE = '~/.zshrc.bak-devenv-migrate'   # 迁移专用备份（不滚动：常规重写不覆盖）
PROBE_SH = '~/.devtest_probe.sh'        # 带引号的设备侧逻辑经 base64 落成脚本再执行
PROBE_RC = '~/.zshrc.devprobe'          # 探针行插到 .zshrc 开头时先落到这里再拼回整份文件
KEEP_SUFFIX = '.devtest-keep'          # 整份替换文件时用的副本（放在目标文件旁边，见 replace_file_script）
INSTALL_TIMEOUT = 20 * 60

EVAL = 'eval "$(/storage/Users/currentUser/.harmonybrew/bin/brew shellenv)"'
_HB = '/storage/Users/currentUser/.harmonybrew'
# 旧版发布版 ensureBrewShellenv 逐行落下的静态姿势（非 PATH 部分）
LEGACY_STATIC = (
    f'export HOMEBREW_PREFIX="{_HB}";\n'
    f'export HOMEBREW_CELLAR="{_HB}/Cellar";\n'
    f'export HOMEBREW_REPOSITORY="{_HB}/Homebrew";\n'
    f'export MANPATH="{_HB}/share/man:${{MANPATH}}";\n'
    f'export INFOPATH="{_HB}/share/info:${{INFOPATH}}";\n'
)
LEGACY_PATH = ('export PATH=$HOME/.harmonybrew/bin:$HOME/.harmonybrew/Homebrew/bin:'
               '$HOME/usr/local/bin:$PATH\n')
# 旧版发布版写下的托管块（静态姿势）+ 块内用户自己加的 HOMEBREW_* 配置（迁移不得误删）
# + 块外用户自己的内容
FX_LEGACY = (
    '# >>> ohpcd devenv >>>\n'
    + LEGACY_STATIC +
    'export HOMEBREW_BOTTLE_DOMAIN="https://mirror.example.test"\n'
    + LEGACY_PATH +
    '# <<< ohpcd devenv <<<\n'
    '\n'
    'alias ll="ls -l"\n'
)
# 托管块里的 PATH 行要带一个真实存在的目录：没有任何目录的 `export PATH=$PATH` 重写时不再保留
# （2.0.1），块里没有 PATH 行时 eval 行排在前面还是后面无从体现（注册态一律是 managed-after）。
# 前置：设备上装过 DevBox 的任一工具（~/usr/local/bin 存在）
REAL_PATH = 'export PATH=$HOME/usr/local/bin:$PATH\n'
# 用户照官方文档手动装 brew：eval 行在托管块外；块内只有 DevBox 的 PATH 行
FX_MANUAL = (
    EVAL + '\n'
    '# >>> ohpcd devenv >>>\n'
    + REAL_PATH +
    '# <<< ohpcd devenv <<<\n'
)
# 用户手动装 brew + 旧版 DevBox 留在块内的静态姿势（环境归用户管，残留同样要迁移）
FX_MANUAL_LEGACY = (
    EVAL + '\n'
    '# >>> ohpcd devenv >>>\n'
    + LEGACY_STATIC + LEGACY_PATH +
    '# <<< ohpcd devenv <<<\n'
)
# 块外用户行 + 块内 DevBox 的 eval 行（进 brew 页去重：块外那条摘掉，块内留一条）
FX_UNINSTALL = (
    EVAL + '\n'
    '# >>> ohpcd devenv >>>\n'
    + EVAL + '\n' + REAL_PATH +
    '# <<< ohpcd devenv <<<\n'
)
# 块内只有 DevBox 的 eval 行（DevBox 托管态）
FX_DANGLING = (
    '# >>> ohpcd devenv >>>\n'
    + EVAL + '\n' + REAL_PATH +
    '# <<< ohpcd devenv <<<\n'
)
# 只有托管块、没有任何 brew 注册（重装 brew 前的干净起点）
FX_BLOCK_ONLY = (
    '# >>> ohpcd devenv >>>\n'
    + REAL_PATH +
    '# <<< ohpcd devenv <<<\n'
)
# 包管理页"一键添加 PATH"写的 base 块（带引号的两行）排在托管块之前；托管块里还没有 eval 行
FX_BASE_FIRST = (
    '# >>> devbox base >>>\n'
    'export PATH="$HOME/usr/local/bin:$PATH"\n'
    'export LD_LIBRARY_PATH="$HOME/usr/local/lib:$LD_LIBRARY_PATH"\n'
    '# <<< devbox base <<<\n'
    '\n'
    '# >>> ohpcd devenv >>>\n'
    + REAL_PATH +
    '# <<< ohpcd devenv <<<\n'
    '\n'
    'alias ll="ls -l"\n'
)
# 托管块缺结束标记：START 之后是 DevBox 写的 PATH 行 + 迁移前的旧静态行，然后是用户行
FX_UNCLOSED = (
    '# >>> ohpcd devenv >>>\n'
    'export PATH=$HOME/usr/local/bin:$PATH\n'
    f'export HOMEBREW_PREFIX={_HB}\n'
    'alias ll="ls -l"\n'
)
# 真块之前多一条游离的起始标记：两条标记之间是用户自己的 alias 与 eval 行
FX_STRAY = (
    '# >>> ohpcd devenv >>>\n'
    'alias ll="ls -l"\n'
    + EVAL + '\n'
    '# >>> ohpcd devenv >>>\n'
    + REAL_PATH +
    '# <<< ohpcd devenv <<<\n'
    'alias la="ls -a"\n'
)

# 本轮运行的唯一后缀：备份、挪开的文件、藏起来的 brew 目录都带它——上一轮中断留下的
# 文件永远不会被这一轮同名覆盖（备份名固定的话，新备份会把"上一轮留下的、可能是用户
# 原件唯一副本"的备份盖掉）。时刻写到秒、后面接进程号：同一天的不同轮次不会撞名
# （只写到时分秒时，隔天同一时刻的那一轮会撞上）。它也用在变量名里，所以只由
# 字母数字和下划线组成
TAG = datetime.datetime.now().strftime('%Y%m%d_%H%M%S') + '_' + str(os.getpid())
BACKUP = f'~/.zshrc.devtest-bak-{TAG}'
BREW_HIDDEN = f'~/.harmonybrew.devtest-{TAG}'   # full 模式：改名藏起来的 brew 本体目录

# 下面几段都是脚本（经 run_script 落成文件再用 zsh 执行）：终端键入通道只证实过
# $ ' ~ | > # 能原样送达，; [ ] $f 这类字符没有证实过，带控制结构的逻辑一律不走键入。
# 运行前：应用自己的两份备份挪到 *.devtest-pre-<TAG>（结束时挪回）
ASIDE_SCRIPT = ('for f in .zshrc.bak-devenv .zshrc.bak-devenv-migrate; do '
                f'if [ -e ~/$f ]; then mv ~/$f ~/$f.devtest-pre-{TAG}; fi; done\n')
# 结束时：藏起来的 brew 本体装回原位。顺序不能变——先把期间重装出来的那份挪开（瞬时），
# 再把原件挪回，最后才删临时那份。先 rm -rf 再 mv 的话，删除耗时超过下一条命令前的
# Ctrl+C 等待时命令被中断，原件就一直留在隐藏目录里。
# 三步逐级把关：期间没有重装出 ~/.harmonybrew 时第一步跳过；三步用 &&
# 串起来，哪一步挪不动就停在哪一步——此时原件仍在隐藏目录里、什么都没删
# （用 ; 串联的话，第二步挪不动时第三步照删，brew 既不在原位也不在隐藏目录）
BREW_RESTORE_SCRIPT = (f'if [ -e {BREW_HIDDEN} ]; then '
                       f'if [ -e ~/.harmonybrew ]; then '
                       f'mv ~/.harmonybrew ~/.harmonybrew.devtest-old-{TAG} && '
                       f'mv {BREW_HIDDEN} ~/.harmonybrew && '
                       f'rm -rf ~/.harmonybrew.devtest-old-{TAG}; '
                       f'else mv {BREW_HIDDEN} ~/.harmonybrew; fi; fi\n')
# 结束时（总是执行）：清掉探针脚本/夹具副本/临时文件/本轮产生的迁移备份，应用备份挪回
UNASIDE_SCRIPT = (f'rm -f ~/.zshrc.fx ~/.zshrc.devbox-tmp {BACKUP_MIGRATE} {PROBE_SH} {PROBE_RC} '
                  f'~/.bashrc{KEEP_SUFFIX} ~/.zshrc{KEEP_SUFFIX}\n'
                  'for f in .zshrc.bak-devenv .zshrc.bak-devenv-migrate; do '
                  f'if [ -e ~/$f.devtest-pre-{TAG} ]; then mv -f ~/$f.devtest-pre-{TAG} ~/$f; fi; done\n')


def run_script(dev, workdir, script: str, wait: float = 3.0) -> bool:
    """把一段 shell 脚本经 base64 落到设备（~/.devtest_probe.sh）再用 zsh 执行。
    终端键入通道传不了带引号的命令：inputText 的文本参数已被单引号整体包住，命令里的
    引号还要再过一层 shell 切分（'>' '|' 会被当重定向/管道）。带引号的逻辑一律走脚本
    文件——base64 串里只有字母数字和 + / =。返回终端是否到位"""
    if not terminal.put(dev, workdir, script.encode('utf-8'), PROBE_SH):
        return False
    return terminal.run(dev, workdir, f'zsh {PROBE_SH}', wait)


def path_arg(p: str, what: str) -> str:
    """脚本里的文件路径：只接受 ~/… 或绝对路径，字符限于字母数字和 . _ / -"""
    if not re.fullmatch(r'~?/[A-Za-z0-9._/-]*', p):
        raise ValueError(f'{what} 只能是 ~/… 或绝对路径（字母数字和 . _ / -）: {p}')
    return p


def same_output(x: str, y: str) -> str:
    """「命令 x 与命令 y 的输出逐字节相同」的 shell 片段（一个整体，可以直接放在 if 后面）。
    $(命令) 会去掉输出末尾的换行：只差末尾换行的两份输出会被判成相同。这里两份输出各在末尾接一个
    echo . 再比较，末尾换行的差别也算进去；读不出来（文件不存在）时输出只有那一个点，与另一份不同。
    （命令替换会丢掉 NUL 字节：两份输出里的 NUL 都被丢掉，不影响比较的结论）"""
    return f'{{ a=$({x}; echo .); b=$({y}; echo .); [ "$a" = "$b" ]; }}'


def same_files(a: str, b: str) -> str:
    """「文件 a 与 b 逐字节相同」的 shell 片段（一个整体，可以直接放在 if 后面）。
    $(<文件) 读文件会去掉末尾的换行：只差末尾换行的两个文件会被判成相同——所以用 same_output 比
    两个 cat 的输出（办法见那里）；文件不存在时 cat 读不到，不成立"""
    a, b = path_arg(a, '文件路径'), path_arg(b, '文件路径')
    return same_output(f'cat {a}', f'cat {b}')


def replace_file_script(new: str, dst: str) -> str:
    """把 dst 的内容整份换成 new 文件的内容（new 保留）——往用户的 ~/.zshrc 写标记行 / 探针结果行、
    从备份还原都用它。不直接往 dst 里写（cp new dst、cat new > dst 都会先清空原文件）：写到一半
    失败（磁盘满、进程被打断）留下的是半截文件，而这时完整的只剩备份。
    做法：dst 原样复制成一份副本 → 新内容写进副本 → 副本读回、与 new 逐字节核对 → 改名（mv -f）
    一步换上去。同一个目录里改名是原子的：前面任何一步失败，dst 都还是原来那份。
    dst 是符号链接时改名换掉的是链接本身，这种情况写穿链接（和 cp 一样）；dst 不存在时直接建出来。
    只用到设备上证实过的命令（cp cat mv -f rm -f）和 zsh 内建的 [ -L ]。
    副本用完由本脚本自己删；脚本中途中断时它会留在 dst.devtest-keep，由 UNASIDE_SCRIPT 收尾清掉"""
    new, dst = path_arg(new, '文件路径'), path_arg(dst, '文件路径')
    keep = dst + KEEP_SUFFIX
    return (f'if [ -e {dst} ]; then cp {dst} {keep}; else : > {keep}; fi && cat {new} > {keep} && '
            f'{same_files(new, keep)} && '
            f'if [ -L {dst} ]; then cat {keep} > {dst}; else mv -f {keep} {dst}; fi; rm -f {keep}')


def mark_top_script(key: str) -> str:
    """把一条 export DEVBOX_<key>_OK=1 的标记行插到 ~/.zshrc **开头**的设备侧脚本。读回通道
    （get_env_info.zshrcVars）只回文件里前 40 个 export 名：标记写在文件末尾时，export 名多的设备上
    读不回。标记行连同原文件先写进临时文件，读回核对后整份换上去（replace_file_script）"""
    return (f"{{ echo 'export DEVBOX_{key}_OK=1'; cat ~/.zshrc; }} > {PROBE_RC} && "
            f"{replace_file_script(PROBE_RC, '~/.zshrc')}; rm -f {PROBE_RC}\n")


def unmark_script(key: str) -> str:
    """把 mark_top_script 写在 ~/.zshrc 开头的标记行摘掉的设备侧脚本，摘完的文件与写标记之前**逐字节相同**
    （原文件末尾没有换行的，摘完也没有）。用于 backup_ok 没通过、调用方又不从备份还原的收尾。
    只在"标记恰好是第 1 行、且文件里只有这一行与它相同"时才动手：读掉第 1 行（zsh 内建 read）、
    其余原样写出（cat）→ 把标记行接回去、与现在的 ~/.zshrc 逐字节比对（same_output），一致才整份
    换上去（replace_file_script）。其余情况（标记不在第 1 行、出现多次、比对不过）什么都不做。
    （不要这样写：grep -vxF 删掉所有相同的行、不核对结果就整份换上去——原文件末尾没有换行时会多出
    一个换行；grep 把文件当成二进制时输出的不是文件内容，整份换上去就把文件截了。）"""
    line = f'export DEVBOX_{key}_OK=1'
    rebuilt = same_output('cat ~/.zshrc', f"echo '{line}'; cat {PROBE_RC}")
    return (f"if [ \"$(grep -nxF '{line}' ~/.zshrc)\" = '1:{line}' ]; then\n"
            f"  {{ read -r m; cat; }} < ~/.zshrc > {PROBE_RC}\n"
            f"  if {rebuilt}; then {replace_file_script(PROBE_RC, '~/.zshrc')}; fi; rm -f {PROBE_RC}\n"
            'fi\n')


def backup_check_script() -> str:
    """备份校验的设备侧脚本：备份文件存在、且与 ~/.zshrc 逐字节相同，才在 .zshrc 开头插一条本轮专属的
    探针变量（经 get_env_info 读回；写在开头的原因见 mark_top_script）。比对用 same_files：zsh 的
    $(<文件) 读文件会去掉末尾的换行，只差末尾换行的两个文件会被判成相同"""
    return (f'if [ -e {BACKUP} ] && {same_files(BACKUP, "~/.zshrc")}; then\n'
            f'  {mark_top_script("BAKCHK_" + TAG)}fi\n')


# 最近一次 backup_ok 没通过时 ~/.zshrc 的实况：调用方的"中止"回执如实引用（backup_fail_note），
# 并据此决定本轮备份文件能不能删（backup_file_intact）
_BACKUP_FAIL = {'note': '~/.zshrc 未改动', 'intact': True}


def backup_fail_note() -> str:
    """最近一次 backup_ok 没通过的原因——~/.zshrc 的实况说明，调用方的"中止"回执里原样引用"""
    return _BACKUP_FAIL['note']


def backup_file_intact() -> bool:
    """最近一次 backup_ok 没通过之后，~/.zshrc 是否**确定**还是原样。False = 开头可能留着校验标记行：
    这时本轮备份文件是用户原貌的逐字节副本，调用方不能删它，回执里也不能写"未改动"。"""
    return _BACKUP_FAIL['intact']


def backup_abort_text() -> str:
    """调用方"中止"回执用的完整说明：~/.zshrc 的实况；文件可能被动过时附上备份的去向"""
    if backup_file_intact():
        return backup_fail_note()
    return f'{backup_fail_note()}；原文件备份保留在 {BACKUP}，核对后手工删除'


def backup_ok(dev, workdir, mcp) -> bool:
    """备份落盘校验（脚本见 backup_check_script；不依赖 diff）。
    True = 备份与 ~/.zshrc 逐字节相同，且校验标记读回。
    False = 没备份成、两者不同、脚本没执行、或结果读不回——一律按"没备份成"处理，不往下铺夹具。
    比对不过时脚本不往 .zshrc 写任何东西；比对通过但结果读不回时文件开头会多一行标记，这里把它摘掉
    （摘完读回确认）。没通过的原因记在 backup_fail_note() / backup_file_intact() 里，调用方的回执
    如实引用——不能一律写".zshrc 未改动"：标记没摘掉时并不属实。
    两种情况下调用方收尾时都不需要（也不能）拿没校验通过的备份去覆盖用户文件"""
    key = f'BAKCHK_{TAG}'
    marker = f'DEVBOX_{key}_OK'
    unsure = f'不确定 ~/.zshrc 开头是否留有一行 export {marker}=1（不影响使用，可手工删除）'

    def fail(text: str, intact: bool) -> bool:
        _BACKUP_FAIL['note'], _BACKUP_FAIL['intact'] = text, intact
        return False

    fail(unsure, False)                 # 还不知道脚本会执行到哪一步：先按最坏的情况记下
    ran = False
    try:
        ran = run_script(dev, workdir, backup_check_script(), 3.0)
        if ran:
            time.sleep(1.0)
            if marker in zshrc_vars(mcp):
                return True
    except Exception as e:
        ran = True                      # 不确定脚本执行到哪一步：按"可能写了标记"处理
        print(f'备份校验异常（{e}）')
    if not ran:
        return fail('~/.zshrc 未改动', True)       # 脚本没执行（终端没到位）：标记没写过
    try:
        cleaned = run_script(dev, workdir, unmark_script(key), 2.5)
    except Exception as e:
        cleaned = False
        print(f'清除校验标记异常（{e}）')
    if not cleaned:
        print(f'提示：终端未到位，{unsure}')
        return fail(unsure, False)
    # 摘标记的脚本执行过了：读回确认（读回通道只回文件里前 40 个 export 名，标记在开头，读得回）
    try:
        time.sleep(1.0)
        names = zshrc_vars(mcp)
    except Exception as e:
        names = None
        print(f'读回校验标记异常（{e}）')
    if names and marker not in names:
        return fail('~/.zshrc 开头没有校验标记（已读回确认）', True)
    if names:
        return fail(f'~/.zshrc 开头留有一行 export {marker}=1（不影响使用，可手工删除）', False)
    return fail(f'{unsure}（摘掉标记之后读不回）', False)


def restore_check_script() -> str:
    """还原核对的设备侧脚本：先把 ~/.zshrc 整份换成备份的内容，再比对两者（办法同 backup_check_script），
    一致才在文件开头插一条本轮专属的探针变量供读回（写在开头的原因见 mark_top_script）"""
    return (f'{replace_file_script(BACKUP, "~/.zshrc")}\n'
            f'if {same_files(BACKUP, "~/.zshrc")}; then\n'
            f'  {mark_top_script("RSTCHK_" + TAG)}fi\n')


def restore_verified(dev, workdir, mcp) -> tuple:
    """从备份还原 ~/.zshrc 并做逐字节核对。返回 (还原命令全部执行, 核对通过)；第一个为 False 时
    还原可能已经做了一半（文件已是备份的内容、开头多一行核对标记——说明见 restore_unfinished_text）。
    核对办法同 backup_ok：还原后比对备份与文件，一致才追加一条本轮专属的探针变量供读回；
    读回之后**再还原一次**，把探针行也抹掉（最终文件 = 备份原貌）。
    核对不通过/结果读不回 → 核对=False：调用方必须把备份留在设备上"""
    key = f'RSTCHK_{TAG}'
    marker = restore_check_script()
    ok = False
    try:
        if run_script(dev, workdir, marker, 3.0):
            time.sleep(1.0)
            ok = f'DEVBOX_{key}_OK' in zshrc_vars(mcp)
    except Exception as e:
        print(f'还原核对异常（{e}）')
    # 再还原一次：抹掉核对用的探针行（核对没过也再还原一次）
    try:
        done = run_script(dev, workdir, replace_file_script(BACKUP, '~/.zshrc') + '\n', 2.5)
    except Exception as e:
        print(f'还原异常（{e}）')
        done = False
    return done, ok


def restore_unfinished_text() -> str:
    """restore_verified 第一个返回值为 False（还原命令没有全部执行）时写进回执的说明。
    第一个脚本（从备份还原 + 写核对标记）可能已经执行：文件内容已经是备份的，只是开头多一行核对标记，
    没执行的只是抹标记的第二次还原——所以不能说"未还原"。"""
    return (f'终端未到位，~/.zshrc 的还原没有做完（可能已还原、开头可能留有一行探针 '
            f'export DEVBOX_RSTCHK_{TAG}_OK=1）——手工执行: cp {BACKUP} ~/.zshrc')


QUOTA_FILE = '~/.zshrc.devtest-quota'    # 摘遗留探针行时，摘剩下的内容先落在这里


def quota_script() -> str:
    """把 ~/.zshrc 里遗留的 export DEVBOX_* 探针行摘掉的设备侧脚本（只动 export DEVBOX_ 开头的行：
    应用自己不写这种行，只有测试探针写；读回通道只回文件里前 40 个 export 名，遗留的探针行会占名额）。
    摘剩下的内容先落到临时文件，**核对它的行数正好等于原文件行数减去摘掉的行数**，才整份换上去
    （replace_file_script：原子替换）。核对不成立（grep 把文件当成二进制、输出被截断）→ 什么都不改。
    原文件末尾没有换行时也不动：grep 的输出会给最后一行补上换行，做不到逐字节相同。
    （不要这样写：cp 临时文件 ~/.zshrc——cp 先清空原文件再写，不是原子的，
    而且不核对 grep 的输出。）"""
    q = QUOTA_FILE
    return (f"n=$(grep -c '^' ~/.zshrc); r=$(grep -c '^export DEVBOX_' ~/.zshrc)\n"
            f"a=$(cat ~/.zshrc; echo .)\n"
            f"if [ -n \"$n\" ] && [ -n \"$r\" ] && [ \"$r\" != 0 ] && [ \"${{a%$'\\n'.}}\" != \"$a\" ]; then\n"
            f"  grep -v '^export DEVBOX_' ~/.zshrc > {q}; m=$(grep -c '^' {q})\n"
            f"  if [ -n \"$m\" ] && [ \"$m\" = \"$((n - r))\" ]; then {replace_file_script(q, '~/.zshrc')}; fi\n"
            f"  rm -f {q}\n"
            'fi\n')


def file_probes(dev, workdir, mcp, checks: dict):
    """文件实况探针：按 grep 条件把结果写回 .zshrc 的 export 行，经 get_env_info 的变量名
    读回（设备侧 → 主机侧的只读通道）。
    checks: {KEY: (grep 模式[固定字符串], 是否期望存在)}；KEY 每次调用须唯一（探针行留在
    文件末尾，到下一次铺夹具才被覆盖）。返回全部达标的 KEY 列表；终端未到位返回 None"""
    parts = []
    for k, (pat, want) in checks.items():
        cond = f"grep -qF '{pat}' ~/.zshrc" if want else f"! grep -qF '{pat}' ~/.zshrc"
        parts.append(f"if {cond}; then echo 'export DEVBOX_{k}_OK=1' >> ~/.zshrc; "
                     f"else echo 'export DEVBOX_{k}_BAD=1' >> ~/.zshrc; fi")
    if not run_script(dev, workdir, '\n'.join(parts) + '\n', 3.0 + 0.6 * len(checks)):
        return None
    time.sleep(1.0)
    names = zshrc_vars(mcp)
    return [k for k in checks if f'DEVBOX_{k}_OK' in names]


def cond_probes(dev, workdir, mcp, checks: dict, at_top: bool = False, tries: int = 3):
    """条件探针：checks 是 {KEY: zsh 条件表达式}（如 '[ -e ~/.harmonybrew/bin/brew ]'），
    成立写 DEVBOX_<KEY>_OK=1，否则 _BAD=1，经 get_env_info 的变量名读回。
    返回 (达标的 KEY, 明确不达标的 KEY)；终端未到位返回 None。探针行追加在 .zshrc 末尾，
    只能用在"之后会从备份还原 .zshrc"的路径上。
    at_top=True：探针行插在 .zshrc 开头——读回通道（get_env_info.zshrcVars）只回文件里前 40 个
    export 名，追加在末尾的探针在 export 名多的设备上读不回（成立 / 不成立都是空）；
    插在开头则一定排在前 40 个里（追加在末尾时 crossproc X4 / X6 两次都读不回）
    tries：脚本送进去却一个键都没读回（探针脚本没有执行——确认小窗刚关、终端窗口还没回到前台，
    按键落到了别处）时稍候重送，最多 tries 次。探针脚本是幂等的，没执行的那次不留痕迹；
    crossproc X4 / X6 各因此误报一次（卸载 / 再装本身都成功）"""
    target = PROBE_RC if at_top else '~/.zshrc'
    parts = [f': > {target}'] if at_top else []
    for k, cond in checks.items():
        parts.append(f"if {cond}; then echo 'export DEVBOX_{k}_OK=1' >> {target}; "
                     f"else echo 'export DEVBOX_{k}_BAD=1' >> {target}; fi")
    if at_top:
        parts.append(f'cat ~/.zshrc >> {target} && {replace_file_script(target, "~/.zshrc")} && rm -f {target}')
    script = '\n'.join(parts) + '\n'
    for attempt in range(max(1, tries)):
        if not run_script(dev, workdir, script, 3.0 + 0.5 * len(checks)):
            return None
        time.sleep(1.0)
        names = zshrc_vars(mcp)
        ok = [k for k in checks if f'DEVBOX_{k}_OK' in names]
        bad = [k for k in checks if f'DEVBOX_{k}_BAD' in names]
        if ok or bad or not checks:
            return (ok, bad)
        time.sleep(2.0)
    return ([], [])


def mcp_text(mcp, tool, args=None, idempotent: bool = True) -> str:
    """MCP 调用（应用冷启/强停后托盘进程可能重启 → 会话失效时重连）。
    idempotent=False：有副作用的工具（brew_install）失败后不重发——第一次可能已经执行，
    重发等于把同一个装包任务排两遍。空回执按失败抛出：失败到底若返回 ''，调用方会把 ''
    当成有效回执继续比对"""
    tries = 2 if idempotent else 1
    last: Exception = RuntimeError(f'{tool} 无回执')
    for i in range(tries):
        try:
            txt = mcp.result_text(tool, args)
            if txt is None or not txt.strip():
                raise RuntimeError(f'{tool} 空回执')
            return txt
        except Exception as e:
            last = e
            if i + 1 < tries:
                time.sleep(3)
                if mcp.connect(retries=10):
                    continue
    raise RuntimeError(f'MCP {tool} 失败: {last}') from last


def env_info(mcp) -> dict:
    return json.loads(mcp_text(mcp, 'get_env_info'))


def brew_env(mcp) -> tuple:
    """(brewShellenv, brewEvalLines, brewLegacy)"""
    e = env_info(mcp)
    return e.get('brewShellenv'), e.get('brewEvalLines'), e.get('brewLegacy')


def zshrc_vars(mcp) -> list:
    """get_env_info.zshrcVars → 变量名列表（.zshrc 里出现过的 export 名，只读诊断）"""
    v = env_info(mcp).get('zshrcVars') or ''
    return [s for s in v.split(',') if s]


def env_is(mcp, state, evals, legacy) -> tuple:
    got = brew_env(mcp)
    return got == (state, evals, legacy), f'state={got[0]} evalLines={got[1]} legacy={got[2]}'


def wait_env(mcp, state, evals, legacy, timeout=20.0) -> tuple:
    """轮询到注册态等于期望值为止，返回 (是否达到, 描述, 等待秒数)。
    页面对 ~/.zshrc 的改写有的在进页那一刻同步做，有的要等页面里的后台命令完成后才做
    （E3b：本体状态检测出来是「未安装」之后才摘悬空的 eval 行）。等待只是给异步检测留的
    余量——到时还没达到就是没达到，如实判 FAIL"""
    t0 = time.time()
    while True:
        ok, desc = env_is(mcp, state, evals, legacy)
        waited = time.time() - t0
        if ok or waited >= timeout:
            return ok, desc, waited
        time.sleep(1.0)


def brew_installed(mcp) -> bool:
    """brew_list 的回执判本体在场。空回执/出错回执不等于"已装"也不等于"未装"——抛错，
    由调用方决定（'' 被当成已装时，还原分支会整段跳过）"""
    txt = mcp_text(mcp, 'brew_list').strip().lower()
    if not txt or txt.startswith('error'):
        raise RuntimeError(f'brew_list 无有效回执: {txt[:60]!r}')
    return 'not installed' not in txt


def switch_on(mcp):
    """PATH 优先开关的文件实况（brew_priority 查询）：True=已开启 / False=已关闭 /
    None=没有可作用的行（未注册、用户自行配置）——此时开关位无从读取"""
    head = mcp_text(mcp, 'brew_priority').split('\n')[0]
    if '已开启' in head:
        return True
    if '已关闭' in head:
        return False
    return None


def is_blue(dev, pt) -> bool:
    img = dev.screenshot('_probe')
    r, g, b = img.getpixel(pt)
    return b > 170 and 90 < g < 200 and r < 110 and (b - r) > 70


def cold_start(dev, workdir, tag):
    """冷启（test_mode）→ 关首启提示，停在总览页。
    铺夹具**之前**先做这一步：HarmonyBrew 页在应用里活着的时候（上一步刚进过），终端里一改
    ~/.zshrc，页面几秒内就会自动同步 brew 环境（2.0.1 的页面自动更新）——"进页之前"的状态
    就测不到了。冷启之后还没进过 brew 页，铺入的夹具原样留到进页"""
    dev.restart_app(wait=9.0, test_mode=True)
    if is_blue(dev, FIRST_RUN_OK):
        dev.click(*FIRST_RUN_NEVER, settle=1.0)
        dev.click(*FIRST_RUN_OK, settle=2.5)
    else:
        # 提示按钮不在校准坐标上时按文字找（只点「知道了」，不勾「不再提示」）
        root0 = dump.fresh_dump(workdir, f'{tag}_tip')
        for a in dump.texts(root0):
            b = [int(v) for v in re.findall(r'-?\d+', a.get('bounds', ''))]
            if a['text'].strip() == '知道了' and len(b) == 4:
                dev.click((b[0] + b[2]) // 2, (b[1] + b[3]) // 2, settle=2.0)
                break


def enter_brew_page(dev, workdir, tag, markers=('PATH 优先',)) -> dict:
    """从别的页面进 brew 页。返回 brew 页 dump 根节点。
    markers=到位判据（页区内出现任一即算到位；默认已装态的 'PATH 优先' 行）。
    应用冷启后的首个点击常被吞（停在总览）——每次重新 dump 定位并校验。"""

    def reached(root) -> bool:
        for a in dump.texts(root):
            b = [int(v) for v in re.findall(r'-?\d+', a.get('bounds', ''))]
            if len(b) == 4 and b[0] > 470 and a['text'].strip() in markers:
                return True
        return False

    root = {}
    for attempt in range(4):
        root = dump.fresh_dump(workdir, f'{tag}_nav{attempt}')
        if reached(root):
            return root
        p = dump.find(root, 'HarmonyBrew', in_region=(0, 500, 470, 2100))
        if not p:
            time.sleep(1.5)
            continue
        dev.click(*p)
        time.sleep(4.0 if attempt == 0 else 3.0)
    root = dump.fresh_dump(workdir, f'{tag}_pg')
    if not reached(root):
        print(f'brew page not reached (markers={markers})')
    return root


def visit_brew_page(dev, workdir, tag, markers=('PATH 优先',)) -> dict:
    """冷启 → 进 brew 页（铺夹具与进页之间不需要插入别的步骤时用）"""
    cold_start(dev, workdir, tag)
    return enter_brew_page(dev, workdir, tag, markers)


def put_zshrc(dev, workdir, content: str) -> bool:
    return terminal.put(dev, workdir, content.encode('utf-8'), '~/.zshrc')


def click_exact(dev, workdir, tag, txt, region, settle=2.0) -> bool:
    """dump 精确等值文本 → 点击中心；返回是否点到"""
    root = dump.fresh_dump(workdir, f'{tag}_cx')
    for a in dump.texts(root):
        if a['text'].strip() != txt:
            continue
        b = [int(v) for v in re.findall(r'-?\d+', a.get('bounds', ''))]
        if len(b) != 4:
            continue
        cx, cy = (b[0] + b[2]) // 2, (b[1] + b[3]) // 2
        if region[0] <= cx <= region[2] and region[1] <= cy <= region[3]:
            dev.click(cx, cy, settle=settle)
            return True
    return False


def page_has_text(dev, workdir, tag, txt) -> bool:
    """页区（侧栏之外）里有没有文字精确等于 txt 的节点（test_mode 下侧栏在 x<470）"""
    root = dump.fresh_dump(workdir, tag)
    for a in dump.texts(root):
        if a['text'].strip() != txt:
            continue
        b = [int(v) for v in re.findall(r'-?\d+', a.get('bounds', ''))]
        if len(b) == 4 and b[0] > 470:
            return True
    return False


def wait_task_done(mcp, timeout, before: str = '') -> str:
    """轮询 get_task_progress 到终态，返回终态回执原文。回执三种形态（McpToolRegistry.taskProgress）：
    运行中 `Background task: …` / `Task: …`；已结束 `Idle (last: done: …)` 或 `Idle (last: failed: …)`；
    没跑过后台任务 `Idle`。调用方按 `'last: done:' in 返回值` 判成败。
    before = 触发任务之前取到的那条回执：任务刚触发时可能还没登记，此时的 `Idle (last: …)`
    是**上一个**任务的终态——与 before 相同、且还没见过运行态，就不当成本次的终态。
    连续 3 次（约 30 秒）仍是这样则任务根本没登记，原样返回"""
    t0 = time.time()
    idle_hits, saw_running, last = 0, False, ''
    while True:
        last = mcp_text(mcp, 'get_task_progress')
        if last.startswith('Background task:') or last.startswith('Task:'):
            saw_running, idle_hits = True, 0
        elif '(last: ' in last and (saw_running or last != before):
            return last
        else:
            idle_hits += 1
            if idle_hits >= 3:
                return last
        if time.time() - t0 >= timeout:
            return last or 'timeout'
        time.sleep(10)


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def skip(aid, note) -> int:
        """记一条 SKIP（不计入 PASS——跳过也记 PASS 的话，汇总里看不出用例其实没跑）"""
        results.append((aid, 'SKIP', note))
        print(f'{aid}: SKIP {note}')
        return report(results)

    if MODE not in ('1', 'full'):
        return skip('PRE', '默认不跑（会改写设备 ~/.zshrc）。开启：DEVBOX_BREW_EVALENV=1 或 =full')
    full = MODE == 'full'

    dev.restart_app(wait=9.0, test_mode=True)
    time.sleep(2)
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动/开关关）')
        return report(results)
    try:
        initial_installed = brew_installed(mcp)
    except Exception as e:
        record('PRE', False, f'brew_list 回执异常，前置状态不明——中止（未改动任何文件）: {e}')
        return report(results)
    if not initial_installed:
        return skip('PRE', 'HarmonyBrew 本体未装（brew_install 前置）。若上一轮用例在 full 模式中途被杀，'
                          'brew 可能只是被改名藏在 ~/.harmonybrew.devtest-<时刻>（含用户已装的包）——'
                          '先在终端执行 mv ~/.harmonybrew.devtest-<时刻> ~/.harmonybrew 再跑')
    try:
        initial = brew_env(mcp)
        initial_on = switch_on(mcp)
    except Exception as e:
        record('PRE', False, f'前置状态读取失败——中止（未改动任何文件）: {e}')
        return report(results)
    print(f'初始注册态: {initial}；开关: {initial_on}')

    def term(script: str, wait: float = 3.0) -> bool:
        """终端执行一段脚本（落文件 → zsh 执行），异常不外抛——中止/还原路径上每一步互不影响"""
        try:
            return run_script(dev, workdir, script, wait)
        except Exception as e:
            print(f'终端通道异常（{e}）')
            return False

    def mv_brew_away() -> str:
        """把 brew 本体目录改名藏起来，并确认改名已经生效。返回 'moved' / 'still-there' / 'terminal'。
        终端键入通道只证实"命令送进去了"，回车偶尔丢失（命令留在输入行里没有执行）——
        改名命令送进去了，5 秒后 brew 也可能还在原位。
        所以改名之后用探针核对两件事（原目录不在了、藏起来的目录在），没生效就重送，最多三次。
        藏起来的目录已经在时不再改名（mv 会把原目录放进它的里面，结束时就回不到原位）"""
        moved = f'[ ! -e ~/.harmonybrew ] && [ -e {BREW_HIDDEN} ]'
        focused = False
        for _ in range(3):
            if not term(f'if [ ! -e {BREW_HIDDEN} ]; then mv ~/.harmonybrew {BREW_HIDDEN}; fi\n', 4.0):
                continue
            focused = True
            time.sleep(2)
            try:
                got = cond_probes(dev, workdir, mcp, {'MVD': moved})
            except Exception as e:
                print(f'改名核对探针异常（{e}）')
                got = None
            if got is not None and got[0] == ['MVD']:
                return 'moved'
        return 'still-there' if focused else 'terminal'

    def switch_back() -> None:
        """开关拨回运行前的状态。运行前读不到开关位（未注册/用户自行配置）就不动，只提示"""
        if initial_on is None:
            print('提示：运行前的开关位读不到（未注册/用户自行配置），未拨回')
            return
        try:
            mcp_text(mcp, 'brew_priority', {'on': 'true' if initial_on else 'false'})
        except Exception as e:
            print(f'开关未拨回（{e}）')

    def abort_before_fixtures(msg: str, state: str = 'clean', keep_backup: bool = False) -> int:
        """E0 阶段中止（还没铺夹具）。state 说明设备上已经动了什么：
        'clean'    什么都没动
        'aside'    只有应用备份被挪开。备份没校验通过——不拿没校验的备份去覆盖 .zshrc
        'touched'  备份已校验通过，.zshrc 可能已被改动（探针行/开关挪行）——先从备份还原，
                   逐字节核对通过才删备份（核对不过 / 结果读不回：备份留着，回执里写明）
        keep_backup=True：本轮备份文件留在设备上不删——备份校验没通过、而 .zshrc 开头可能留着校验
        标记行的时候，备份是用户原貌的逐字节副本"""
        record('E0', False, msg)
        restored = True
        if state == 'touched':
            restored, verified = restore_verified(dev, workdir, mcp)
            if not restored:
                record('E0-还原', False, f'终端未到位，设备上留着三处改动，需手工还原：① ~/.zshrc 可能含探针行、'
                                         f'开关被挪行——执行 cp {BACKUP} ~/.zshrc 并重启应用（开关位随文件还原；'
                                         f'确认后删除备份）；② 应用自己的备份被挪开——把 ~/.zshrc.bak-devenv*'
                                         f'.devtest-pre-{TAG} 去掉 .devtest-pre-{TAG} 改回原名；③ 删除 ~/.devtest_probe.sh')
                keep_backup = True
            elif not verified:
                record('E0-还原', False, f'已从 {BACKUP} 还原，但逐字节核对未通过或结果读不回——'
                                         f'备份保留在设备上，核对后手工删除')
                keep_backup = True
        if restored:
            if state == 'touched':
                switch_back()
            if state != 'clean' and not keep_backup:
                if term(UNASIDE_SCRIPT, 3.0):
                    term(f'rm -f {BACKUP}\n', 1.5)
                else:
                    record('E0-清理', False, f'终端未到位——手工：把 *.devtest-pre-{TAG} 改回原名；删除 {BACKUP} 与 ~/.devtest_probe.sh')
        terminal.finish(dev, workdir)
        return report(results)

    # E0 备份（还原用）+ 应用的备份文件挪到一旁 + 备份校验。全部排在任何会改 .zshrc 的操作
    # **之前**：备份里存的是运行前的原貌；任何一步没成就中止，此时设备上只有备份文件本身
    if not term(f'cp ~/.zshrc {BACKUP}\n', 2.5):
        return abort_before_fixtures('终端未到位，.zshrc 未备份——中止（未改动任何文件）')
    if not term(ASIDE_SCRIPT, 3.0):
        return abort_before_fixtures(f'已备份到 {BACKUP}，但终端未到位、应用备份未挪开——中止', state='aside')
    if not backup_ok(dev, workdir, mcp):
        return abort_before_fixtures(f'备份未落盘、与 .zshrc 不一致，或校验结果读不回——中止；{backup_abort_text()}',
                                     state='aside', keep_backup=not backup_file_intact())
    # 开关归默认关（后续"进页后 eval 落在 PATH 行之前"的期望都按关算）。必须在铺夹具
    # **之前**：带 on 参数调用会顺带迁移托管块（旧姿势残留 → eval 行）——放在夹具之后，
    # E1 的迁移就不是"进入 brew 页"触发的，断言会假通过。它本身会改 .zshrc（挪 eval
    # 行），所以放在备份**之后**；它失败就中止并从（已校验的）备份还原
    try:
        mcp_text(mcp, 'brew_priority', {'on': 'false'})
    except Exception as e:
        return abort_before_fixtures(f'开关归默认关失败（MCP: {e}）——中止并还原', state='touched')
    record('E0', True, f'已备份到 {BACKUP} 并校验一致；初始 state={initial[0]} evalLines={initial[1]} '
                       f'legacy={initial[2]}；开关={initial_on}')

    def put(fixture, aid) -> bool:
        """铺夹具；失败记 FAIL 并抛出（终端未到位——后续断言无意义）"""
        if not put_zshrc(dev, workdir, fixture):
            record(aid, False, '夹具未铺入（终端未到位）')
            raise RuntimeError('terminal')
        return True

    try:
        # ── E1 存量迁移 ─────────────────────────────────────
        put(FX_LEGACY, 'E1')
        # 夹具副本留在盘上：迁移前备份 .zshrc.bak-devenv 必须与它逐字节相同
        fx_ok = terminal.run(dev, workdir, 'cp ~/.zshrc ~/.zshrc.fx', 2.0)
        # 铺入后、进页前：旧姿势残留可见（6 行=5 静态 + PATH 行；用户自己的那行不计），
        # 且没有任何 eval 行（同时验证残留探测本身；此后到进页之间没有任何写操作）
        ok, desc = env_is(mcp, 'none', 0, 6)
        record('E1-铺入', ok, f'旧姿势夹具就位 → {desc}（期望 none / 0 条 eval / 6 行残留）')
        visit_brew_page(dev, workdir, 'e1')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E1-迁移', ok, f'进入 brew 页后 → {desc}（期望 managed-before / 1 / 0）')
        vars1 = zshrc_vars(mcp)
        record('E1-用户行', 'HOMEBREW_BOTTLE_DOMAIN' in vars1,
               f"块内用户自己的 HOMEBREW_BOTTLE_DOMAIN 行迁移后仍在: vars={vars1}")
        # 迁移前备份：与夹具逐字节相同才算（备份在清理旧姿势**之前**落盘）。比对在设备侧
        # 脚本里做，结果写进 .zshrc 的一行 export，经 get_env_info 读回（设备侧 → 主机侧
        # 唯一只读通道）。无 diff 命令时记 NA，不算通过。
        # 两份备份都查：.bak-devenv 是滚动备份（之后的常规重写会覆盖），迁移专用备份
        # .bak-devenv-migrate 不滚动——两者此刻都应是迁移前原貌
        def backup_probe(key: str, bak: str) -> tuple:
            if not fx_ok or not run_script(dev, workdir, (
                    f"if command -v diff >/dev/null; then\n"
                    f"  if diff -q {bak} ~/.zshrc.fx >/dev/null; then echo 'export DEVBOX_{key}_OK=1' >> ~/.zshrc;\n"
                    f"  else echo 'export DEVBOX_{key}_BAD=1' >> ~/.zshrc; fi;\n"
                    f"else echo 'export DEVBOX_{key}_NA=1' >> ~/.zshrc; fi\n"), 3.0):
                return False, '终端未到位'
            time.sleep(1.0)
            names = zshrc_vars(mcp)
            hit = [v for v in names if v.startswith(f'DEVBOX_{key}_')]
            return f'DEVBOX_{key}_OK' in names, f'{bak} 与迁移前原貌{"一致" if f"DEVBOX_{key}_OK" in names else "不一致、缺失或无 diff"}: vars={hit}'

        bak_ok, bak_desc = backup_probe('BAKM', BACKUP_MIGRATE)
        record('E1-迁移备份', bak_ok, f'迁移专用备份落盘且为原貌={bak_ok}（{bak_desc}）')
        bak_ok, bak_desc = backup_probe('BAK', BACKUP_BAK)
        record('E1-备份', bak_ok, f'滚动备份此刻也是迁移前原貌={bak_ok}（{bak_desc}）')

        # ── E2 手动配置：brew 已装、官方 eval 行写在托管块外 → 纳入管理 ─────────────
        # 2.0.1 起不区分是谁装的 brew：块外的官方 eval 行收进托管块，位置沿用它在块外
        # 相对托管块的前后（这条在块前 → 写进块首）
        cold_start(dev, workdir, 'e2cs')
        put(FX_MANUAL, 'E2')
        ok, desc = env_is(mcp, 'none', 0, 0)
        record('E2-铺入', ok, f'手动配置夹具就位 → {desc}（期望 none / 0 / 0：块外的 eval 行不算已注册）')
        root = enter_brew_page(dev, workdir, 'e2')
        subs = [a['text'].strip() for a in dump.texts(root) if a['text'].strip() == SUBTITLE_USER]
        record('E2-提示', len(subs) == 0, 'brew 页不再提示"已自行配置 brew 环境"' if not subs else '旧提示仍在副标题里')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E2-纳入', ok, f'进入 brew 页后 → {desc}（期望 managed-before / 1 / 0：块外的 eval 行收进托管块，只有一条）')
        r1 = mcp_text(mcp, 'brew_priority', {'on': 'true'})
        ok1, desc1 = env_is(mcp, 'managed-after', 1, 0)
        r2 = mcp_text(mcp, 'brew_priority', {'on': 'false'})
        ok2, desc2 = env_is(mcp, 'managed-after', 1, 0)
        record('E2-开关', ok1 and ok2,
               f'开关开/关后 → {desc1} / {desc2}（开启时 eval 行排到 PATH 行之后；关闭只记偏好、不动行）；回执: {r1[:40]}…')

        # ── E2d 停在 brew 页时 ~/.zshrc 在别处被改：页面自动同步，不用重新进页 ──
        # 应用还停在 brew 页（上一步进页之后没有重启）；终端里把 eval 行写回托管块之外
        put(FX_MANUAL, 'E2d')
        time.sleep(15)
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E2-自动', ok, f'停在 brew 页，终端里改写 ~/.zshrc（eval 行在托管块外）→ 约 15 秒后 {desc}'
                             f'（期望 managed-before / 1 / 0：页面自动把它收进托管块，先后不变）')

        # ── E2b 手动配置 + 旧版残留：残留同样要迁移，块外的 eval 行同时收进来 ──────
        cold_start(dev, workdir, 'e2bcs')
        put(FX_MANUAL_LEGACY, 'E2b')
        ok, desc = env_is(mcp, 'none', 0, 6)
        record('E2b-铺入', ok, f'块外 eval 行 + 块内旧姿势 → {desc}（期望 none / 0 / 6）')
        enter_brew_page(dev, workdir, 'e2b')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E2b-迁移', ok, f'进入 brew 页后 → {desc}（期望 managed-before / 1 / 0：残留清掉、块内只有一条 eval 行）')

        # ── E2c 块外 eval 行 + 块内重复 eval 行：去重，只在块内留一条 ──
        cold_start(dev, workdir, 'e2ccs')
        put(FX_UNINSTALL, 'E2c')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E2c-铺入', ok, f'块外 eval 行 + 块内 eval 行 → {desc}（期望 managed-before / 1 / 0）')
        enter_brew_page(dev, workdir, 'e2c')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E2c-去重', ok, f'进入 brew 页后 → {desc}（期望 managed-before / 1 / 0：块外那条摘掉，块内仍只有一条）')
        got = cond_probes(dev, workdir, mcp, {
            'E2cO': f'[ "$(grep -cF \'{EVAL}\' ~/.zshrc)" -eq 1 ]',   # 全文件只剩一条 eval 行
        })
        record('E2c-块外', got is not None and got[0] == ['E2cO'],
               f'文件里只剩一条 eval 行: 达标={got[0] if got else None} 不达标={got[1] if got else None}')

        # ── E5 `devbox base` 块不被当成托管块 ────────────────
        cold_start(dev, workdir, 'e5cs')
        put(FX_BASE_FIRST, 'E5')
        ok, desc = env_is(mcp, 'none', 0, 0)
        record('E5-铺入', ok, f'base 块在前、托管块无 eval 行 → {desc}（期望 none / 0 / 0）')
        enter_brew_page(dev, workdir, 'e5')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E5-注册', ok, f'进入 brew 页后 → {desc}（期望 managed-before / 1 / 0：eval 行写进真正的托管块）')
        got = file_probes(dev, workdir, mcp, {
            'E5S': ('# >>> devbox base >>>', True),      # base 块起始标记还在
            'E5E': ('# <<< devbox base <<<', True),      # 结束标记还在
            'E5L': ('usr/local/lib', True),               # base 块里的 LD 行没被并走
        })
        record('E5-原样', got == ['E5S', 'E5E', 'E5L'], f'base 块的标记与内容原样保留: 命中={got}')

        # ── E6 缺结束标记的托管块自愈 ────────────────────────
        cold_start(dev, workdir, 'e6cs')
        put(FX_UNCLOSED, 'E6')
        ok, desc = env_is(mcp, 'none', 0, 1)
        record('E6-铺入', ok, f'缺结束标记、块内旧静态行 → {desc}（期望 none / 0 / 1：认领的旧姿势计入残留）')
        enter_brew_page(dev, workdir, 'e6')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E6-自愈', ok, f'进入 brew 页后 → {desc}（期望 managed-before / 1 / 0：补上结束标记、旧静态行已迁移）')
        gone = 'HOMEBREW_PREFIX' not in zshrc_vars(mcp)
        record('E6-旧静态行', gone, '迁移前的 HOMEBREW_PREFIX 静态行已清掉' if gone
               else f'HOMEBREW_PREFIX 静态行仍留在文件里: vars={zshrc_vars(mcp)}')
        got = file_probes(dev, workdir, mcp, {
            'E6E': ('# <<< ohpcd devenv <<<', True),     # 结束标记已补上
            'E6A': ('alias ll', True),                    # 其后的用户行保留
        })
        record('E6-闭合', got == ['E6E', 'E6A'], f'结束标记补上、用户行保留: 命中={got}')

        # ── E7 游离起始标记：其间的用户行不被圈进块 ───────────
        cold_start(dev, workdir, 'e7cs')
        put(FX_STRAY, 'E7')
        # 用户的 eval 行在两条标记之间——按真块判它在块外：进页前注册态 none、块内 0 条；
        # 打开 brew 页后收进真正的托管块（游离标记不圈它），两条用户 alias 原地不动
        ok, desc = env_is(mcp, 'none', 0, 0)
        record('E7-铺入', ok, f'游离 START + 用户行 + 真块 → {desc}（期望 none / 0 / 0）')
        enter_brew_page(dev, workdir, 'e7')
        ok, desc = env_is(mcp, 'managed-before', 1, 0)
        record('E7-纳入', ok, f'进入 brew 页后 → {desc}（期望 managed-before / 1 / 0：eval 行收进真正的托管块）')
        got = file_probes(dev, workdir, mcp, {
            'E7A': ('alias ll="ls -l"', True),            # 两条标记之间的用户 alias 还在
            'E7L': ('alias la="ls -a"', True),            # 块后的用户 alias 还在
        })
        record('E7-用户行', got == ['E7A', 'E7L'], f'两条用户 alias 都保留（游离标记不影响重写）: 命中={got}')

        if full:
            # ── E3b brew 被手动删除：进 brew 页自动摘掉悬空 eval 行 ──
            # 场景是"brew 没了之后用户进 brew 页"：先冷启动离开 brew 页（上一段刚进过），
            # 否则停在 brew 页时本体一没，页面自己就把行摘了，测不到"进页才摘"
            cold_start(dev, workdir, 'e3cs')
            # 本体目录改名藏起来（不 rm -rf：用户已装的包要原样回来）
            put(FX_DANGLING, 'E3b')
            ok, desc = env_is(mcp, 'managed-before', 1, 0)
            record('E3b-铺入', ok, f'块内 eval 行夹具就位 → {desc}（期望 managed-before / 1 / 0）')
            mv = mv_brew_away()
            if mv != 'moved':
                # 改名没生效：此刻设备上的 brew 就是用户那一份，往下任何一步（进页、卸载）
                # 的对象都是它——立即中止，交给 finally 还原 .zshrc
                why = '终端未到位，brew 未移走' if mv == 'terminal' else '三次改名核对都没生效'
                record('E3b', False, f'{why}——中止，不进入卸载流程')
                raise RuntimeError(f'brew not moved aside ({mv})')
            time.sleep(1)
            st = 'installed' if brew_installed(mcp) else 'uninstalled'
            if st != 'uninstalled':
                # 目录已经不在原位，应用却还认它装着——如实报出；原件在隐藏目录里，finally 会挪回
                record('E3b', False, '本体目录已改名，brew_list 仍报已装——中止，不进入卸载流程')
                raise RuntimeError('brew_list still reports installed after rename')
            ok, desc = env_is(mcp, 'managed-before', 1, 0)
            record('E3b-未进页', ok, f'brew 已移走、还没进 brew 页 → {desc}（期望 managed-before / 1 / 0：行要等进了页才摘）')
            # 到位判据只能用 brew 页独有的文字。「未安装」「已安装」不行：总览页上没装的工具
            # （Rust、Perl、PHP、Go……）各有一处「未安装」，HarmonyBrew 卡片也是「未安装」，拿它们做判据会把
            # 一直停在总览页误判成"已进页"，摘行也就不会被触发
            enter_brew_page(dev, workdir, 'e3b', markers=('HarmonyBrew 未安装',))
            # 进页那一刻页面显示的可能是上一次缓存的「已安装」；本体状态的重新检测和摘行在
            # 页面里的后台命令完成后才做——等到期望的状态出现为止
            ok, desc, waited = wait_env(mcp, 'none', 0, 0, 20.0)
            page_un = page_has_text(dev, workdir, 'e3b_chk', 'HarmonyBrew 未安装')
            record('E3b', ok and page_un,
                   f'手动移走 brew（brew={st}）后进 brew 页 → {desc}（期望 none / 0 / 0：悬空行已摘）；'
                   f'进页后查了 {waited:.0f} 秒达到；页面显示「HarmonyBrew 未安装」={page_un}')

            # ── E4 装完即注册（MCP 通道——不进应用） ─────────
            # 先冷启动：停在 brew 页时装完那一刻页面自己也会补 eval 行，分不清是不是安装流程写的
            cold_start(dev, workdir, 'e4cs')
            put(FX_BLOCK_ONLY, 'E4')
            ok, desc = env_is(mcp, 'none', 0, 0)
            record('E4-铺入', ok, f'干净块夹具就位 → {desc}（期望 none / 0 / 0）')
            before = mcp_text(mcp, 'get_task_progress')
            mcp_text(mcp, 'brew_install', idempotent=False)
            final = wait_task_done(mcp, INSTALL_TIMEOUT, before)
            time.sleep(3)
            e4_installed = brew_installed(mcp)
            ok, desc = env_is(mcp, 'managed-before', 1, 0)
            record('E4', ok and e4_installed and 'last: done:' in final,
                   f'MCP brew_install 终态: {final[:70]}；brew={"已装" if e4_installed else "未装"}；'
                   f'→ {desc}（期望 managed-before / 1 / 0）')

            # ── E3 UI 卸载：块内 eval 行摘净 ─────────────────
            # 卸载对象只能是 E4 装回来的那一份（用户的那份改名藏着）：E4 没装成就不点卸载
            if not e4_installed:
                record('E3', False, 'E4 没有装回 brew——不执行 UI 卸载')
                raise RuntimeError('nothing installed by E4')
            put(FX_DANGLING, 'E3')
            visit_brew_page(dev, workdir, 'e3')
            # 包管理器页危险区「卸载」（页区右侧，精确等值）→ 危险确认「确认卸载」
            if not click_exact(dev, workdir, 'e3_un', '卸载', (1200, 300, 3120, 2000)):
                record('E3', False, '卸载按钮未定位')
                raise RuntimeError('uninstall button')
            time.sleep(1.5)
            if not click_exact(dev, workdir, 'e3_conf', '确认卸载', (500, 500, 2600, 1900), settle=4.0):
                record('E3', False, '确认卸载按钮未定位')
                raise RuntimeError('confirm button')
            time.sleep(3)
            st = 'installed' if brew_installed(mcp) else 'uninstalled'
            ok, desc = env_is(mcp, 'none', 0, 0)
            record('E3', ok and st == 'uninstalled', f'UI 卸载后 brew={st}；→ {desc}（期望 none / 0 / 0）')

    except Exception as e:
        # 用例自身出错（驱动 / 断言代码抛异常）：记一条带调用栈尾部的 FAIL，报告照常落盘——
        # 否则异常直接冒出去，连一份报告都不留，只能从控制台日志倒查
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        # ── 还原（任何一步失败都走；每一步各自兜底，不让还原本身抛错盖掉原始失败） ──
        time.sleep(1)
        # ① full 模式：藏起来的 brew 本体装回原位（mv → mv → rm，顺序见 BREW_RESTORE_SCRIPT）。
        #    回位脚本可以重复执行（藏起来的目录已经不在时什么都不做）。回车偶尔丢失（见 mv_brew_away），
        #    所以送进去之后用探针核对，没回位就重送，最多三次
        brew_hidden_left = False
        if full:
            manual = f'手工执行: mv {BREW_HIDDEN} ~/.harmonybrew（若 ~/.harmonybrew 已存在，先把现状改名再挪）'
            got, sent = None, False
            for _ in range(3):
                if not term(BREW_RESTORE_SCRIPT, 5.0):
                    continue
                sent = True
                # 藏起来的本体必须已经回到原位。残留在隐藏目录 = 三步里有一步挪不动（原件没丢，
                # 但此刻 brew 不在原位）——必须报出来，且不能走 ③ 的"本体不在就重装"另装一份
                try:
                    got = cond_probes(dev, workdir, mcp, {
                        f'BRK{TAG}': '[ -e ~/.harmonybrew/bin/brew ]',               # brew 回到原位
                        f'BRN{TAG}': f'[ ! -e {BREW_HIDDEN} ]',                      # 隐藏目录已让出
                        f'BRO{TAG}': f'[ ! -e ~/.harmonybrew.devtest-old-{TAG} ]',   # 临时目录已删
                    })
                except Exception as e:
                    got = None
                    print(f'RESTORE-brew 本体核对异常（{e}）')
                if got is not None and f'BRK{TAG}' in got[0] and f'BRN{TAG}' in got[0]:
                    break
                time.sleep(2)
            if not sent:
                record('RESTORE-brew', False, f'终端未到位——{manual}')
                brew_hidden_left = True   # 回位没执行：原件多半还在隐藏目录
            else:
                ok, bad = got if got is not None else ([], [])
                # 读不回（终端未到位）时回位结果未知：按"原件可能还在隐藏目录"处理——
                # 否则会走 ② 另装一份，把原位占住，原件反而挪不回来
                brew_hidden_left = got is None or f'BRN{TAG}' in bad
                unread = ('；结果读不回（终端未到位）' if got is None else
                          '；部分探针读不回' if len(ok) + len(bad) < 3 else '')
                record('RESTORE-brew', got is not None and len(ok) == 3,
                       f'本体回位核对: 达标={ok} 不达标={bad}{unread}' + (f'——{manual}' if got is None or bad else ''))
        # ② 本体不在而运行前在 → 经 MCP 装回。装回和下一步的开关回拨都会让应用改写 ~/.zshrc 的托管块，
        #    所以都放在"从备份还原文件"**之前**：先做这两步、最后整份还原，留在设备上的才是用户文件的原貌
        #    （先还原再做这两步的话：刚还原好的文件又被改写，备份却因为"终态一致"被删掉）
        try:
            brew_ok = brew_installed(mcp)
        except Exception as e:
            brew_ok = None
            print(f'RESTORE: brew_list 回执异常（{e}）')
        if brew_hidden_left:
            # 原件还在隐藏目录里：重装会把原位占住，原件反而挪不回来
            record('RESTORE-重装', False, f'原件仍在 {BREW_HIDDEN}（或回位未执行），不另装新的一份——'
                                          f'手工: mv {BREW_HIDDEN} ~/.harmonybrew')
        elif brew_ok is False and initial_installed:
            print('还原前重装 HarmonyBrew…')
            try:
                before = mcp_text(mcp, 'get_task_progress')
                mcp_text(mcp, 'brew_install', idempotent=False)
                reinstall = wait_task_done(mcp, INSTALL_TIMEOUT, before)
                time.sleep(3)
                brew_ok = brew_installed(mcp)
            except Exception as e:
                reinstall = f'error: {e}'
            record('RESTORE-重装', brew_ok is True,
                   f'brew 重装终态: {reinstall[:70]}；brew={"已装回" if brew_ok else "未装回"}')
        # ③ 开关拨回运行前的状态（文件随之按开关落位）
        switch_back()
        # ④ ~/.zshrc ← 运行前的备份。**无条件**：备份就是用户文件的原貌（本体没装回时它可能含指向
        #    不存在 brew 的 eval 行——那也是原貌，由 ② 的结论负责说明）
        restored, verified = restore_verified(dev, workdir, mcp)
        if not restored:
            record('RESTORE', False, restore_unfinished_text())
        # ⑤ 核对终态
        restore_ok = False
        if restored:
            try:
                after = brew_env(mcp)
                restore_ok = verified and after == initial
                record('RESTORE', restore_ok,
                       f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过/读不回"}；'
                       f'state={after[0]} evalLines={after[1]} legacy={after[2]}（运行前 {initial}）')
            except Exception as e:
                record('RESTORE', False, f'~/.zshrc 已从备份还原，但终态核对失败（MCP: {e}）')
        # ⑥ 清理（总是执行）：探针脚本/夹具副本/临时文件/本轮产生的迁移备份，应用备份挪回原位
        if not term(UNASIDE_SCRIPT, 4.0):
            record('RESTORE-清理', False, f'终端未到位——手工：把 *.devtest-pre-{TAG} 改回原名；'
                                           f'删除 ~/.zshrc.fx ~/.devtest_probe.sh {BACKUP_MIGRATE}')
        # ⑦ 备份只在"已还原、逐字节核对通过、终态一致"后删除；否则留在设备上——它是用户文件的原貌
        if restore_ok:
            term(f'rm -f {BACKUP}\n', 1.5)
        elif restored:
            record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
        try:
            dev.screenshot('evalenv_final')
        except Exception:
            pass
        # 测试期间新开的终端标签页关掉（只影响整洁，不计入结论）
        terminal.finish(dev, workdir)

    return report(results)


def report(results) -> int:
    ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
    rp = f'{ROOT}/reports/case_brew_evalenv_{ts}.md'
    os.makedirs(f'{ROOT}/reports', exist_ok=True)
    with open(rp, 'w', encoding='utf-8') as f:
        f.write(f'# brew 终端环境注册（eval 行）用例 {ts}\n\nMODE={MODE or "off"}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
        for aid, st, note in results:
            f.write(f'| {aid} | {st} | {note} |\n')
    fails = sum(1 for _, st, _ in results if st == 'FAIL')
    skips = sum(1 for _, st, _ in results if st == 'SKIP')
    print(f'\n报告: {rp}\nPASS {len(results)-fails-skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
    return fails


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
