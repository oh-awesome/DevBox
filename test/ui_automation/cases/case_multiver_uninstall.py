"""
case_multiver_uninstall.py —— 多版本依次卸载的端到端回归

背景：卸载的"还剩哪些版本"与"要不要摘配方行"不能在任务排队时算。连击卸载两个版本时，
第二个任务排队那一刻第一个还没卸完，算出来的"剩余"里仍带着第一个版本——最后一个版本被
当成"还有剩余"：配方行不摘、活跃链接切向已经删掉的那个版本。
所以两者都在任务真正执行时再算，已装快照在卸载成功时同步去掉被卸的版本。

本用例覆盖的是：依次卸载时每个分支的对外结果（回执文案、已装快照、current 链接、配方行、
命令链接、目录）。MCP 的卸载在任务进行中会直接拒绝（不排队），所以"连击排队"的时序在设备上
走不到，
那一段不在本用例里。

被测语言在 node / python 里挑：目录里有两个以上可安装版本、且设备上一个都没装的第一个
（两者都是多版本包、下载各 50 MB 左右；node 另有切换时生成的命令包装脚本，覆盖面更大）。

断言矩阵（操作走 MCP + 管理通道确认，文件实况走终端侧探针）：
  V1  装两个版本（高、低各一）→ 两个版本都在已装列表里
  V2  先卸活跃（高）版本 → 回执"活跃已切至 <低>"；current 指向低版本且可用；配方行还在；
      高版本目录已删
  V3  再卸低版本 → 回执"无剩余版本"（走的是最后一个版本的分支）；目录段已摘、包目录与
      命令链接都不留
  V4  再装两个版本，反过来先卸非活跃（低）版本 → 回执"活跃版本仍为 <高>"（剩余最高版本就是
      当前活跃版本，活跃没变）、current 仍指向高；再卸高版本 → "无剩余版本"、目录段已摘
  V5  三个版本且活跃版本不是最高的（另挑有三个以上可安装版本的语言；没有则跳过）：先把活跃
      切到中间版本，再卸非活跃的最低版本 → 预览与回执都说"活跃版本将变为 / 已切至 <最高>"
      （执行器卸完一律指向剩余版本里最高的一个，此时活跃会变，不能说"仍为"）；current 指向最高版本

⚠ 会改写设备上真实的 ~/.zshrc，并临时安装 / 卸载被测语言的两个（V5 再加三个）版本。默认 SKIP；
  按需开启：DEVBOX_MULTIVER=1。结束时还原（finally，失败也走）：仍装着的版本逐个卸掉 →
  开关拨回运行前的状态 → ~/.zshrc ← 运行前的备份（逐字节核对后才删备份）。
  设备上原本就装着被测语言、或它的目录里有不在安装记录里的文件时换下一个候选，都不可用则跳过。

前置：HarmonyBrew 本体已装且环境由 DevBox 注册 + MCP 开关开 + HiShell 终端已登录
      （备份 / 探针走终端，见 case_brew_evalenv）。

用法：python cases/case_multiver_uninstall.py [workdir]
"""

import sys, os, re, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import admin, terminal
from core.mcp import McpClient
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, FIRST_RUN_NEVER,  # noqa: F401
                               FIRST_RUN_OK, is_blue, run_script, backup_ok, restore_verified, backup_fail_note,
                               restore_unfinished_text,
                               mcp_text, brew_env, switch_on, wait_task_done)
from case_shellrc_merge import shell_probe

ROOT = os.path.dirname(_HERE)
MODE = os.environ.get('DEVBOX_MULTIVER', '').lower()
TASK_TIMEOUT = 20 * 60
# 候选语言 → 该语言在 ~/usr/local/bin 里可能留下的命令（node 的 npm / npx / corepack 是
# 切换活跃版本时生成的包装脚本）
CANDIDATES = [
    ('node', ['node', 'npm', 'npx', 'corepack']),
    ('python', ['python', 'python3', 'pip', 'pip3']),
]


def versions(mcp, lang: str) -> tuple:
    """(可安装版本列表, 已装版本列表, 活跃版本)——取 get_available_versions 的文本回执"""
    txt = mcp_text(mcp, 'get_available_versions', {'lang': lang})
    avail, inst, active = [], [], ''
    m = re.search(r'"available":\s*\[(.*?)\]', txt, re.S)
    if m:
        avail = re.findall(r'"([0-9][0-9.]*)', m.group(1))
    m = re.search(r'"installed":\s*"([^"]*)"', txt)
    if m:
        inst = [v.strip() for v in m.group(1).split(',') if v.strip()]
    m = re.search(r'"active":\s*"([^"]*)"', txt)
    if m:
        active = m.group(1).strip()
    return avail, inst, active


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def report() -> int:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        rp = f'{ROOT}/reports/case_multiver_uninstall_{ts}.md'
        os.makedirs(f'{ROOT}/reports', exist_ok=True)
        with open(rp, 'w', encoding='utf-8') as f:
            f.write(f'# 多版本连击卸载用例 {ts}\n\nMODE={MODE or "off"}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
            for aid, st, note in results:
                f.write(f'| {aid} | {st} | {note} |\n')
        fails = sum(1 for _, st, _ in results if st == 'FAIL')
        skips = sum(1 for _, st, _ in results if st == 'SKIP')
        print(f'\n报告: {rp}\nPASS {len(results) - fails - skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
        return fails

    if MODE != '1':
        results.append(('PRE', 'SKIP', '默认不跑（会改写设备 ~/.zshrc，并临时安装 / 卸载两个版本）。开启：DEVBOX_MULTIVER=1'))
        return report()

    dev.restart_app(wait=9.0, test_mode=True)
    if is_blue(dev, FIRST_RUN_OK):
        dev.click(*FIRST_RUN_NEVER, settle=1.0)
        dev.click(*FIRST_RUN_OK, settle=2.5)
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动/开关关）')
        return report()
    try:
        initial = brew_env(mcp)
        initial_on = switch_on(mcp)
    except Exception as e:
        record('PRE', False, f'前置状态读取失败，未改动任何文件: {e}')
        return report()
    print(f'初始注册态: {initial}；开关: {initial_on}')
    # 选被测语言：两个以上可安装版本、设备上一个都没装
    lang, cmds, avail, high, low = '', [], [], '', ''
    for cand, cand_cmds in CANDIDATES:
        a, inst, _ = versions(mcp, cand)
        print(f'{cand} 可装版本: {a}；已装: {inst}')
        if len(a) >= 2 and not inst:
            lang, cmds, avail, high, low = cand, cand_cmds, a, a[0], a[1]
            break
    if lang == '':
        results.append(('PRE', 'SKIP', 'node / python 都没有"两个以上可安装版本且一个未装"的候选——无法验证多版本连击卸载'))
        return report()

    def term(script: str, wait: float = 3.0) -> bool:
        try:
            return run_script(dev, workdir, script, wait)
        except Exception as e:
            print(f'终端通道异常（{e}）')
            return False

    def confirmed(tool: str, args: dict, before: str) -> str:
        """L4 工具：首次调用返回预览并登记待确认 → 管理通道同意 → 等任务终态"""
        preview = mcp_text(mcp, tool, args)
        if '操作 ID' not in preview:
            return f'no-confirm: {preview[:80]}'
        admin.approve(preview)
        return wait_task_done(mcp, TASK_TIMEOUT, before)

    def install(ver: str, lname: str = '') -> str:
        before = mcp_text(mcp, 'get_task_progress')
        mcp_text(mcp, 'install_runtime', {'lang': lname or lang, 'ver': ver}, idempotent=False)
        return wait_task_done(mcp, TASK_TIMEOUT, before)

    def installed() -> tuple:
        return versions(mcp, lang)[1:]

    def current_points(ver: str, lname: str = '') -> str:
        # readlink 可能给相对路径（<版本>）也可能给绝对路径——按版本号匹配。
        # 卸载活跃版本后 current 被重新链接，读回的不是裸版本号，两个分支都会走到
        l = lname or lang
        return (f'[ "$(readlink ~/usr/local/{l}/current 2>/dev/null)" = "{ver}" ] || '
                f'readlink ~/usr/local/{l}/current 2>/dev/null | grep -q \'/usr/local/{l}/{ver}\'')

    def no_links(lcmds=None) -> str:
        return ' && '.join(f'[ ! -e ~/usr/local/bin/{c} ] && [ ! -L ~/usr/local/bin/{c} ]' for c in (lcmds or cmds))

    def ver_key(v: str) -> list:
        """版本号 → 数值段列表（主机侧排序用；与应用的 verCmp 同一规则：数字段逐位比）"""
        return [int(x) for x in re.findall(r'\d+', v)[:3]]

    # ── E0 备份 + 应用备份挪开 + 校验 + 设备前置（与 case_shellrc_merge 同一套）──
    if not term(f'cp ~/.zshrc {BACKUP}\n', 2.5):
        record('E0', False, '终端未到位，.zshrc 未备份——中止（未改动任何文件）')
        terminal.finish(dev, workdir)
        return report()
    if not term(ASIDE_SCRIPT, 3.0):
        record('E0', False, f'已备份到 {BACKUP}，但应用备份未挪开（终端未到位）——中止，.zshrc 未改动；'
                            f'手工删除备份: rm {BACKUP}')
        terminal.finish(dev, workdir)
        return report()
    if not backup_ok(dev, workdir, mcp):
        record('E0', False, f'备份未落盘或校验结果读不回——中止，未装卸任何包；{backup_fail_note()}；'
                            f'备份 {BACKUP} 留在设备上，核对后手工删除')
        term(UNASIDE_SCRIPT, 3.0)
        terminal.finish(dev, workdir)
        return report()
    pre = shell_probe(dev, workdir, mcp, 'MV0', {
        'A': f'[ ! -e ~/usr/local/{lang} ] || [ -z "$(ls -A ~/usr/local/{lang} 2>/dev/null)" ]',
        'L': no_links(),
    })
    if pre is None or set(pre) != {'A', 'L'}:
        restored, verified = restore_verified(dev, workdir, mcp)
        term(UNASIDE_SCRIPT, 3.0)
        if restored and verified:
            term(f'rm -f {BACKUP}\n', 1.5)
        terminal.finish(dev, workdir)
        record('PRE', False, f'设备上 ~/usr/local/{lang} 里有不在安装记录里的文件，或已有同名命令（不是本用例'
                             f'装的）——不碰，中止；前置={pre}')
        return report()
    record('E0', True, f'被测语言 {lang} {high} / {low}；已备份到 {BACKUP} 并校验一致；设备前置: 目录空闲、无同名命令')

    def cleanup(lname: str = '', lcmds=None) -> None:
        """收尾：仍装着的版本逐个经确认链卸掉（最多五轮，防死循环）；最后核对快照与目录都清空"""
        l = lname or lang
        for _ in range(5):
            inst, _ = versions(mcp, l)[1:]
            if not inst:
                break
            try:
                final = confirmed('uninstall_runtime', {'lang': l, 'ver': inst[0]},
                                  mcp_text(mcp, 'get_task_progress'))
                record('RESTORE-卸载', 'last: done:' in final, f'收尾卸载 {l} {inst[0]}: {final[:70]}')
            except Exception as e:
                record('RESTORE-卸载', False, f'收尾卸载异常（{e}）——手工: 应用语言环境页卸载 {l}')
                return
        time.sleep(3)
        inst, active = versions(mcp, l)[1:]
        left = shell_probe(dev, workdir, mcp, 'RS', {
            'D': f'[ ! -e ~/usr/local/{l} ]',
            'K': no_links(lcmds),
        }) or []
        record('RESTORE-核对', not inst and active in ('', 'none') and left == ['D', 'K'],
               f'收尾后已装={inst} 活跃={active} 探针命中={left}（期望已装为空、[\'D\', \'K\']）')

    lang5, cmds5 = '', []

    try:
        # ── V1 装两个版本 ───────────────────────────────
        f1, f2 = install(high), install(low)
        time.sleep(2)
        inst, active = installed()
        record('V1', 'last: done:' in f1 and 'last: done:' in f2 and sorted(inst) == sorted([high, low]),
               f'安装终态: 高 {f1[:40]} / 低 {f2[:40]}；已装={inst} 活跃={active}（期望已装 {[high, low]}）')

        # ── V2 先卸活跃（高）版本：活跃切到低版本，配方行保留 ──────
        final = confirmed('uninstall_runtime', {'lang': lang, 'ver': high},
                          mcp_text(mcp, 'get_task_progress'))
        time.sleep(4)
        inst, active = installed()
        got = shell_probe(dev, workdir, mcp, 'V2', {
            'C': current_points(low),                                   # current 指向低版本
            'R': f'[ -e ~/usr/local/{lang}/current/bin/{lang} ]',       # 且可用
            'L': f'grep -qF \'usr/local/{lang}/current/bin\' ~/.zshrc',  # 还有剩余版本：配方行保留
            'D': f'[ ! -e ~/usr/local/{lang}/{high} ]',                 # 高版本目录已删
        }) or []
        record('V2', 'last: done:' in final and f'活跃已切至 {low}' in final and inst == [low] and active == low
               and got == ['C', 'R', 'L', 'D'],
               f'卸 {high} 终态: {final[:90]}；已装={inst} 活跃={active}；探针命中={got}（期望 [\'C\', \'R\', \'L\', \'D\']）')

        # ── V3 紧接着卸低版本：走最后一个版本的分支 ─────────────
        final = confirmed('uninstall_runtime', {'lang': lang, 'ver': low},
                          mcp_text(mcp, 'get_task_progress'))
        time.sleep(5)
        inst, active = installed()
        got = shell_probe(dev, workdir, mcp, 'V3', {
            'N': f'! grep -q \'usr/local/{lang}\' ~/.zshrc',             # 目录段已摘
            'D': f'[ ! -e ~/usr/local/{lang} ]',                        # 包目录已删
            'K': no_links(),                                            # 命令与包装脚本都不留
        }) or []
        record('V3', 'last: done:' in final and '无剩余版本' in final and '活跃已切至' not in final
               and inst == [] and active in ('', 'none') and got == ['N', 'D', 'K'],
               f'卸 {low} 终态: {final[:90]}；已装={inst} 活跃={active}；探针命中={got}（期望 [\'N\', \'D\', \'K\']）')

        # ── V4 反过来：先卸非活跃（低）版本，再卸活跃（高）版本 ────
        install(high)
        install(low)
        time.sleep(2)
        # 预览文案与执行后的回执一致：卸的是非活跃版本 → 活跃版本不变
        preview = mcp_text(mcp, 'uninstall_runtime', {'lang': lang, 'ver': low})
        record('V4-预览', f'活跃版本仍为 {high}' in preview and '活跃版本将变为' not in preview,
               f'卸 {low} 的预览: {preview[:90]}')
        admin.approve(preview)
        final = wait_task_done(mcp, TASK_TIMEOUT, mcp_text(mcp, 'get_task_progress'))
        time.sleep(4)
        inst, active = installed()
        got = shell_probe(dev, workdir, mcp, 'V4A', {
            'C': current_points(high),                                  # 活跃仍是高版本
            'R': f'[ -e ~/usr/local/{lang}/current/bin/{lang} ]',
            'L': f'grep -qF \'usr/local/{lang}/current/bin\' ~/.zshrc',
        }) or []
        record('V4-先卸非活跃', 'last: done:' in final and f'活跃版本仍为 {high}' in final
               and '活跃已切至' not in final
               and inst == [high] and active == high and got == ['C', 'R', 'L'],
               f'卸 {low} 终态: {final[:90]}；已装={inst} 活跃={active}；探针命中={got}'
               f'（期望回执含"活跃版本仍为 {high}"、已装=[{high}]、探针 [\'C\', \'R\', \'L\']）')
        final = confirmed('uninstall_runtime', {'lang': lang, 'ver': high},
                          mcp_text(mcp, 'get_task_progress'))
        time.sleep(5)
        inst, active = installed()
        got = shell_probe(dev, workdir, mcp, 'V4B', {
            'N': f'! grep -q \'usr/local/{lang}\' ~/.zshrc',
            'D': f'[ ! -e ~/usr/local/{lang} ]',
            'K': no_links(),
        }) or []
        record('V4-再卸活跃', 'last: done:' in final and '无剩余版本' in final and inst == []
               and active in ('', 'none') and got == ['N', 'D', 'K'],
               f'卸 {high} 终态: {final[:90]}；已装={inst} 活跃={active}；探针命中={got}（期望 [\'N\', \'D\', \'K\']）')

        # ── V5 三个版本、活跃版本不是最高的：卸非活跃的最低版本后活跃会变──
        # 执行器卸完一律指向剩余版本里最高的一个——此时预览与回执都必须说"将变为 / 已切至"，
        # 不能说"仍为"。另挑一个有三个以上可安装版本的语言（node 目录里只有两个版本）
        for cand, cand_cmds in CANDIDATES:
            a, inst5, _ = versions(mcp, cand)
            if len(a) >= 3 and not inst5:
                lang5, cmds5 = cand, cand_cmds
                top, mid, low5 = sorted(a, key=ver_key, reverse=True)[:3]
                break
        if lang5 == '':
            record('V5', 'SKIP', 'node / python 里没有"三个以上可安装版本且一个未装"的候选——'
                              '三版本的预览文案与切换不在本用例的验证范围')
        else:
            pre5 = shell_probe(dev, workdir, mcp, 'MV5', {
                'A': f'[ ! -e ~/usr/local/{lang5} ] || [ -z "$(ls -A ~/usr/local/{lang5} 2>/dev/null)" ]',
                'L': no_links(cmds5),
            })
            if pre5 is None or set(pre5) != {'A', 'L'}:
                record('V5', 'SKIP', f'设备上 ~/usr/local/{lang5} 里有不在安装记录里的文件，或已有同名命令'
                                     f'（不是本用例装的）——不碰，跳过；前置={pre5}')
                lang5, cmds5 = '', []
            else:
                f1, f2, f3 = install(top, lang5), install(mid, lang5), install(low5, lang5)
                time.sleep(2)
                inst5, active5 = versions(mcp, lang5)[1:]
                record('V5-安装', all('last: done:' in f for f in (f1, f2, f3))
                       and sorted(inst5, key=ver_key) == sorted([top, mid, low5], key=ver_key) and active5 == top,
                       f'装 {top} / {mid} / {low5}：终态 {f1[:30]} / {f2[:30]} / {f3[:30]}；'
                       f'已装={inst5} 活跃={active5}（期望已装 {[top, mid, low5]}、活跃 {top}）')
                # 把活跃版本切到中间那个：最高版本装着但不是活跃的
                final = confirmed('switch_runtime', {'lang': lang5, 'ver': mid},
                                  mcp_text(mcp, 'get_task_progress'))
                time.sleep(2)
                inst5, active5 = versions(mcp, lang5)[1:]
                record('V5-切换', 'last: done:' in final and active5 == mid,
                       f'切到 {mid}：终态 {final[:60]}；已装={inst5} 活跃={active5}（期望活跃 {mid}）')
                # 卸非活跃的最低版本：剩余最高版本（top）不是当前活跃版本（mid）→ 预览要说"将变为"
                preview = mcp_text(mcp, 'uninstall_runtime', {'lang': lang5, 'ver': low5})
                record('V5-预览', f'活跃版本将变为 {top}' in preview and '仍为' not in preview,
                       f'卸 {low5}（活跃 {mid}）的预览: {preview[:100]}（期望含"活跃版本将变为 {top}"）')
                admin.approve(preview)
                final = wait_task_done(mcp, TASK_TIMEOUT, mcp_text(mcp, 'get_task_progress'))
                time.sleep(4)
                inst5, active5 = versions(mcp, lang5)[1:]
                got = shell_probe(dev, workdir, mcp, 'V5', {
                    'C': current_points(top, lang5),                         # current 指向剩余最高版本
                    'D': f'[ ! -e ~/usr/local/{lang5}/{low5} ]',             # 最低版本目录已删
                    'M': f'[ -e ~/usr/local/{lang5}/{mid} ]',                # 中间版本还在
                }) or []
                record('V5-卸非活跃最低', 'last: done:' in final and f'活跃已切至 {top}' in final
                       and '仍为' not in final
                       and sorted(inst5, key=ver_key) == sorted([top, mid], key=ver_key)
                       and active5 == top and got == ['C', 'D', 'M'],
                       f'卸 {low5} 终态: {final[:90]}；已装={inst5} 活跃={active5}；探针命中={got}'
                       f'（期望回执含"活跃已切至 {top}"、已装 {[top, mid]}、活跃 {top}、探针 [\'C\', \'D\', \'M\']）')

    except Exception as e:
        # 用例自身出错（驱动 / 断言代码抛异常）：记一条带调用栈尾部的 FAIL，报告照常落盘——
        # 否则异常直接冒出去，连一份报告都不留，只能从控制台日志倒查
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        time.sleep(1)
        try:
            cleanup()
            if lang5 != '':
                cleanup(lang5, cmds5)
        except Exception as e:
            record('RESTORE-卸载', False, f'收尾异常（{e}）——手工: 应用语言环境页卸载 {lang} / {lang5}')
        if initial_on is not None:
            try:
                mcp_text(mcp, 'brew_priority', {'on': 'true' if initial_on else 'false'})
            except Exception as e:
                record('RESTORE-开关', False, f'开关未拨回运行前的状态: {e}')
        restored, verified = restore_verified(dev, workdir, mcp)
        restore_ok = False
        if not restored:
            record('RESTORE', False, restore_unfinished_text())
        else:
            try:
                after = brew_env(mcp)
                restore_ok = verified and after == initial
                record('RESTORE', restore_ok,
                       f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过/读不回"}；'
                       f'→ {after}（运行前 {initial}）')
            except Exception as e:
                record('RESTORE', False, f'~/.zshrc 已从备份还原，但终态核对失败（MCP: {e}）')
        if not term(UNASIDE_SCRIPT, 4.0):
            record('RESTORE-清理', False, f'终端未到位——手工：把 *.devtest-pre-* 改回原名；删除 ~/.devtest_probe.sh')
        if restore_ok:
            term(f'rm -f {BACKUP}\n', 1.5)
        elif restored:
            record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
        try:
            dev.screenshot('multiver_final')
        except Exception:
            pass
        terminal.finish(dev, workdir)
    return report()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
