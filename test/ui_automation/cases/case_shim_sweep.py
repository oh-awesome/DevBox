"""
case_shim_sweep.py —— 卸载收尾清命令链接与包装脚本（node 的 npm / npx / corepack）

背景：版本切换会给 node 生成 npm / npx / corepack 的命令包装脚本——它们是普通文件，不是
符号链接，readlink 看不出指向哪里。卸载 node 时只按链接目标清，这三个脚本会留在
~/usr/local/bin 里，执行时报"文件不存在"。

包装脚本由激活配方（shim 步骤）生成：安装不生成，只有切换活跃版本才生成；切到当前活跃
版本会被判为无事可做直接拒绝。所以要造出"包装脚本在"的形态，得装两个版本再切到另一个。

断言矩阵：
  S1  install_runtime node <高> → 任务成功
  S1a install_runtime node <低> → 任务成功；已装 = [高, 低]，活跃仍是 <高>（装版不抢活跃）
  S1b switch_runtime → <低>（L4）→ 任务成功
  S2  切换后的形态：npm 是普通文件（不是链接）、内容引用 /usr/local/node/current/；node 是
      命令链接；npm / npx / corepack 都在
  S3  uninstall_runtime <低>（正活跃，L4）→ 任务成功、回执"活跃已切至 <高>"；包装脚本还在
      且仍引用 current（随新的活跃版本重新生成——还有剩余版本时不清它们）
  S4  uninstall_runtime <高>（L4）→ 任务成功、回执"无剩余版本"；已装列表为空
  S5  卸完后 ~/usr/local/bin 里 node / npm / npx / corepack 都不在（文件与链接都不留），
      ~/usr/local/node 目录已删

⚠ 会临时安装并卸载 node 的两个版本（下载约 100 MB）。默认 SKIP；按需开启：DEVBOX_SHIM_SWEEP=1
设备上原本就装着 node、或目录里不足两个可装版本时整条跳过——不拿用户装的东西当卸载对象。
安装会改写 ~/.zshrc 托管块，所以与其他用例同一套备份 / 还原（逐字节核对后才删备份）。

前置：MCP 开关开 + HiShell 终端已登录（备份 / 探针走终端，见 case_brew_evalenv）。

用法：python cases/case_shim_sweep.py [workdir]
"""

import sys, os, re, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import admin, terminal
from core.mcp import McpClient
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP,  # noqa: F401
                               run_script, backup_ok, restore_verified, backup_fail_note,
                               restore_unfinished_text,
                               mcp_text, brew_env, zshrc_vars, switch_on,
                               wait_task_done)

ROOT = os.path.dirname(_HERE)
MODE = os.environ.get('DEVBOX_SHIM_SWEEP', '').lower()
TASK_TIMEOUT = 20 * 60
CMDS = ('node', 'npm', 'npx', 'corepack')
SHIMS = ('npm', 'npx', 'corepack')


def node_versions(mcp) -> tuple:
    """(可安装版本列表, 已装版本列表, 活跃版本)——取 get_available_versions 的文本回执"""
    txt = mcp_text(mcp, 'get_available_versions', {'lang': 'node'})
    # 版本行形如 "24.19.0 (53 MB)"——取版本号，不带体积后缀
    m = re.search(r'"available":\s*\[(.*?)\]', txt, re.S)
    avail = re.findall(r'"([0-9][0-9.]*)', m.group(1)) if m else []
    m = re.search(r'"installed":\s*"([^"]*)"', txt)
    inst = [v.strip() for v in m.group(1).split(',') if v.strip()] if m else []
    m = re.search(r'"active":\s*"([^"]*)"', txt)
    return avail, inst, (m.group(1).strip() if m else '')


def gone(name: str) -> str:
    return f'[ ! -e ~/usr/local/bin/{name} ] && [ ! -L ~/usr/local/bin/{name} ]'


def present(name: str) -> str:
    return f'[ -e ~/usr/local/bin/{name} ] || [ -L ~/usr/local/bin/{name} ]'


def probe(dev, workdir, mcp, step: str, checks: dict):
    """设备侧文件实况探针（同 case_shellrc_merge.shell_probe）：条件成立写
    export DEVBOX_<step>_<KEY>_OK=1，否则 _BAD=1，经 get_env_info 的变量名读回"""
    parts = []
    for k, cond in checks.items():
        parts.append(f"if {cond}; then echo 'export DEVBOX_{step}_{k}_OK=1' >> ~/.zshrc; "
                     f"else echo 'export DEVBOX_{step}_{k}_BAD=1' >> ~/.zshrc; fi")
    if not run_script(dev, workdir, '\n'.join(parts) + '\n', 3.0 + 0.5 * len(checks)):
        return None
    time.sleep(1.0)
    names = zshrc_vars(mcp)
    return [k for k in checks if f'DEVBOX_{step}_{k}_OK' in names]


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []
    want0 = ['D'] + [c.upper() for c in CMDS]   # node 目录与四个命令都不在

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def report() -> int:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        rp = f'{ROOT}/reports/case_shim_sweep_{ts}.md'
        os.makedirs(f'{ROOT}/reports', exist_ok=True)
        with open(rp, 'w', encoding='utf-8') as f:
            f.write(f'# 卸载收尾清包装脚本用例 {ts}\n\nMODE={MODE or "off"}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
            for aid, st, note in results:
                f.write(f'| {aid} | {st} | {note} |\n')
        fails = sum(1 for _, st, _ in results if st == 'FAIL')
        skips = sum(1 for _, st, _ in results if st == 'SKIP')
        print(f'\n报告: {rp}\nPASS {len(results) - fails - skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
        return fails

    if MODE != '1':
        results.append(('PRE', 'SKIP', '默认不跑（会临时安装并卸载 node 的两个版本）。开启：DEVBOX_SHIM_SWEEP=1'))
        return report()

    dev.restart_app(wait=9.0, test_mode=True)
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动/开关关）')
        return report()
    try:
        avail, inst0, _ = node_versions(mcp)
    except Exception as e:
        record('PRE', False, f'取不到 node 的版本信息（目录未加载完？稍后重试）: {e}')
        return report()
    if inst0:
        results.append(('PRE', 'SKIP', f'设备上已装着 node {inst0}——不拿用户装的东西当卸载对象'))
        return report()
    if len(avail) < 2:
        results.append(('PRE', 'SKIP', f'目录里 node 的可装版本不足两个（{avail}）——包装脚本只在切换活跃版本时生成，无法验证'))
        return report()
    ver, ver2 = avail[0], avail[1]   # 高版本先装（首版即活跃），再装低版本并切过去

    def confirmed_call(tool: str, args: dict, before: str) -> str:
        """L4 工具（卸载 / 切换）：首次调用返回预览并登记待确认 → 管理通道同意 → 等任务终态"""
        preview = mcp_text(mcp, tool, args)
        if '操作 ID' not in preview:
            return f'no-confirm: {preview[:80]}'
        admin.approve(preview)
        return wait_task_done(mcp, TASK_TIMEOUT, before)

    BUSY_MARKS = ('Another task is running', 'Another task is being dispatched', 'UI 正在执行任务', '未执行')

    def is_busy(text: str) -> bool:
        return any(m in text for m in BUSY_MARKS)

    def uninstall_confirmed(v: str) -> str:
        """卸载（L4）。上一个任务还在收尾时 MCP 直接拒绝（不排队）：预览回执不带操作 ID、
        文案说明有任务在跑——这种稍等重试。其余不带操作 ID 的回执（版本没装、参数非法…）
        和工具报错都是重试也不会变的拒绝：立即抛出，不白等 6 轮"""
        last = ''
        for _ in range(6):
            try:
                res = confirmed_call('uninstall_runtime', {'lang': 'node', 'ver': v},
                                     mcp_text(mcp, 'get_task_progress'))
                if not res.startswith('no-confirm:'):
                    return res
                last = res
                if not is_busy(res):
                    break
            except Exception as e:
                last = str(e)
                if not is_busy(last):
                    break
            time.sleep(10)
        raise RuntimeError(last)

    # ── E0 备份 + 应用备份挪开 + 校验（安装会改写 .zshrc 托管块）──
    if not run_script(dev, workdir, f'cp ~/.zshrc {BACKUP}\n', 2.5):
        record('E0', False, '终端未到位，.zshrc 未备份——中止（未改动任何文件）')
        terminal.finish(dev, workdir)
        return report()
    run_script(dev, workdir, ASIDE_SCRIPT, 3.0)
    initial, initial_on, touched = None, None, False
    try:
        initial = brew_env(mcp)
        initial_on = switch_on(mcp)
        if not backup_ok(dev, workdir, mcp):
            record('E0', False, f'备份未落盘或校验结果读不回——中止；{backup_fail_note()}；'
                                f'备份 {BACKUP} 留在设备上，核对后手工删除')
            return report()
        pre = probe(dev, workdir, mcp, 'N0', {
            'D': '[ ! -e ~/usr/local/node ]',                       # node 目录不存在
            **{c.upper(): gone(c) for c in CMDS},                    # 四个命令都不在
        })
        record('E0', True, f'已备份到 {BACKUP} 并校验一致；设备前置: {pre}（期望 {want0}）')
        if pre != want0:
            record('PRE', False, '设备上已有 node 目录或同名命令（不是本用例装的）——不碰，中止')
            return report()
        touched = True

        # ── S1 安装高版本 ───────────────────────────
        before = mcp_text(mcp, 'get_task_progress')
        mcp_text(mcp, 'install_runtime', {'lang': 'node', 'ver': ver}, idempotent=False)
        final = wait_task_done(mcp, TASK_TIMEOUT, before)
        time.sleep(2)
        record('S1', 'last: done:' in final, f'install_runtime node {ver} 终态: {final[:70]}')

        # ── S1a 再装低版本：装版不抢活跃 ────────────────
        before = mcp_text(mcp, 'get_task_progress')
        mcp_text(mcp, 'install_runtime', {'lang': 'node', 'ver': ver2}, idempotent=False)
        final = wait_task_done(mcp, TASK_TIMEOUT, before)
        time.sleep(2)
        _, inst, active = node_versions(mcp)
        record('S1a', 'last: done:' in final and sorted(inst) == sorted([ver, ver2]) and active == ver,
               f'install_runtime node {ver2} 终态: {final[:70]}；已装={inst} 活跃={active}（期望已装 {[ver, ver2]}、活跃 {ver}）')

        # ── S1b 切到低版本：npm / npx / corepack 的包装脚本由激活配方（switch_runtime）
        # 生成，安装不生成——不切换，这条用例验的就不是包装脚本这一形态 ──
        final = confirmed_call('switch_runtime', {'lang': 'node', 'ver': ver2},
                               mcp_text(mcp, 'get_task_progress'))
        time.sleep(2)
        record('S1b', 'last: done:' in final, f'switch_runtime node {ver} → {ver2} 终态: {final[:70]}')

        # ── S2 切换后的形态：npm 是引用 current 的包装脚本（普通文件）────
        got = probe(dev, workdir, mcp, 'S2', {
            'F': '[ -f ~/usr/local/bin/npm ] && [ ! -L ~/usr/local/bin/npm ]',          # 普通文件而非链接
            'C': "grep -q 'usr/local/node/current/' ~/usr/local/bin/npm",               # 内容引用 current
            'N': '[ -L ~/usr/local/bin/node ]',                                          # node 是命令链接
            **{c.upper(): present(c) for c in SHIMS},
        }) or []
        want = ['F', 'C', 'N', 'NPM', 'NPX', 'COREPACK']
        record('S2', got == want, f'切换后形态: 命中={got}（期望 {want}；N= node 链接在，F/C= npm 是引用 current 的普通文件包装脚本）')

        # ── S3 卸掉正活跃的低版本：活跃切回高版本，包装脚本随新的活跃版本重新生成 ──
        final = uninstall_confirmed(ver2)
        time.sleep(5)   # 链接清理是异步的，给设备侧一点时间
        _, inst, active = node_versions(mcp)
        got = probe(dev, workdir, mcp, 'S3', {
            'C': "grep -q 'usr/local/node/current/' ~/usr/local/bin/npm",
            **{c.upper(): present(c) for c in SHIMS},
            'N': '[ -L ~/usr/local/bin/node ]',
        }) or []
        want3 = ['C', 'NPM', 'NPX', 'COREPACK', 'N']
        record('S3', 'last: done:' in final and f'活跃已切至 {ver}' in final
               and inst == [ver] and active == ver and got == want3,
               f'uninstall_runtime node {ver2} 终态: {final[:70]}；已装={inst} 活跃={active}；'
               f'探针命中={got}（期望回执含"活跃已切至 {ver}"、探针 {want3}）')

        # ── S4 卸掉最后一个版本 ───────────────────────
        final = uninstall_confirmed(ver)
        time.sleep(5)
        _, inst, active = node_versions(mcp)
        record('S4', 'last: done:' in final and '无剩余版本' in final and not inst and active == '',
               f'uninstall_runtime node {ver} 终态: {final[:70]}；账本已装={inst or "（空）"} 活跃={active or "（空）"}')

        # ── S5 卸载后：四个命令与 node 目录都不在 ─────────────────
        got = probe(dev, workdir, mcp, 'S5', {
            'D': '[ ! -e ~/usr/local/node ]',
            **{c.upper(): gone(c) for c in CMDS},
        }) or []
        record('S5', got == want0, f'卸载后残留检查: 命中={got}（期望 {want0}）')

    except Exception as e:
        # 用例自身出错（驱动 / 断言代码抛异常）：记一条带调用栈尾部的 FAIL，报告照常落盘——
        # 否则异常直接冒出去，连一份报告都不留，只能从控制台日志倒查
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        # ── 还原（任何一步失败都走）：卸干净 → 开关拨回 → ~/.zshrc ← 备份并核对 → 应用备份放回 ──
        time.sleep(1)
        if touched:
            try:
                for _ in range(3):
                    _, inst, _ = node_versions(mcp)
                    if not inst:
                        break
                    final = uninstall_confirmed(inst[0])
                    record('RESTORE-node', 'last: done:' in final, f'收尾卸载 node {inst[0]}: {final[:70]}')
                time.sleep(3)
                _, inst, active = node_versions(mcp)
                left = probe(dev, workdir, mcp, 'RS', {
                    'D': '[ ! -e ~/usr/local/node ]',
                    **{c.upper(): gone(c) for c in CMDS},
                })
                record('RESTORE-核对', not inst and active == '' and left == want0,
                       f'收尾后已装={inst} 活跃={active!r} 探针={left}（期望已装为空、探针 {want0}）')
            except Exception as e:
                record('RESTORE-node', False, f'node 收尾卸载异常（{e}）——手工: 应用语言环境页卸载 node')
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
