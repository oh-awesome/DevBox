"""
case_mcp_busy.py —— MCP 进度通道：忙碌拒绝 / 被取消的确认 / 排队中的切换

背景：
  · install_runtime 若不做"本进程有运行时任务在跑"的预检、只靠派发链兜底，回的是 isError=false 的
    "Another task is running…"——只看 isError 的调用方会把没派发当成已派发
  · 切换任务排队时的提示若走结果回调，会被派发链当成任务结果：进度记成 "failed: 已加入队列（第 N 位）"
  · 确认被用户取消 / 超时：不能直接把进度文字写成 failed——否则正在跑的任务被轮询方当成失败、启动标记被清掉

断言矩阵：
  E0  ~/.zshrc 已备份并逐字节核对（安装 / 切换会改写托管块）；记下运行前 node 的已装版本与活跃版本
  M1  装一个此前没装过的 node 版本（占住运行时队列）。任务登记为运行中之后：
        · install_runtime（再调用一次，装别的版本）→ isError："Another task is running: runtime task: node|<版本>. Retry after it finishes…"
        · switch_runtime / uninstall_runtime 预览 → 同样 isError 的忙碌拒绝（预检在预览阶段完成，
          call() 给预览失败的回执加"操作已拒绝："前缀——McpToolRegistry.ets call()）
        · pip_uninstall / uninstall_tool 预览 → 同样被回绝，且不登记待确认操作（待确认操作数不变；
          需要确认的卸载工具在预览阶段先做忙碌预检）
        · get_task_progress → Task: node <版本> + 进度文字（没有被改写成 failed）
      · 装完立刻查状态：node 此前一个版本都没装时，活跃版本 = 刚装的这个版本（不能等异步目录纠正，
        要等异步目录纠正的话，装完立刻查会是"已装、无活跃"；已有活跃版本时活跃不变）
  M2  空闲时预览一次"卸载第一个版本"（登记待确认）→ 再装第二个版本 → 任务进行中经管理通道同意这次卸载：
      回执"未执行：Another task is running: runtime task: node|<第二个版本>. Retry after it finishes…"；
      get_task_progress 仍是正在跑的那个安装（没有被改写成 failed）；第二个版本装完后第一个版本还在、
      活跃版本没变（同意时遇忙的操作没有排队、没有执行）
      （切换任务排队时的提示改进度通道一事，MCP 入口走不到——预检先行回绝）
  M3  同一批预览里的"卸载工具 node"在任务进行中被拒绝（管理通道 confirm.reject）：get_task_progress 仍以
      正在跑的任务开头，末尾附"（另一个操作未执行：确认被用户取消（…，opId=<操作 ID>））"；进度没有被改写
  M4  空闲时发起一次卸载确认再拒绝：get_task_progress → "Idle (last: failed: 确认被用户取消（…，opId=<操作 ID>）)"；
      node 的版本一个没少（什么都没执行）
  M5  空闲时预览一个执行不了的操作（Conan 未安装时 conan_uninstall_package）→ 按拒绝答复
      "操作已拒绝：Conan not installed"（isError），不登记待确认操作；
      设备上装了 Conan 时这条跳过（分支走不到）
  M6  同一操作重复提交只登记一条、只发一次通知；合并回执写明此前的操作 ID 与剩余有效期（刚提交 → 30 分钟）；
      参数不同（卸载另一个版本）另登记一条；被拒绝后什么都没执行
收尾：登记过的待确认操作逐个拒绝（用例中途异常也执行）；切回运行前的活跃版本；卸掉本用例装的版本；
      ~/.zshrc ← 备份并逐字节核对

设备上 node 没有两个未安装的可装版本时整条跳过。
前置：MCP 开关开 + HiShell 终端已登录（备份走终端，见 case_brew_evalenv）。
用法：python cases/case_mcp_busy.py [workdir]   （约 3-6 分钟，含两次 node 下载）
"""

import sys, os, re, time, json, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import admin, terminal
from core.mcp import McpClient
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP,  # noqa: F401
                               run_script, backup_ok, restore_verified, backup_fail_note,
                               restore_unfinished_text,
                               mcp_text, brew_env, switch_on, wait_task_done)
from case_brew_priority import dismiss_overlays
from case_multiver_uninstall import versions

ROOT = os.path.dirname(_HERE)
LANG = 'node'
TASK_TIMEOUT = 20 * 60


def call_text(mcp, tool: str, args: dict | None = None) -> str:
    """'ok:<回执>' 或 'err:<回执>'——isError 的回执在 McpClient.call 里抛 RuntimeError"""
    try:
        return 'ok:' + '\n'.join(c.get('text', '') for c in mcp.call(tool, args).get('content', []))
    except RuntimeError as e:
        return 'err:' + str(e)


def running_as(mcp, ver: str, timeout: float) -> str:
    """等 <ver> 的任务被登记为运行中（claim 之后），返回此时的 get_task_progress；超时 / 已结束返回 ''"""
    t0 = time.time()
    while time.time() - t0 < timeout:
        try:
            s = mcp_text(mcp, 'get_task_progress')
        except Exception:
            s = ''
        if s.startswith(f'Task: {LANG} {ver}\n') and not s.endswith('starting…') and '已加入队列' not in s:
            return s
        if s.startswith('Idle (last:'):
            return ''
        time.sleep(0.3)
    return ''


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def skip(aid, note):
        results.append((aid, 'SKIP', note))
        print(f'{aid}: SKIP {note}')

    def report() -> int:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        rp = f'{ROOT}/reports/case_mcp_busy_{ts}.md'
        os.makedirs(f'{ROOT}/reports', exist_ok=True)
        with open(rp, 'w', encoding='utf-8') as f:
            f.write(f'# MCP 进度通道回归（{ts}）\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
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
    initial, initial_on, touched = None, None, False
    inst0, active0 = [], ''
    added: list[str] = []          # 本用例装上去的版本（收尾逐个卸掉）
    ops: list[str] = []            # 本用例登记过的待确认操作（收尾逐个拒绝——已处理 / 已过期的拒绝无副作用）

    def term(script: str, wait: float = 3.0) -> bool:
        try:
            return run_script(dev, workdir, script, wait)
        except Exception as e:
            print(f'终端通道异常（{e}）')
            return False

    def confirmed(tool: str, args: dict) -> str:
        """L4 工具：预览 → 管理通道同意 → 等任务终态"""
        preview = mcp_text(mcp, tool, args)
        if '操作 ID' not in preview:
            return f'no-confirm: {preview[:80]}'
        admin.approve(preview)
        return wait_task_done(mcp, TASK_TIMEOUT, mcp_text(mcp, 'get_task_progress'))

    def reply(cmd: str) -> str:
        """管理通道回执里的 result 文本（回执是 {"ok":true,"result":"…"}）；解析不了原样返回"""
        raw = admin._post(cmd)
        try:
            return str(json.loads(raw).get('result', raw))
        except Exception:  # noqa: BLE001
            return raw

    def pending_op(tool: str, args: dict) -> tuple[str, str]:
        """L4 工具只预览（登记待确认操作）。返回 (操作 ID, 预览回执)；没登记上时操作 ID 为 ''"""
        try:
            preview = mcp_text(mcp, tool, args)
        except RuntimeError as e:
            return '', f'err:{e}'
        oid = admin.op_id(preview)
        if oid != '':
            ops.append(oid)
        return oid, preview

    def reject(tool: str, args: dict) -> tuple[str, str]:
        """L4 工具：只预览（登记待确认）→ 管理通道拒绝。返回 (管理通道回执, 操作 ID)"""
        oid, preview = pending_op(tool, args)
        if oid == '':
            return f'no-confirm: {preview[:80]}', ''
        return reply(f'confirm.reject:{oid}'), oid


    try:
        initial = brew_env(mcp)
        initial_on = switch_on(mcp)
        avail, inst0, active0 = versions(mcp, LANG)
        print(f'{LANG} 可装版本: {avail}；已装: {inst0}；活跃: {active0}')
        fresh = [v for v in avail if v not in inst0]
        if len(fresh) < 2:
            skip('PRE', f'{LANG} 没有两个未安装的可装版本（可装 {len(avail)}、已装 {inst0}）——无法占住运行时队列，整条跳过')
            return report()
        occ, occ2 = fresh[0], fresh[1]

        # ── E0 备份 ──────────────────────────────────────────────
        if not term(f'cp ~/.zshrc {BACKUP}\n', 2.5):
            record('E0', False, '终端未到位，.zshrc 未备份——中止（未改动任何文件）')
            terminal.finish(dev, workdir)
            return report()
        term(ASIDE_SCRIPT, 3.0)
        if not backup_ok(dev, workdir, mcp):
            record('E0', False, f'备份未落盘或校验结果读不回——中止；{backup_fail_note()}；备份 {BACKUP} 留在设备上，核对后手工删除')
            term(UNASIDE_SCRIPT, 3.0)
            terminal.finish(dev, workdir)
            return report()
        touched = True
        record('E0', True, f'已备份到 {BACKUP} 并校验一致；运行前已装={inst0} 活跃={active0}；本用例装 {occ} / {occ2}')

        # ── M1 第一个版本安装进行中：各入口的忙碌拒绝 ─────────────────
        before = mcp_text(mcp, 'get_task_progress')
        d1 = call_text(mcp, 'install_runtime', {'lang': LANG, 'ver': occ})
        added.append(occ)
        busy_expect = f'err:tool error: Another task is running: runtime task: {LANG}|{occ}. Retry after it finishes (get_task_progress).'
        # 需要确认的工具：忙碌预检在预览阶段就回绝，call() 给预览失败的回执加"操作已拒绝："前缀
        busy_expect_preview = f'err:tool error: 操作已拒绝：Another task is running: runtime task: {LANG}|{occ}. ' \
                              f'Retry after it finishes (get_task_progress).'
        prog = running_as(mcp, occ, 30.0) if d1.startswith(f'ok:Task dispatched: {LANG} {occ}.') else ''
        m1 = {}
        if prog != '':
            m1['install'] = call_text(mcp, 'install_runtime', {'lang': LANG, 'ver': occ2})
            m1['switch'] = call_text(mcp, 'switch_runtime', {'lang': LANG, 'ver': occ, 'confirm': 'false'})
            m1['uninstall'] = call_text(mcp, 'uninstall_runtime', {'lang': LANG, 'ver': occ, 'confirm': 'false'})
            m1['progress'] = mcp_text(mcp, 'get_task_progress')
            # 需要确认的包 / 工具卸载工具：预览阶段同样先做忙碌预检，被回绝的预览不登记待确认
            n0 = admin.pending()
            m1['pip'] = call_text(mcp, 'pip_uninstall', {'name': 'pip', 'confirm': 'false'})
            m1['tool'] = call_text(mcp, 'uninstall_tool', {'name': LANG})
            n1 = admin.pending()
            for k in ('pip', 'tool'):          # 预检失效时预览会登记待确认操作——收掉，别把通知留在设备上
                oid = admin.op_id(m1[k])
                if oid != '':
                    reply(f'confirm.reject:{oid}')
        record('M1-安装', d1.startswith(f'ok:Task dispatched: {LANG} {occ}.'), f'install_runtime {occ}: {d1[:70]}')
        if prog == '':
            skip('M1', f'{occ} 的安装任务没能观察到运行中（派发回执 {d1[:40]}；任务可能几秒内就完成了）——忙碌拒绝没法测')
        else:
            record('M1-install', m1['install'] == busy_expect,
                   f'安装进行中再调 install_runtime → {m1["install"][:110]}')
            record('M1-切换卸载', m1['switch'] == busy_expect_preview and m1['uninstall'] == busy_expect_preview,
                   f'switch_runtime → {m1["switch"][:70]} | uninstall_runtime → {m1["uninstall"][:70]}')
            record('M1-包卸载预览', m1['pip'] == busy_expect_preview,
                   f'安装进行中 pip_uninstall 预览 → {m1["pip"][:110]}')
            record('M1-工具卸载预览', m1['tool'] == busy_expect_preview,
                   f'安装进行中 uninstall_tool 预览 → {m1["tool"][:110]}')
            # 待确认操作数读不出来时 pending() 回 -1：-1 == -1 恒成立，不能算证据
            record('M1-未登记', n0 == n1 and n0 >= 0, f'待确认操作数 {n0} → {n1}（被回绝的预览不登记待确认操作）')
            record('M1-进度', m1['progress'].startswith(f'Task: {LANG} {occ}\n') and 'failed' not in m1['progress'],
                   f'get_task_progress → {m1["progress"][:80]!r}')
        f1 = wait_task_done(mcp, TASK_TIMEOUT, before)
        record('M1-装完', 'last: done:' in f1, f'{occ} 安装终态: {f1[:70]}')
        if 'last: done:' not in f1:
            raise RuntimeError(f'{occ} 没装上，后面的断言没有前置状态')
        # 装完立刻查状态：运行前一个版本都没装 → 活跃版本就是刚装的这个（安装完成时同步记活跃版本）；
        # 已有活跃版本 → 不变
        _, inst_a, active_a = versions(mcp, LANG)
        want_active = active0 if active0 != '' else occ
        record('M1-首版活跃', occ in inst_a and active_a == want_active,
               f'装完立刻查状态：已装={inst_a} 活跃={active_a}（期望活跃 {want_active}；运行前已装={inst0} 活跃={active0}）')

        # ── M2 确认通过时已有任务在跑：回"未执行"，正在跑的任务进度原样 ──────────
        # 待确认操作的预览只能在空闲时登记（uninstall_runtime / uninstall_tool 的预览都带忙碌预检，
        # 任务跑起来之后才预览会被直接回绝）。真实顺序 = 对话方空闲时预览 → 另一次调用开始装
        # 新版本 → 用户这才在通知上处理。同意卸载走的是同一个预检：回"未执行"，不排队、不执行
        before = mcp_text(mcp, 'get_task_progress')
        _, inst1, active1 = versions(mcp, LANG)
        oid_sw, ps = pending_op('uninstall_runtime', {'lang': LANG, 'ver': occ, 'confirm': 'false'})
        oid_un, pu = pending_op('uninstall_tool', {'name': LANG})
        d2 = call_text(mcp, 'install_runtime', {'lang': LANG, 'ver': occ2})
        added.append(occ2)
        prog2 = running_as(mcp, occ2, 30.0) if d2.startswith(f'ok:Task dispatched: {LANG} {occ2}.') else ''
        if oid_sw == '' or oid_un == '':
            skip('M2', f'空闲时的预览没有登记待确认操作（卸载版本 → {ps[:70]}；工具卸载 → {pu[:70]}）')
            skip('M3', '没有登记上的待确认操作可拒绝')
        elif prog2 == '':
            skip('M2', f'{occ2} 的安装任务没能观察到运行中（派发回执 {d2[:40]}）——确认后遇忙没法测')
            skip('M3', '同上（没有进行中的任务）')
        else:
            r2 = reply(f'confirm.approve:{oid_sw}')
            p2 = mcp_text(mcp, 'get_task_progress')
            record('M2-确认后遇忙', r2 == f'未执行：Another task is running: runtime task: {LANG}|{occ2}. '
                                          f'Retry after it finishes (get_task_progress).'
                   and p2.startswith(f'Task: {LANG} {occ2}\n') and 'failed' not in p2
                   and '已加入队列' not in p2 and '未执行' not in p2,
                   f'管理通道 {r2[:100]!r}；get_task_progress → {p2[:100]!r}')

            # ── M3 任务进行中：确认被拒绝只记附注 ───────────────────────
            r3 = reply(f'confirm.reject:{oid_un}')
            p3 = mcp_text(mcp, 'get_task_progress')
            m3 = re.search(r'\n（另一个操作未执行：确认被用户取消（.+，opId=' + re.escape(oid_un) + r'））$', p3)
            record('M3-进行中拒绝', '用户已取消该操作' in r3 and m3 is not None
                   and p3.startswith(f'Task: {LANG} {occ2}\n') and 'failed' not in p3,
                   f'管理通道 {r3[:60]!r}；get_task_progress → {p3[:150]!r}'
                   + ('' if p3.startswith(f'Task: {LANG} {occ2}\n') else f'（此刻任务已不在运行）'))
        for oid in (oid_sw, oid_un):
            if oid != '':
                reply(f'confirm.reject:{oid}')     # 跳过 / 没处理的那一个收掉，别把通知留在设备上
        f2 = wait_task_done(mcp, TASK_TIMEOUT, before)
        record('M2-第二个装完', 'last: done:' in f2 and occ2 in versions(mcp, LANG)[1], f'{occ2} 安装终态: {f2[:70]}；已装={versions(mcp, LANG)[1]}')
        want1 = set(inst1) | {occ2}
        record('M2-卸载未执行', set(versions(mcp, LANG)[1]) == want1 and versions(mcp, LANG)[2] == active1,
               f'已装={versions(mcp, LANG)[1]} 活跃={versions(mcp, LANG)[2]}（期望已装 {sorted(want1)}、活跃 {active1}；'
               f'同意时遇忙的卸载没有排队、没有执行）')

        # ── M4 空闲时：确认被拒绝记成终态 ─────────────────────────
        _, inst3, _ = versions(mcp, LANG)
        r4, oid4 = reject('uninstall_tool', {'name': LANG})
        p4 = mcp_text(mcp, 'get_task_progress')
        record('M4-空闲拒绝', '用户已取消该操作' in r4 and oid4 != ''
               and re.fullmatch(r'Idle \(last: failed: 确认被用户取消（.+，opId=' + re.escape(oid4) + r'）\)', p4) is not None,
                   f'管理通道 {r4[:60]!r}；get_task_progress → {p4[:120]!r}')
        record('M4-未执行', versions(mcp, LANG)[1] == inst3, f'node 已装版本未变: {versions(mcp, LANG)[1]}（拒绝前 {inst3}）')

        # ── M5 空闲时：预览没有给出可确认的操作说明（如本体未安装）→ 按拒绝答复，不登记待确认 ──────
        # （这种预览弹确认没有意义：用户同意后执行也注定失败，白白消耗一次确认）
        n5a = admin.pending()
        c5 = call_text(mcp, 'conan_uninstall_package', {'name': 'zlib'})
        n5b = admin.pending()
        oid5 = admin.op_id(c5)
        if oid5 != '':
            reply(f'confirm.reject:{oid5}')     # 设备上装了 Conan：预览照常登记——收掉，别把通知留在设备上
        if c5 == 'err:tool error: 操作已拒绝：Conan not installed':
            record('M5-无法执行的预览', n5a == n5b and n5a >= 0,
                   f'Conan 未安装时 conan_uninstall_package → {c5[:90]!r}；待确认操作数 {n5a} → {n5b}')
        elif oid5 != '':
            skip('M5', f'设备上已装 Conan，预览照常登记（{c5[:60]!r}）——"本体未安装"分支在设备上走不到，'
                       f'本用例不覆盖')
        else:
            record('M5-无法执行的预览', False, f'回执既不是拒绝答复、也没有登记待确认操作: {c5[:110]!r}')

        # ── M6 同一操作重复提交：只登记一条、只发一次通知（参数值只差首尾空白也算同一操作）──
        # 每次提交都登记一条的话，用户要确认两次；第二条执行时目标已被第一条卸掉，回"未执行"还把刚成功的进度改写成失败
        n6a = admin.pending()
        oid6, c6a = pending_op('uninstall_tool', {'name': LANG})
        oid6b, c6b = pending_op('uninstall_tool', {'name': LANG})
        oid6c, c6c = pending_op('uninstall_tool', {'name': f' {LANG} '})
        n6c = admin.pending()
        _, inst6, _ = versions(mcp, LANG)
        oid6d, c6d = pending_op('uninstall_runtime', {'lang': LANG, 'ver': occ, 'confirm': 'false'})
        n6d = admin.pending()
        merged = '同一操作此前已提交设备确认，仍在等待用户处理'
        record('M6-同一操作合并', oid6 != '' and oid6b == oid6 and oid6c == oid6 and n6a >= 0
               and n6c == n6a + 1 and merged not in c6a and merged in c6b and merged in c6c
               and f'（操作 ID {oid6}）' in c6b and f'（操作 ID {oid6}）' in c6c,
               f'同一卸载提交两次 + 包名带首尾空白提交一次 → 操作 ID {oid6} / {oid6b} / {oid6c}；'
               f'待确认操作数 {n6a} → {n6c}（只多 1 条）；第二次回执 {c6b[:110]!r}')
        # 有效期按那一条的剩余时间向下取整（留 1 秒容差）：刚提交 → 30 分钟；两次提交之间隔了 1 秒以上 → 29 分钟
        valid = re.compile(r'通知 (29|30) 分钟内有效')
        record('M6-合并回执有效期', all(valid.search(c) is not None for c in (c6b, c6c)),
               f'合并的回执按那一条的剩余时间写有效期（刚提交 → 30 分钟）: {c6c[-150:]!r}')
        record('M6-参数不同另登记', oid6d != '' and oid6d != oid6 and n6a >= 0 and n6d == n6a + 2 and merged not in c6d,
               f'另一个操作（卸载 {LANG} {occ}）→ 操作 ID {oid6d}；待确认操作数 {n6a} → {n6d}（多 2 条）')
        for oid in (oid6, oid6d):
            if oid != '':
                reply(f'confirm.reject:{oid}')     # 收掉，别把通知留在设备上
        record('M6-未执行', versions(mcp, LANG)[1] == inst6, f'node 已装版本未变: {versions(mcp, LANG)[1]}（提交前 {inst6}）')

    except Exception as e:
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        time.sleep(1)
        # 用例登记过的待确认操作全部收掉（中途异常时也有机会执行）：已同意 / 已拒绝 / 已过期的再拒绝一次无副作用
        for oid in ops:
            try:
                reply(f'confirm.reject:{oid}')
            except Exception:  # noqa: BLE001
                pass
        try:
            _, inst, active = versions(mcp, LANG)
            if active0 and active != active0 and active0 in inst:
                f = confirmed('switch_runtime', {'lang': LANG, 'ver': active0, 'confirm': 'true'})
                record('RESTORE-活跃', f'last: done: 已切换 {LANG} → {active0}' in f, f'切回 {active0}: {f[:70]}')
            for v in added:
                if v in versions(mcp, LANG)[1]:
                    f = confirmed('uninstall_runtime', {'lang': LANG, 'ver': v, 'confirm': 'true'})
                    record(f'RESTORE-{v}', 'last: done:' in f, f'卸掉本用例装的 {LANG} {v}: {f[:70]}')
            _, inst, active = versions(mcp, LANG)
            record('RESTORE-版本', inst == inst0 and active == active0, f'收尾后已装={inst} 活跃={active}（运行前 {inst0} / {active0}）')
        except Exception as e:
            record('RESTORE-版本', False, f'收尾异常（{e}）——手工核对 node 已装版本（运行前 {inst0}，本用例装了 {added}）')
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
                term(f'rm -f {BACKUP}\n', 1.5)
            elif restored:
                record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
            if not term(UNASIDE_SCRIPT, 4.0):
                record('RESTORE-清理', False, '终端未到位——手工：把 *.devtest-pre-* 改回原名；删除 ~/.devtest_probe.sh')
        terminal.finish(dev, workdir)

    return report()


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
