"""
case_shellrc_merge.py —— 终端环境托管块的合并 / 摘除 E2E（装、卸带 shell_rc 配方的包）

背景：托管块（# >>> ohpcd devenv >>> … <<<）由 brew 环境行和各工具安装配方写入的环境行
共用。每个包的安装 / 切换若把整块替换成本包配方的几行——装一个工具，brew 的 eval 行
和其他工具的行就没了；卸载若只摘 PATH 里的目录段，配方写的值型行（JAVA_HOME、
SSL_CERT_DIR…）会留在文件里指向已删除的目录。

断言矩阵（操作走 MCP，文件实况走终端侧探针，注册态走 get_env_info）：
  M0  铺夹具：块内 eval 行 + PATH 锚点行 + 其他行（GOPROXY / 用户变量），块外用户 alias
  M1  安装 lua（配方带 shell_rc）→ 任务成功；eval 行仍恰好 1 条、注册态不变；lua 的目录段
      进了块；块内其他行与块外用户行逐字保留；开始 / 结束标记各 1 条
  M5  同一版本重复安装 → 被"已安装"短路（回执 already installed，不重装也不重写托管块）；
      重复安装前后 ~/.zshrc 逐字节相同、eval 行仍 1 条
  M2  开关拨到"PATH 优先"→ eval 行落到 PATH 行之后；lua 段与其他行都还在
  M4  lua 还装着时装 curl（通用工具同一条合并链路）→ SSL_CERT_DIR 行并入块；curl 配方里只写
      usr/local/bin 的那行 PATH 已被 lua 的 PATH 行覆盖，不另写一行；卸载 curl（L4）→
      SSL_CERT_DIR 行随工具摘掉（设备上没有别的工具也写它时）、lua 的行原样、版本目录与
      命令链接清掉；账本已删时再次卸载应答"未安装"
  M3  卸载 lua（最后一个工具，L4）→ lua 目录段摘掉、eval 行与其他行原样；包目录与
      ~/usr/local/bin 里指向 lua 的命令链接都不留

⚠ 本用例会改写设备上真实的 ~/.zshrc，并临时安装 / 卸载 lua（0.4 MB）与 curl（3 MB）。
  默认 SKIP；按需开启：DEVBOX_SHELLRC_MERGE=1
  结束时还原（finally，失败也走）：开关拨回运行前的状态 → ~/.zshrc ← 运行前的备份
  ~/.zshrc.devtest-bak-<时刻>（逐字节核对后才删备份）；用例装上的 lua / curl 若仍在则卸掉。
  设备上原本就装着 lua、~/usr/local/lua 里有不在安装记录里的文件、或 ~/usr/local/curl 目录
  已存在时对应的段跳过——不拿用户装的东西当卸载对象。

前置：HarmonyBrew 本体已装且环境由 DevBox 注册（brewShellenv 为 managed-*）+ MCP 开关开
      + HiShell 终端已登录（备份 / 探针走终端，见 case_brew_evalenv）。

用法：python cases/case_shellrc_merge.py [workdir]
"""

import sys, os, re, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import admin, terminal
from core.mcp import McpClient
# 备份 / 还原 / 探针 / MCP 封装与 evalenv 用例同一套（同一个模块对象 → 同一个本轮后缀 TAG）
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, EVAL, FIRST_RUN_OK, TAG,  # noqa: F401
                               FIRST_RUN_NEVER, is_blue, run_script, backup_ok, restore_verified, backup_fail_note,
                               restore_unfinished_text,
                               mcp_text, env_info, brew_env, zshrc_vars, switch_on,
                               wait_task_done, put_zshrc, same_files)

ROOT = os.path.dirname(_HERE)
MODE = os.environ.get('DEVBOX_SHELLRC_MERGE', '').lower()
TASK_TIMEOUT = 15 * 60
S = '# >>> ohpcd devenv >>>'
E = '# <<< ohpcd devenv <<<'
CERT = 'export SSL_CERT_DIR=/system/etc/security/certificates'
GOPROXY = 'export GOPROXY=https://goproxy.cn,direct'
USERVAR = 'export MERGE_PROBE_USER=keepme'
ALIAS1 = 'alias ll="ls -l"'
ALIAS2 = 'alias la="ls -a"'
# 块内：eval 行 + PATH 锚点行 + 其他工具 / 用户可能留在块里的行；块外：用户自己的 alias
FIXTURE = (
    ALIAS1 + '\n'
    + S + '\n'
    + EVAL + '\n'
    'export PATH=$PATH\n'
    + GOPROXY + '\n'
    + USERVAR + '\n'
    + E + '\n'
    + ALIAS2 + '\n'
)


def lua_version(mcp) -> str:
    txt = mcp_text(mcp, 'get_available_versions', {'lang': 'lua'})
    m = re.search(r'"available":\s*\[\s*"([0-9.]+)', txt)
    return m.group(1) if m else ''


def lua_installed(mcp) -> bool:
    txt = mcp_text(mcp, 'get_available_versions', {'lang': 'lua'})
    m = re.search(r'"installed":\s*"([^"]*)"', txt)
    return bool(m and m.group(1).strip())


def shell_probe(dev, workdir, mcp, step: str, checks: dict):
    """设备侧文件实况探针：checks = {KEY: zsh 条件表达式}。每个条件成立写
    export DEVBOX_<step>_<KEY>_OK=1，否则写 _BAD=1，经 get_env_info 的变量名读回。
    返回成立的 KEY 列表；终端未到位返回 None。KEY 用短名——.zshrc 的 export 名列表有上限。
    ⚠ 条件是 if 后面的整条命令：命令取反写在方括号外（`! grep -q …`）——zsh 的 test 把
    `[ ! grep -q a b ]` 当成五参数表达式，结果与文件内容无关（≥5 个参数时行为不可靠）"""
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

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def skip(aid, note) -> int:
        results.append((aid, 'SKIP', note))
        print(f'{aid}: SKIP {note}')
        return report(results)

    if MODE != '1':
        return skip('PRE', '默认不跑（会改写设备 ~/.zshrc，并临时安装 / 卸载 lua 与 curl）。开启：DEVBOX_SHELLRC_MERGE=1')

    dev.restart_app(wait=9.0, test_mode=True)
    if is_blue(dev, FIRST_RUN_OK):
        dev.click(*FIRST_RUN_NEVER, settle=1.0)
        dev.click(*FIRST_RUN_OK, settle=2.5)
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动/开关关）')
        return report(results)
    try:
        initial = brew_env(mcp)
        initial_on = switch_on(mcp)
    except Exception as e:
        record('PRE', False, f'前置状态读取失败，未改动任何文件: {e}')
        return report(results)
    print(f'初始注册态: {initial}；开关: {initial_on}')
    if not (initial[0] or '').startswith('managed'):
        return skip('PRE', f'brew 环境不是由 DevBox 注册的（{initial[0]}）——本用例的对象是托管块内的 eval 行')
    ver = lua_version(mcp)
    if ver == '':
        return skip('PRE', '取不到 lua 的可安装版本（目录未加载完？稍后重试）')
    if lua_installed(mcp):
        return skip('PRE', '设备上已装着 lua——不拿用户装的东西当卸载对象')

    def term(script: str, wait: float = 3.0) -> bool:
        try:
            return run_script(dev, workdir, script, wait)
        except Exception as e:
            print(f'终端通道异常（{e}）')
            return False

    def switch_back() -> None:
        if initial_on is None:
            return
        try:
            mcp_text(mcp, 'brew_priority', {'on': 'true' if initial_on else 'false'})
        except Exception as e:
            record('RESTORE-开关', False, f'开关未拨回运行前的状态: {e}')

    def uninstall_via_mcp(tool: str, args: dict, before: str) -> str:
        """L4 工具：首次调用返回预览并登记待确认 → 管理通道同意 → 等任务终态"""
        preview = mcp_text(mcp, tool, args)
        if '操作 ID' not in preview:
            return f'no-confirm: {preview[:80]}'
        admin.approve(preview)
        return wait_task_done(mcp, TASK_TIMEOUT, before)

    def bail_no_change(note: str) -> int:
        """.zshrc 没被用例改动（只可能多了一行备份校验探针）时的中止：还原并核对后再删备份"""
        record('E0', False, note)
        restored, verified = restore_verified(dev, workdir, mcp)
        if not restored:
            record('RESTORE', False, restore_unfinished_text())
        term(UNASIDE_SCRIPT, 3.0)
        if restored and verified:
            term(f'rm -f {BACKUP}\n', 1.5)
        elif restored:
            record('RESTORE-备份', False, f'还原未能逐字节确认，备份保留在 {BACKUP}——核对后手工删除')
        terminal.finish(dev, workdir)
        return report(results)

    # ── E0 备份（还原用）+ 应用备份挪开 + 校验：排在任何会改 .zshrc 的操作之前 ──
    if not term(f'cp ~/.zshrc {BACKUP}\n', 2.5):
        record('E0', False, '终端未到位，.zshrc 未备份——中止（未改动任何文件）')
        terminal.finish(dev, workdir)
        return report(results)
    if not term(ASIDE_SCRIPT, 3.0):
        record('E0', False, f'已备份到 {BACKUP}，但应用备份未挪开（终端未到位）——中止，.zshrc 未改动；'
                            f'手工删除备份: rm {BACKUP}')
        terminal.finish(dev, workdir)
        return report(results)
    if not backup_ok(dev, workdir, mcp):
        # 比对通过、结果却读不回时，设备侧往 .zshrc 开头写过一行备份校验探针（backup_ok 收尾时自己摘）
        # ——文件里到底有没有它，以 backup_fail_note() 记下的实况为准
        return bail_no_change(f'备份未落盘或校验结果读不回——中止，未铺夹具、未装卸任何包；'
                              f'{backup_fail_note()}；'
                              f'备份 {BACKUP} 留在设备上，核对后手工删除')
    # 设备上的现状：curl 版本目录不存在（M4 的前提）；lua 目录不存在或只是空壳（M1 的前提——
    # 目录里有不在安装记录里的东西时不往里装，卸载时会动到它）；没有 lua / curl 命令链接；
    # 没有别的工具也写 SSL_CERT_DIR
    pre = shell_probe(dev, workdir, mcp, 'P0', {
        'C': '[ ! -e ~/usr/local/curl ]',
        'A': '[ ! -e ~/usr/local/lua ] || [ -z "$(ls -A ~/usr/local/lua 2>/dev/null)" ]',
        'L': '[ ! -e ~/usr/local/bin/lua ] && [ ! -L ~/usr/local/bin/lua ]',
        'U': '[ ! -e ~/usr/local/bin/curl ] && [ ! -L ~/usr/local/bin/curl ]',
        'G': '[ ! -e ~/usr/local/git ] && [ ! -e ~/usr/local/node ]',
    })
    if pre is None:
        return bail_no_change('探针未执行（终端未到位）——中止，.zshrc 未改动')
    pre_ok = set(pre)
    record('E0', True, f'已备份到 {BACKUP} 并校验一致；设备前置: curl 目录空闲={"C" in pre_ok} '
                       f'lua 目录空闲={"A" in pre_ok} 无 lua 链接={"L" in pre_ok} 无 curl 链接={"U" in pre_ok} '
                       f'无 git/node={"G" in pre_ok}')
    if not {'A', 'L'} <= pre_ok:
        return bail_no_change(f'设备上 ~/usr/local/lua 里有不在安装记录里的文件，或有 lua 命令链接（不是本用例'
                              f'装的）——不碰，中止；前置={sorted(pre_ok)}')

    curl_ok = {'C', 'U'} <= pre_ok
    try:
        # ── M0 铺夹具 + 开关归默认关 ───────────────────────
        try:
            mcp_text(mcp, 'brew_priority', {'on': 'false'})
        except Exception as e:
            record('M0', False, f'开关归默认关失败: {e}')
            raise
        if not put_zshrc(dev, workdir, FIXTURE):
            record('M0', False, '夹具未铺入（终端未到位）')
            raise RuntimeError('terminal')
        st = brew_env(mcp)
        record('M0', st == ('managed-before', 1, 0), f'夹具就位 → state={st[0]} evalLines={st[1]} legacy={st[2]}（期望 managed-before / 1 / 0）')

        # ── M1 安装 lua：eval 行与其他行保留 ────────────────
        before = mcp_text(mcp, 'get_task_progress')
        mcp_text(mcp, 'install_runtime', {'lang': 'lua', 'ver': ver}, idempotent=False)
        final = wait_task_done(mcp, TASK_TIMEOUT, before)
        time.sleep(2)
        st = brew_env(mcp)
        got = shell_probe(dev, workdir, mcp, 'M1', {
            'E': '[ "$(grep -c \'brew shellenv\' ~/.zshrc)" = 1 ]',   # eval 行恰好 1 条
            'S': '[ "$(grep -c \'^# >>> ohpcd devenv >>>$\' ~/.zshrc)" = 1 ]',
            'Z': '[ "$(grep -c \'^# <<< ohpcd devenv <<<$\' ~/.zshrc)" = 1 ]',
            'L': 'grep -qF \'usr/local/lua/current/bin\' ~/.zshrc',    # lua 的目录段进了块
            'G': f'grep -qF \'{GOPROXY}\' ~/.zshrc',                    # 块内其他行保留
            'U': f'grep -qF \'{USERVAR}\' ~/.zshrc',
            'A': f'grep -qF \'{ALIAS1}\' ~/.zshrc && grep -qF \'{ALIAS2}\' ~/.zshrc',   # 块外用户行保留
            'B': ('l=$(grep -n \'brew shellenv\' ~/.zshrc | head -1); el=${l%%:*}; '
                  'l=$(grep -n \'^export PATH=\' ~/.zshrc | head -1); pl=${l%%:*}; '
                  '[ "$el" -lt "$pl" ]'),                              # 开关关：eval 行在首条 PATH 行之前
        }) or []
        want = ['E', 'S', 'Z', 'L', 'G', 'U', 'A', 'B']
        record('M1', 'last: done:' in final and st == ('managed-before', 1, 0) and got == want,
               f'安装终态: {final[:60]}；→ state={st[0]} evalLines={st[1]} legacy={st[2]}；'
               f'文件探针命中={got}（期望 {want}）')
        print(f'    (info) {mcp_text(mcp, "brew_priority").splitlines()[2]}')

        # ── M5 重复安装：被"已安装"短路——不重装也不重写托管块，文件逐字节不变 ──
        if not term('cp ~/.zshrc ~/.zshrc.m5pre\n', 1.5):
            record('M5', False, '终端未到位，重复安装前的快照副本没落盘——这一段未验证')
        else:
            before = mcp_text(mcp, 'get_task_progress')
            txt = mcp_text(mcp, 'install_runtime', {'lang': 'lua', 'ver': ver}, idempotent=False)
            final = wait_task_done(mcp, TASK_TIMEOUT, before)
            time.sleep(2)
            st = brew_env(mcp)
            got = shell_probe(dev, workdir, mcp, 'M5', {
                # 与重复安装前的副本逐字节相同（命令替换会去掉结尾的换行，只在结尾差一个换行的两份文件
                # 用 $(cat …) 比是比不出来的；same_files 用 cmp 逐字节比，同 backup_ok）
                'Q': same_files('~/.zshrc', '~/.zshrc.m5pre'),
                'E': '[ "$(grep -c \'brew shellenv\' ~/.zshrc)" = 1 ]',
                'L': '[ "$(grep -c \'usr/local/lua/current/bin\' ~/.zshrc)" = 1 ]',   # lua 段只有一处
                'S': '[ "$(grep -c \'^# >>> ohpcd devenv >>>$\' ~/.zshrc)" = 1 ]',
            }) or []
            term('rm -f ~/.zshrc.m5pre\n', 1.5)
            record('M5', 'already installed' in txt and st == ('managed-before', 1, 0) and got == ['Q', 'E', 'L', 'S'],
                   f'重复安装回执: {txt[:60]}；任务终态: {final[:60]}；→ {st}；'
                   f'探针命中={got}（期望 [\'Q\', \'E\', \'L\', \'S\']，Q= 与重复安装前逐字节相同）')

        # ── M2 开关拨到 PATH 优先：eval 行落到 PATH 行之后 ─────
        mcp_text(mcp, 'brew_priority', {'on': 'true'})
        st = brew_env(mcp)
        got = shell_probe(dev, workdir, mcp, 'M2', {
            'L': 'grep -qF \'usr/local/lua/current/bin\' ~/.zshrc',
            'G': f'grep -qF \'{GOPROXY}\' ~/.zshrc && grep -qF \'{USERVAR}\' ~/.zshrc',
            'B': ('l=$(grep -n \'brew shellenv\' ~/.zshrc | head -1); el=${l%%:*}; '
                  'l=$(grep -n \'^export PATH=\' ~/.zshrc | tail -1); pl=${l%%:*}; '
                  '[ "$el" -gt "$pl" ]'),                              # 开关开：eval 行在末条 PATH 行之后
        }) or []
        record('M2', st == ('managed-after', 1, 0) and got == ['L', 'G', 'B'],
               f'开关开后 → state={st[0]} evalLines={st[1]} legacy={st[2]}；探针命中={got}（期望 [\'L\', \'G\', \'B\']）')

        # ── M4 lua 还装着时装 / 卸 curl：通用工具走同一条合并链路 ──
        if not curl_ok:
            # 设备上已有 curl 的目录 / 命令链接：这一段没跑，按 SKIP 记，不算通过
            results.append(('M4', 'SKIP', f'设备上 curl 目录或命令链接已存在（不是本用例装的），不碰；前置={sorted(pre_ok)}'))
            print(f'M4: SKIP 设备上 curl 目录或命令链接已存在（不是本用例装的），不碰；前置={sorted(pre_ok)}')
        else:
            before = mcp_text(mcp, 'get_task_progress')
            mcp_text(mcp, 'install_tool', {'name': 'curl'}, idempotent=False)
            final = wait_task_done(mcp, TASK_TIMEOUT, before)
            time.sleep(2)
            st = brew_env(mcp)
            got = shell_probe(dev, workdir, mcp, 'M4I', {
                'E': '[ "$(grep -c \'brew shellenv\' ~/.zshrc)" = 1 ]',
                'C': f'grep -qF \'{CERT}\' ~/.zshrc',                  # curl 配方的 SSL_CERT_DIR 行并入块
                'L': 'grep -qF \'usr/local/lua/current/bin\' ~/.zshrc',   # lua 的行原样
                'G': f'grep -qF \'{GOPROXY}\' ~/.zshrc',
                # curl 配方里只写 usr/local/bin 的 PATH 行已被 lua 的 PATH 行覆盖：含 usr/local/bin 的
                # PATH 行仍然只有一条
                'P': '[ "$(grep -c \'^export PATH=.*usr/local/bin\' ~/.zshrc)" = 1 ]',
            }) or []
            want_i = ['E', 'C', 'L', 'G', 'P']
            record('M4-安装', 'last: done:' in final and st == ('managed-after', 1, 0) and got == want_i,
                   f'install_tool 终态: {final[:60]}；→ {st}；探针命中={got}（期望 {want_i}）')
            before = mcp_text(mcp, 'get_task_progress')
            final = uninstall_via_mcp('uninstall_tool', {'name': 'curl'}, before)
            time.sleep(3)
            st = brew_env(mcp)
            # 设备上没有别的工具也写 SSL_CERT_DIR（git / node 都没装）→ 这一行应随 curl 摘掉；
            # 有别的工具在用 → 必须保留
            cert_cond = ('! grep -q \'SSL_CERT_DIR\' ~/.zshrc') if 'G' in pre_ok else f'grep -qF \'{CERT}\' ~/.zshrc'
            got = shell_probe(dev, workdir, mcp, 'M4U', {
                'E': '[ "$(grep -c \'brew shellenv\' ~/.zshrc)" = 1 ]',
                'C': cert_cond,
                'D': '[ ! -e ~/usr/local/curl ]',                      # 版本目录已删（不留空壳）
                'K': '[ ! -e ~/usr/local/bin/curl ] && [ ! -L ~/usr/local/bin/curl ]',   # 命令链接已清
                'G': f'grep -qF \'{GOPROXY}\' ~/.zshrc',
                'L': 'grep -qF \'usr/local/lua/current/bin\' ~/.zshrc',   # lua 的行不受影响
            }) or []
            want_u = ['E', 'C', 'D', 'K', 'G', 'L']
            record('M4-卸载', 'last: done:' in final and st == ('managed-after', 1, 0) and got == want_u,
                   f'uninstall_tool 终态: {final[:60]}；→ {st}；探针命中={got}'
                   f'（期望 {want_u}，其中 C={"该行已摘" if "G" in pre_ok else "该行保留（有其他工具在用）"}）')
            # 账本已删：再次调用应答"未安装"——L4 工具的预检拒绝以 isError 返回
            # （回执形如"操作已拒绝：curl is not installed (no …)"），客户端封装层抛异常
            try:
                again = mcp_text(mcp, 'uninstall_tool', {'name': 'curl'})
            except RuntimeError as e:
                again = str(e)
            record('M4-账本', 'is not installed' in again, f'卸载后再次卸载的回执: {again[:70]}')

        # ── M3 卸载 lua（最后一个工具）：目录段摘掉，其余原样 ──────
        before = mcp_text(mcp, 'get_task_progress')
        final = uninstall_via_mcp('uninstall_runtime', {'lang': 'lua', 'ver': ver}, before)
        time.sleep(3)
        lua_gone = not lua_installed(mcp)
        st = brew_env(mcp)
        got = shell_probe(dev, workdir, mcp, 'M3', {
            'E': '[ "$(grep -c \'brew shellenv\' ~/.zshrc)" = 1 ]',
            'N': '! grep -q \'usr/local/lua\' ~/.zshrc',              # lua 的目录段已摘
            'G': f'grep -qF \'{GOPROXY}\' ~/.zshrc && grep -qF \'{USERVAR}\' ~/.zshrc',
            'A': f'grep -qF \'{ALIAS1}\' ~/.zshrc && grep -qF \'{ALIAS2}\' ~/.zshrc',
            'D': '[ ! -e ~/usr/local/lua ]',                           # 包目录已删（不留空壳）
            'K': '[ ! -e ~/usr/local/bin/lua ] && [ ! -L ~/usr/local/bin/lua ] && '
                 '[ ! -e ~/usr/local/bin/luac ] && [ ! -L ~/usr/local/bin/luac ]',   # 无悬空命令链接
        }) or []
        want_m3 = ['E', 'N', 'G', 'A', 'D', 'K']
        record('M3', 'last: done:' in final and lua_gone and st == ('managed-after', 1, 0) and got == want_m3,
               f'卸载终态: {final[:60]}；lua 已卸={lua_gone}；→ {st}；探针命中={got}（期望 {want_m3}）')

    except Exception as e:
        # 用例自身出错（驱动 / 断言代码抛异常）：记一条带调用栈尾部的 FAIL，报告照常落盘——
        # 否则异常直接冒出去，连一份报告都不留，只能从控制台日志倒查
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        # ── 还原（任何一步失败都走）──
        time.sleep(1)
        # ① 用例装上去、可能还在的 lua / curl：先经同一条确认链卸掉（目录与命令链接），再还原文件
        try:
            if lua_installed(mcp):
                final = uninstall_via_mcp('uninstall_runtime', {'lang': 'lua', 'ver': ver},
                                          mcp_text(mcp, 'get_task_progress'))
                record('RESTORE-lua', 'last: done:' in final and not lua_installed(mcp),
                       f'收尾卸载 lua: {final[:70]}')
        except Exception as e:
            record('RESTORE-lua', False, f'lua 收尾卸载异常（{e}）——手工: 应用语言环境页卸载 lua')
        try:
            if curl_ok:
                left = shell_probe(dev, workdir, mcp, 'RC', {'D': '[ -e ~/usr/local/curl ]'}) or []
                if 'D' in left:
                    final = uninstall_via_mcp('uninstall_tool', {'name': 'curl'},
                                              mcp_text(mcp, 'get_task_progress'))
                    time.sleep(3)
                    gone = shell_probe(dev, workdir, mcp, 'RG', {
                        'D': '[ ! -e ~/usr/local/curl ]',
                        'K': '[ ! -e ~/usr/local/bin/curl ] && [ ! -L ~/usr/local/bin/curl ]',
                    })
                    record('RESTORE-curl', 'last: done:' in final and gone == ['D', 'K'],
                           f'收尾卸载 curl: {final[:70]}；卸后探针={gone}（期望 [\'D\', \'K\']：目录与命令链接都不留）')
        except Exception as e:
            record('RESTORE-curl', False, f'curl 收尾卸载异常（{e}）——手工: 应用工具页卸载 curl')
        # ② 开关拨回运行前的状态（它会重写托管块——排在还原文件之前，还原后文件不再被改）
        switch_back()
        # ③ ~/.zshrc ← 运行前的备份（无条件：备份就是用户文件的原貌），逐字节核对
        restored, verified = restore_verified(dev, workdir, mcp)
        if not restored:
            record('RESTORE', False, restore_unfinished_text())
        restore_ok = False
        if restored:
            try:
                after = brew_env(mcp)
                restore_ok = verified and after == initial
                record('RESTORE', restore_ok,
                       f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过/读不回"}；'
                       f'→ {after}（运行前 {initial}）；开关={"已拨回" if initial_on is not None else "原本读不到，未动"}')
            except Exception as e:
                record('RESTORE', False, f'~/.zshrc 已从备份还原，但终态核对失败（MCP: {e}）')
        # ④ 清理：探针脚本 / 应用备份挪回
        if not term(UNASIDE_SCRIPT, 4.0):
            record('RESTORE-清理', False, f'终端未到位——手工：把 *.devtest-pre-* 改回原名；删除 ~/.devtest_probe.sh')
        if restore_ok:
            term(f'rm -f {BACKUP}\n', 1.5)
        elif restored:
            record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
        try:
            dev.screenshot('shellrc_merge_final')
        except Exception:
            pass
        terminal.finish(dev, workdir)
    return report(results)


def report(results) -> int:
    ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
    rp = f'{ROOT}/reports/case_shellrc_merge_{ts}.md'
    os.makedirs(f'{ROOT}/reports', exist_ok=True)
    with open(rp, 'w', encoding='utf-8') as f:
        f.write(f'# 托管块合并 / 摘除用例 {ts}\n\nMODE={MODE or "off"}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
        for aid, st, note in results:
            f.write(f'| {aid} | {st} | {note} |\n')
    fails = sum(1 for _, st, _ in results if st == 'FAIL')
    skips = sum(1 for _, st, _ in results if st == 'SKIP')
    print(f'\n报告: {rp}\nPASS {len(results) - fails - skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
    return fails


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
