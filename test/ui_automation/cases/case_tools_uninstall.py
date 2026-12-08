"""
case_tools_uninstall.py —— 通用工具页「卸载」走协议链

工具页的卸载不能是裸 rm -rf：那样安装记录不删（卸完仍显示已装）、~/.zshrc 里本工具的 PATH 目录段
与配方行不摘、也不进任务队列与跨进程锁（能和另一个进程里的安装同时动 ~/usr/local）。所以与
MCP uninstall_tool 同一条链路：RuntimeMgr.uninstall → DevEnvUninstall.afterRemove
（删版本目录 → 摘 PATH 目录段与配方行 → 清命令链接 → 删账本）。

断言矩阵：
  E0  ~/.zshrc 已备份并逐字节核对（本用例的安装 / 卸载都会改写托管块）
  S0  夹具：经 MCP install_tool 装 cflow → 任务成功；设备实况：版本目录在、安装账本有记录、
      全局命令链接在；运行前 ~/.zshrc 没有全局 bin 目录的 PATH 行时，安装后写出这一行
  S1  通用工具页「已安装」tab 列出该工具；选中后详情面板是「已安装」、操作区有「卸载」
  S2  点「卸载」弹确认框：标题「卸载 cflow」、「确认卸载」按钮在 → 点确认
  S3  卸载走协议链（设备实况）：版本目录不在、账本无记录、全局命令链接不在
      （全局 bin 目录的 PATH 行由所有工具共用，卸载后按设计留在块里——只记录不断言）
  S4  页面收尾：「已安装」tab 不再列出该工具；详情操作区不再有针对它的「卸载」；
      MCP 侧任务空闲（工具页卸载不占用托盘进程的任务通道）
  S5  （附加信息）确认后立刻经 MCP 探测跨进程锁：install_runtime 在 UI 任务执行期间应被
      "UI 正在执行任务"挡下。窗口很短，没观察到只记录不计失败

收尾：夹具若还装着 → MCP uninstall_tool 卸掉；~/.zshrc ← 备份并逐字节核对；应用备份挪回。

前置：MCP 开关开 + HiShell 终端已登录（备份 / 探针走终端，见 case_brew_evalenv）。
设备上原本就装着 cflow 时整条跳过——不拿用户装的东西当卸载对象。

用法：python cases/case_tools_uninstall.py [workdir]   （约 2-4 分钟，含 cflow 下载）
"""

import sys, os, re, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import admin, terminal, dump
from core.device import _sh
from core.mcp import McpClient
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP,  # noqa: F401
                               run_script, backup_ok, restore_verified, backup_fail_note,
                               restore_unfinished_text,
                               mcp_text, brew_env, switch_on, wait_task_done, zshrc_vars)
from case_brew_priority import (goto_page, click_button, find_exact_in, find_containing_in,
                                has_text_containing, dismiss_overlays)

ROOT = os.path.dirname(_HERE)
TOOL = 'cflow'
TASK_TIMEOUT = 20 * 60
LEDGER = '~/usr/local/.devbox/devenv-pkg-registry.json'
# 标定系区域（3120×2080；经 case_brew_priority._p 换算到实际屏幕）
CONTENT = (500, 150, 3120, 2080)          # 侧栏以外的内容区
TAB_REGION = (500, 200, 3120, 700)        # 分段 tab 一行
# 列表列宽 38%：全屏窗口下列表到 x≈1488、详情面板从 x≈1507 起。
# 详情区不能从 2200 起——「卸载」按钮（DevBtn 外层被 layoutWeight 拉满、可见按钮只有左端一小块，
# 文字在 x≈1606）落在区域外，S1 把"按钮在"判成了"不在"
# 列表上沿：tab 一行在 y≈265–326，首行标题在 y≈443–470（中心 456）——上沿不能取 500，只有一条已装记录时
# 它就是首行，标题中心落在区域外，S1 把"列出了"判成"没列出"
LIST_REGION = (500, 380, 1500, 1950)      # 左侧列表
DETAIL_REGION = (1500, 300, 3120, 1950)   # 右侧详情面板
DIALOG_REGION = (700, 700, 2600, 1900)
PAGE_MARK = '基础命令行工具的安装与管理'   # 通用工具页标题的副标题（侧栏也有「通用工具」四字，不能当页面标记）


def probe(dev, workdir, mcp, step: str, checks: dict):
    """设备侧文件实况探针（同 case_shellrc_merge.shell_probe）：条件成立写
    export DEVBOX_<step>_<KEY>_OK=1，否则 _BAD=1，经 get_env_info 的变量名读回。
    返回 (成立的 KEY, 明确不成立的 KEY)；终端未到位返回 None"""
    parts = []
    for k, cond in checks.items():
        parts.append(f"if {cond}; then echo 'export DEVBOX_{step}_{k}_OK=1' >> ~/.zshrc; "
                     f"else echo 'export DEVBOX_{step}_{k}_BAD=1' >> ~/.zshrc; fi")
    if not run_script(dev, workdir, '\n'.join(parts) + '\n', 3.0 + 0.5 * len(checks)):
        return None
    time.sleep(1.0)
    names = zshrc_vars(mcp)
    return ([k for k in checks if f'DEVBOX_{step}_{k}_OK' in names],
            [k for k in checks if f'DEVBOX_{step}_{k}_BAD' in names])


def app_front(dev) -> None:
    """终端用过之后把 DevBox 调回前台（已在运行 = 切到前台；HiShell 窗口可能盖住点击落点）"""
    _sh('hdc shell "aa start -b com.develop.opensource.devbox -a EntryAbility"', 30)
    time.sleep(2.5)


GLOBAL_BIN_LINE = 'usr/local/bin'   # 通用工具的命令链接目录：它的 PATH 行由所有工具共用，卸载后按设计留在块里


def installed_checks(bin_line_new: bool) -> dict:
    """夹具已装形态的设备实况条件。bin_line_new：运行前 ~/.zshrc 里没有全局 bin 目录的 PATH 行——
    安装后应写出这一行（运行前就有则无从区分是不是本次写的，不断言）"""
    checks = {
        'D': f'[ -e ~/usr/local/{TOOL} ]',                       # 版本目录在
        'L': f"grep -q '\"name\": *\"{TOOL}\"' {LEDGER}",     # 安装账本有记录
        'K': f'[ -e ~/usr/local/bin/{TOOL} ] || [ -L ~/usr/local/bin/{TOOL} ]',   # 全局命令链接在
    }
    if bin_line_new:
        checks['Z'] = f"grep -q '{GLOBAL_BIN_LINE}' ~/.zshrc"    # 托管块里写出全局 bin 目录的 PATH 行
    return checks


def removed_checks() -> dict:
    """夹具已卸形态的设备实况条件（协议链的落点：版本目录 / 账本记录 / 命令链接）"""
    return {
        'D': f'[ ! -e ~/usr/local/{TOOL} ]',                     # 版本目录已删
        'L': f"! grep -q '\"name\": *\"{TOOL}\"' {LEDGER}",   # 账本记录已删
        'K': f'[ ! -e ~/usr/local/bin/{TOOL} ] && [ ! -L ~/usr/local/bin/{TOOL} ]',   # 命令链接已清
        'Z': f"grep -q '{GLOBAL_BIN_LINE}' ~/.zshrc",            # 全局 bin 目录的 PATH 行仍在（按设计保留，仅供信息）
    }


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def report() -> int:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        rp = f'{ROOT}/reports/case_tools_uninstall_{ts}.md'
        os.makedirs(f'{ROOT}/reports', exist_ok=True)
        with open(rp, 'w', encoding='utf-8') as f:
            f.write(f'# 通用工具页卸载走协议链用例 {ts}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
            for aid, st, note in results:
                f.write(f'| {aid} | {st} | {note} |\n')
        fails = sum(1 for _, st, _ in results if st == 'FAIL')
        skips = sum(1 for _, st, _ in results if st == 'SKIP')
        print(f'\n报告: {rp}\nPASS {len(results) - fails - skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
        return fails

    dev.restart_app(wait=9.0, test_mode=True)
    time.sleep(2)
    dismiss_overlays(dev, workdir, 'pre')
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动/开关关）')
        return report()
    initial, initial_on, touched, installed = None, None, False, False

    def confirmed(tool: str, args: dict, before: str) -> str:
        """L4 工具（卸载）：首次调用返回预览并登记待确认 → 管理通道同意 → 等任务终态"""
        preview = mcp_text(mcp, tool, args)
        if '操作 ID' not in preview:
            return f'no-confirm: {preview[:80]}'
        admin.approve(preview)
        return wait_task_done(mcp, TASK_TIMEOUT, before)

    try:
        # 设备上原本就装着夹具工具：不拿用户装的东西当卸载对象。
        # 顺带记下运行前 ~/.zshrc 里有没有全局 bin 目录的 PATH 行（安装应写出这一行）
        pre = probe(dev, workdir, mcp, 'TU0', {'D': f'[ -e ~/usr/local/{TOOL} ]',
                                               'Z': f"grep -q '{GLOBAL_BIN_LINE}' ~/.zshrc"})
        if pre is None:
            record('PRE', False, '终端未到位，设备前置探针没做成——中止（未改动任何文件）')
            terminal.finish(dev, workdir)
            return report()
        if 'D' in pre[0]:
            results.append(('PRE', 'SKIP', f'设备上已有 ~/usr/local/{TOOL}（不是本用例装的）——不碰'))
            terminal.finish(dev, workdir)
            return report()
        bin_line_new = 'Z' not in pre[0]

        # ── E0 备份 + 应用备份挪开 + 校验 ───────────────────────────
        if not run_script(dev, workdir, f'cp ~/.zshrc {BACKUP}\n', 2.5):
            record('E0', False, '终端未到位，.zshrc 未备份——中止（未改动任何文件）')
            terminal.finish(dev, workdir)
            return report()
        run_script(dev, workdir, ASIDE_SCRIPT, 3.0)
        try:
            initial = brew_env(mcp)
            initial_on = switch_on(mcp)
        except Exception as e:
            print(f'读运行前状态异常（{e}）')
        if not backup_ok(dev, workdir, mcp):
            record('E0', False, f'备份未落盘或校验结果读不回——中止；{backup_fail_note()}；'
                                f'备份 {BACKUP} 留在设备上，核对后手工删除')
            run_script(dev, workdir, UNASIDE_SCRIPT, 4.0)
            terminal.finish(dev, workdir)
            return report()
        touched = True
        record('E0', True, f'已备份到 {BACKUP} 并校验一致')

        # ── S0 夹具：经 MCP 装 cflow ──────────────────────────────
        before = mcp_text(mcp, 'get_task_progress')
        try:
            mcp_text(mcp, 'install_tool', {'name': TOOL}, idempotent=False)
            final = wait_task_done(mcp, TASK_TIMEOUT, before)
        except Exception as e:
            final = f'异常: {e}'
        installed = 'last: done:' in final
        got = lost = None
        if installed:
            time.sleep(2)
            got, lost = probe(dev, workdir, mcp, 'TU1', installed_checks(bin_line_new)) or (None, None)
        want0 = ['D', 'L', 'K'] + (['Z'] if bin_line_new else [])
        record('S0', installed and got is not None and all(k in got for k in want0),
               f'install_tool {TOOL} 终态: {final[:70]}；设备实况成立={got} 不成立={lost}'
               f'（必备 {want0}；Z=托管块写出全局 bin 目录的 PATH 行，运行前已有则不断言）')
        if not (installed and got is not None and all(k in got for k in want0)):
            return report()

        # ── S1 通用工具页：已安装 tab 列出该工具，详情有「卸载」 ─────────
        app_front(dev)
        if not goto_page(dev, workdir, '通用工具', PAGE_MARK, 'tu'):
            record('S1', False, '通用工具页未到位')
            return report()
        root = None
        listed = False
        for attempt in range(4):
            click_button(dev, workdir, f'tu_tab{attempt}', '已安装', TAB_REGION, settle=1.5)
            root = dump.fresh_dump(workdir, f'tu_list{attempt}')
            listed = find_exact_in(root, TOOL, LIST_REGION) is not None
            if listed:
                break
            time.sleep(1.5)
        if not listed:
            record('S1', False, f'「已安装」tab 没有列出 {TOOL}')
            return report()
        p = find_exact_in(root, TOOL, LIST_REGION)
        dev.click(*p, settle=1.5)
        root = dump.fresh_dump(workdir, 'tu_sel')
        chip = has_text_containing(root, '已安装', DETAIL_REGION)
        has_un = find_exact_in(root, '卸载', DETAIL_REGION) is not None
        record('S1', chip and has_un, f'「已安装」tab 列出 {TOOL}；详情「已安装」={chip}，「卸载」按钮={has_un}')
        if not (chip and has_un):
            return report()

        # ── S2 点「卸载」→ 确认框 → 确认 ─────────────────────────────
        if not click_button(dev, workdir, 'tu_un', '卸载', DETAIL_REGION, settle=1.2):
            record('S2', False, '「卸载」按钮没点成')
            return report()
        root = dump.fresh_dump(workdir, 'tu_dlg')
        title = find_containing_in(root, f'卸载 {TOOL}', DIALOG_REGION) is not None
        if not title:
            record('S2', False, '点「卸载」后没有出现确认框（或标题不是「卸载 <工具名>」）')
            return report()
        if not click_button(dev, workdir, 'tu_ok', '确认卸载', DIALOG_REGION, settle=0.3):
            record('S2', False, '确认框里没有「确认卸载」按钮')
            return report()
        record('S2', True, f'确认框标题「卸载 {TOOL}」在，「确认卸载」已点')

        # ── S5（附加信息）确认后立刻探跨进程锁：UI 任务执行期间 install_runtime 应被挡下 ──
        locked = '(未观察到)'
        try:
            r = mcp_text(mcp, 'install_runtime', {'lang': 'node', 'ver': '0.0.0-probe'})
            locked = 'UI 正在执行任务' if 'UI 正在执行任务' in r else f'未挡下: {r[:50]}'
        except Exception as e:
            locked = f'异常: {str(e)[:60]}'

        # ── 等页面收尾：已安装 tab 不再列出该工具（卸载在 UI 进程里跑，期间不切窗口）──
        gone, toast = False, False
        for attempt in range(30):
            root = dump.fresh_dump(workdir, f'tu_wait{attempt}')
            gone = find_exact_in(root, TOOL, LIST_REGION) is None
            if gone:
                toast = has_text_containing(root, '已卸载')
                break
            time.sleep(1.0)
        if not gone:
            # 页面还列着：再等一会（目录大时删得慢），仍然列着就是没收尾
            time.sleep(10)
            root = dump.fresh_dump(workdir, 'tu_wait_last')
            gone = find_exact_in(root, TOOL, LIST_REGION) is None
            toast = has_text_containing(root, '已卸载')

        # ── S3 设备实况：协议链的落点（版本目录 / 账本记录 / 命令链接）───────────
        got, lost = (None, None)
        if gone:
            time.sleep(2)
            got, lost = probe(dev, workdir, mcp, 'TU3', removed_checks()) or (None, None)
        record('S3', gone and got is not None and all(k in got for k in ('D', 'L', 'K')),
               f'页面已不再列出={gone}；设备实况成立={got} 不成立={lost}'
               f'（必备 D/L/K；Z=全局 bin 目录的 PATH 行仍在，按设计保留，仅供信息）')

        # ── S4 页面收尾 + MCP 侧空闲 ────────────────────────────────
        idle = 'Idle' in mcp_text(mcp, 'get_task_progress')
        un_left = False
        app_front(dev)
        if gone and goto_page(dev, workdir, '通用工具', PAGE_MARK, 'tu_end'):
            click_button(dev, workdir, 'tu_tab_end', '已安装', TAB_REGION, settle=1.5)
            root = dump.fresh_dump(workdir, 'tu_end_list')
            un_left = find_exact_in(root, TOOL, LIST_REGION) is not None
        record('S4', gone and not un_left and idle,
               f'「已安装」tab 不再列出 {TOOL}={gone and not un_left}；toast「已卸载」抓到={toast}；MCP 任务通道={idle}')
        record('S5', True, f'（附加信息，不计失败）确认后跨进程锁探测: {locked}')
        installed = not (got is not None and 'D' in got)

    except Exception as e:
        # 用例自身出错（驱动 / 断言代码抛异常）：记一条带调用栈尾部的 FAIL，报告照常落盘
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        time.sleep(1)
        if installed:
            # 中途失败、夹具还装着：经 MCP 卸掉（L4：预览 → 管理通道同意）
            try:
                final = confirmed('uninstall_tool', {'name': TOOL}, mcp_text(mcp, 'get_task_progress'))
                record('RESTORE-夹具', 'last: done:' in final, f'收尾卸掉夹具 {TOOL}: {final[:70]}')
            except Exception as e:
                record('RESTORE-夹具', False, f'夹具 {TOOL} 未卸掉（{e}）——手工: 应用通用工具页卸载 {TOOL}')
        if touched:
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
                    restore_ok = verified and initial is not None and after == initial
                    record('RESTORE', restore_ok,
                           f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过/读不回"}；'
                           f'→ {after}（运行前 {initial}）')
                except Exception as e:
                    record('RESTORE', False, f'~/.zshrc 已从备份还原，但终态核对失败（MCP: {e}）')
            if restore_ok:
                run_script(dev, workdir, f'rm -f {BACKUP}\n', 1.5)
            elif restored:
                record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
            if not run_script(dev, workdir, UNASIDE_SCRIPT, 4.0):
                record('RESTORE-清理', False, '终端未到位——手工：把 *.devtest-pre-* 改回原名；删除 ~/.devtest_probe.sh')
        terminal.finish(dev, workdir)

    return report()



if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
