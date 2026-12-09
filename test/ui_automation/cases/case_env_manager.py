"""
case_env_manager.py —— 环境变量页的增删改查 / 排序 / 同步 / 只读定义 E2E

被测的是 docs/产品需求文档.md §3.6 的规则（brew 开关联动、PATH 跨 Homebrew 排序由
case_brew_priority.py 覆盖，这里不重复）：
  · DevBox 写入的和用户写的 export 放在同一个列表里；自己写在文件顶层的定义可以编辑、
    上移、下移、删除，改动先记在页面上，点「保存」才写文件
  · 只写在条件 / 循环 / 函数里的定义只展示：不给编辑和删除，换值走「新增自己的定义」
    （在托管块之外追加一条自己的行，后出现的生效）；补了自己的定义以后仍不给删除
  · 定义里有 DevBox 不解析的写法（一行里定义多个变量等）的变量标「只读」，不给编辑
  · 同步：目标文件与源文件保持一致——源文件的 DevBox 托管块整块按原文复制过去（目标文件里已有
    托管块的原位更新），目标文件缺少的变量逐字复制（直接落盘）；再同步一次不再写入
  · 文件末尾有没写完的结构时不往末尾追加新行，用 toast 说明原因

操作走界面，断言走两类真值：
  界面 dump   详情里的来源芯片、按钮、「第 N 行」定义行、toast 文案、右下角编辑区的「未保存 / 撤销 / 保存」
  文件实况    设备 → 主机只有 get_env_info 这一条只读通道，而且只回 ~/.zshrc 里前 40 个
              export 名。探针把判定结果写成 export 行放在 ~/.zshrc 开头读回（zshrc_probes），
              判定表达式里可以读任何文件（同步那一步查的是 ~/.bashrc）

⚠ 本用例直接改写设备上真实的 ~/.zshrc；同步那一步还会改写 ~/.bashrc（目标文件缺少的变量、
  源文件的 DevBox 托管块会被写进去，含用户自己的变量）。开始前两个文件都备份到 *.devtest-bak-<时刻> 并逐字节
  核对，应用的备份文件（.zshrc.bak-devenv / .bashrc.bak-devenv）挪到 *.devtest-pre-<时刻>；
  结束时（finally，中途失败也走）两个文件整份从备份还原并逐字节核对——不靠界面逐项撤销。
  还原并核对通过，备份文件才删除；还原不了 / 核对不过则记 RESTORE FAIL、备份留在设备上
  并给出手工命令。设备上没有 ~/.bashrc 时，同步那一步用临时建的一个空文件：结束时删除它和应用在
  这一轮为它建的 ~/.bashrc.bak-devenv，还原成「原先没有这两个文件」（只删认得出的内容，见 restore_env）。
  逐字节核对在设备上做，结果经 ~/.zshrc 开头的探针行读回（设备 → 主机只有 get_env_info 这
  一条只读通道，它只回前 40 个 export 名）；核对不通过的那条路径上，被核对的文件不会被改动。
  往 ~/.zshrc 整份写内容（标记行、探针结果行、还原）都是先写副本、读回核对、再改名换上去，
  不会留下写了一半的文件（replace_file_script）。备份阶段中止时按内容收尾（pre_abort_script）：
  核对通过之前不删备份。

断言矩阵：
  E0    备份逐字节校验通过（.zshrc；.bashrc 存在时一并备份）
  E1    夹具：文件顶层相邻的两条自己的定义（A=1、B=2）→ 详情标「自己的定义」、列出原文和
        行号，底部有 编辑 / 上移 / 下移 / 删除，没有「新增自己的定义」
  E2    新增变量（值 x:y）→ 未保存态、详情标「新增」、生效值分成两段；保存后文件里是
        export N='x:y'（DevBox 写入的纯文本值带单引号）
  E3    改值：多值变量在编辑弹窗里一段值一个输入框。改第一段 → 「已修改」；保存后
        文件里是 export N='z:y'，原来的 'x:y' 不在了
  E3b   删掉一段（该行行尾的 ✕）→ 保存后文件里只剩 export N='z'
  E3c   添加一个值（「+ 添加值」→ 新行填 w）→ 保存后文件里是 export N='z:w'
  E3d   值内换位（第二段行尾的 ↑）→ 保存后文件里是 export N='w:z'
  E4    打开编辑弹窗，字段都不改直接「保存」→ 页面不进入未保存态
  E5    上移：B 与相邻的 A 交换位置；保存后文件里 B 在 A 之前
  E6    删除 → 确认弹窗 → 保存后文件里不再有这个变量
  E7    同步到 ~/.bashrc（弹窗默认目标）：toast「已同步 …」，~/.bashrc 里出现逐字复制的 A、B 两行；
        源文件（~/.zshrc）里有 DevBox 托管块时，~/.bashrc 里的托管块与源文件的逐行相同，A、B 两行
        排在它后面；紧接着再同步一次，提示「无需同步」。源文件里有 DevBox 不能同步的定义（用户自己
        文件里的）时整次同步不执行——toast 点名的不是本用例的变量就如实记 SKIP。
        旧版同步写进目标文件的拼接值会被清掉，这一条没有用例：那一行的内容取决于源文件当时的值，
        用例里事先写不出来
  E8a   夹具：只写在 if 里的定义（C）→ 详情标「写在条件 / 循环 / 函数里」，定义行标
        「条件 / 循环 / 函数里」；没有编辑和删除，只有「新增自己的定义」
  E8b   「新增自己的定义」填 9 → 保存后文件里多一条顶层的 export C='9'，条件里那一行原样保留
  E8c   此后 C 的详情有编辑、仍然没有删除
  E8d   夹具：一行里定义两个变量（L、L2）→ 标「只读」、说明里有「不解析的写法」、没有编辑
  E9    文件末尾留一个没闭合的 if → 新增变量被拦下：toast「末尾有没写完的内容」（取界面内容太慢、
        提示没留在里面时，看点击时设备的连拍）、页面不进入未保存态、文件里没有这个变量
        （DEVBOX_ENV_STEPS=E9 可以只跑这一步）
  RESTORE  两个文件从备份还原并逐字节核对；~/.zshrc 还要确认本轮写进文件开头的探针行都已清掉

文件实况的判据只看"某个固定串在不在文件里"和"两行的先后"，不比对整份文件。
探针会改写 ~/.zshrc 的开头（增删结果行）→ 页面快照随之过期：探针之后要在页面上保存，
必须先让页面重新读取（reload_env_page）。

界面定位一律按文字，区域按 3120×2080 标定（见 case_brew_priority.py）；这些区域是按布局
推算的，首次真机运行时先校准。

用法：DEVBOX_ENV_MANAGER=1 python cases/case_env_manager.py [workdir]
  默认不跑（改写的是设备上真实的文件），run_all.py 里记 SKIP；开启方式同上一行
"""

import sys, os, re, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import burst, dump, terminal
from core.mcp import McpClient
# 备份挪移 / 清理脚本、MCP 封装与另两个用例同一套（同一个模块对象 → 同一个本轮后缀 TAG：备份文件名、
# 挪开的文件名各用例一致）。备份的逐字节核对不用那里追加在 ~/.zshrc 末尾再读回的办法，见 cmp_script
# 路径校验、逐字节比较、整份替换文件的脚本片段也在那里（各用例共用）
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, TAG, run_script,  # noqa: F401
                               mcp_text, zshrc_vars, KEEP_SUFFIX, replace_file_script,
                               path_arg as _path, same_files, same_output)
import case_brew_priority as bp

ROOT = os.path.dirname(_HERE)
# 变量名带本轮标识（日期_时刻_进程号）：设备上已有同名变量（上一轮中断的残留）时"新增"会被
# "变量名已存在"拒掉，而断言只看"文件里有这个名字"——会空过
_TS = TAG
# 默认不跑（见文件头的 ⚠）：只有 DEVBOX_ENV_MANAGER=1 时才动设备上的文件
MODE = os.environ.get('DEVBOX_ENV_MANAGER', '').strip().lower()


def fx(suffix: str) -> str:
    """本轮用的变量名"""
    return f'DEVBOX_EM_{_TS}_{suffix}'


VA, VB, VN, VC, VL, VL2, VT = (fx(s) for s in ('A', 'B', 'N', 'C', 'L', 'L2', 'T'))
BRC_BAK = f'~/.bashrc.devtest-bak-{TAG}'
BRC_BAK_NAME = f'.bashrc.devtest-bak-{TAG}'
BRC_PRE = f'.bashrc.bak-devenv.devtest-pre-{TAG}'   # 应用的 ~/.bashrc.bak-devenv 挪开后的名字
# 比对结果文件（设备侧，本轮专属名，结束时删）：备份与原文件是否逐字节相同，在设备上比对，
# 结果先写进这里，再经 ~/.zshrc 开头的探针行读回——比对这一步不改动任何被核对的文件
RC_BAK = f'~/.devtest-rc-zsh-{TAG}'
RC_BRC = f'~/.devtest-rc-brc-{TAG}'
RC_RST = f'~/.devtest-rc-rst-{TAG}'
RC_FILES = f'{RC_BAK} {RC_BRC} {RC_RST}'
EMARK = '~/.zshrc.devtest-emark'                    # 往 ~/.zshrc 开头写标记行时用的临时文件
ABORT_TMP = '~/.zshrc.devtest-abort'                # 备份阶段中止时核对用的临时文件（见 pre_abort_script）
# ~/.zshrc 备份核对通过后写在文件开头的标记名。只能含字母数字（mark_script / drop_if_same_script 的要求）：
# TAG 里的下划线去掉，剩下的日期、时刻、进程号仍然各不相同
BAK_KEY = 'BAK' + TAG.replace('_', '')
CLEAN_TMP_SCRIPT = f'rm -f {RC_FILES} {EMARK}{KEEP_SUFFIX} {ABORT_TMP} ~/.bashrc{KEEP_SUFFIX}\n'
TOAST_TAIL = '没写完的内容'       # openTailText 里的片段（toast 会折行，取不会断开的短串）
TOAST_SYNCED = '已同步'
# 连拍里某一张和点击前的画面相差这么多个像素（缩到 1/4 后计数）= 屏幕上出现了提示：
# 提示出现的那几张相差 5304 个像素，提示消失后的几张相差 55–62 个
TOAST_PX = 3000
# DEVBOX_ENV_STEPS=E9  → 只跑列出的步骤（逗号分隔），其余记 SKIP；准备、备份和还原照常执行。
# 电脑很忙、某一步没有拍到提示时，用它单独重跑那一步
ONLY = {s.strip() for s in os.environ.get('DEVBOX_ENV_STEPS', '').split(',') if s.strip()}
CHIP_OWN = '自己的定义'
CHIP_COND = '写在条件 / 循环 / 函数里'
CHIP_LOCKED = '只读'
CHIP_NEW = '新增'
CHIP_MODIFIED = '已修改'
ROW_COND = '条件 / 循环 / 函数里'  # 定义行上的来源芯片
BTN_OWN = '新增自己的定义'
DIALOG_REGION = (500, 300, 3120, 1800)   # 居中弹窗里的标题


# ─── 生成脚本 / 判定表达式（纯函数）────────────────────

def fixture_script(lines) -> str:
    """把若干行追加到 ~/.zshrc 末尾的脚本（经 run_script 落成文件后用 zsh 执行）。
    先补一个换行：原文件末尾没有换行时，追加的第一行会粘在它原来最后一行的后面。
    行内容放在单引号里，所以不能含单引号"""
    out = 'echo >> ~/.zshrc\n'
    for ln in lines:
        if "'" in ln:
            raise ValueError(f'夹具行不能含单引号: {ln}')
        out += f"echo '{ln}' >> ~/.zshrc\n"
    return out


def brc_aside_script(aside: bool) -> str:
    """应用的 ~/.bashrc.bak-devenv 挪开（aside=True）/ 挪回（aside=False）。同步会写 ~/.bashrc，
    页面写之前会覆盖这份备份——用户原有的那份先挪开"""
    if aside:
        return f'if [ -e ~/.bashrc.bak-devenv ]; then mv ~/.bashrc.bak-devenv ~/{BRC_PRE}; fi\n'
    return f'if [ -e ~/{BRC_PRE} ]; then mv -f ~/{BRC_PRE} ~/.bashrc.bak-devenv; fi\n'


def _plain(text: str, what: str, spaces: bool = False) -> str:
    """判定表达式里按字面匹配的部分：不能含正则 / shell 的特殊字符（空格只在 spaces=True 时允许）"""
    pattern = r'[A-Za-z0-9:._/=-]*' if not spaces else r'[A-Za-z0-9:._/= -]*'
    if not re.fullmatch(pattern, text):
        raise ValueError(f'{what} 只能含字母数字和 : . _ / = -（{"以及空格" if spaces else "不含空格"}）: {text}')
    return text


def cond_has_quoted(name: str, value: str) -> str:
    """「~/.zshrc 里有一行 export name='value'」的判定。DevBox 写入的不含 $ 的值带单引号；
    判定表达式本身要放进单引号里，单引号用 . 匹配"""
    return f"grep -q '^export {_plain(name, '变量名')}=.{_plain(value, '值')}.$' ~/.zshrc"


def cond_absent(name: str) -> str:
    """「~/.zshrc 里没有 export name=」的判定"""
    return f'[ "$(grep -c "^export {_plain(name, "变量名")}=" ~/.zshrc)" -eq 0 ]'


def cond_count_ge(name: str, n: int) -> str:
    """「~/.zshrc 里至少有 n 行 export name=」的判定（带缩进的也算）"""
    return f'[ "$(grep -c "export {_plain(name, "变量名")}=" ~/.zshrc)" -ge {n} ]'


def _lineno(name: str) -> str:
    return '"$(grep -n "^export ' + _plain(name, '变量名') + '=" ~/.zshrc | head -n 1 | cut -d: -f1)"'


def cond_line_before(first: str, second: str) -> str:
    """「first 的第一行在 second 的第一行之前」的判定。行号取不到（空串）时不算成立"""
    a, b = _lineno(first), _lineno(second)
    return f'[ -n {a} ] && [ -n {b} ] && [ {a} -lt {b} ]'


def cond_brc_has(line: str) -> str:
    """「~/.bashrc 里有一行与 line 完全相同」的判定（同步是逐字复制）"""
    return f"grep -qxF '{_plain(line, '变量行', spaces=True)}' ~/.bashrc"


def cond_brc_same_as_backup() -> str:
    """「~/.bashrc 与本轮备份逐字节相同」的判定"""
    return same_files('~/.bashrc', '~/' + BRC_BAK_NAME)


def cond_has_block(path: str) -> str:
    """「文件里有 DevBox 托管块（起始、结束两条标记行都在）」的判定"""
    return (f"grep -qxF '{bp.BLOCK_START}' {_path(path, '文件路径')} "
            f"&& grep -qxF '{bp.BLOCK_END}' {_path(path, '文件路径')}")


def block_lines_cmd(path: str) -> str:
    """命令：把文件里的 DevBox 托管块（起始标记到结束标记，两条标记行也在内）按行取出来。
    取不到标记的行号时什么都不输出：行号是空串时不能拿去做算术（zsh 里算式出错会中止整个脚本），
    所以先判非空再取"""
    p = _path(path, '文件路径')
    start = f"$(grep -nF '{bp.BLOCK_START}' {p} | head -n 1 | cut -d: -f1)"
    end = f"$(grep -nF '{bp.BLOCK_END}' {p} | head -n 1 | cut -d: -f1)"
    return (f'{{ n={start}; m={end}; [ -n "$n" ] && [ -n "$m" ] '
            f'&& tail -n +"$n" {p} | head -n $((m - n + 1)); }}')


def cond_block_same() -> str:
    """「~/.bashrc 里的 DevBox 托管块与 ~/.zshrc 里的逐行相同」的判定。两个文件里没有托管块时
    两边都取不出内容，同样算相同——要不要按这一条下结论由调用方先看两个文件里有没有托管块"""
    return same_output(block_lines_cmd('~/.zshrc'), block_lines_cmd('~/.bashrc'))


def cond_brc_after_end(line: str) -> str:
    """「~/.bashrc 里 line 这一行排在 DevBox 托管块的结束标记之后」的判定（行号取不到时不算成立）"""
    at = f'"$(grep -nF \'{_plain(line, "变量行", spaces=True)}\' ~/.bashrc | head -n 1 | cut -d: -f1)"'
    end = f'"$(grep -nF \'{bp.BLOCK_END}\' ~/.bashrc | head -n 1 | cut -d: -f1)"'
    return f'[ -n {at} ] && [ -n {end} ] && [ {at} -gt {end} ]'


def cmp_script(result: str, original: str, backup: str) -> str:
    """在设备上比对 backup 与 original 是否逐字节相同，结果 OK / BAD 写进 result 文件。
    这一步只读 original、只写 result：被核对的文件本身一个字节都不动。backup 不存在也算 BAD"""
    result = _path(result, '文件路径')
    return f'if [ -e {_path(backup, "文件路径")} ] && {same_files(original, backup)}; then echo OK > {result}; else echo BAD > {result}; fi\n'


def rc_is_ok(result: str) -> str:
    """探针条件：result 文件里记的是 OK"""
    return f'[ "$(<{_path(result, "文件路径")})" = OK ]'


def mark_script(key: str, result: str) -> str:
    """result 里是 OK 时，在 ~/.zshrc 开头写一条标记行，经 get_env_info 读回（它只回文件里前
    40 个 export 名，所以写在开头）。不是 OK 时什么都不做：这时没有核对过的备份，用户的文件
    不能动。标记行已经在了（脚本重送）就不再写。标记行连同原文件先写进临时文件，读回核对后
    整份换上去（replace_file_script）：不会出现写了一半的 ~/.zshrc"""
    if not re.fullmatch(r'[A-Za-z0-9]+', key):
        raise ValueError(f'标记名只能含字母数字: {key}')
    return (f'if [ "$(<{_path(result, "文件路径")})" = OK ] && ! grep -q \'^export DEVBOX_{key}_OK=1$\' ~/.zshrc; then\n'
            f"  {{ echo 'export DEVBOX_{key}_OK=1'; cat ~/.zshrc; }} > {EMARK} && "
            f"{replace_file_script(EMARK, '~/.zshrc')} && rm -f {EMARK}\n"
            'fi\n')


def drop_if_same_script(backup: str, original: str, result: str) -> str:
    """original 与 backup 逐字节相同时删除 backup（它只是多余的一份），结果写进 result 文件：
    OK = 备份已删除（或者本来就不存在）；BAD = 两者不同，备份保留。original 本身不动"""
    backup, result = _path(backup, '文件路径'), _path(result, '文件路径')
    return (f'if [ -e {backup} ] && ! {same_files(original, backup)}; then echo BAD > {result}; '
            f'else rm -f {backup}; echo OK > {result}; fi\n')


def restore_script(src: str, dst: str) -> str:
    """把 dst 的内容整份换回 src（本轮备份）的内容，src 保留。换法见 replace_file_script"""
    return replace_file_script(src, dst) + '\n'


def pre_abort_script(key: str, backup: str, rc_files: str) -> str:
    """备份阶段中止时在设备上的收尾（aside=True 的路径，见 abort_pre）。只按内容判断，不看标记行在不在：
    ① ~/.zshrc 与备份逐字节相同 → 文件没被动过，备份是多余的一份，删掉；
    ② 去掉标记行之后与备份相同（文件只多了标记行）→ 拿备份还原，还原后核对一致才删备份；
    ③ 其余情况不动 ~/.zshrc，备份保留，交给用户核对——不同的原因说不清：可能是别的程序刚改过
      这个文件，拿旧备份盖上去会丢掉这些改动；也可能文件损坏了，这时备份是仅有的完整副本。
    不要"标记行在才还原、不管还原没还原成都删备份"：标记行写到一半时文件是半截的、里面没有完整的
    标记行，于是不还原、备份照删，用户就没有完整的副本了。
    核对用的结果文件、临时文件总是删掉"""
    if not re.fullmatch(r'[A-Za-z0-9]+', key):
        raise ValueError(f'标记名只能含字母数字: {key}')
    backup = _path(backup, '文件路径')
    files = ' '.join(_path(f, '文件路径') for f in rc_files.split())
    return (f'if {same_files("~/.zshrc", backup)}; then\n'
            f'  rm -f {backup}\n'
            f'else\n'
            f"  grep -v -e '^export DEVBOX_{key}_OK=1$' ~/.zshrc > {ABORT_TMP}\n"
            f'  if [ -e {backup} ] && {same_files(ABORT_TMP, backup)} '
            f'&& {replace_file_script(backup, "~/.zshrc")} && {same_files("~/.zshrc", backup)}; then\n'
            f'    rm -f {backup}\n'
            f'  fi\n'
            f'fi\n'
            f'rm -f {ABORT_TMP} {files}\n')


def probe_names(names) -> list:
    """export 名里像探针结果行的那些（export DEVBOX_…_OK=1 / _BAD=1）"""
    return [v for v in names if re.fullmatch(r'DEVBOX_[A-Za-z0-9]*_(OK|BAD)', v)]


def value_rows(root) -> list:
    """编辑弹窗里的值行（按 y 升序），每行 {'text', 'input', 'up', 'down', 'remove'}：
    input 是该行输入框的中心（实际坐标），其余是该行行尾按钮的中心（这一行没有这个按钮时为 None）。
    多值变量在弹窗里一段值一个输入框：dialog_inputs 的第 0 个是变量名，之后每个是一段值"""
    rows = []
    for c in bp.dialog_inputs(root)[1:]:
        row = {'input': c, 'up': None, 'down': None, 'remove': None}
        for a in dump.texts(root):
            key = {'↑': 'up', '↓': 'down', '✕': 'remove'}.get(a.get('text', ''))
            b = bp._bounds(a) if key else None
            if b and bp._center(b)[0] > c[0] and abs(bp._center(b)[1] - c[1]) <= 30:
                row[key] = bp._center(b)
        rows.append(row)
    for a in dump.nodes_by_type(root, 'TextInput'):
        b = bp._bounds(a)
        for row in rows:
            if b and row['input'] == bp._center(b):
                row['text'] = a.get('text', '')
    return rows


def add_variable_now(dev, workdir, tag, name, value, shots: int = 12):
    """新增变量、点「添加」。点的同时让设备连拍 shots 张（core/burst.py）：被拦下时的提示约 2 秒即逝，
    电脑很忙时取一次界面内容要 4 秒左右，提示来不及留在里面；连拍由设备自己进行，不受电脑快慢影响。
    返回 (点完之后马上取的 dump, 连拍的本地文件)；弹窗没走完返回 (None, [])"""
    before = bp.remember_buttons(workdir, f'{tag}_m')
    if not bp.file_row_button(dev, workdir, f'{tag}_nb', '新增变量', settle=1.8):
        return None, []
    pts = bp.dialog_inputs(dump.fresh_dump(workdir, f'{tag}_dlg'))
    if len(pts) < 2:
        return None, []
    bp.type_into(dev, pts[0], name)
    bp.type_into(dev, pts[1], value)
    time.sleep(0.6)
    # 弹窗里的「添加」= 打开弹窗之后新出现的那个（页面里同名的按钮也还在 dump 里），同 bp.dialog_click；
    # 这里先找准位置再开拍、再点，点击一定落在连拍开始之后
    old = {(r[0] // 12, r[1] // 12) for r in before.get('添加', [])}
    hit = None
    for r in bp.dialog_buttons(dump.fresh_dump(workdir, f'{tag}_ok_sub'), '添加'):
        if (r[0] // 12, r[1] // 12) not in old:
            hit = r
            break
    if hit is None:
        return None, []
    proc = burst.start(tag, shots)
    bp._click_r(dev, hit, 0.0)
    root = dump.fresh_dump(workdir, f'{tag}_toast')
    return root, burst.collect(proc, workdir, tag, shots)


def texts_with(root, *subs) -> list:
    """dump 里含有这些片段之一的文字（输入框除外）"""
    out = []
    for a in dump.texts(root):
        t = a.get('text', '')
        if bp._is_input(a) or not any(s in t for s in subs):
            continue
        out.append(t)
    return out


def main(workdir: str) -> int:
    if MODE != '1':
        return report([('PRE', 'SKIP', '默认不跑（会改写设备 ~/.zshrc 和 ~/.bashrc）。开启：DEVBOX_ENV_MANAGER=1')])
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note, status=None):
        st = status or ('PASS' if ok else 'FAIL')
        results.append((aid, st, note))
        print(f'{aid}: {st} {note}')

    def skip(note):
        results.append(('PRE', 'SKIP', note))
        print(f'PRE: SKIP {note}')
        return report(results)

    # PRE：先启动应用（托盘进程随持久化 MCP 开关拉起——刚装机时必经）
    dev.restart_app(wait=9.0, test_mode=True)
    time.sleep(2)
    bp.dismiss_overlays(dev, workdir, 'em_pre')
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动/开关关）')
        return report(results)
    names0 = zshrc_vars(mcp)
    # 运行前文件里就有的探针样式变量名（上一轮中断留下的）：结束时的"本轮探针行都已清掉"以它为基准
    stale_probes = set(probe_names(names0))
    leftovers = [v for v in names0 if v.startswith('DEVBOX_EM_')]
    if leftovers:
        print(f'提示：设备上已有探针样式的变量 {leftovers}（上一轮中断的残留？）——本轮变量名带时间戳 {_TS}，不与之冲突')

    def term(script: str, wait: float = 3.0) -> bool:
        """终端执行一段脚本（落文件 → zsh 执行），异常不外抛"""
        try:
            return run_script(dev, workdir, script, wait)
        except Exception as e:
            print(f'终端通道异常（{e}）')
            return False

    def probes(checks: dict):
        """~/.zshrc 文件实况探针 → (成立的 KEY, 不成立的 KEY)；探针没读回返回 None"""
        try:
            return bp.zshrc_probes(dev, workdir, mcp, 'em', checks)
        except Exception as e:
            print(f'探针异常（{e}）')
            return None

    def abort_pre(msg: str, aside: bool) -> int:
        """备份阶段中止。aside=True：应用的 ~/.zshrc 备份已经挪开，~/.zshrc 的备份已经尝试建立并核对。
        这时 ~/.zshrc 只可能被本用例动过一处：核对通过后写在文件开头的标记行。收尾按内容判断
        （pre_abort_script）：文件与备份相同 → 备份是多余的一份，删掉；文件去掉标记行之后与备份
        相同 → 拿备份还原，还原后核对一致才删备份；其余情况不动文件、备份保留，交给用户核对。
        不要采用"标记行在才还原、不管还原成没成都删备份"的做法"""
        record('PRE', False, msg)
        if aside:
            if not term(pre_abort_script(BAK_KEY, BACKUP, RC_FILES), 3.0):
                record('PRE-清理', False, f'终端未到位——手工：{BACKUP} 与 ~/.zshrc 相同就删除它；不同就先核对，'
                                          f'确认 ~/.zshrc 开头只多了一行 export DEVBOX_{BAK_KEY}_OK=1 时删掉这一行')
            if not term(UNASIDE_SCRIPT, 3.0):
                record('PRE-清理', False, '终端未到位——手工：把 *.devtest-pre-* 改回原名（去掉后缀）')
        terminal.finish(dev, workdir)
        return report(results)

    def zshrc_backup_ok() -> bool:
        """~/.zshrc 的备份与原文件逐字节相同，并且这个结果读回了 → True。
        比对在设备上做，结果先落文件，核对通过才在 ~/.zshrc 开头写标记行（见 cmp_script / mark_script）。
        脚本可以重复执行：读不回时重送，最多 3 次（终端窗口不在前台时脚本没有执行）"""
        script = cmp_script(RC_BAK, '~/.zshrc', BACKUP) + mark_script(BAK_KEY, RC_BAK)
        for _ in range(3):
            if not term(script, 2.5):
                return False
            time.sleep(1.0)
            try:
                if f'DEVBOX_{BAK_KEY}_OK' in zshrc_vars(mcp):
                    return True
            except Exception as e:
                print(f'备份核对的标记读回异常（{e}）')
            time.sleep(2.0)
        return False

    # 备份（还原用）+ 应用备份挪到一旁 + 备份逐字节核对：本用例改写真实的 ~/.zshrc，
    # 没有确认可用的还原通道就不开工
    if not term(f'cp ~/.zshrc {BACKUP}\n', 2.5):
        return abort_pre('终端未到位，~/.zshrc 未备份——中止（未改动任何文件）', aside=False)
    if not term(ASIDE_SCRIPT, 3.0):
        return abort_pre(f'已备份到 {BACKUP}，但终端未到位、应用备份未挪开——中止', aside=False)
    if not zshrc_backup_ok():
        return abort_pre(f'备份没有落盘，或与 ~/.zshrc 逐字节核对不一致、结果读不回——中止；'
                         f'收尾按内容核对：{BACKUP} 与 ~/.zshrc 相同时已删除；~/.zshrc 只多了标记行时已还原并删除；'
                         f'其余情况 ~/.zshrc 没有动，备份保留在设备上，请核对后删除', aside=True)
    record('E0', True, f'~/.zshrc 已备份到 {BACKUP} 并逐字节核对一致')

    # 同步那一步的目标文件：存在 → 备份（备份 + 逐字节核对 + 应用的备份挪开）并核对通过才做；
    # 不存在 → 临时建一个空的 ~/.bashrc（结束时删除，还原成"原先没有这个文件"）
    got = probes({'BRCX': '[ -e ~/.bashrc ]', 'BRCBK': '[ -e ~/.bashrc.bak-devenv ]'})
    brc_state = 'none'      # none = 没有动 ~/.bashrc；aside = 备份文件建了 / 应用的备份挪开了，但没有核对通过；
                            # backed = 备份已逐字节核对；created = 原本没有这个文件，这一轮临时建了空的并读回核对；
                            # created-unverified = 临时建的命令已送出，但没能读回核对（结束时同样清理）
    brc_aside = False       # 应用的 ~/.bashrc.bak-devenv 已挪开（结束时必须挪回，不管备份有没有核对通过）
    if got and 'BRCX' in got[0]:
        if not term(f'cp ~/.bashrc {BRC_BAK}\n', 2.5):
            record('E0-BASHRC', False, '~/.bashrc 存在，但终端未到位、没能备份——同步那一步不做')
        else:
            brc_state = 'aside'
            if not term(brc_aside_script(True), 2.5):
                record('E0-BASHRC', False, '~/.bashrc 已备份，但终端未到位、应用的备份没有挪开——同步那一步不做')
            else:
                brc_aside = True
                got = None
                if term(cmp_script(RC_BRC, '~/.bashrc', BRC_BAK), 2.5):
                    got = probes({'BRCB': rc_is_ok(RC_BRC)})
                if got and 'BRCB' in got[0]:
                    brc_state = 'backed'
                    record('E0-BASHRC', True, f'~/.bashrc 已备份到 {BRC_BAK} 并逐字节核对一致')
                else:
                    record('E0-BASHRC', False, '~/.bashrc 的备份没有落盘，或与原文件逐字节核对不一致、结果读不回——同步那一步不做')
    elif got and 'BRCX' in got[1]:
        # 设备上没有 ~/.bashrc：同步需要第二个文件，临时建一个空的。应用往 ~/.bashrc 写之前会建
        # ~/.bashrc.bak-devenv：它原先就在的话先挪开、结束时挪回（同步那一步做不了）；
        # 原先不在的话它也是这一轮产生的，结束时和 ~/.bashrc 一并删除
        if 'BRCBK' in got[0]:
            brc_aside = term(brc_aside_script(True), 2.5)
            if not brc_aside:
                record('E0-BASHRC', False, '没有 ~/.bashrc，但应用留的 ~/.bashrc.bak-devenv 挪不开——同步那一步不做')
        if not ('BRCBK' in got[0] and not brc_aside):
            if not term(': > ~/.bashrc\n', 2.5):
                record('E0-BASHRC', False, '终端未到位，没能临时建 ~/.bashrc——同步那一步不做')
            else:
                brc_state = 'created-unverified'
                time.sleep(1.0)
                g2 = probes({'BRCN': '[ -e ~/.bashrc ] && [ ! -s ~/.bashrc ]'})
                if g2 and 'BRCN' in g2[0]:
                    brc_state = 'created'
                    record('E0-BASHRC', True, '设备上没有 ~/.bashrc：已临时建一个空文件用来验证同步，结束时删除')
                else:
                    record('E0-BASHRC', False, '临时建的 ~/.bashrc 没有落盘，或者读不回——同步那一步不做；结束时仍会清理它')
    else:
        record('E0-BASHRC', False, '有没有 ~/.bashrc 读不回（探针失败）——同步那一步不做')

    def restore_env() -> None:
        """结束时还原（finally 调用；任何一步抛错都不能盖掉原始失败）"""
        # ① 页面上可能还留着未保存的修改：先放弃（只影响整洁，文件随后整份还原）
        try:
            bp.undo_env(dev, workdir, 'em_fin')
        except Exception as e:
            print(f'RESTORE: 放弃页面修改异常（{e}）')
        # ② ~/.bashrc。核对结果经 ~/.zshrc 开头的结果行读回，所以要排在 ~/.zshrc 还原之前
        if brc_state == 'backed':
            done, verified = False, False
            try:
                done = term(restore_script(BRC_BAK, '~/.bashrc'), 2.5)
                time.sleep(1.0)
                got = probes({'RSTB': cond_brc_same_as_backup()})
                verified = bool(got and 'RSTB' in got[0])
            except Exception as e:
                print(f'RESTORE: ~/.bashrc 还原异常（{e}）')
            record('RESTORE-BASHRC', done and verified,
                   f'~/.bashrc {"已从备份还原" if done else "未还原——终端未到位"}'
                   f'{"并逐字节核对一致" if verified else "，但逐字节核对未通过 / 读不回"}')
            if done and verified:
                term(f'rm -f {BRC_BAK}\n', 1.5)
            else:
                record('RESTORE-备份', False, f'~/.bashrc 的备份保留在 {BRC_BAK}——核对后手工删除；'
                                              f'本轮往 ~/.bashrc 同步过变量，需要手工处理')
        elif brc_state in ('created', 'created-unverified'):
            # 这一轮临时建的 ~/.bashrc（原先没有这个文件）：同步往里面复制过变量行。删除它和这一轮
            # 应用为它建的 ~/.bashrc.bak-devenv，还原成"原先没有这两个文件"。只删认得出的内容：
            # 空文件，或者里面有本轮同步过去的 A 那一行；别的内容不动，留给用户核对
            gone = False
            try:
                if term(f"if [ ! -s ~/.bashrc ] || grep -qxF 'export {VA}=1' ~/.bashrc; "
                        f'then rm -f ~/.bashrc ~/.bashrc.bak-devenv; fi\n', 2.5):
                    time.sleep(1.0)
                    got = probes({'BRCG': '[ ! -e ~/.bashrc ] && [ ! -e ~/.bashrc.bak-devenv ]'})
                    gone = bool(got and 'BRCG' in got[0])
            except Exception as e:
                print(f'RESTORE: ~/.bashrc 清理异常（{e}）')
            record('RESTORE-BASHRC', gone,
                   '临时建的 ~/.bashrc 和这一轮应用为它建的备份已删除（还原成原先没有这两个文件）' if gone
                   else '临时建的 ~/.bashrc 没有删成，或者删了但读不回——手工核对后删除: ~/.bashrc ~/.bashrc.bak-devenv')
        elif brc_state == 'aside':
            # 备份建了、但没有核对通过：同步那一步没有做，这一轮没有往 ~/.bashrc 写过东西。
            # 它与备份相同的话备份就是多余的，删掉；不同（比如没有复制完整）就留着，交给用户核对
            dropped = False
            try:
                dropped = term(drop_if_same_script(BRC_BAK, '~/.bashrc', RC_BRC), 2.5)
                got = probes({'BRCD': rc_is_ok(RC_BRC)})
                dropped = dropped and bool(got and 'BRCD' in got[0])
            except Exception as e:
                print(f'RESTORE: ~/.bashrc 备份清理异常（{e}）')
            record('RESTORE-BASHRC', dropped,
                   f'~/.bashrc 这一轮没有被写过；与它相同的备份{"已删除" if dropped else "没有删成，保留在 " + BRC_BAK + "——核对后手工删除"}')
        # 应用的备份挪回原位：没有核对通过的那条路径上它也被挪开过，同样要挪回（只在核对通过时才挪回
        # 的话，应用的 ~/.bashrc.bak-devenv 会一直留在挪开后的名字上）
        if brc_aside and not term(brc_aside_script(False), 2.5):
            record('RESTORE-清理', False, f'终端未到位——手工：把 ~/{BRC_PRE} 改回 ~/.bashrc.bak-devenv')
        # ③ ~/.zshrc ← 运行前备份 + 逐字节核对
        restored, verified, clean = False, False, False
        try:
            restored = term(restore_script(BACKUP, '~/.zshrc'), 2.5)
            got = None
            if restored and term(cmp_script(RC_RST, '~/.zshrc', BACKUP), 2.5):
                got = probes({'RST': rc_is_ok(RC_RST)})
            verified = bool(got and 'RST' in got[0])
        except Exception as e:
            print(f'RESTORE: 终端通道异常（{e}）')
        restore_ok = False
        if not restored:
            record('RESTORE', False, f'终端未到位，~/.zshrc 未还原——手工执行: cp {BACKUP} ~/.zshrc'
                                     f'（本轮可能留下：测试变量 {VA} / {VB} / {VN} / {VC} / {VL}、'
                                     f'文件末尾没闭合的 if true; then）')
        else:
            record('RESTORE', verified,
                   f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过/读不回"}')
            # 核对用的结果行写在文件开头：再从备份还原一次把它抹掉。之后只做不改动文件的检查——
            # 本轮写进文件的探针名一个都不剩（结果行都在文件开头，一定排在前 40 个 export 名里）
            if term(restore_script(BACKUP, '~/.zshrc'), 2.5):
                try:
                    time.sleep(1.0)
                    left = set(probe_names(zshrc_vars(mcp))) - stale_probes
                    clean = not left
                except Exception as e:
                    print(f'RESTORE: 探针行检查异常（{e}）')
            if verified and clean:
                restore_ok = True
            elif verified:
                record('RESTORE-探针', False, f'还原之后 ~/.zshrc 的开头仍留着本轮的探针行（最后一次还原没有生效）'
                                              f'——手工执行: cp {BACKUP} ~/.zshrc')
            if not restore_ok:
                record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
        # ④ 应用备份挪回原位 + 清临时文件（总是执行）
        try:
            cleaned = term(UNASIDE_SCRIPT, 4.0) and term(CLEAN_TMP_SCRIPT, 2.0)
        except Exception as e:
            print(f'RESTORE: 清理异常（{e}）')
            cleaned = False
        if not cleaned:
            record('RESTORE-清理', False, '终端未到位——手工：把 *.devtest-pre-* 改回原名（去掉后缀）；'
                                           '删除 ~/.zshrc.devbox-tmp ~/.devtest_probe.sh 和 ~/.devtest-rc-*')
        # ⑤ 备份只在"已还原、逐字节核对通过、核对用的结果行也清掉了"后删除；否则留在设备上——
        #    它是用户文件的原貌
        if restore_ok:
            term(f'rm -f {BACKUP}\n', 1.5)
        # 测试期间新开的终端标签页关掉（只影响整洁，不计入结论）
        try:
            terminal.finish(dev, workdir)
        except Exception:
            pass

    page_ok = True     # 环境变量页到不到位；不到位时后面的界面步骤如实记 SKIP

    def step(aid: str, fn, needs_page: bool = True) -> bool:
        """一步一隔离：fn 返回 (状态, 说明)，状态是 PASS / FAIL / SKIP；fn 抛异常记 FAIL，
        后面的步骤照跑。返回这一步是否通过"""
        if needs_page and not page_ok:
            record(aid, False, '环境变量页没到位，本步没有执行', status='SKIP')
            return False
        if ONLY and aid not in ONLY:
            record(aid, False, '按 DEVBOX_ENV_STEPS 只跑指定的步骤，本步没有执行', status='SKIP')
            return False
        try:
            st, note = fn()
        except Exception as e:
            st, note = 'FAIL', (f'步骤异常：{e.__class__.__name__}: {str(e)[:140]} ← '
                                f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
        record(aid, st == 'PASS', note, status=st)
        return st == 'PASS'

    def resync() -> bool:
        """探针改写了 ~/.zshrc 的开头 → 让页面重新读取（当前文件没有未保存修改时才能用）"""
        ok = bp.reload_env_page(dev, workdir, 'em_rl')
        if not ok:
            print('提示：页面重新读取后环境变量页没到位')
        return ok

    def detail(name: str, tag: str):
        """选中变量并取详情的 dump；选中失败返回 None"""
        if not bp.select_var(dev, workdir, tag, name):
            return None
        return dump.fresh_dump(workdir, f'{tag}_d')

    def chips_of(root) -> list:
        return [c for c in (CHIP_OWN, 'DevBox 写入', CHIP_COND, CHIP_LOCKED, CHIP_NEW, CHIP_MODIFIED)
                if bp._node(root, c, bp.DETAIL)]

    def buttons_of(root) -> list:
        return [b for b in ('编辑', '上移', '下移', '删除', BTN_OWN) if bp._node(root, b, bp.DETAIL)]

    def line_rows(root) -> list:
        """详情里「第 N 行」的行号 + 该行的来源芯片文字（按 y 排序）"""
        rows = []
        for a in dump.texts(root):
            t = a['text'].strip()
            m = re.fullmatch(r'第 (\d+) 行', t)
            if bp._is_input(a) or not m:
                continue
            b = bp._bounds(a)
            if b and bp._in(bp._center(b), bp.DETAIL):
                rows.append((bp._center(bp._rb(b))[1], int(m.group(1))))
        out = []
        for y, n in sorted(rows):
            chip = ''
            for c in ('DevBox', '自己的', ROW_COND, '续行', '不解析'):
                r = bp._node(root, c, bp.DETAIL)
                if r and abs(bp._center(r)[1] - y) <= bp.ROW_TOL:
                    chip = c
                    break
            out.append((n, chip))
        return out

    def e1():
        if not term(fixture_script([f'export {VA}=1', f'export {VB}=2']), 3.0):
            return 'FAIL', '终端未到位，夹具没有写入'
        if not bp.open_env_page(dev, workdir, 'em_e1'):
            return 'FAIL', '环境变量页没到位'
        root = detail(VA, 'em_e1a')
        if root is None:
            return 'FAIL', f'列表里找不到 {VA}'
        chips, btns, rows = chips_of(root), buttons_of(root), line_rows(root)
        raw = bp._node_has(root, f'export {VA}=1', bp.DETAIL) is not None
        ok = (chips == [CHIP_OWN] and all(b in btns for b in ('编辑', '上移', '下移', '删除'))
              and BTN_OWN not in btns and raw)
        return ('PASS' if ok else 'FAIL'), f'芯片 {chips}；按钮 {btns}；定义行 {rows}；原文{"在" if raw else "不在"}'

    def e2():
        if not bp.add_variable(dev, workdir, 'em_e2', VN, 'x:y'):
            return 'FAIL', '新增弹窗没有走完'
        if not bp.env_dirty(workdir, 'em_e2d'):
            return 'FAIL', '新增后页面没有进入未保存态'
        root = detail(VN, 'em_e2s')
        if root is None:
            return 'FAIL', f'列表里找不到新变量 {VN}'
        segs = [v for v in ('x', 'y') if bp._node(root, v, bp.DETAIL) is not None]
        chips = chips_of(root)
        if not bp.save_env(dev, workdir, 'em_e2sv'):
            return 'FAIL', '保存后右下角仍有未保存标记'
        got = probes({'N1': cond_has_quoted(VN, 'x:y')})
        resync()
        ok = bool(got and 'N1' in got[0]) and len(segs) == 2 and CHIP_NEW in chips
        return ('PASS' if ok else 'FAIL'), f'生效值分段 {segs}；芯片 {chips}；文件实况 {got}'

    def edit_open(tag):
        """选中 VN →「编辑」。返回 (弹窗打开前的按钮快照, 弹窗里的值行)；弹窗没打开返回 (None, [])"""
        before = bp.open_edit_dialog(dev, workdir, tag, VN)
        if not before:
            return None, []
        return before, value_rows(dump.fresh_dump(workdir, f'{tag}_v'))

    def edit_save(tag, before) -> bool:
        """弹窗里的「保存」→ 页面进入未保存态 → 页面「保存」写文件。没走完的那一步打印出来"""
        if not bp.dialog_click(dev, workdir, f'{tag}_ds', before, '保存', settle=0.2):
            print(f'{tag}: 弹窗里的「保存」没有点上')
            return False
        if not bp.env_dirty(workdir, f'{tag}_d'):
            print(f'{tag}: 改动后页面没有进入未保存态')
            return False
        if not bp.save_env(dev, workdir, f'{tag}_sv'):
            print(f'{tag}: 保存后右下角仍有未保存标记')
            return False
        return True

    def edit_cancel(tag, before) -> None:
        """步骤中途没走完时关掉还开着的编辑弹窗（只影响整洁，不计入结论）"""
        try:
            bp.dialog_click(dev, workdir, f'{tag}_x', before, '取消')
        except Exception as e:
            print(f'{tag}: 取消编辑弹窗异常（{e}）')

    def e3():
        if not bp.edit_variable(dev, workdir, 'em_e3', VN, 'z'):
            return 'FAIL', '编辑弹窗没有走完'
        if not bp.env_dirty(workdir, 'em_e3d'):
            return 'FAIL', '改值后页面没有进入未保存态'
        root = dump.fresh_dump(workdir, 'em_e3c')
        chips = chips_of(root)
        line = bp._node_has(root, f"export {VN}='z:y'", bp.DETAIL) is not None
        if not bp.save_env(dev, workdir, 'em_e3sv'):
            return 'FAIL', '保存后右下角仍有未保存标记'
        got = probes({'N2': cond_has_quoted(VN, 'z:y'), 'N3': cond_has_quoted(VN, 'x:y')})
        resync()
        ok = bool(got and 'N2' in got[0] and 'N3' in got[1]) and CHIP_MODIFIED in chips and line
        return ('PASS' if ok else 'FAIL'), (f'芯片 {chips}；详情里的定义行{"是" if line else "不是"} export {VN}=\'z:y\'；'
                                            f'文件实况 {got}（N2 = 新值 z:y 在，N3 = 旧值 x:y 还在）')

    def e3b():
        """删掉第二段：该行行尾的 ✕"""
        before, rows = edit_open('em_e3b')
        if before is None:
            return 'FAIL', '编辑弹窗没有打开'
        if len(rows) != 2 or rows[1]['text'] != 'y' or not rows[1]['remove']:
            edit_cancel('em_e3b', before)
            return 'FAIL', f'弹窗里的值行和预期（两段：z、y）不一样: {rows}'
        dev.click(*rows[1]['remove'], settle=0.8)
        rows = value_rows(dump.fresh_dump(workdir, 'em_e3b2'))
        if len(rows) != 1 or rows[0]['text'] != 'z':
            edit_cancel('em_e3b', before)
            return 'FAIL', f'点 ✕ 之后值行不是只剩一段 z: {rows}'
        if not edit_save('em_e3b', before):
            edit_cancel('em_e3b', before)
            return 'FAIL', '删掉一段之后没有保存成功（见上面的打印）'
        got = probes({'N4': cond_has_quoted(VN, 'z'), 'N5': cond_has_quoted(VN, 'z:y')})
        resync()
        ok = bool(got and 'N4' in got[0] and 'N5' in got[1])
        return ('PASS' if ok else 'FAIL'), f'文件实况 {got}（N4 = 只剩 z，N5 = z:y 还在）'

    def e3c():
        """添加一个值：「+ 添加值」→ 新行填 w"""
        before, rows = edit_open('em_e3c')
        if before is None:
            return 'FAIL', '编辑弹窗没有打开'
        if len(rows) != 1:
            edit_cancel('em_e3c', before)
            return 'FAIL', f'弹窗里的值行不是一段: {rows}'
        add = bp.find_containing_in(dump.fresh_dump(workdir, 'em_e3c2'), '添加值', DIALOG_REGION)
        if not add:
            edit_cancel('em_e3c', before)
            return 'FAIL', '弹窗里找不到「+ 添加值」'
        dev.click(*add, settle=1.0)
        rows = value_rows(dump.fresh_dump(workdir, 'em_e3c3'))
        if len(rows) != 2 or rows[1]['text'] != '':
            edit_cancel('em_e3c', before)
            return 'FAIL', f'点「+ 添加值」之后没有多出一个空行: {rows}'
        bp.type_into(dev, rows[1]['input'], 'w')
        time.sleep(0.6)
        if not edit_save('em_e3c', before):
            edit_cancel('em_e3c', before)
            return 'FAIL', '添加一个值之后没有保存成功（见上面的打印）'
        got = probes({'N6': cond_has_quoted(VN, 'z:w')})
        resync()
        ok = bool(got and 'N6' in got[0])
        return ('PASS' if ok else 'FAIL'), f'文件实况 {got}（N6 = 新值 z:w 在）'

    def e3d():
        """值内换位：第二段行尾的 ↑"""
        before, rows = edit_open('em_e3d')
        if before is None:
            return 'FAIL', '编辑弹窗没有打开'
        if len(rows) != 2 or [r['text'] for r in rows] != ['z', 'w'] or not rows[1]['up']:
            edit_cancel('em_e3d', before)
            return 'FAIL', f'弹窗里的值行和预期（两段：z、w）不一样: {rows}'
        dev.click(*rows[1]['up'], settle=0.8)
        rows = value_rows(dump.fresh_dump(workdir, 'em_e3d2'))
        if [r['text'] for r in rows] != ['w', 'z']:
            edit_cancel('em_e3d', before)
            return 'FAIL', f'点 ↑ 之后两段的次序不对: {rows}'
        if not edit_save('em_e3d', before):
            edit_cancel('em_e3d', before)
            return 'FAIL', '值内换位之后没有保存成功（见上面的打印）'
        got = probes({'N7': cond_has_quoted(VN, 'w:z')})
        resync()
        ok = bool(got and 'N7' in got[0])
        return ('PASS' if ok else 'FAIL'), f'文件实况 {got}（N7 = 新值 w:z 在）'

    def e4():
        if not bp.edit_variable(dev, workdir, 'em_e4', VN, 'w'):
            return 'FAIL', '编辑弹窗没有走完'
        dirty = bp.env_dirty(workdir, 'em_e4d')
        return ('FAIL' if dirty else 'PASS'), ('没有改动却进入了未保存态' if dirty else '没有改动 → 页面不在未保存态')

    def e5():
        root = detail(VB, 'em_e5a')
        before_rows = line_rows(root) if root is not None else []
        if root is None or not bp.detail_button(dev, workdir, 'em_e5m', '上移'):
            return 'FAIL', f'没有选中 {VB}，或者详情里没有「上移」'
        if not bp.env_dirty(workdir, 'em_e5d'):
            return 'FAIL', '上移后页面没有进入未保存态'
        root = dump.fresh_dump(workdir, 'em_e5r')
        after_rows = line_rows(root)
        if not bp.save_env(dev, workdir, 'em_e5sv'):
            return 'FAIL', '保存后右下角仍有未保存标记'
        got = probes({'ORD': cond_line_before(VB, VA)})
        resync()
        ok = bool(got and 'ORD' in got[0])
        return ('PASS' if ok else 'FAIL'), f'{VB} 的定义行 上移前 {before_rows} → 上移后 {after_rows}；文件实况 {got}（ORD = B 在 A 之前）'

    def e6():
        if not bp.delete_variable(dev, workdir, 'em_e6', VN):
            return 'FAIL', '删除确认弹窗没有走完'
        if not bp.env_dirty(workdir, 'em_e6d'):
            return 'FAIL', '删除后页面没有进入未保存态'
        if not bp.save_env(dev, workdir, 'em_e6sv'):
            return 'FAIL', '保存后右下角仍有未保存标记'
        got = probes({'G1': cond_absent(VN)})
        resync()
        ok = bool(got and 'G1' in got[0])
        return ('PASS' if ok else 'FAIL'), f'文件实况 {got}（G1 = 文件里已没有 {VN}）'

    def e7():
        if brc_state not in ('backed', 'created'):
            return 'SKIP', '~/.bashrc 没有可用的备份（或没能临时建出来），本步没有执行'
        if bp.env_dirty(workdir, 'em_e7c'):
            bp.undo_env(dev, workdir, 'em_e7u')
        before = bp.remember_buttons(workdir, 'em_e7m')
        if not bp.click_button(dev, workdir, 'em_e7', '同步', bp.TOOLBAR, settle=1.8):
            return 'FAIL', '顶部的「同步」没有点上'
        root = dump.fresh_dump(workdir, 'em_e7dlg')
        if bp.find_exact_in(root, '同步环境变量', DIALOG_REGION) is None:
            shown = texts_with(root, '同步', '未保存')[:(4)]
            return 'FAIL', f'同步弹窗没有出现；屏幕上相关的文字: {shown}'
        summary = texts_with(root, '→')
        if not bp.dialog_click(dev, workdir, 'em_e7go', before, '开始同步', settle=0.2):
            return 'FAIL', '弹窗里的「开始同步」没有点上'
        shown = texts_with(dump.fresh_dump(workdir, 'em_e7t'), TOAST_SYNCED, '无法', '不能', '不完整',
                           '已被其他程序修改', '失败')
        if not shown:
            shown = texts_with(dump.fresh_dump(workdir, 'em_e7t2'), TOAST_SYNCED, '无法', '不能', '不完整',
                               '已被其他程序修改', '失败')
        if any(TOAST_SYNCED in t for t in shown):
            # SA / SB：A、B 两行逐字复制；ZS：源文件里有 DevBox 托管块；有托管块时再看 BS（~/.bashrc 里
            # 也有了）、SAME（两边逐行相同）、OA（A 那一行排在托管块后面——源文件里它排在托管块后面）
            got = probes({'SA': cond_brc_has(f'export {VA}=1'), 'SB': cond_brc_has(f'export {VB}=2'),
                          'ZS': cond_has_block('~/.zshrc'), 'BS': cond_has_block('~/.bashrc'),
                          'SAME': cond_block_same(), 'OA': cond_brc_after_end(f'export {VA}=1')})
            resync()
            hit = set(got[0]) if got else set()
            ok = 'SA' in hit and 'SB' in hit and ('ZS' not in hit or {'BS', 'SAME', 'OA'} <= hit)
            # 说明里只列同步完成的提示：其余命中「不能 / 失败」的多半是详情区里的固定说明文字
            toast = [t for t in shown if TOAST_SYNCED in t][:1]
            note = (f'弹窗摘要 {summary}；toast {toast}；~/.bashrc 实况 {sorted(hit)}'
                    f'（SA / SB = A、B 两行已逐字复制；ZS = 源文件里有托管块；有托管块时 BS / SAME / OA = '
                    f'~/.bashrc 里的托管块与源文件逐行相同、A 那一行排在它后面）')
            if not ok:
                return 'FAIL', note
            # 再同步一次：目标文件已经和源文件一致，不应再写入。提示约 2 秒即逝，没有拍到时不下结论；
            # 拍到的是「已同步」才算不对（第一次同步之后两边还有不一致的地方）。
            # 上一步的探针在 ~/.zshrc 开头留了结果行（它们是普通的 export），不先清掉的话，这一次同步
            # 会把这些探针变量当作"目标文件缺少的变量"复制过去
            probes({})
            resync()
            before2 = bp.remember_buttons(workdir, 'em_e7m2')
            again = '再同步一次的提示没有拍到'
            if (bp.click_button(dev, workdir, 'em_e7b', '同步', bp.TOOLBAR, settle=1.8)
                    and bp.find_exact_in(dump.fresh_dump(workdir, 'em_e7dlg2'), '同步环境变量', DIALOG_REGION) is not None
                    and bp.dialog_click(dev, workdir, 'em_e7go2', before2, '开始同步', settle=0.2)):
                shown2 = texts_with(dump.fresh_dump(workdir, 'em_e7t3'), TOAST_SYNCED, '无需同步')
                if any('无需同步' in t for t in shown2):
                    again = '再同步一次提示「无需同步」'
                elif any(TOAST_SYNCED in t for t in shown2):
                    again = '再同步一次仍然提示「已同步」（第一次同步之后两边还有不一致的地方）'
                    ok = False
            return ('PASS' if ok else 'FAIL'), f'{note}；{again}'
        # 没有同步成：toast 点名的不是本用例的变量 = 用户文件里有 DevBox 不能同步的定义，
        # 整次同步不执行是设计行为；点名的是本用例的变量才算失败
        mine = [t for t in shown if any(n in t for n in (VA, VB, VN, VC, VL))]
        if shown and not mine:
            return 'SKIP', f'源文件里有 DevBox 不能同步的定义（不是本用例写的），整次同步没有执行；toast: {shown[0][:90]}'
        return 'FAIL', f'没有看到同步完成的提示；屏幕上相关的文字: {shown[:3]}'

    def e8a():
        nonlocal page_ok
        if not term(fixture_script(['if true; then', f'export {VC}=3', 'fi',
                                    f'export {VL}=1 {VL2}=2']), 3.5):
            return 'FAIL', '终端未到位，夹具没有写入'
        if not resync():
            page_ok = False
            return 'FAIL', '写入夹具后环境变量页没到位'
        root = detail(VC, 'em_e8a')
        if root is None:
            return 'FAIL', f'列表里找不到 {VC}'
        chips, btns, rows = chips_of(root), buttons_of(root), line_rows(root)
        ok = (CHIP_COND in chips and '编辑' not in btns and '删除' not in btns and BTN_OWN in btns
              and any(c == ROW_COND for _n, c in rows))
        return ('PASS' if ok else 'FAIL'), f'芯片 {chips}；按钮 {btns}；定义行 {rows}'

    def e8b():
        before = bp.remember_buttons(workdir, 'em_e8bm')
        if not bp.select_var(dev, workdir, 'em_e8bs', VC) or not bp.detail_button(dev, workdir, 'em_e8bb', BTN_OWN):
            return 'FAIL', f'没有选中 {VC}，或者详情里没有「{BTN_OWN}」'
        pts = bp.dialog_inputs(dump.fresh_dump(workdir, 'em_e8bd'))
        if len(pts) < 2:
            return 'FAIL', '「新增自己的定义」的弹窗没有出现'
        bp.type_into(dev, pts[1], '9')
        time.sleep(0.6)
        if not bp.dialog_click(dev, workdir, 'em_e8bo', before, '添加'):
            return 'FAIL', '弹窗里的「添加」没有点上'
        if not bp.env_dirty(workdir, 'em_e8bd2'):
            return 'FAIL', '添加后页面没有进入未保存态'
        if not bp.save_env(dev, workdir, 'em_e8bsv'):
            return 'FAIL', '保存后右下角仍有未保存标记'
        got = probes({'C1': cond_has_quoted(VC, '9'), 'C2': cond_count_ge(VC, 2)})
        resync()
        ok = bool(got and 'C1' in got[0] and 'C2' in got[0])
        return ('PASS' if ok else 'FAIL'), f'文件实况 {got}（C1 = 顶层多了 export {VC}=\'9\'，C2 = 条件里那一行还在）'

    def e8c():
        root = detail(VC, 'em_e8c')
        if root is None:
            return 'FAIL', f'列表里找不到 {VC}'
        chips, btns, rows = chips_of(root), buttons_of(root), line_rows(root)
        ok = ('编辑' in btns and '删除' not in btns and CHIP_OWN in chips and CHIP_COND in chips)
        return ('PASS' if ok else 'FAIL'), f'芯片 {chips}；按钮 {btns}；定义行 {rows}'

    def e8d():
        root = detail(VL, 'em_e8d')
        if root is None:
            return 'FAIL', f'列表里找不到 {VL}'
        chips, btns, rows = chips_of(root), buttons_of(root), line_rows(root)
        why = bp.has_text_containing(root, '不解析的写法', region=bp.DETAIL)
        raw = bp._node_has(root, f'export {VL}=1', bp.DETAIL) is not None
        ok = (CHIP_LOCKED in chips and '编辑' not in btns and BTN_OWN in btns and why and raw)
        return ('PASS' if ok else 'FAIL'), f'芯片 {chips}；按钮 {btns}；定义行 {rows}；说明{"在" if why else "不在"}；原文{"在" if raw else "不在"}'

    def e9():
        nonlocal page_ok
        if not term(fixture_script(['if true; then']), 2.5):
            return 'FAIL', '终端未到位，文件末尾的结构没有写入'
        if not resync():
            page_ok = False
            return 'FAIL', '写入夹具后环境变量页没到位'
        before = bp.remember_buttons(workdir, 'em_e9m')
        root, files = add_variable_now(dev, workdir, 'em_e9', VT, '1')
        if root is None:
            return 'FAIL', '新增弹窗没有走完'
        toast = bp.has_text_containing(root, TOAST_TAIL)
        shown = texts_with(root, TOAST_TAIL)[:(1)]
        # 取界面内容太慢时提示已经消失：看连拍里有没有哪一张和点击前的画面（第一张）差得多——
        # 提示出现时盖住屏幕中部一大块；点击没被响应、没有提示时各张几乎相同
        diffs = burst.frame_diffs(files)
        by_shot = bool(diffs) and max(diffs) >= TOAST_PX
        # 被拦下时弹窗不会自己关：取消它，后面的步骤才有干净的界面
        bp.dialog_click(dev, workdir, 'em_e9x', before, '取消')
        dirty = bp.env_dirty(workdir, 'em_e9d')
        got = probes({'T1': cond_absent(VT)})
        resync()
        ok = (toast or by_shot) and not dirty and bool(got and 'T1' in got[0])
        return ('PASS' if ok else 'FAIL'), (f'toast {shown}；连拍 {len(files)} 张，各张与第一张相差的像素 {diffs}'
                                            f'（>{"=" if by_shot else "<"}{TOAST_PX} 算出现了提示）；'
                                            f'页面{"进入了" if dirty else "没有进入"}未保存态；'
                                            f'文件实况 {got}（T1 = 文件里没有这个变量）')

    try:
        if not step('E1', e1):
            page_ok = bp.open_env_page(dev, workdir, 'em_e1r')
        step('E2', e2)
        step('E3', e3)
        step('E3b', e3b)
        step('E3c', e3c)
        step('E3d', e3d)
        step('E4', e4)
        step('E5', e5)
        step('E6', e6)
        step('E7', e7)
        step('E8a', e8a)
        step('E8b', e8b)
        step('E8c', e8c)
        step('E8d', e8d)
        step('E9', e9)
    except Exception as e:
        # 用例自身出错（驱动 / 断言代码抛异常）：记一条带调用栈尾部的 FAIL，报告照常落盘
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        restore_env()

    return report(results)


def report(results) -> int:
    ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
    rp = f'{ROOT}/reports/case_env_manager_{ts}.md'
    os.makedirs(f'{ROOT}/reports', exist_ok=True)
    with open(rp, 'w', encoding='utf-8') as f:
        f.write(f'# 环境变量页用例 {ts}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
        for aid, st, note in results:
            f.write(f'| {aid} | {st} | {note} |\n')
    fails = sum(1 for _, st, _ in results if st == 'FAIL')
    skips = sum(1 for _, st, _ in results if st == 'SKIP')
    print(f'\n报告: {rp}\nPASS {len(results)-fails-skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
    return fails


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
