"""
case_ledger_missing.py —— 安装账本目录不存在时的第一次安装

安装账本是 ~/usr/local/.devbox/devenv-pkg-registry.json。全新安装的应用没有这个目录：第一次装工具时
账本"读不出"必须按"还没有账本"处理、由这次安装把目录和文件建出来——不能当成"账本损坏"而拒绝写入
（真机上应用一装好就建了目录，这个状态靠把目录挪开来模拟）。

断言矩阵：
  E0  清掉 .zshrc 里遗留的 DEVBOX_* 探针行；~/.zshrc 已备份并逐字节核对（安装会改写托管块）
  A1  把账本目录整个挪开后：~/usr/local/.devbox 不存在（设备实况）
  A2  经 MCP install_tool 装 cflow → 任务成功（不是"登记失败"）
  A3  设备实况：账本目录与账本文件已重新建出、账本里有 cflow 的记录、版本目录在
  A4  经 MCP 卸载 cflow → 任务成功；账本里 cflow 的记录已删（新建的账本可读可写）
  收尾：账本目录 ← 挪开的原目录（内容逐项核对：记录条数与运行前一致）；~/.zshrc ← 备份并逐字节核对

设备上原本就装着 cflow、或账本目录本来就不在时整条跳过。
前置：MCP 开关开 + HiShell 终端已登录（备份 / 探针走终端，见 case_brew_evalenv）。
用法：python cases/case_ledger_missing.py [workdir]   （约 2-3 分钟，含 cflow 下载）
"""

import sys, os, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import admin, terminal
from core.mcp import McpClient
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, TAG,  # noqa: F401
                               run_script, backup_ok, restore_verified, backup_fail_note, quota_script,
                               restore_unfinished_text, cond_probes,
                               mcp_text, brew_env, switch_on, wait_task_done)
from case_brew_priority import dismiss_overlays

ROOT = os.path.dirname(_HERE)
TOOL = 'cflow'
TASK_TIMEOUT = 20 * 60
LEDGER_DIR = '~/usr/local/.devbox'
LEDGER = f'{LEDGER_DIR}/devenv-pkg-registry.json'
ASIDE = f'{LEDGER_DIR}.devtest-aside-{TAG}'


def probes(dev, workdir, mcp, checks: dict):
    """cond_probes 的重试包装：探针行一律插在 .zshrc 开头（读回通道只回前 40 个 export 名）。
    终端焦点刚被别的窗口抢走时脚本送不进去（返回 None）——稍候重送，最多三次"""
    for i in range(3):
        got = cond_probes(dev, workdir, mcp, checks, at_top=True)
        if got is not None:
            return got
        time.sleep(2.0)
    return None


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def report() -> int:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        rp = f'{ROOT}/reports/case_ledger_missing_{ts}.md'
        os.makedirs(f'{ROOT}/reports', exist_ok=True)
        with open(rp, 'w', encoding='utf-8') as f:
            f.write(f'# 账本目录不存在时的第一次安装用例 {ts}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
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
    initial, initial_on, touched, installed, moved = None, None, False, False, False

    def confirmed(tool: str, args: dict, before: str) -> str:
        """L4 工具（卸载）：首次调用返回预览并登记待确认 → 管理通道同意 → 等任务终态"""
        preview = mcp_text(mcp, tool, args)
        if '操作 ID' not in preview:
            return f'no-confirm: {preview[:80]}'
        admin.approve(preview)
        return wait_task_done(mcp, TASK_TIMEOUT, before)

    try:
        pre = probes(dev, workdir, mcp, {
            'T': f'[ -e ~/usr/local/{TOOL} ]',            # 设备上已有夹具工具
            'B': f'[ -f {LEDGER} ]',                      # 账本文件在
        })
        if pre is None:
            record('PRE', False, '终端未到位，设备前置探针没做成——中止（未改动任何文件）')
            terminal.finish(dev, workdir)
            return report()
        if 'T' in pre[0]:
            results.append(('PRE', 'SKIP', f'设备上已有 ~/usr/local/{TOOL}（不是本用例装的）——不碰'))
            terminal.finish(dev, workdir)
            return report()
        if 'B' not in pre[0]:
            results.append(('PRE', 'SKIP', '账本文件本来就不在（没有可挪开的目录）——本用例没有可铺的前置状态'))
            terminal.finish(dev, workdir)
            return report()

        # ── E0 清掉遗留探针行 → 备份 → 应用备份挪开 → 校验 ──────────────────
        # 读回通道（get_env_info.zshrcVars）只回文件里前 40 个 export 名：之前各轮留在 .zshrc 末尾的
        # DEVBOX_* 探针行占名额时，备份校验 / 还原校验追加在末尾的探针读不回（会被当成"没备份成"）。
        # 只摘 export DEVBOX_* 行（应用自己不写这种行，只有测试探针写）；备份在摘除之后
        quota = quota_script()
        if not run_script(dev, workdir, quota + f'cp ~/.zshrc {BACKUP}\n', 3.5):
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
            record('E0', False, f'备份未落盘或校验结果读不回——中止；{backup_fail_note()}；备份 {BACKUP} 留在设备上，核对后手工删除')
            run_script(dev, workdir, UNASIDE_SCRIPT, 4.0)
            terminal.finish(dev, workdir)
            return report()
        touched = True
        record('E0', True, f'已备份到 {BACKUP} 并校验一致')

        # ── A1 挪开账本目录（原目录整体留作还原用；记下原账本的记录条数） ──────
        mv_script = (f'n=$(grep -c \'"name"\' {LEDGER})\n'
                     f'echo "$n" > ~/.devtest_ledger_n0\n'
                     f'mv {LEDGER_DIR} {ASIDE}\n')
        if not run_script(dev, workdir, mv_script, 2.5):
            record('A1', False, '终端未到位，账本目录没挪开——中止')
            return report()
        moved = True
        g1 = probes(dev, workdir, mcp, {
            'G': f'[ ! -e {LEDGER_DIR} ]',                 # 账本目录已不在
            'K': f'[ -f {ASIDE}/devenv-pkg-registry.json ]',          # 原账本在挪开的位置
        })
        record('A1', g1 is not None and 'G' in g1[0] and 'K' in g1[0],
               f'账本目录已挪到 {ASIDE}：目录不在={g1 and "G" in g1[0]} 原账本还在={g1 and "K" in g1[0]} 不成立={g1 and g1[1]}')

        # ── A2 没有账本目录时经 MCP 安装 ────────────────────────────
        before = mcp_text(mcp, 'get_task_progress')
        try:
            mcp_text(mcp, 'install_tool', {'name': TOOL}, idempotent=False)
            final = wait_task_done(mcp, TASK_TIMEOUT, before)
        except Exception as e:
            final = f'异常: {e}'
        installed = 'last: done:' in final
        record('A2', installed and '登记失败' not in final,
               f'install_tool {TOOL} 终态: {final[:90]}')

        # ── A3 设备实况：目录与账本重新建出、有记录、版本目录在 ──────────
        g3 = None
        if installed:
            time.sleep(2)
            g3 = probes(dev, workdir, mcp, {
                'F': f'[ -f {LEDGER} ]',                           # 账本文件重新建出
                'R': f"grep -q '\"records\"' {LEDGER}",            # 是一份账本（records 数组）
                'L': f"grep -q '\"name\": *\"{TOOL}\"' {LEDGER}",   # 里有 cflow 的记录
                'D': f'[ -e ~/usr/local/{TOOL} ]',                  # 版本目录在
            })
        record('A3', g3 is not None and all(k in g3[0] for k in ['F', 'R', 'L', 'D']),
               f'设备实况成立={g3 and g3[0]} 不成立={g3 and g3[1]}（F=账本文件重新建出 R=是账本格式 L=有 cflow 记录 D=版本目录在）')

        # ── A4 新建的账本可读可写：经 MCP 卸载，记录随之删除 ────────────
        f4 = confirmed('uninstall_tool', {'name': TOOL}, mcp_text(mcp, 'get_task_progress'))
        gone = 'last: done:' in f4
        installed = not gone
        g4 = None
        if gone:
            time.sleep(2)
            g4 = probes(dev, workdir, mcp, {
                'L': f"! grep -q '\"name\": *\"{TOOL}\"' {LEDGER}",   # 账本里 cflow 的记录已删
                'D': f'[ ! -e ~/usr/local/{TOOL} ]',                  # 版本目录已删
            })
        record('A4', gone and g4 is not None and 'L' in g4[0] and 'D' in g4[0],
               f'卸载: {f4[:70]}；设备实况成立={g4 and g4[0]} 不成立={g4 and g4[1]}')

    except Exception as e:
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        time.sleep(1)
        if installed:
            try:
                final = confirmed('uninstall_tool', {'name': TOOL}, mcp_text(mcp, 'get_task_progress'))
                record('RESTORE-夹具', 'last: done:' in final, f'收尾卸掉夹具 {TOOL}: {final[:70]}')
            except Exception as e:
                record('RESTORE-夹具', False, f'夹具 {TOOL} 未卸掉（{e}）——手工: 应用通用工具页卸载 {TOOL}')
        if moved:
            # 原账本目录挪回去。期间新建的目录先改名挪开（不直接删）：里面若只有这次安装建的
            # 账本文件才删掉；夹具没卸掉 / 还有别的文件时留着（记录里有位置），不盲删。
            # 核对：原账本回到原位、记录条数与运行前一致
            NEW = f'{LEDGER_DIR}.devtest-new-{TAG}'
            back = (f'if [ -e {LEDGER_DIR} ]; then mv {LEDGER_DIR} {NEW}; fi\n'
                    f'mv {ASIDE} {LEDGER_DIR}\n'
                    f'c=$(ls -A {NEW} | wc -l)\n'
                    f'if [ "$c" = "1" ] && [ -f {NEW}/devenv-pkg-registry.json ]; then rm -rf {NEW}; fi\n')
            names_ok = None
            try:
                okb = run_script(dev, workdir, back, 3.5)
                time.sleep(1.0)
                if okb:
                    names_ok = probes(dev, workdir, mcp, {
                        'LMB': f'[ -f {LEDGER} ] && [ "$(grep -c \'"name"\' {LEDGER})" = "$(<~/.devtest_ledger_n0)" ]',
                        'NEW': f'[ ! -e {NEW} ]',                   # 期间新建的目录已清掉
                    })
                    run_script(dev, workdir, 'rm -f ~/.devtest_ledger_n0\n', 1.5)
            except Exception as e:
                okb = False
                print(f'账本目录还原异常（{e}）')
            good = names_ok is not None and 'LMB' in names_ok[0]
            note = ('原账本目录已挪回并核对记录条数一致' if good else
                    f'账本目录未确认还原（终端到位={okb}，核对探针成立={names_ok and names_ok[0]} 不成立={names_ok and names_ok[1]}）'
                    f'——手工: ls {ASIDE} {LEDGER_DIR}，必要时 mv {ASIDE} {LEDGER_DIR}')
            if names_ok is not None and 'NEW' in names_ok[1]:
                note += f'；期间新建的目录留在了 {NEW}（夹具未卸掉或里面有其他文件）——核对后手工删除'
            record('RESTORE-账本', good, note)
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
