"""
case_brew_crossproc.py —— 「brew PATH 优先」开关跨进程生效

开关在 UI 主进程里拨动；安装任务经 MCP 派发、在托盘（MCP）进程里执行，往托管块写 PATH 行时
必须按磁盘上最新的开关给 eval 行落位。偏好若读各进程自己的 preferences 缓存：托盘进程
按它上一次经 MCP 设过的旧值落位，"UI 里拨了开关再经 MCP 装工具"与"装完再拨开关"结果不一样。

夹具 cflow（通用工具，安装配方会往托管块写全局 bin 目录的 PATH 行）。开关位只有在块里有
静态 PATH 行时才读得出来，所以先装一次把 PATH 行垫出来，再开始拨开关。

断言矩阵：
  E0  ~/.zshrc 已备份并逐字节核对（本用例的安装 / 卸载 / 拨开关都会改写托管块）
  E1  清掉 .zshrc 里遗留的 DEVBOX_* 探针行（探针读回通道只回前 40 个 export 名；结束时整份还原）
  X1  夹具：经 MCP 装 cflow → 任务成功；之后开关位读得出（块里有 PATH 行）
  X2  经 MCP 把开关拨到"开"（这是托盘进程自己设的值）→ 托管块 PATH 行在前、eval 行在后
  X3  在 brew 页点开关拨到"关"（UI 主进程保存）→ MCP 查询"已关闭"、托管块 eval 行在前
      （托盘进程读到的是另一个进程刚存的值）
  X4  MCP 卸载 cflow → MCP 再装 cflow：托管块仍是 eval 行在前（按 UI 拨的"关"落位，
      不是托盘进程上次设的"开"）；文件实况同向
  X5  在 brew 页点开关拨到"开" → MCP 查询"已开启"
  X6  MCP 卸载 → MCP 再装：托管块 PATH 行在前、eval 行在后；文件实况同向
  收尾：夹具若还装着经 MCP 卸掉；开关拨回运行前状态；~/.zshrc ← 备份并逐字节核对；
        应用备份挪回；终端标签页关掉

设备上原本就装着 cflow、或 brew 没装时整条跳过。

前置：MCP 开关开 + HiShell 终端已登录（备份 / 探针走终端，见 case_brew_evalenv）。
用法：python cases/case_brew_crossproc.py [workdir]   （约 4-6 分钟，含 cflow 下载）
"""

import sys, os, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import admin, terminal, dump
from core.mcp import McpClient
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, run_script, backup_ok,
                               restore_verified, backup_fail_note, quota_script,
                               restore_unfinished_text, cond_probes, mcp_text, brew_env, switch_on,
                               brew_installed, wait_task_done)
from case_brew_priority import _p, SWITCH_X, brew_page_switch, dismiss_overlays

ROOT = os.path.dirname(_HERE)
TOOL = 'cflow'
TASK_TIMEOUT = 20 * 60
BLOCK = "/^# >>> ohpcd devenv >>>/,/^# <<< ohpcd devenv <<</"   # sed 地址范围（不含两端引号和 p 命令）
BEFORE = 'managed-before'   # eval 行在前
AFTER = 'managed-after'     # PATH 行在前、eval 行在后


def block_lines(pattern: str) -> str:
    """托管块里第一条匹配 pattern 的行在块内的序号（设备 shell 无 awk：sed 取块、grep -n 取行号）。
    sed 的地址范围连同 p 命令写在同一对单引号里——BLOCK 若自带一个结尾单引号，拼出来是
    `…<<<'p' ~/.zshrc | grep -n 'brew shellenv'`，引号配对整体错位，sed 拿到的是一条没写完的地址"""
    return f"$(sed -n '{BLOCK}p' ~/.zshrc | grep -n '{pattern}' | head -1 | cut -d: -f1)"


def order_checks(tag: str) -> dict:
    """托管块内 eval 行与 PATH 行先后的文件实况（KEY 带步骤号：探针行追加在 .zshrc 末尾，读回时按名区分）"""
    ev = block_lines('brew shellenv')
    pa = block_lines('usr/local/bin')
    return {
        f'{tag}_E': f"[ -n {ev} ] && [ -n {pa} ]",      # 块里两种行都在
        f'{tag}_B': f"[ {ev} -lt {pa} ]",                # eval 行在 PATH 行之前
        f'{tag}_A': f"[ {pa} -lt {ev} ]",                # PATH 行在 eval 行之前
    }


def ui_toggle(dev, workdir, mcp, want: bool):
    """在 brew 页点开关，拨到 want（点一下翻转一次；首击被吞则重点）。返回 (到位, 描述)"""
    for i in range(3):
        cy = brew_page_switch(dev, workdir)
        if cy is None:
            return False, '开关行未定位（brew 页未到位）'
        dev.click(_p(SWITCH_X, cy)[0], cy, settle=2.5)
        got = switch_on(mcp)
        if got == want:
            return True, f'点击 {i + 1} 次'
    return False, f'查询回执的开关位是 {got}'


def mcp_install(mcp) -> str:
    before = mcp_text(mcp, 'get_task_progress')
    try:
        mcp_text(mcp, 'install_tool', {'name': TOOL}, idempotent=False)
        return wait_task_done(mcp, TASK_TIMEOUT, before)
    except Exception as e:
        return f'异常: {e}'


def mcp_uninstall(mcp) -> str:
    preview = mcp_text(mcp, 'uninstall_tool', {'name': TOOL})
    if '操作 ID' not in preview:
        return f'no-confirm: {preview[:80]}'
    admin.approve(preview)
    return wait_task_done(mcp, TASK_TIMEOUT, mcp_text(mcp, 'get_task_progress'))


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def report() -> int:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        rp = f'{ROOT}/reports/case_brew_crossproc_{ts}.md'
        os.makedirs(f'{ROOT}/reports', exist_ok=True)
        with open(rp, 'w', encoding='utf-8') as f:
            f.write(f'# 「brew PATH 优先」开关跨进程生效用例 {ts}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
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

    try:
        if not brew_installed(mcp):
            results.append(('PRE', 'SKIP', 'brew 未安装——托管块里没有 eval 行，本用例没有可拨的对象'))
            return report()
        # 设备上原本就装着夹具工具：不拿用户装的东西当装卸对象
        pre = cond_probes(dev, workdir, mcp, {'CPRE_D': f'[ -e ~/usr/local/{TOOL} ]'})
        if pre is None:
            record('PRE', False, '终端未到位，设备前置探针没做成——中止（未改动任何文件）')
            return report()
        if 'CPRE_D' in pre[0]:
            results.append(('PRE', 'SKIP', f'设备上已有 ~/usr/local/{TOOL}（不是本用例装的）——不碰'))
            return report()

        # ── E0 备份 + 应用备份挪开 + 校验 ───────────────────────────
        if not run_script(dev, workdir, f'cp ~/.zshrc {BACKUP}\n', 2.5):
            record('E0', False, '终端未到位，.zshrc 未备份——中止（未改动任何文件）')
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
            return report()
        touched = True
        record('E0', True, f'已备份到 {BACKUP} 并校验一致；运行前 state={initial[0]} 开关位={initial_on}')

        # 探针读回通道（get_env_info.zshrcVars）只回文件里前 40 个 export 名：之前各轮留在 .zshrc
        # 里的 DEVBOX_* 探针行占满名额时，本用例追加的探针读不回。
        # 备份已逐字节核对，这里把遗留的探针行摘掉腾名额——只动 export DEVBOX_* 行（应用自己不写
        # 这种行，只有测试探针写），结束时整份文件从备份还原
        quota = quota_script()
        record('E1', run_script(dev, workdir, quota, 3.0), '清掉遗留的 DEVBOX_* 探针行，给本轮探针腾出读回名额')

        # ── X1 夹具：经 MCP 装 cflow（垫出块里的 PATH 行）────────────
        final = mcp_install(mcp)
        installed = 'last: done:' in final
        st1 = brew_env(mcp)[0]
        sw1 = switch_on(mcp)
        record('X1', installed and sw1 is not None,
               f'install_tool {TOOL} 终态: {final[:70]}；之后 state={st1}、开关位读出={sw1}')
        if not (installed and sw1 is not None):
            return report()

        # ── X2 经 MCP 拨到"开"（托盘进程自己设的值）────────────────────
        r2 = mcp_text(mcp, 'brew_priority', {'on': 'true'})
        on2, st2 = switch_on(mcp), brew_env(mcp)[0]
        record('X2', on2 is True and st2 == AFTER, f'MCP 设置回执: {r2[:40]}；查询开关位={on2}、state={st2}')

        # ── X3 UI 拨到"关" → 托盘进程读到的是 UI 进程刚存的值 ───────────
        ok3, why3 = ui_toggle(dev, workdir, mcp, False)
        on3, st3 = switch_on(mcp), brew_env(mcp)[0]
        record('X3', ok3 and st3 == BEFORE,
               f'brew 页点开关（{why3}）；MCP 查询开关位={on3}、state={st3}')

        # ── X4 MCP 卸载 → MCP 再装：仍按 UI 拨的"关"落位 ────────────────
        f4a = mcp_uninstall(mcp)
        f4b = mcp_install(mcp)
        installed = 'last: done:' in f4b
        st4 = brew_env(mcp)[0]
        time.sleep(2)
        # 探针行插在 .zshrc 开头读回：读回通道只回前 40 个 export 名，追加在末尾在本机读不回
        # 备份在探针之前、还原在探针之后，不留痕
        got4 = cond_probes(dev, workdir, mcp, order_checks('X4'), at_top=True)
        record('X4', 'last: done:' in f4a and installed and st4 == BEFORE and got4 is not None
               and 'X4_B' in got4[0] and 'X4_A' in got4[1],
               f'卸载: {f4a[:40]}；再装: {f4b[:40]}；state={st4}；文件实况成立={got4 and got4[0]} 不成立={got4 and got4[1]}'
               + ('（探针读不回：探针脚本没有执行）' if got4 is not None and not got4[0] and not got4[1] else '')
               + '（X4_B=eval 行在 PATH 行之前，X4_A=PATH 行在 eval 行之前）')

        # ── X5 UI 拨到"开" ──────────────────────────────────────────
        ok5, why5 = ui_toggle(dev, workdir, mcp, True)
        on5, st5 = switch_on(mcp), brew_env(mcp)[0]
        record('X5', ok5 and st5 == AFTER, f'brew 页点开关（{why5}）；MCP 查询开关位={on5}、state={st5}')

        # ── X6 MCP 卸载 → MCP 再装：按 UI 拨的"开"落位 ────────────────
        f6a = mcp_uninstall(mcp)
        f6b = mcp_install(mcp)
        installed = 'last: done:' in f6b
        st6 = brew_env(mcp)[0]
        time.sleep(2)
        got6 = cond_probes(dev, workdir, mcp, order_checks('X6'), at_top=True)
        record('X6', 'last: done:' in f6a and installed and st6 == AFTER and got6 is not None
               and 'X6_A' in got6[0] and 'X6_B' in got6[1],
               f'卸载: {f6a[:40]}；再装: {f6b[:40]}；state={st6}；文件实况成立={got6 and got6[0]} 不成立={got6 and got6[1]}'
               + ('（探针读不回：探针脚本没有执行）' if got6 is not None and not got6[0] and not got6[1] else ''))

    except Exception as e:
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        time.sleep(1)
        if installed:
            try:
                final = mcp_uninstall(mcp)
                record('RESTORE-夹具', 'last: done:' in final, f'收尾卸掉夹具 {TOOL}: {final[:70]}')
            except Exception as e:
                record('RESTORE-夹具', False, f'夹具 {TOOL} 未卸掉（{e}）——手工: 应用通用工具页卸载 {TOOL}')
        if touched:
            if initial_on is not None:
                try:
                    mcp_text(mcp, 'brew_priority', {'on': 'true' if initial_on else 'false'})
                except Exception as e:
                    record('RESTORE-开关', False, f'开关未拨回运行前的状态: {e}')
            try:
                restored, verified = restore_verified(dev, workdir, mcp)
            except Exception as e:
                print(f'RESTORE: 终端通道异常（{e}）')
                restored, verified = False, False
            restore_ok = False
            if not restored:
                record('RESTORE', False, restore_unfinished_text())
            else:
                try:
                    after = brew_env(mcp)
                    restore_ok = verified and after == initial
                    record('RESTORE', restore_ok,
                           f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过/读不回"}；'
                           f'终态 {after}（运行前 {initial}）')
                except Exception as e:
                    record('RESTORE', False, f'~/.zshrc 已从备份还原，但终态核对失败（MCP: {e}）')
            if not run_script(dev, workdir, 'rm -f ~/.zshrc.devtest-quota\n' + UNASIDE_SCRIPT, 4.0):
                record('RESTORE-清理', False, '终端未到位——手工：把 *.devtest-pre-* 改回原名；删除 ~/.devtest_probe.sh')
            if restore_ok:
                try:
                    run_script(dev, workdir, f'rm -f {BACKUP}\n', 1.5)
                except Exception as e:
                    print(f'RESTORE: 备份删除异常（{e}）')
            elif restored:
                record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
        terminal.finish(dev, workdir)

    return report()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
