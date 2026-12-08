"""
run_all.py —— 全量回归套件编排（run_smoke + 全部 case 顺序执行 + 汇总）

用例分级：
  L1 冒烟   run_smoke（全 13 页导航渲染）
  L2 功能   现有四件（brew_conan_smoke / brew_sources / lang_queue / tools_queue）
  L3 边缘   search_edge / keyboard_nav / theme_toggle / pagination_edge / mcp_security /
            brew_priority / brew_evalenv / env_manager / var_order（brew_priority / brew_evalenv / env_manager 会改写设备上真实的 ~/.zshrc，
            默认不跑、汇总里记 SKIP——DEVBOX_BREW_PRIORITY=1、DEVBOX_BREW_EVALENV=1|=full、
            DEVBOX_ENV_MANAGER=1 才跑，见各用例头注释）

一个用例的汇总状态：退出码非 0、或输出里有失败的断言行，记 FAIL；否则断言行全是 SKIP 的（默认不跑、
前置不满足）记 SKIP，其余记 PASS。

用法：python run_all.py [workdir] [--quick]
  --quick 只跑 L1 + L3（跳过 L2 含真实安装的长用例，约 10 分钟）
"""

import sys, os, time, datetime, re, subprocess

ROOT = os.path.dirname(os.path.abspath(__file__))

L1 = ['run_smoke.py']
L2 = ['cases/case_brew_conan_smoke.py', 'cases/case_brew_sources.py',
      'cases/case_lang_queue.py', 'cases/case_tools_queue.py']
L3 = ['cases/case_search_edge.py', 'cases/case_keyboard_nav.py',
      'cases/case_theme_toggle.py', 'cases/case_pagination_edge.py',
      'cases/case_mcp_security.py', 'cases/case_brew_priority.py',
      'cases/case_brew_evalenv.py', 'cases/case_env_manager.py',
      'cases/case_var_order.py']


def classify(returncode: int, out: str) -> str:
    """一个用例的汇总状态。各用例每条断言打印一行"<编号>: PASS|FAIL|SKIP <说明>"。
    有失败的断言、或退出码非 0 → FAIL；退出码 0 且一条断言都没执行、只有 SKIP 的（默认不跑的
    真机用例、前置不满足）→ SKIP——没跑的东西不算通过；其余 → PASS。输出里没有断言行的用例按退出码判"""
    states = re.findall(r'^\S+: (PASS|FAIL|SKIP) ', out, re.M)
    if 'FAIL' in states or returncode != 0:
        return 'FAIL'
    if states and all(s == 'SKIP' for s in states):
        return 'SKIP'
    return 'PASS'


def run_one(script: str, workdir: str) -> tuple[str, str]:
    t0 = time.time()
    print(f'\n{"="*60}\n▶ {script}\n{"="*60}')
    r = subprocess.run([sys.executable, f'{ROOT}/{script}', workdir],
                       capture_output=True, text=True, encoding='utf-8', errors='replace',
                       cwd=ROOT, timeout=1800)
    dt = time.time() - t0
    out = (r.stdout or '') + (r.stderr or '')
    print(out[-1500:])
    status = classify(r.returncode, out)
    print(f'◀ {script} → {status}（{dt:.0f}s，exit={r.returncode}）')
    return status, f'{dt:.0f}s'


def normalize_theme() -> bool:
    """归一化到模板捕获主题（浅色）：NCC 模板对反色失配——深色下全量导航会假失败。
    探针=侧栏空白 (200,900)；非浅色则点顶栏主题开关中心（⟳+64 点位）切换。"""
    import sys
    sys.path.insert(0, ROOT)
    from core.device import Device
    try:
        dev = Device('.')
        cur = dev.screenshot('ra_theme')
        p = cur.getpixel((200, 900))[:3]
        if p[0] > 128:
            print('主题归一化: 已是浅色（模板主题）✓')
            return True
        import time
        dev.click(3044, 46, settle=1.5)
        time.sleep(1.0)
        after = dev.screenshot('ra_theme2')
        p2 = after.getpixel((200, 900))[:3]
        ok = p2[0] > 128
        print(f'主题归一化: 深→浅 {"✓" if ok else "FAIL（需人工切浅色再跑）"}')
        return ok
    except Exception as e:
        print(f'主题归一化异常（跳过）: {e}')
        return True


def main() -> int:
    workdir = sys.argv[1] if len(sys.argv) > 1 and not sys.argv[1].startswith('--') else '.'
    quick = '--quick' in sys.argv
    suite = L1 + (L3 if quick else L2 + L3)

    print(f'DevBox 全量回归  quick={quick}  workdir={workdir}')
    normalize_theme()
    t0 = time.time()
    summary = []
    for s in suite:
        try:
            status, note = run_one(s, workdir)
        except subprocess.TimeoutExpired:
            status, note = 'FAIL', '1800s 超时'
        except Exception as e:
            status, note = 'FAIL', str(e)[:60]
        summary.append((s, status, note))

    ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
    rp = f'{ROOT}/reports/run_all_{ts}.md'
    os.makedirs(f'{ROOT}/reports', exist_ok=True)
    with open(rp, 'w', encoding='utf-8') as f:
        f.write(f'# 全量回归汇总 {ts}（{"quick" if quick else "full"}，{time.time()-t0:.0f}s）\n\n')
        f.write('| 用例 | 结果 | 耗时 |\n|---|---|---|\n')
        for s, st, note in summary:
            f.write(f'| {s} | {st} | {note} |\n')
    fails = sum(1 for _, st, _ in summary if st == 'FAIL')
    skips = sum(1 for _, st, _ in summary if st == 'SKIP')
    print(f'\n{"="*60}\n汇总: PASS {len(summary)-fails-skips} / FAIL {fails}'
          + (f' / SKIP {skips}' if skips else '') + f' → {rp}')
    return fails


if __name__ == '__main__':
    sys.exit(main())
