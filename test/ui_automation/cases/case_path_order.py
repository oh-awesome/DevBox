"""
case_path_order.py —— 环境变量页「PATH 生效顺序」：Homebrew / DevBox / 自己的目录逐行互换位置 + Homebrew 优先开关

规则：
  · 列表自上而下依次生效。Homebrew、DevBox 工具目录、自己的目录每一行都能上移 / 下移，每按一次和相邻的一行
    互换位置；Homebrew 和 DevBox 的目录只能调整顺序，不能改值、不能删除（行上没有 ✕）
  · Homebrew 优先关闭：只记下选择，不改 ~/.zshrc（文件里原来排在哪还排在哪）
  · Homebrew 优先开启：Homebrew 固定排在最前（托管块里的 brew eval 行挪到所有 PATH 行之后，排在它前面的用户
    PATH 行整行挪到托管块之前）；列表里 Homebrew 那一行没有上移 / 下移，别的行也不能排到它前面

操作走 UI（环境变量页 PATH 详情里的 ↑ ↓ 和「Homebrew 优先」开关），断言走两类真值：
  页面：列表各行的先后、每行有没有 ↑ ↓ ✕
  MCP / 文件：get_env_info 的 brewShellenv（managed-after = eval 行在托管块所有 PATH 行之后）、
             brew_priority 查询里的「PATH 托管块序」（块内目录的文件顺序）、~/.zshrc 探针（测试目录相对
             托管块的位置，探针写法同 case_brew_priority.zshrc_probes）

前置、备份与还原同 case_brew_priority（开始前把 ~/.zshrc 备份并逐字节校验，结束时整份还原并核对）。
默认不跑：DEVBOX_PATH_ORDER=1 python cases/case_path_order.py [workdir]（workdir 用反斜杠或相对路径写法）

断言矩阵：
  P1   经 MCP 开启再关闭：关闭后 ~/.zshrc 原样（eval 行仍在所有 PATH 行之后），查询回"已关闭"
  P2   环境页（开关关闭）：标题 / 说明与页面文案一致；Homebrew、DevBox 的行有 ↑ ↓ 没有 ✕；自己的目录有 ✕
  P3   Homebrew 下移一位：只和相邻的一行互换（DevBox 那一行里有两个目录时排在两个目录之间——文件里那一行
       拆成两行，eval 行在中间）；保存后 eval 行排在某一条 PATH 行之前（managed-before）
  P3-ON / P3-OFF  Homebrew 不在最前时打开开关：Homebrew 回到最前、其余各行的先后不变、Homebrew 行没有 ↑ ↓；
       再关闭：文件不变，Homebrew 行恢复 ↑ ↓
  P4   Homebrew 逐行下移到列表末尾的 $PATH 上面：每按一次只和相邻的一行互换；越过自己的目录时，那个目录
       排到 Homebrew 前面，它的 PATH 行写进托管块里
  P5   Homebrew 逐行上移回到最前：各行的先后同运行前，保存后 eval 行回到所有 PATH 行之后（managed-after）
  P7   DevBox 目录上移 / 下移：相邻两个 DevBox 目录互换；同一行里的两个目录互换后文件里它们的先后跟着变
  P8   自己的目录上移越过 DevBox 目录：排到两个 DevBox 目录之间（那一行拆开，目录写进托管块里两行之间），
       再上移越过 Homebrew：写到托管块之后
  P8d  排进托管块的目录在托管块重建后位置不变：开启一次开关（重建托管块），列表先后不变、目录仍在块里；
       再关闭，文件不变
  P9   页面开关开启：提示"已开启：Homebrew 固定排在最前"，Homebrew 行没有 ↑ ↓，之前排在它前面的目录挪到它后面
       （托管块之前）；此时 DevBox 目录不能再上移到 Homebrew 前面
  P10  页面开关关闭：提示"已关闭 Homebrew 优先"，~/.zshrc 不变，Homebrew 行恢复 ↑ ↓
"""

import sys, os, time, re
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device, _sh  # noqa: E402
from core import dump, terminal  # noqa: E402
from core.mcp import McpClient  # noqa: E402
import case_brew_priority as bp  # noqa: F401,E402
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, TAG, run_script,  # noqa: F401,E402
                               backup_ok, restore_verified, backup_abort_text, backup_file_intact,
                               mcp_text, brew_env, zshrc_vars, replace_file_script)

# 报告用本用例自己的名字（bp.report 默认写 case_brew_priority_<时刻>.md）
bp.REPORT_PREFIX = 'case_path_order'
bp.REPORT_TITLE = 'PATH 列表与 brew 优先用例'

MODE = os.environ.get('DEVBOX_PATH_ORDER', '').strip().lower()
TITLE = 'PATH 生效顺序'
TITLE_TIP = '自上而下，依次生效'
SWITCH_LABEL = 'brew 优先'
SUBTITLE_ON = 'brew 固定排在最前'
SUBTITLE_OFF = '按下方列表的顺序生效'
TOAST_ON = '固定排在最前'
TOAST_OFF = '已关闭 brew 优先'
TOAST_BLOCK = 'brew 优先已开启'
FOOTER = '只能调整顺序'
NOTES = ('末尾', '只读', '固定最前', '重设 PATH')
# 来源标签：brew、自己的；DevBox 写入的目录按安装包标（commandline-tools、python、通用工具…），
# 名字随机器上装了什么而变，按目录路径认（都在 ~/usr/local/ 之下）
CHIP_BREW = 'brew'
CHIP_USER = '自己的'
PO_DIR = f'$HOME/po_{TAG}'          # 本轮添加的测试目录（保存才写文件；结束时整份还原）


def path_rows(root):
    """PATH 详情里的行（自上而下）：[(kind, entry, ↑, ↓, ✕)]，kind = brew / devbox / user / base / locked。
    None = 详情没到位。每行最左边是序号：以序号为锚，中心 y 接近的文字算同一行"""
    title = bp._node(root, TITLE, bp.DETAIL)
    if title is None:
        return None
    nodes = []
    for a in dump.texts(root):
        if bp._is_input(a):
            continue
        b = bp._bounds(a)
        if b and bp._in(bp._center(b), bp.DETAIL):
            nodes.append((a['text'].strip(), bp._rb(b)))
    out = []
    for t, r in nodes:
        if not re.fullmatch(r'\d+', t) or r[1] <= title[3]:
            continue
        cy = bp._center(r)[1]
        same = [(t2, r2) for t2, r2 in nodes if abs(bp._center(r2)[1] - cy) <= bp.ROW_TOL and r2[0] > r[0]]
        entry, ew, chip, note = '', 0, '', ''
        flags = {'↑': False, '↓': False, '✕': False}
        for t2, r2 in same:
            if t2 in flags:
                flags[t2] = True
            elif chip == '' and t2 in (CHIP_BREW, CHIP_USER):
                chip = t2
            elif t2 in NOTES and note == '':
                note = t2
            elif (r2[2] - r2[0]) > ew:
                entry, ew = t2, r2[2] - r2[0]
        if entry == '':
            continue
        if chip == CHIP_BREW:
            kind = 'brew'
        elif entry == '$PATH':
            kind = 'base'
        elif flags['✕'] or chip == CHIP_USER:
            kind = 'user'
        elif 'usr/local/' in entry and flags['↑'] and flags['↓']:
            kind = 'devbox'
        else:
            kind = 'locked'
        out.append((kind, entry, flags['↑'], flags['↓'], flags['✕']))
    return out


def order(rows):
    """只看先后：(kind, entry) 列表"""
    return [(r[0], r[1]) for r in rows]


def brief(rows) -> str:
    tag = {'brew': 'B', 'devbox': 'D', 'user': 'U', 'base': '$', 'locked': 'L'}
    return ' > '.join(f'{tag.get(k, "?")}:{e.rstrip("/").rsplit("/", 1)[-1][:18] or e[:10]}' for k, e in order(rows)) \
        if rows else '(空)'


def moved(rows, i, step):
    """第 i 行和相邻一行互换后的先后（纯模型）；不能换时 None"""
    j = i + step
    if i < 0 or i >= len(rows) or j < 0 or j >= len(rows) or rows[j][0] == 'base':
        return None
    out = list(order(rows))
    out[i], out[j] = out[j], out[i]
    return out


def find(rows, kind, entry=None):
    """第一行 kind（可再按 entry 过滤）的下标；没有 = -1"""
    for i, r in enumerate(rows or []):
        if r[0] == kind and (entry is None or r[1] == entry):
            return i
    return -1


def open_page(dev, workdir, tag) -> list | None:
    """进环境变量页，右侧显示 PATH 的顺序列表 → 行列表；没到位返回 None"""
    if not bp.goto_page(dev, workdir, '环境变量', bp.ENV_PAGE, tag):
        return None
    root = dump.fresh_dump(workdir, f'{tag}_pg')
    if bp._node(root, TITLE, bp.DETAIL) is None:
        p = bp._node(root, 'PATH', bp.LEFT_LIST)
        if not p:
            return None
        bp._click_r(dev, p)
        root = dump.fresh_dump(workdir, f'{tag}_pg2')
    return path_rows(root)


def reload_page(dev, workdir, tag) -> list | None:
    """让页面重新读文件（探针改写 ~/.zshrc 之后、继续在页面上保存或拨开关之前用）。要求没有未保存的修改"""
    bp.goto_page(dev, workdir, 'HarmonyBrew', 'PATH 优先', f'{tag}_away')
    return open_page(dev, workdir, f'{tag}_re')


def click_row(dev, workdir, tag, entry, glyph) -> bool:
    """点 entry 那一行的 ↑ / ↓；返回是否点到了（点击被吞时调用方按先后没变处理）"""
    return bp.path_row_action(dev, workdir, tag, entry, glyph)


def save(dev, workdir, mcp, tag) -> tuple:
    """页面保存 → (保存成功, brew_env)"""
    ok = bp.save_env(dev, workdir, tag)
    return ok, brew_env(mcp)


def click_switch(dev, workdir, tag) -> list | None:
    """点 PATH 详情里的「Homebrew 优先」开关，紧接着连着取屏抓约 2 秒即逝的提示。
    返回取到的提示文字（没有提示 = 空列表；开关行没定位到 = None）"""
    root = dump.fresh_dump(workdir, f'{tag}_sw')
    lab = bp._node(root, SWITCH_LABEL, bp.DETAIL)
    if lab is None:
        return None
    tip = bp._node(root, TITLE_TIP, bp.DETAIL)
    sx = (tip[2] - 24) if tip else bp.SWITCH_X      # 开关右缘与卡片内缘对齐
    dev.click(*bp._p(sx, bp._center(lab)[1]), settle=0.3)
    seen = []
    for k in range(4):
        shot = dump.fresh_dump(workdir, f'{tag}_swt{k}')
        for a in dump.texts(shot):
            t = a['text'].strip()
            if (TOAST_ON in t or TOAST_OFF in t or TOAST_BLOCK in t) and t not in seen:
                seen.append(t)
        if seen:
            break
        time.sleep(0.3)
    return seen


def line_pos(dev, workdir, mcp, tag, needle):
    """~/.zshrc 里含 needle 的那一行相对托管块的位置：above = 托管块之后，inside = 块内，below = 托管块之前。
    None = 这一行不在文件里 / 探针没读回"""
    line = f'"$(grep -nF \'{needle}\' ~/.zshrc | head -n 1 | cut -d: -f1)"'
    start = f'"$(grep -nF \'{bp.BLOCK_START}\' ~/.zshrc | head -n 1 | cut -d: -f1)"'
    end = f'"$(grep -nF \'{bp.BLOCK_END}\' ~/.zshrc | head -n 1 | cut -d: -f1)"'
    checks = {
        'PA': f'[ -n {line} ] && [ -n {end} ] && [ {line} -gt {end} ]',
        'PI': f'[ -n {line} ] && [ -n {start} ] && [ -n {end} ] && [ {line} -gt {start} ] && [ {line} -lt {end} ]',
        'PB': f'[ -n {line} ] && [ -n {start} ] && [ {line} -gt 0 ] && [ {line} -lt {start} ]',
    }
    got = bp.zshrc_probes(dev, workdir, mcp, tag, checks)
    if got is None:
        return None
    ok, _bad = got
    return 'above' if 'PA' in ok else ('inside' if 'PI' in ok else ('below' if 'PB' in ok else None))


def block_order(mcp) -> str:
    """brew_priority 查询里的「PATH 托管块序」一行（块内目录的文件顺序）"""
    for ln in mcp_text(mcp, 'brew_priority').split('\n'):
        if '托管块序' in ln:
            return ln
    return ''


def warm_terminal(workdir, tries: int = 6) -> bool:
    """终端在前台。终端进程冷启动慢，拉起后要等它到前台（一次拉起就检查会太早）"""
    for _ in range(tries):
        if terminal.in_front(workdir):
            return True
        _sh('hdc shell "aa start -b com.huawei.hmos.hishell -a EntryAbility"', 30)
        time.sleep(3.0)
    return terminal.in_front(workdir)


def main(workdir: str) -> int:
    if MODE != '1':
        note = '默认不跑（会改写设备上真实的 ~/.zshrc）。开启：DEVBOX_PATH_ORDER=1'
        print(f'PRE: SKIP {note}')
        return bp.report([('PRE', 'SKIP', note)])
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def skip(note):
        print(f'PRE: SKIP {note}')
        return bp.report([('PRE', 'SKIP', note)])

    dev.restart_app(wait=9.0, test_mode=True)
    time.sleep(2)
    bp.dismiss_overlays(dev, workdir, 'pre')
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动 / MCP 开关关）')
        return bp.report(results)
    bl = mcp_text(mcp, 'brew_list').strip().lower()
    if not bl:
        record('PRE', False, 'brew_list 回执为空——本体状态不明，中止（未改动任何文件）')
        return bp.report(results)
    if 'not installed' in bl:
        return skip('HarmonyBrew 本体未装')
    initial = brew_env(mcp)
    if initial[0] in ('user', 'none'):
        return skip(f'brew 终端环境不是 DevBox 托管（brewShellenv={initial[0]}），本用例不适用')
    head = mcp_text(mcp, 'brew_priority').split('\n')[0]
    initial_on = True if '已开启' in head else (False if '已关闭' in head else None)
    if initial_on is None:
        record('PRE', False, f'开关位读不到（brew_priority 回执: {head[:60]}），中止（未改动任何文件）')
        return bp.report(results)

    def term(script: str, wait: float = 3.0) -> bool:
        """终端执行一段脚本（落文件 → zsh 执行）。终端刚被拉起时常常夺不到焦点：先等它到前台，再重试；异常不外抛"""
        for _ in range(3):
            try:
                warm = warm_terminal(workdir)
                if warm and run_script(dev, workdir, script, wait):
                    return True
                print(f'终端未到位：已到前台={warm}；此刻到前台={terminal.in_front(workdir)}；'
                      f'标签栏={terminal.tab_bar(workdir)}；本进程的标签页={terminal._TAB}')
            except Exception as e:
                print(f'终端通道异常（{e}）')
            time.sleep(2.0)
        return False

    def abort_pre(msg: str, aside: bool, keep_backup: bool = False) -> int:
        record('PRE', False, msg)
        if aside and term(UNASIDE_SCRIPT, 3.0) and not keep_backup:
            term(f'rm -f {BACKUP}\n', 1.5)
        terminal.finish(dev, workdir)
        return bp.report(results)

    if not term(f'cp ~/.zshrc {BACKUP}\n', 2.5):
        return abort_pre('终端未到位，~/.zshrc 未备份——中止（未改动任何文件）', aside=False)
    if not term(ASIDE_SCRIPT, 3.0):
        return abort_pre(f'已备份到 {BACKUP}，但应用备份未挪开——中止', aside=False)
    if not backup_ok(dev, workdir, mcp):
        return abort_pre(f'备份未落盘或校验读不回——中止；{backup_abort_text()}',
                         aside=True, keep_backup=not backup_file_intact())

    try:
        # P1 关闭只记选择、不改文件：先经 MCP 开启（eval 行排到所有 PATH 行之后），再关闭
        mcp_text(mcp, 'brew_priority', {'on': 'true'})
        st_on = brew_env(mcp)
        q_off = mcp_text(mcp, 'brew_priority', {'on': 'false'})
        st_off = brew_env(mcp)
        head_off = mcp_text(mcp, 'brew_priority').split('\n')[0]
        record('P1', st_on[0] == 'managed-after' and st_on[1] == 1 and st_off == st_on and '已关闭' in head_off,
               f'经 MCP 开启 → {st_on}；再关闭 → {st_off}（文件原样={st_off == st_on}）；查询: {head_off[:40]}；'
               f'回执: {q_off[:50]}')

        # P2 环境页（开关关闭）
        r0 = open_page(dev, workdir, 'p2')
        if r0 is None:
            record('P2', False, '环境变量页的 PATH 列表没到位')
            return bp.report(results)
        root = dump.fresh_dump(workdir, 'p2_txt')
        ib = find(r0, 'brew')
        devs = [r for r in r0 if r[0] == 'devbox']
        users = [r for r in r0 if r[0] == 'user']
        base = [r for r in r0 if r[0] == 'base']
        text_ok = bp.has_text_containing(root, TITLE_TIP, bp.DETAIL) and bp.has_text_containing(root, FOOTER, bp.DETAIL)
        brew_ok = ib >= 0 and r0[ib][2] and r0[ib][3] and not r0[ib][4]
        devs_ok = bool(devs) and all(r[2] and r[3] and not r[4] for r in devs)
        users_ok = all(r[2] and r[3] and r[4] for r in users)
        record('P2', text_ok and brew_ok and devs_ok and users_ok and len(base) == 1 and not any(base[0][2:]),
               f'{brief(r0)}；说明文字到位={text_ok}；Homebrew 行有 ↑↓ 无 ✕={brew_ok}；'
               f'DevBox 行有 ↑↓ 无 ✕={devs_ok}；自己的目录有 ↑↓✕={users_ok}；末尾一行={len(base)}')
        if ib < 0 or not devs:
            record('P3', False, '列表里没有 Homebrew 或 DevBox 的行，后面的步骤无从断言')
            return bp.report(results)
        brew_entry = r0[ib][1]

        # P3 Homebrew 下移一位：只和相邻的一行互换；保存后 eval 行排在某一条 PATH 行之前
        #   （相邻的 DevBox 目录所在的 PATH 行里还有别的目录时，那一行从它旁边拆成两行）
        rows = r0
        want = moved(rows, ib, 1)
        click_row(dev, workdir, 'p3', brew_entry, '↓')
        rows = path_rows(dump.fresh_dump(workdir, 'p3_after'))
        ui_ok = rows is not None and order(rows) == want
        saved, st3 = save(dev, workdir, mcp, 'p3')
        record('P3', ui_ok and saved and st3[1] == 1 and st3[0] == 'managed-before',
               f'{brief(r0)} → {brief(rows)}；只和相邻一行互换={ui_ok}；保存={saved}；{st3}')

        # P3-ON Homebrew 不在最前时打开开关：Homebrew 回到最前（eval 行挪到所有 PATH 行之后），
        #      其余各行的先后不变，Homebrew 行没有 ↑↓；再关闭：文件不变，Homebrew 行恢复 ↑↓
        rows = reload_page(dev, workdir, 'p3on') or rows
        seen = click_switch(dev, workdir, 'p3on')
        st3on = brew_env(mcp)
        rows = path_rows(dump.fresh_dump(workdir, 'p3on_rows'))
        ib = find(rows, 'brew')
        record('P3-ON', seen is not None and any(TOAST_ON in t for t in seen) and ib == 0
               and rows[ib][2:4] == (False, False) and order(rows) == order(r0) and st3on == st_on,
               f'{brief(rows)}；Homebrew 回到最前且没有 ↑↓={ib == 0 and rows[ib][2:4] == (False, False)}；'
               f'其余先后不变={order(rows) == order(r0)}；提示={seen}；{st3on}（运行前 {st_on}）')
        rows = reload_page(dev, workdir, 'p3off') or rows
        seen = click_switch(dev, workdir, 'p3off')
        st3off = brew_env(mcp)
        rows = reload_page(dev, workdir, 'p3offr') or rows
        ib = find(rows, 'brew')
        record('P3-OFF', seen is not None and any(TOAST_OFF in t for t in seen) and st3off == st3on
               and ib == 0 and bool(rows[ib][2]) and bool(rows[ib][3]),
               f'关闭后文件不变={st3off == st3on}；Homebrew 行恢复 ↑↓={ib == 0 and bool(rows[ib][2]) and bool(rows[ib][3])}；'
               f'提示={seen}')

        # P4 Homebrew 逐行下移，直到紧挨列表末尾的 $PATH：每按一次只和相邻的一行互换。越过自己的目录时，
        #    那个目录排到 Homebrew 前面，它的 PATH 行写进托管块里（eval 行和 DevBox 的 PATH 行之间）
        steps = 0
        crossed = None          # 越过的自己的目录（最后一行）
        ui_ok = True
        while steps < 10:
            ib = find(rows, 'brew')
            if ib < 0 or ib + 1 >= len(rows) or rows[ib + 1][0] in ('base', 'locked'):
                break
            if rows[ib + 1][0] == 'user':
                crossed = rows[ib + 1][1]
            want = moved(rows, ib, 1)
            click_row(dev, workdir, f'p4_{steps}', brew_entry, '↓')
            got = path_rows(dump.fresh_dump(workdir, f'p4_after{steps}'))
            if got is None:      # 取屏时详情没到位（被别的窗口盖住等）：再取一次；仍没有按先后没变处理
                got = path_rows(dump.fresh_dump(workdir, f'p4_after{steps}b'))
            rows = got if got is not None else rows
            ok = got is not None and order(got) == want
            ui_ok = ui_ok and ok
            if not ok:
                break
            steps += 1
        saved, st4 = save(dev, workdir, mcp, 'p4')
        # 探针按目录名查（文件里这一行可能写成别的等价路径）
        pos4 = line_pos(dev, workdir, mcp, 'p4p', crossed.rsplit('/', 1)[-1]) if crossed else ''
        ib = find(rows, 'brew')
        record('P4', ui_ok and saved and steps >= 1 and 0 <= ib and ib + 1 < len(rows)
               and rows[ib + 1][0] in ('base', 'locked') and st4[1] == 1 and st4[0] == 'managed-before'
               and pos4 in ('', 'inside'),
               f'下移 {steps} 次 → {brief(rows)}；每次只和相邻一行互换={ui_ok}；保存={saved}；{st4}；'
               f'越过的自己的目录={crossed or "无"}，它的行在文件里的位置={pos4 or "—"}（预期 inside：托管块里）')

        # P5 Homebrew 逐行上移回到最前：保存后 eval 行回到所有 PATH 行之后，各行的先后同运行前
        steps5 = 0
        ui_ok = True
        while steps5 < 10:
            ib = find(rows, 'brew')
            if ib <= 0:
                break
            want = moved(rows, ib, -1)
            click_row(dev, workdir, f'p5_{steps5}', brew_entry, '↑')
            got = path_rows(dump.fresh_dump(workdir, f'p5_after{steps5}'))
            if got is None:
                got = path_rows(dump.fresh_dump(workdir, f'p5_after{steps5}b'))
            rows = got if got is not None else rows
            ok = got is not None and order(got) == want
            ui_ok = ui_ok and ok
            if not ok:
                break
            steps5 += 1
        saved, st5 = save(dev, workdir, mcp, 'p5')
        ib = find(rows, 'brew')
        record('P5', ui_ok and saved and ib == 0 and steps5 == steps and order(rows) == order(r0) and st5 == st_on,
               f'上移 {steps5} 次 → {brief(rows)}；每次只和相邻一行互换={ui_ok}；保存={saved}；'
               f'先后同运行前={order(rows) == order(r0)}；{st5}（运行前 {st_on}）')

        # P7 DevBox 目录和相邻的 DevBox 目录互换：同一行里的两个目录互换后，文件里它们的先后跟着变
        rows = reload_page(dev, workdir, 'p7') or rows
        i = next((k for k in range(len(rows) - 1) if rows[k][0] == 'devbox' and rows[k + 1][0] == 'devbox'), -1)
        if i < 0:
            record('P7', True, '列表里没有相邻的两个 DevBox 目录，本步不适用')
        else:
            top, low = rows[i][1], rows[i + 1][1]
            before = block_order(mcp)
            want = moved(rows, i + 1, -1)
            click_row(dev, workdir, 'p7', low, '↑')
            rows = path_rows(dump.fresh_dump(workdir, 'p7_after'))
            ui_ok = rows is not None and order(rows) == want
            saved, _ = save(dev, workdir, mcp, 'p7')
            mid = block_order(mcp)
            same_line = before.find(top) < before.find(low)      # 文件顺序 top 在前 = 两个目录在同一行
            file_ok = (not same_line) or (mid.find(low) < mid.find(top))
            back = moved(rows, i, 1) if rows else None
            click_row(dev, workdir, 'p7b', low, '↓')
            rows = path_rows(dump.fresh_dump(workdir, 'p7b_after'))
            ui_back = rows is not None and order(rows) == back
            saved2, st7 = save(dev, workdir, mcp, 'p7b')
            after = block_order(mcp)
            file_back = (not same_line) or (after.find(top) < after.find(low))
            record('P7', ui_ok and saved and file_ok and ui_back and saved2 and file_back and st7 == st_on,
                   f'{top.rsplit("/", 2)[-2]}/{top.rsplit("/", 1)[-1]} ⇄ {low.rsplit("/", 3)[-3]} 上移={ui_ok}；'
                   f'文件里的先后跟着变={file_ok}（同一行={same_line}）；移回={ui_back}，文件复原={file_back}；{st7}')

        # P8 自己的目录上移：越过 DevBox 目录时排到两个 DevBox 目录之间（写进托管块里），再越过 Homebrew
        #    （写到托管块之后）。每一步都保存后用文件探针核对
        rows = reload_page(dev, workdir, 'p8') or rows
        if not bp.add_path_dir(dev, workdir, 'p8', PO_DIR):
            record('P8', False, f'添加测试目录 {PO_DIR} 失败')
        else:
            rows = path_rows(dump.fresh_dump(workdir, 'p8_added'))
            ip = find(rows, 'user', PO_DIR)
            n_dev = sum(1 for r in rows if r[0] == 'devbox')
            # 新目录排在最后：先在同是自己的目录之间上移，直到紧挨最下面的 DevBox 目录
            n_user_above = sum(1 for r in rows[:ip] if r[0] == 'user')
            ok_swap = True
            for k in range(n_user_above):
                want = moved(rows, find(rows, 'user', PO_DIR), -1)
                click_row(dev, workdir, f'p8u{k}', PO_DIR, '↑')
                rows = path_rows(dump.fresh_dump(workdir, f'p8u{k}_a'))
                ok_swap = ok_swap and rows is not None and order(rows) == want
            # 越过最下面的 DevBox 目录
            want = moved(rows, find(rows, 'user', PO_DIR), -1)
            click_row(dev, workdir, 'p8a', PO_DIR, '↑')
            rows = path_rows(dump.fresh_dump(workdir, 'p8a_after'))
            ui_a = rows is not None and order(rows) == want
            saved_a, st_a = save(dev, workdir, mcp, 'p8a')
            pos_a = line_pos(dev, workdir, mcp, 'p8pa', PO_DIR)
            record('P8a', ok_swap and ui_a and saved_a and pos_a == 'inside' and n_dev >= 2 and st_a[1] == 1,
                   f'自己的目录上移 {n_user_above} 次到 DevBox 目录下面={ok_swap}；再上移排到两个 DevBox 目录之间={ui_a}；'
                   f'保存={saved_a}；文件里这一行{pos_a}（预期 inside：托管块里两行之间）；{brief(rows)}')
            # P8d 排进托管块的目录在托管块重建后位置不变：开启一次开关（= 重建托管块 + Homebrew 固定最前），
            #    列表先后不变、目录仍在块里两条 PATH 行之间；再关闭，文件不变
            rows = reload_page(dev, workdir, 'p8d') or rows
            before_d = order(rows)
            seen = click_switch(dev, workdir, 'p8d')
            st_d = brew_env(mcp)
            rows = path_rows(dump.fresh_dump(workdir, 'p8d_rows'))
            pos_d = line_pos(dev, workdir, mcp, 'p8dp', PO_DIR)
            ib = find(rows, 'brew')
            record('P8d', seen is not None and any(TOAST_ON in t for t in seen) and order(rows) == before_d
                   and ib == 0 and rows[ib][2:4] == (False, False) and pos_d == 'inside' and st_d == st_on,
                   f'开启开关（重建托管块）→ {brief(rows)}；先后不变={order(rows) == before_d}；'
                   f'测试目录仍在块里={pos_d == "inside"}；提示={seen}；{st_d}')
            rows = reload_page(dev, workdir, 'p8e') or rows
            seen = click_switch(dev, workdir, 'p8e')
            st_e = brew_env(mcp)
            pos_e = line_pos(dev, workdir, mcp, 'p8ep', PO_DIR)
            record('P8e', seen is not None and any(TOAST_OFF in t for t in seen) and st_e == st_d
                   and pos_e == 'inside', f'关闭开关 → 文件不变={st_e == st_d and pos_e == "inside"}；提示={seen}')
            rows = reload_page(dev, workdir, 'p8b') or rows
            # 再上移：越过剩下的 DevBox 目录，排到它们和 Homebrew 之间（仍在托管块里）
            for k in range(n_dev - 1):
                want = moved(rows, find(rows, 'user', PO_DIR), -1)
                click_row(dev, workdir, f'p8d{k}', PO_DIR, '↑')
                rows = path_rows(dump.fresh_dump(workdir, f'p8d{k}_a'))
            saved_b, st_b = save(dev, workdir, mcp, 'p8b')
            pos_b = line_pos(dev, workdir, mcp, 'p8pb', PO_DIR)
            ib = find(rows, 'brew')
            ip = find(rows, 'user', PO_DIR)
            # 排到 Homebrew 正下方 = 列表里 Homebrew 那一行的下一行就是它（ib + 1 == ip；
            # 不能写成 ip + 1 == ib：那判的是"正上方"，是下一步 P8c 的结果）
            record('P8b', 0 <= ip and ib + 1 == ip and saved_b and pos_b == 'inside' and st_b == st_on,
                   f'再上移 {n_dev - 1} 次排到 Homebrew 下面={ib + 1 == ip}；保存={saved_b}；'
                   f'文件里这一行{pos_b}（预期 inside）；{brief(rows)}；{st_b}')
            # 再上移：越过 Homebrew，排到最前（写到托管块之后）
            rows = reload_page(dev, workdir, 'p8c') or rows
            want = moved(rows, find(rows, 'user', PO_DIR), -1)
            click_row(dev, workdir, 'p8c', PO_DIR, '↑')
            rows = path_rows(dump.fresh_dump(workdir, 'p8c_after'))
            ui_c = rows is not None and order(rows) == want and order(rows)[0][0] == 'user'
            saved_c, st_c = save(dev, workdir, mcp, 'p8c')
            pos_c = line_pos(dev, workdir, mcp, 'p8pc', PO_DIR)
            record('P8c', ui_c and saved_c and pos_c == 'above' and st_c == st_on,
                   f'越过 Homebrew 排到最前={ui_c}；保存={saved_c}；文件里这一行{pos_c}（预期 above：托管块之后）；{st_c}')

            # P9 页面开关开启：Homebrew 固定最前、没有 ↑↓；之前排在它前面的目录挪到它后面
            rows = reload_page(dev, workdir, 'p9') or rows
            seen = click_switch(dev, workdir, 'p9')
            st9 = brew_env(mcp)
            rows = path_rows(dump.fresh_dump(workdir, 'p9_rows'))
            ib = find(rows, 'brew')
            i_d = next((k for k, r in enumerate(rows or []) if r[0] == 'devbox'), -1)
            ip = find(rows, 'user', PO_DIR)
            root = dump.fresh_dump(workdir, 'p9_txt')
            sub_on = bp.has_text_containing(root, SUBTITLE_ON, bp.DETAIL)
            record('P9', seen is not None and any(TOAST_ON in t for t in seen) and ib == 0 and rows[ib][2:4] == (False, False)
                   and st9 == st_on and ip > i_d >= 1 and sub_on,
                   f'提示={seen}；{brief(rows)}；Homebrew 在最前且没有 ↑↓={ib == 0 and rows[ib][2:4] == (False, False)}；'
                   f'测试目录排在 DevBox 目录之后={ip > i_d >= 1}；开关说明到位={sub_on}；{st9}')
            # 开启时 DevBox 目录不能再上移到 Homebrew 前面
            seen = None
            if i_d >= 1:
                seen = click_row_toast(dev, workdir, 'p9b', rows[i_d][1])
            record('P9b', seen is not None and any(TOAST_BLOCK in t for t in seen), f'开启后第一个 DevBox 目录上移 → 提示={seen}')

            # P10 页面开关关闭：文件不变，Homebrew 行恢复 ↑ ↓
            rows = reload_page(dev, workdir, 'p10') or rows
            seen = click_switch(dev, workdir, 'p10')
            st10 = brew_env(mcp)
            pos10 = line_pos(dev, workdir, mcp, 'p10p', PO_DIR)
            rows = reload_page(dev, workdir, 'p10r') or rows
            ib = find(rows, 'brew')
            head10 = mcp_text(mcp, 'brew_priority').split('\n')[0]
            record('P10', seen is not None and any(TOAST_OFF in t for t in seen) and st10 == st9 and pos10 == 'below'
                   and ib >= 0 and rows[ib][2] and rows[ib][3] and '已关闭' in head10,
                   f'提示={seen}；{st10}（关闭前 {st9}）；测试目录仍在托管块之前={pos10 == "below"}；'
                   f'Homebrew 行恢复 ↑↓={ib >= 0 and rows[ib][2] and rows[ib][3]}；查询: {head10[:30]}')
    finally:
        bp.restore(dev, workdir, mcp, record, initial_on, initial)
    return bp.report(results)


def click_row_toast(dev, workdir, tag, entry):
    """点 entry 那一行的 ↑ 并抓提示（不能移动时页面弹一条说明）"""
    root = dump.fresh_dump(workdir, f'{tag}_ct')
    er = bp._node(root, entry, bp.DETAIL)
    if er is None:
        return None
    cy = bp._center(er)[1]
    hit = None
    for a in dump.texts(root):
        if a['text'].strip() != '↑':
            continue
        b = bp._bounds(a)
        if b:
            r = bp._rb(b)
            if abs(bp._center(r)[1] - cy) <= bp.ROW_TOL and r[0] > er[2] and bp._in(bp._center(b), bp.DETAIL):
                hit = r
                break
    if hit is None:
        return None
    bp._click_r(dev, hit, settle=0.3)
    seen = []
    for k in range(4):
        shot = dump.fresh_dump(workdir, f'{tag}_ctt{k}')
        for a in dump.texts(shot):
            t = a['text'].strip()
            if TOAST_BLOCK in t and t not in seen:
                seen.append(t)
        if seen:
            break
        time.sleep(0.3)
    return seen


if __name__ == '__main__':
    _wd = sys.argv[1] if len(sys.argv) > 1 else '.'
    try:
        _rc = main(_wd)
    except Exception as _e:  # noqa: BLE001
        # 用例自身出错（驱动 / 断言代码抛异常）：~/.zshrc 的还原在 main 的 finally 里已经做过；
        # 这里补一份报告——否则异常直接冒出去、不留报告，只能从控制台日志倒查
        import traceback
        _tb = ' | '.join(traceback.format_exc().strip().splitlines()[-3:])
        _note = f'用例执行中断：{_e.__class__.__name__}: {str(_e)[:160]} ← {_tb}'
        print(f'EXC: FAIL {_note}')
        _rc = bp.report([('EXC', False, _note)])
    sys.exit(_rc)
