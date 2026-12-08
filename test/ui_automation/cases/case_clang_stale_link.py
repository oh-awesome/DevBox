# -*- coding: utf-8 -*-
"""
case_clang_stale_link.py —— 早先的安装方式留下的 ~/usr/local/bin/clang、clang++ 链接：检测工具链时自动清掉

背景：早先的命令行工具安装清单在 ~/usr/local/bin 下建 clang、clang++ 两个链接，并把
~/usr/local/bin 的 PATH 行放在托管块最后（最优先）。clang 按"自己被调用时所在的目录"找系统头文件，
经过这个链接调用时搜索列表里只有 clang 自带的头文件目录、没有 sysroot（features.h not found，链接时
cannot open Scrt1.o）。按早先的清单装过、之后没有卸载重装的设备上链接还在，新开终端和 Conan 构建里
按名字调用的 clang 就落在它上面。现行清单不建这两个链接。

应用检测工具链时（总览页、C / C++ 页、Conan 页）发现按名字调用的 clang 不能用，并且落在
这两个链接上，就把它们清掉。按名字调用本来就能用时不动它们；用户自己的同名文件
（不是指向命令行工具目录的链接）也不动。

断言矩阵：
  C0  ~/.zshrc 已备份并逐字节核对（本用例往托管块末尾加一行 PATH，探针也写这个文件）
  C1  前置：命令行工具已装；~/usr/local/bin 下没有 clang、clang++（有则整条跳过——不是本用例建的，不碰）
  C2  夹具：建两个指向命令行工具目录的链接。模拟早先清单的顺序（块里的环境设置之后再把 ~/usr/local/bin
      放到最前）时，按名字调用的 clang 落在链接上、预处理不过 → 把那一行 PATH 真写进托管块末尾
  C3  进 C / C++ 页（探测）→ 两个链接已清掉；按名字调用的 clang 是命令行工具目录里的那一个、能用
  C4  页面：clang 行显示版本，没有"指向 ~/usr/local/bin"的提示，也没有"没有检测到"
  C5  用户自己的同名普通文件不被清：建一个普通文件 ~/usr/local/bin/clang（按名字调用落在它上面、不能用）
      → 离开再进页面 → 文件还在，页面仍显示 clang 的版本
  C6  按名字调用本来就能用时不动链接：~/.zshrc 还原成运行前的样子（现行清单的顺序）后再建两个链接
      → 离开再进页面 → 链接还在，按名字调用的是命令行工具目录里的 clang
  收尾：删除本用例建的链接 / 文件；~/.zshrc ← 备份并逐字节核对；应用备份挪回；终端标签页关掉

前置：MCP 开关开 + HiShell 终端已登录（备份 / 探针走终端，见 case_brew_evalenv）。
用法：python cases/case_clang_stale_link.py [workdir]   （约 4 分钟）
"""

import sys, os, re, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import terminal, dump
from core.mcp import McpClient
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, run_script,
                               backup_ok, restore_verified, backup_fail_note,
                               restore_unfinished_text, cond_probes, zshrc_vars)
from case_brew_priority import goto_page, dismiss_overlays, has_text_containing, _bounds

ROOT = os.path.dirname(_HERE)
CLANG_BIN = '~/usr/local/commandline-tools/current/sdk/default/openharmony/native/llvm/bin/clang'
LINKS = '~/usr/local/bin/clang ~/usr/local/bin/clang++'
APPENV = '~/.devtest_appenv.sh'      # 按应用自己的环境设置（托管块）看按名字调用的是哪一个 clang
CONTENT = (480, 120, 3120, 2000)     # 页面内容区（标定系；侧栏在 x<470）
OVERVIEW_MARK = '鸿蒙 PC 开发环境管理。'
CPP_MARK = '工具链 · 包管理'

# 设备侧：照应用的探测办法搭环境（只执行托管块里的行），看按名字调用的 clang 是哪一个、能不能用。
# DBX_USRLOCAL_FIRST=1：之后再像早先的清单那样把 ~/usr/local/bin 放到最前
APPENV_SH = r'''B="/storage/Users/currentUser/usr/local/commandline-tools/current/sdk/default/openharmony/native/llvm/bin/clang"
E="$HOME/.devtest_env.sh"
sed -n '/^# >>> ohpcd devenv >>>/,/^# <<< ohpcd devenv <<</p' "$HOME/.zshrc" | grep -v -e '^#' -e '^$' > "$E"
PATH=/system/bin:/vendor/bin
export PATH
{ . "$E"; } 2>/dev/null
rm -f "$E"
if [ -n "$DBX_USRLOCAL_FIRST" ]; then export PATH="$HOME/usr/local/bin:$PATH"; fi
w=$(command -v clang 2>/dev/null)
case "$w" in
  "$B") if echo '#include <features.h>' | clang -E -x c - >/dev/null 2>&1; then echo REAL-OK; else echo REAL-BAD; fi;;
  "$HOME/usr/local/bin/clang") if echo '#include <features.h>' | clang -E -x c - >/dev/null 2>&1; then echo LINK-OK; else echo LINK-BAD; fi;;
  "") echo NONE;;
  *) echo OTHER;;
esac
'''

# 建两个旧链接
MAKE_LINKS = (
    'T="$HOME/usr/local/commandline-tools/current/sdk/default/openharmony/native/llvm/bin"\n'
    'for n in clang "clang++"; do rm -f "$HOME/usr/local/bin/$n"; ln -s "$T/$n" "$HOME/usr/local/bin/$n"; done\n'
    f'ls -l {LINKS} 2>&1 | cut -c1-80\n'
)
# 把 ~/.zshrc 的 PATH 行加到托管块末尾（END 标记之前）——早先的清单就是这样让 ~/usr/local/bin 最优先的
ADD_LAST_LINE = (
    'L=$(grep -n "^# <<< ohpcd devenv <<<" "$HOME/.zshrc" | head -1 | cut -d: -f1)\n'
    'if [ -n "$L" ]; then\n'
    '  head -n $((L-1)) "$HOME/.zshrc" > ~/.zshrc.devtest-new\n'
    "  echo 'export PATH=$HOME/usr/local/bin:$PATH' >> ~/.zshrc.devtest-new\n"
    '  tail -n +$L "$HOME/.zshrc" >> ~/.zshrc.devtest-new\n'
    '  cat ~/.zshrc.devtest-new > ~/.zshrc && rm -f ~/.zshrc.devtest-new\n'
    "  echo 'export DEVBOX_C2F_OK=1' >> ~/.zshrc\n"
    'else\n'
    "  echo 'export DEVBOX_C2F_BAD=1' >> ~/.zshrc\n"
    'fi\n'
)
# 用户自己的同名普通文件（不是链接）
MAKE_OWN_FILE = (
    'F="$HOME/usr/local/bin/clang"\n'
    'rm -f "$F" "$HOME/usr/local/bin/clang++"\n'
    "printf '#!/system/bin/sh\\necho \"my own clang\"\\nexit 7\\n' > \"$F\"\n"
    'chmod 755 "$F"\n'
    'ls -l "$F" 2>&1 | cut -c1-80\n'
)


def row_version(root, name: str) -> str:
    """页面工具链列表里 name 这一行的版本号（行右侧的数字文本；没有显示版本时为空串）"""
    row = None
    for a in dump.texts(root):
        if a['text'].strip() == name and _bounds(a):
            row = _bounds(a)
            break
    if row is None:
        return ''
    best = ''
    for a in dump.texts(root):
        b = _bounds(a)
        if not b or not re.fullmatch(r'\d+(\.\d+)+', a['text'].strip()):
            continue
        cy = (b[1] + b[3]) // 2
        if b[0] > 2500 and row[1] - 30 <= cy <= row[3] + 30:
            best = a['text'].strip()
    return best


def page_state(dev, workdir, tag: str) -> tuple:
    """(clang 行的版本, 页面内容区是否有 ~/usr/local/bin 的提示, 是否有"没有检测到")"""
    root = dump.fresh_dump(workdir, f'{tag}_pg')
    return (row_version(root, 'clang / clang++'),
            has_text_containing(root, 'usr/local/bin', CONTENT),
            has_text_containing(root, '没有检测到', CONTENT))


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def report() -> int:
        ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
        rp = f'{ROOT}/reports/case_clang_stale_link_{ts}.md'
        os.makedirs(f'{ROOT}/reports', exist_ok=True)
        with open(rp, 'w', encoding='utf-8') as f:
            f.write(f'# clang 旧链接自动清理用例 {ts}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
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
        record('PRE', False, 'MCP 未连接（应用未启动 / 开关关）')
        return report()
    touched = False

    try:
        # ── C0 备份 + 应用备份挪开 + 校验（先于一切探针：探针会往 .zshrc 追加行）────
        if not run_script(dev, workdir, f'cp ~/.zshrc {BACKUP}\n', 2.5):
            record('C0', False, '终端未到位，.zshrc 未备份——中止（未改动任何文件）')
            return report()
        run_script(dev, workdir, ASIDE_SCRIPT, 3.0)
        if not backup_ok(dev, workdir, mcp):
            record('C0', False, f'备份未落盘或校验结果读不回——中止；{backup_fail_note()}；备份 {BACKUP} 留在设备上，核对后手工删除')
            run_script(dev, workdir, UNASIDE_SCRIPT, 4.0)
            return report()
        touched = True
        record('C0', True, f'已备份到 {BACKUP} 并校验一致')
        # 设备侧的环境脚本（只落文件，不执行）
        if not terminal.put(dev, workdir, APPENV_SH.encode('utf-8'), APPENV):
            record('C0', False, '终端未到位，设备侧环境脚本没有写到设备上——中止')
            return report()

        # ── C1 前置 ───────────────────────────────────────────────
        pre = cond_probes(dev, workdir, mcp, {'C1C': f'[ -x {CLANG_BIN} ]',
                                              'C1L': f'[ -e ~/usr/local/bin/clang ] || [ -e ~/usr/local/bin/clang++ ]'})
        if pre is None:
            record('C1', False, '终端未到位，前置探针没做成')
            return report()
        if 'C1L' in pre[0]:
            results.append(('C1', 'SKIP', '设备上 ~/usr/local/bin 下已有 clang 或 clang++（不是本用例建的）——不碰'))
            return report()
        if 'C1C' not in pre[0]:
            results.append(('C1', 'SKIP', '命令行工具未安装（找不到命令行工具目录里的 clang）——没有可测的对象'))
            return report()
        record('C1', True, '命令行工具已装；~/usr/local/bin 下没有 clang、clang++')

        # ── C2 夹具 ───────────────────────────────────────────────
        run_script(dev, workdir, MAKE_LINKS, 3.0)
        time.sleep(1.5)
        got = cond_probes(dev, workdir, mcp, {
            'C2L': '[ -L ~/usr/local/bin/clang ] && [ -L ~/usr/local/bin/clang++ ]',
            'C2B': f'[ "$(DBX_USRLOCAL_FIRST=1 sh {APPENV})" = LINK-BAD ]'})
        if got is None or 'C2L' not in got[0]:
            record('C2', False, f'旧链接没有建成（探针读回：{got}）')
            return report()
        if 'C2B' not in got[0]:
            record('C2', False, f'链接在，但"按名字调用落在链接上、不能用"不成立（探针读回：{got}）')
            return report()
        # 模拟的顺序下问题成立 → 把那一行 PATH 真写进托管块
        run_script(dev, workdir, ADD_LAST_LINE, 3.0)
        time.sleep(1.0)
        got2 = cond_probes(dev, workdir, mcp, {'C2F': '[ "$(sh ~/.devtest_appenv.sh)" = LINK-BAD ]'})
        record('C2', got2 is not None and 'C2F' in got2[0],
               f'两个旧链接已建；托管块末尾加了一行 ~/usr/local/bin 的 PATH 后，按名字调用的 clang 落在链接上、不能用'
               + ('' if got2 is not None and 'C2F' in got2[0] else f'（探针读回：{got2}）'))

        # ── C3 进 C / C++ 页 → 链接被清掉 ─────────────────────────
        time.sleep(4.0)      # 终端刚改过 .zshrc：等应用自己的巡检（3 秒一轮）过去，页面上的探测由"进页"触发
        ok_nav = goto_page(dev, workdir, 'C / C++', CPP_MARK, 'c3')
        time.sleep(3.0)
        got3 = cond_probes(dev, workdir, mcp, {
            'C3L': '[ ! -e ~/usr/local/bin/clang ] && [ ! -e ~/usr/local/bin/clang++ ]',
            'C3B': f'[ "$(sh {APPENV})" = REAL-OK ]'})
        record('C3', ok_nav and got3 is not None and 'C3L' in got3[0] and 'C3B' in got3[0],
               f'{"已进 C / C++ 页" if ok_nav else "没有进到 C / C++ 页"}；两个链接{"已清掉" if got3 and "C3L" in got3[0] else "还在"}；'
               f'按名字调用的 clang {"是命令行工具目录里的那一个、能用" if got3 and "C3B" in got3[0] else "不是预期的那一个"}'
               + (f'（探针读回：{got3}）' if got3 is None or not got3[0] and not got3[1] else ''))

        # ── C4 页面 ───────────────────────────────────────────────
        ver, hint, miss = page_state(dev, workdir, 'c4')
        record('C4', ver != '' and not hint and not miss,
               f'clang 行显示版本 {ver or "（空）"}；{"有" if hint else "没有"}指向 ~/usr/local/bin 的提示；{"有" if miss else "没有"}"没有检测到"')

        # ── C5 用户自己的同名普通文件 ─────────────────────────────
        run_script(dev, workdir, MAKE_OWN_FILE, 3.0)
        time.sleep(1.5)
        goto_page(dev, workdir, '总览', OVERVIEW_MARK, 'c5a')
        ok_nav5 = goto_page(dev, workdir, 'C / C++', CPP_MARK, 'c5b')
        time.sleep(3.0)
        got5 = cond_probes(dev, workdir, mcp, {
            'C5F': '[ -f ~/usr/local/bin/clang ] && [ ! -L ~/usr/local/bin/clang ]',
            'C5B': f'[ "$(sh {APPENV})" = OTHER ]'})
        ver5, hint5, miss5 = page_state(dev, workdir, 'c5c')
        record('C5', ok_nav5 and got5 is not None and 'C5F' in got5[0] and ver5 != '',
               f'{"已重新进页" if ok_nav5 else "没有进到 C / C++ 页"}；普通文件 {"还在" if got5 and "C5F" in got5[0] else "不在了"}；'
               f'按名字调用落在它上面={"是" if got5 and "C5B" in got5[0] else "否"}；clang 行显示版本 {ver5 or "（空）"}'
               + (f'（探针读回：{got5}）' if got5 is None or not got5[0] and not got5[1] else ''))

        # ── C6 按名字调用本来就能用时不动链接 ──────────────────────
        run_script(dev, workdir, f'cat {BACKUP} > ~/.zshrc\n', 2.5)
        time.sleep(5.0)
        run_script(dev, workdir, MAKE_LINKS, 3.0)
        time.sleep(1.5)
        got6a = cond_probes(dev, workdir, mcp, {'C6A': f'[ "$(sh {APPENV})" = REAL-OK ]'})
        goto_page(dev, workdir, '总览', OVERVIEW_MARK, 'c6a')
        ok_nav6 = goto_page(dev, workdir, 'C / C++', CPP_MARK, 'c6b')
        time.sleep(3.0)
        got6 = cond_probes(dev, workdir, mcp, {
            'C6L': '[ -L ~/usr/local/bin/clang ] && [ -L ~/usr/local/bin/clang++ ]'})
        ver6, hint6, miss6 = page_state(dev, workdir, 'c6c')
        record('C6', 'C6A' in (got6a or [[]])[0] and ok_nav6 and got6 is not None and 'C6L' in got6[0] and ver6 != '',
               f'还原 .zshrc 后按名字调用的 clang {"本来就能用" if got6a and "C6A" in got6a[0] else "不能用（前置不成立）"}；'
               f'{"已重新进页" if ok_nav6 else "没有进到 C / C++ 页"}；两个链接 {"还在（没有被清）" if got6 and "C6L" in got6[0] else "不在了"}；'
               f'clang 行显示版本 {ver6 or "（空）"}'
               + (f'（探针读回：{got6}）' if got6 is None or not got6[0] and not got6[1] else ''))

    except Exception as e:
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        time.sleep(1)
        # 本用例建的链接 / 文件：前置已确认运行前它们不在
        try:
            if touched:
                run_script(dev, workdir, f'rm -f {LINKS} {APPENV}\n', 2.5)
        except Exception as e:
            print(f'清理异常（{e}）')
        if touched:
            try:
                restored, verified = restore_verified(dev, workdir, mcp)
            except Exception as e:
                print(f'RESTORE: 终端通道异常（{e}）')
                restored, verified = False, False
            if not restored:
                record('RESTORE', False, restore_unfinished_text())
            else:
                record('RESTORE', verified,
                       f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过 / 读不回"}')
            if not run_script(dev, workdir, 'rm -f ~/.zshrc.devtest-quota ~/.zshrc.devtest-new\n' + UNASIDE_SCRIPT, 4.0):
                record('RESTORE-清理', False, '终端未到位——手工：把 *.devtest-pre-* 改回原名；删除 ~/.devtest_probe.sh')
            if restored and verified:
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
