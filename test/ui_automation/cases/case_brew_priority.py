"""
case_brew_priority.py —— brew PATH 优先开关 + 环境变量页 E2E

⚠ 现行规则（见 case_path_order.py）：Homebrew 优先关闭时应用不挪动 eval 行（只记下选择）；
  打开时 Homebrew 固定排在最前；PATH 列表里 Homebrew 和 DevBox 的目录也能逐行调整顺序（不能改值、不能删除）。
  下面的断言（B0 归零到 managed-before、B2/B3/B3b 一拨开关文件就变、B4/B5 把目录挪到 Homebrew
  之后并记为未保存修改、B5b' 开启时排在最前的目录不能再往前）与现行行为不符，尚未改写——
  这部分以 case_path_order.py 为准。本文件里的公共函数（环境页定位、保存、文件探针、备份还原）仍被其他用例
  复用，页面文案常量与现行界面一致。

功能语义：
  brew 的终端环境由托管块内一行官方 eval 提供——
      eval "$(/storage/Users/currentUser/.harmonybrew/bin/brew shellenv)"
  brew shellenv 是 PATH 前置形态，谁后执行谁排最前。开关不排段，而是移动这一行：
  开 → eval 行在静态 PATH 行**之后**（brew 命令最前）；关（默认）→ 在之前。
  环境变量页里 PATH 是一个按生效顺序排的目录列表：Homebrew（对应 eval 行）、DevBox 工具目录、
  末尾的 $PATH 是固定条目；自己的目录可以上移 / 下移 / 删除 / 添加，跨过 Homebrew 时这一项
  被写到 eval 行另一侧的用户 PATH 行里（托管块之外）。Homebrew 优先开启时，排在 Homebrew
  之前的目录在列表里标出来，「移到 brew 之后」把它们改到它后面（保存后生效）。
  环境变量页里的「Homebrew 优先」和 brew 页的「PATH 优先」是同一个开关。

操作走 UI（点开关 / 环境变量页增删改和排序），断言走两类真值：
  MCP get_env_info：brewShellenv  managed-after | managed-before | user | none
                    brewEvalLines 托管块内 eval 行条数（managed-* 态恒 1）
                    brewLegacy    旧版静态配置残留行数（恒 0）
  ~/.zshrc 文件实况：设备 → 主机只有 get_env_info 这一条只读通道，而且只回文件里前 40 个
                    export 名。探针把结果写成 export 行放在 ~/.zshrc 开头读回，每次先滤掉
                    上一轮的结果行（见 zshrc_probes）。

前置：HarmonyBrew 本体已装 + MCP 开关开（MCP brew_list 预检；未装 SKIP）+ HiShell
      终端已登录（备份/还原 ~/.zshrc 走终端，见下）。
      没有"用户自行配置 brew 环境"这一态：块外的官方 eval 行在打开 brew 页时
      收进托管块，开关照常生效。

⚠ 本用例直接改写设备上真实的 ~/.zshrc（新增/删除变量、增删 PATH 里的测试目录、移动 eval 行）。
  开始前把 ~/.zshrc 备份到 ~/.zshrc.devtest-bak-<时刻> 并逐字节校验，应用的备份文件
  （.zshrc.bak-devenv / .zshrc.bak-devenv-migrate）挪到 *.devtest-pre-<时刻>；结束时
  （finally，中途失败也走）开关拨回运行前状态、~/.zshrc 整份从备份还原并逐字节核对——
  不靠 UI 逐项撤销（中途失败会漏：探针变量、测试目录、开着的开关）。
  还原并核对通过，备份文件才删除；还原不了/核对不过则记 RESTORE FAIL、备份留在设备上
  并给出手工命令。备份、挪开的文件都带本轮标识（日期_时刻_进程号），上一轮中断留下的不会被覆盖。

默认不跑：全量回归（run_all.py）默认也会走到本用例，不开开关就直接记 PRE: SKIP、不碰设备。
按需开启：DEVBOX_BREW_PRIORITY=1

断言矩阵：
  B0   归零：开关 OFF → managed-before，eval 行恒 1 条，无旧姿势残留
  B0-清理  上一轮残留的测试目录（brewtest / brewm）从 PATH 列表里移除并保存（用例幂等）。
       环境页的 ✕ 只移除那一个目录，同一行里用户自己的其他目录不受影响
  B1   brew 页 'PATH 优先' 行就位（默认副标题）
  B2   brew 页开启 → managed-after；brew_priority 查询文本含"已开启/PATH 行之后"
  B3   brew 页关闭 → managed-before（往返恢复，仍 1 条 eval 行）
  B3b  MCP 切换（托盘进程静态位水化）→ 状态跟随，eval 行不增不减
  B3c-对账  环境页打开后 ~/.zshrc 被托盘进程改写（MCP 开关）→ 页面保存被落盘前对账拦下：
       提示"文件已被其他程序修改"，不整文件覆盖（MCP 刚写入的开关位不被页面旧快照冲掉），
       未保存的修改保留；撤销后回到磁盘内容
  B3c-位置  Homebrew 优先关闭时：新目录先排在最后，上移一次跨过 Homebrew 和 DevBox 工具目录、
       排到 Homebrew 之前（用户 PATH 行在托管块之后）；保存后文件实况一致
  B4   环境变量页的开关开启：排在 Homebrew 之前的目录先被改为排在它后面（记为未保存的修改，
       提示"保存后生效"——和"已开启 brew 优先"在同一条提示里，连着弹两条时第二句显示不出来）。
       撤销 = 放弃这次调整：用户那一行原样留在托管块之后、页面标出来，托管块已按开关改写
  B5   「移到 brew 之后」→ 提示"保存后生效" → 保存 → 那一行改到托管块之前，不再标出
  B5b  跨过 Homebrew 调顺序（开关关闭）：新目录上移一次与同一行里的目录互换，再上移跨过
       固定条目 → PATH 拆到 eval 行两侧：brewtest 在托管块之后（Homebrew 之前）、
       brewm 在托管块之前
  B5b' 开关开启时排在最前面的目录不能再往前：有说明提示，不产生修改
  B5c  无关保存不动 PATH：只新增别的变量并保存，PATH 的两行位置不变
       （存量缺陷回归：保存若把合并模拟值写回用户行，$PATH 会被单引号冻结）
  B5d  无改动确认不算修改：打开编辑弹窗不改任何字段直接「保存」→ 页面不进入未保存态
  B5e  改名撞名拒绝：把探针变量改名成另一个已存在的变量 → 弹窗内报「变量名已存在」且不落修改
  B5f  未保存守卫：有修改时点「刷新」弹确认——继续编辑保留修改 / 放弃修改才重载
  B5g  侧栏切页守卫：有修改时点侧栏其他页面先弹确认——继续编辑留在本页 / 放弃修改才切走
  B5h  同步守卫：有未保存修改时点「同步」直接提示、不弹同步弹窗，修改仍在
  B3c/B4/B5/B5b/B6 每次保存后：块内 eval 行仍是 1 条、注册态符合当时的开关位
       （环境页保存不能弄丢它）
  B6   清理：删除两个探针变量和两个测试目录 → 保存 → 文件里都不再出现，页面没有未保存的修改
  B7   收尾：brew 页开关切回默认关 → managed-before
  FIXTURE  设备上的工具全卸了时托管块里只有 brew 的 eval 行、没有静态 PATH 行（brew_priority
       查询首行"暂无作用对象"）——开关此刻挪不动任何行，B2/B3 无从断言：先经 MCP install_runtime
       装一个最小的运行时（lua，约 400 KB）垫出 PATH 行再开工（结束前卸掉；中途失败也在 finally 卸）。
       夹具用带自己目录段的运行时（usr/local/lua/current/bin）。它的 PATH 行里同时带着全局
       $HOME/usr/local/bin 段——卸载只摘本工具的目录段，这个全局段按设计留在块里（其他工具共用），
       所以卸掉夹具后块里通常还剩一条静态 PATH 行，并不回到"只剩 eval 行"
  B8   （仅在装了夹具时）卸掉夹具，按块里的实况断言：只剩 eval 行 → MCP 开 / 关 / 查询都如实
       回报"暂无作用对象"；还剩静态 PATH 行 → 开 / 关照常重写块、注册态随之切换。两种形态下都
       不得报"未完成"（没有静态 PATH 行时 on=true 会被误报成未完成）
  B0-ON 装夹具之前块里没有静态 PATH 行时（设备上没装工具）补验同一误报：经 MCP 开启 → 回执
       "暂无作用对象"、不报"未完成"、注册态不变（块里有静态 PATH 行时本步不适用，如实记注）

文件实况的判据只看"哪一行在托管块之前 / 之后"和"某个固定串在不在文件里"，不比对整份文件：
  设备装过的工具不同，托管块里的目录段也不同。

UI 操作要点：应用冷启后、系统权限弹窗后的首个点击常被吞（窗口夺焦），
所有导航一律"点击 → dump 校验 → 未到位重试"，绝不盲信单击。toast 约 2 秒即逝，点完马上 dump。
文件探针会改写 ~/.zshrc 的开头（增删结果行）→ 页面快照随之过期：探针之后要在页面上保存或
切换开关，必须先让页面重读（reload_env_page），否则保存会被落盘前对账拦下。

坐标：按 3120×2080 标定（与 core/device.py 的 SCREEN_W/SCREEN_H 一致）。页面元素一律按文字
  定位，坐标只用来区分区域；区域一律经 _in() 判定、阈值比较经 _rb()、直接下发的点击/取色
  经 _p()——屏幕尺寸不同时等比缩放。环境变量页的区域（TOOLBAR / LEFT_LIST / DETAIL 等）是按
  真机 dump 的行位和新版布局推算的，首次真机运行时先校准。

用法：DEVBOX_BREW_PRIORITY=1 python cases/case_brew_priority.py [workdir]（默认不跑，见上）
"""

import sys, os, time, re, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device, _sh, SCREEN_W, SCREEN_H
from core import dump, terminal
from core.mcp import McpClient
from core import admin
# 备份挪移/清理脚本、备份校验、还原核对、MCP 封装与 evalenv 用例同一套（同一个模块对象
# → 同一个本轮后缀 TAG：备份文件名、挪开的文件名两用例一致）
from case_brew_evalenv import (ASIDE_SCRIPT, UNASIDE_SCRIPT, BACKUP, TAG, run_script,  # noqa: F401
                               backup_ok, restore_verified, backup_abort_text, backup_file_intact,
                               restore_unfinished_text, mcp_text, brew_env, zshrc_vars,
                               switch_on, wait_task_done, replace_file_script)

ROOT = os.path.dirname(_HERE)
# 默认不跑（见文件头的 ⚠）：只有 DEVBOX_BREW_PRIORITY=1 时才动设备上的文件
MODE = os.environ.get('DEVBOX_BREW_PRIORITY', '').strip().lower()
TASK_TIMEOUT = 20 * 60      # 夹具安装 / 卸载的任务终态等待上限
FIXTURE_LANG = 'lua'        # 托管块内没有静态 PATH 行时用来垫出 PATH 行的最小运行时（自带 current/bin 目录段）
SWITCH_X = 3000            # 开关行右端（'PATH 优先' 行 y 由 dump 动态取）
SIDEBAR = (0, 500, 470, 2100)
ENV_PAGE = '__env__'   # 环境页哨兵（到位判定见 page_reached）
# 环境页到位判据：页面副标题 + 顶部「刷新/同步/添加」（折叠态、展开态都有）。不能
# 用 '~/.zshrc'——总览页底部状态栏也有 "~/.zshrc · N 个 export"；
# 也不能用表头「变量/值」或「新增」——冷启后文件卡是折叠态，要先点「详细」才展开
ENV_MARKERS = ('管理 shell 配置文件中的环境变量', '同步', '添加文件', '刷新')
SUBTITLE_DEFAULT = '开启后 brew 命令固定排在最前'   # 页面文案
FIRST_RUN_OK = (1855, 1228)     # 首启提示「知道了」按钮中心（蓝底——主题无关）
FIRST_RUN_NEVER = (1240, 1228)  # 「不再提示」复选框
# 探针变量名带本轮标识（日期_时刻_进程号）：设备上已有同名变量（上一轮中断的残留、或用户自己的）时，"新增"
# 一步会被"变量名已存在"拒掉，而断言只看"文件里有这个名字"——会空过
PROBE = f'DEVBOX_PROBE_{TAG}'
PROBE2 = f'{PROBE}B'


# ─── 坐标缩放（标定系 3120×2080 → 实际屏幕） ─────────────────
_SX, _SY = SCREEN_W / 3120.0, SCREEN_H / 2080.0


def _p(x, y):
    """标定系坐标 → 实际屏幕坐标"""
    return int(x * _SX), int(y * _SY)


def _rb(b):
    """实际 bounds → 标定系 [x1, y1, x2, y2]"""
    return [int(b[0] / _SX), int(b[1] / _SY), int(b[2] / _SX), int(b[3] / _SY)]


def _in(c, region):
    """实际坐标 c 是否落在标定系区域 region 内"""
    return region[0] <= c[0] / _SX <= region[2] and region[1] <= c[1] / _SY <= region[3]


def _bounds(a: dict):
    b = [int(v) for v in re.findall(r'-?\d+', a.get('bounds', ''))]
    return b if len(b) == 4 else None


def _center(b):
    return (b[0] + b[2]) // 2, (b[1] + b[3]) // 2


def find_exact_in(root, txt, region=None):
    """dump 精确等值匹配 → 中心坐标（子串匹配陷阱：'删除'会先命中弹窗标题
    '删除变量 PATH'——标题/按钮同词共存时必须等值）"""
    for a in dump.texts(root):
        if a['text'].strip() != txt:
            continue
        b = _bounds(a)
        if not b:
            continue
        c = _center(b)
        if region and not _in(c, region):
            continue
        return c
    return None


def find_containing_in(root, txt, region):
    """= dump.find(…, in_region=…)：包含匹配 + 区域限定（区域按标定系，经 _in 换算）"""
    for a in dump.texts(root):
        if txt not in a.get('text', ''):
            continue
        b = _bounds(a)
        if b and _in(_center(b), region):
            return _center(b)
    return None


def has_text_containing(root, sub, region=None) -> bool:
    """dump 里是否有文本包含 sub（toast 这类长文案可能被折行，用子串判）"""
    for a in dump.texts(root):
        if sub not in a['text']:
            continue
        b = _bounds(a)
        if region and b and not _in(_center(b), region):
            continue
        return True
    return False


def is_blue(dev, pt) -> bool:
    img = dev.screenshot('_probe')
    r, g, b = img.getpixel(pt)
    return b > 170 and 90 < g < 200 and r < 110 and (b - r) > 70


def dismiss_overlays(dev, workdir, tag):
    """盖在应用上面的系统层：MCP 开启后的通知权限弹窗（允许）+ 首启提示"""
    root = dump.fresh_dump(workdir, f'{tag}_ovl')
    p = find_exact_in(root, '允许', (1500, 1100, 1950, 1250))
    if p:
        dev.click(*p, settle=1.5)
    if is_blue(dev, _p(*FIRST_RUN_OK)):
        dev.click(*_p(*FIRST_RUN_NEVER), settle=1.0)
        dev.click(*_p(*FIRST_RUN_OK), settle=2.0)


def page_reached(root, marker) -> bool:
    ts = {a['text'].strip() for a in dump.texts(root)}
    if marker == ENV_PAGE:
        return all(m in ts for m in ENV_MARKERS)
    return marker in ts


def fixture_version(mcp) -> tuple:
    """夹具运行时的 (可装版本列表, 已装版本列表)——取 get_available_versions 的文本回执"""
    txt = mcp_text(mcp, 'get_available_versions', {'lang': FIXTURE_LANG})
    m = re.search(r'"available":\s*\[(.*?)\]', txt, re.S)
    avail = re.findall(r'"([0-9][0-9.]*)', m.group(1)) if m else []
    m = re.search(r'"installed":\s*"([^"]*)"', txt)
    inst = [v.strip() for v in m.group(1).split(',') if v.strip()] if m else []
    return avail, inst


def goto_page(dev, workdir, name, marker, tag) -> bool:
    """侧栏导航：点击 → dump 校验页面标记 → 未到位重试（首击被吞是常态）"""
    root = dump.fresh_dump(workdir, f'{tag}_g0')
    for attempt in range(4):
        if page_reached(root, marker):
            return True
        p = find_containing_in(root, name, SIDEBAR)
        if not p:
            time.sleep(1.5)
            root = dump.fresh_dump(workdir, f'{tag}_g{attempt}r')
            continue
        dev.click(*p, settle=3.0)
        root = dump.fresh_dump(workdir, f'{tag}_g{attempt + 1}')
    return page_reached(root, marker)


def env_ok(mcp, want_state) -> tuple:
    """注册态符合预期且块内 eval 行恒 1 条、无旧姿势残留 → (ok, 描述)"""
    st, n, legacy = brew_env(mcp)
    return (st == want_state and n == 1 and legacy == 0), f'state={st} evalLines={n} legacy={legacy}'


# ─── 环境页（左列表右详情）────────────────────────────────────
# 环境变量页：左侧变量列表（PATH 固定第一行），右侧是所选变量的详情。
# PATH 的详情是按生效顺序排的目录列表：Homebrew / DevBox 工具目录 / $PATH 是固定条目，
# 自己的目录每行有 ↑ ↓ ✕。顶部一行是文件级的操作（文件标签 + 同步 / 添加文件 / 刷新）；
# 新增变量 / 保存 / 撤销在右下角的编辑区按钮栏。
# 页面上的东西一律按文字定位，坐标只用来区分区域；点击一律"点 → dump 校验 → 未到位重试"。
# 区域按 3120×2080 的布局 dump 估的（屏幕密度约 2 倍：左列 300vp ≈ 600px，x≈543–1143；
# 工具行 y≈295，文件标签 y≈295，左列搜索框 y≈380，列表自 y≈450 起，详情区 x≥1140，按钮栏 y≈1880）。
# ⚠ 这些区域是按布局 dump 的行位和当前页面布局推算的，没有在真机上量过——首次真机运行时先校准。

TOOLBAR = (480, 240, 3120, 360)         # 顶部工具行（同步 / 添加文件 / 刷新）
LEFT_LIST = (520, 420, 1150, 2000)      # 左侧：搜索框 + 变量列表
SEARCH_BOX = (480, 330, 1150, 640)      # 左列搜索框（上沿到 y≈345）
DETAIL = (1160, 360, 3100, 1975)        # 右侧详情区（上沿到 y≈360：上面没有文件名那一行；下沿在右下角按钮栏之上）
PATH_TITLE = 'PATH 生效顺序'            # 页面标题
PATH_TIP = '自上而下，依次生效'          # 标题行右端（右对齐到卡片内缘——开关行的 x 参照它）
BREW_ROW = 'HarmonyBrew（~/.harmonybrew/bin）'   # 页面上的文字
BREW_PREFIX = 'HarmonyBrew（~/.harmonybrew/bin'
VIOL_BANNER = '项排在 brew 之前'
TOAST_RECONCILE = '已被其他程序修改'
TOAST_ON = '已开启：brew 固定排在最前'       # 开关开启的提示（只提示这一句）
TOAST_FIX = '已移到 brew 之后，保存后生效'
TOAST_LIMIT = 'brew 优先已开启'
GUARD_TOAST = '有未保存的修改，请先保存或撤销后再同步'
DIALOG_X = (900, 2400)                 # 弹窗居中：弹窗里的文字横向落在这个范围（旧弹窗 x≈1050–2070）
ROW_TOL = 16                           # 同一行里文字的中心 y 差不超过这个值（标定系）
BLOCK_END = '# <<< ohpcd devenv <<<'
BLOCK_START = '# >>> ohpcd devenv >>>'
PROBE_TMP = '~/.zshrc.devprobe'        # 本用例的文件实况探针（结果行 + 过滤后的原文件）
PROBE_CLEAN = '~/.zshrc.devclean'
GUARD_TITLE = '有未保存的修改'
CONFIRM_REGION = (500, 700, 3120, 2000)  # 未保存守卫 / 删除确认这类居中弹窗里的按钮
# 探针用的两条用户 PATH 行（页面写出来的样子：值里带 $PATH → 双引号）
BM_LINE = 'export PATH="$HOME/brewm:$PATH"'      # 排在 Homebrew 之后 → 在托管块之前
BT_LINE = 'export PATH="$HOME/brewtest:$PATH"'   # 排在 Homebrew 之前 → 在托管块之后


def _is_input(a: dict) -> bool:
    """输入框节点（它的 text 属性是里面输入的内容——按文字找页面元素时要排除，否则搜变量名时
    会先命中搜索框里刚输入的那个名字）"""
    return 'TextInput' in a.get('type', '')


def _node(root, txt, region=None):
    """dump 里精确等值的文字（输入框除外）→ 标定系 bounds [x1, y1, x2, y2]（None = 没找到 / 不在区域里）"""
    for a in dump.texts(root):
        if _is_input(a) or a['text'].strip() != txt:
            continue
        b = _bounds(a)
        if b and (region is None or _in(_center(b), region)):
            return _rb(b)
    return None


def _node_has(root, sub, region=None):
    """dump 里包含 sub 的文字（输入框除外）→ 区域里最靠上的一个的标定系 bounds"""
    hits = []
    for a in dump.texts(root):
        if _is_input(a) or sub not in a['text']:
            continue
        b = _bounds(a)
        if b and (region is None or _in(_center(b), region)):
            hits.append(_rb(b))
    return min(hits, key=lambda r: r[1]) if hits else None


def _click_r(dev, r, settle=1.5):
    """点标定系 bounds 的中心"""
    x, y = _p(*_center(r))
    dev.click(x, y, settle=settle)


def toolbar_y(root):
    """顶部工具行（同步 / 添加文件 / 刷新）的中心 y（标定系）；None = 页面没到位"""
    ys = {}
    for a in dump.texts(root):
        t = a['text'].strip()
        if t not in ('同步', '刷新') or _is_input(a):
            continue
        b = _bounds(a)
        if b and _in(_center(b), TOOLBAR):
            ys[t] = _center(_rb(b))[1]
    if '同步' not in ys or '刷新' not in ys:
        return None
    return (ys['同步'] + ys['刷新']) // 2




def file_row_region(root):
    """编辑区按钮栏所在的区域（右下角，以「新增变量」所在的横带为准——窗口高度不同时它的 y 会变）；
    None = 页面没到位。
    新增变量、撤销、保存按钮在右下角的编辑区（页面上没有文件名那一行），
    函数名保持不变：其他用例都按这个名字调用"""
    if toolbar_y(root) is None:
        return None
    nb = _node(root, '新增变量', (1160, 1000, 3120, 2080))
    if nb is None:
        return None
    cy = _center(nb)[1]
    return (1160, cy - 45, 3120, cy + 45)


def show_path(dev, workdir, tag) -> bool:
    """让右侧显示 PATH 的顺序列表（左侧 PATH 行选中）"""
    root = dump.fresh_dump(workdir, f'{tag}_sp')
    if _node(root, PATH_TITLE, DETAIL) is not None:
        return True
    p = _node(root, 'PATH', LEFT_LIST)
    if not p:
        # 搜索框里还留着上一步的关键字、把 PATH 行滤掉了：清空搜索
        if not search_var(dev, workdir, f'{tag}_clr', ''):
            return False
        root = dump.fresh_dump(workdir, f'{tag}_sp1')
        p = _node(root, 'PATH', LEFT_LIST)
        if not p:
            return False
    _click_r(dev, p)
    return _node(dump.fresh_dump(workdir, f'{tag}_sp2'), PATH_TITLE, DETAIL) is not None


def open_env_page(dev, workdir, tag) -> bool:
    """进环境变量页。进页默认选中 PATH：右侧就是 PATH 的顺序列表"""
    if not goto_page(dev, workdir, '环境变量', ENV_PAGE, tag):
        return False
    return show_path(dev, workdir, f'{tag}_pg')


def reload_env_page(dev, workdir, tag) -> bool:
    """让页面重新从磁盘读取：先切到 brew 页再回来（停在原页时页面不会重读）。
    只能在当前文件没有未保存修改时用（有修改时切页会弹确认）"""
    goto_page(dev, workdir, 'HarmonyBrew', 'PATH 优先', f'{tag}_away')
    return open_env_page(dev, workdir, f'{tag}_re')


def file_row_button(dev, workdir, tag, txt, settle=1.5) -> bool:
    """点右下角编辑区按钮栏里的按钮（新增变量 / 保存 / 撤销）。
    只认这一条按钮栏里的文字：弹窗里的「保存」「添加」在屏幕中部，不会误中"""
    root = dump.fresh_dump(workdir, f'{tag}_fr')
    fr = file_row_region(root)
    if fr is None:
        return False
    p = _node(root, txt, fr)
    if not p:
        return False
    _click_r(dev, p, settle)
    return True


def env_dirty(workdir, tag) -> bool:
    """当前文件有未保存修改：那一行出现「保存」和「撤销」"""
    root = dump.fresh_dump(workdir, f'{tag}_dirty')
    fr = file_row_region(root)
    if fr is None:
        return False
    return all(_node(root, t, fr) is not None for t in ('保存', '撤销'))


def search_var(dev, workdir, tag, kw) -> bool:
    """左侧列表上方的搜索框里填入关键字（列表只留名字或值含关键字的变量）；kw 为空 = 清空"""
    root = dump.fresh_dump(workdir, f'{tag}_sch')
    boxes = []
    for a in dump.nodes_by_type(root, 'TextInput'):
        b = _bounds(a)
        if b and _in(_center(b), SEARCH_BOX):
            boxes.append(_rb(b))
    if not boxes:
        return False
    r = min(boxes, key=lambda x: x[1])
    x, y = _p(r[0] + 60, _center(r)[1])
    clear_input(dev, x, y)
    if kw:
        input_at(dev, x, y, kw)
    return True


def user_dir_rows(root):
    """PATH 详情里自己的目录，按生效顺序（自上而下 = 优先级从高到低）。None = 详情没到位。
    自己的目录行带 ✕；固定条目（Homebrew / DevBox 工具目录 / $PATH / 不能排序的 PATH 行）没有"""
    title = _node(root, PATH_TITLE, DETAIL)
    if title is None:
        return None
    ys = []
    for a in dump.texts(root):
        if _is_input(a) or a['text'].strip() != '✕':
            continue
        b = _bounds(a)
        if b and _in(_center(b), DETAIL) and _rb(b)[1] > title[3]:
            ys.append(_rb(b))
    rows = []
    for r in sorted(ys, key=lambda x: x[1]):
        cy = _center(r)[1]
        best, bw = None, 0
        for a in dump.texts(root):
            t = a['text'].strip()
            if _is_input(a) or t in ('↑', '↓', '✕', '', '只读', '末尾', '固定最前', '重设 PATH', 'Homebrew', 'DevBox') \
                    or re.fullmatch(r'\d+', t):
                continue
            b = _bounds(a)
            if not b:
                continue
            q = _rb(b)
            # 同一行（中心 y 接近）、在序号列右边、是这一行里最宽的文字 = 目录
            if abs(_center(q)[1] - cy) <= ROW_TOL and q[0] > title[0] + 20 and (q[2] - q[0]) > bw:
                best, bw = t, q[2] - q[0]
        rows.append(best)
    return rows


def brew_row_above(root, entry):
    """目录排在 Homebrew 之前（详情里 Homebrew 那一行在它的下面）。
    True / False；None = 详情没到位、文件里没有 Homebrew 条目或没有这个目录"""
    hb = _node(root, BREW_ROW, DETAIL) or _node_has(root, BREW_PREFIX, DETAIL)
    er = _node(root, entry, DETAIL)
    if not hb or not er:
        return None
    return er[3] < hb[1]


def path_row_action(dev, workdir, tag, entry, glyph, settle=1.5) -> bool:
    """点 PATH 详情里 entry 那一行的 ↑ / ↓ / ✕（行内三个按钮按这个顺序从左到右）。
    点完要看约 2 秒即逝的 toast 时 settle 传小一点（默认的 1.5 秒等完 toast 已经没了）"""
    root = dump.fresh_dump(workdir, f'{tag}_act')
    er = _node(root, entry, DETAIL)
    if not er:
        return False
    cy = _center(er)[1]
    hits = []
    for a in dump.texts(root):
        if a['text'].strip() != glyph:
            continue
        b = _bounds(a)
        if not b:
            continue
        r = _rb(b)
        if abs(_center(r)[1] - cy) <= ROW_TOL and r[0] > er[2] and _in(_center(b), DETAIL):
            hits.append(r)
    if not hits:
        return False
    hits.sort(key=lambda r: r[0])
    _click_r(dev, hits[0] if glyph == '↑' else hits[-1], settle)
    return True


def add_path_dir(dev, workdir, tag, entry) -> bool:
    """PATH 详情底部添加一个目录（先排在最后），点「添加」。改动记在页面上，保存才写文件。
    点「添加」后以列表里出现这个目录为准，没出现（点击被吞）就重填重点"""
    for i in range(3):
        root = dump.fresh_dump(workdir, f'{tag}_add{i}')
        if _node(root, PATH_TITLE, DETAIL) is None:
            return False
        rows = user_dir_rows(root)
        if rows is not None and entry in rows:
            return True
        boxes = []
        for a in dump.nodes_by_type(root, 'TextInput'):
            b = _bounds(a)
            if b and _in(_center(b), DETAIL):
                boxes.append(_rb(b))
        if not boxes:
            return False
        r = max(boxes, key=lambda x: x[1])      # 详情区里最下面的输入框 = 添加目录
        x, y = _p(r[0] + 60, _center(r)[1])
        clear_input(dev, x, y)
        input_at(dev, x, y, entry)
        typed = dump.fresh_dump(workdir, f'{tag}_typed{i}')
        boxes = [a for a in dump.nodes_by_type(typed, 'TextInput') if a.get('text', '').strip() == entry]
        if not boxes:
            continue
        p = _node(typed, '添加', DETAIL)
        if not p or abs(_center(p)[1] - _center(_rb(_bounds(boxes[0])))[1]) > 60:
            return False
        _click_r(dev, p)
    return False


def remove_path_dirs(dev, workdir, tag, needle) -> int:
    """把 PATH 详情里路径含 needle 的自己的目录逐个移除（每个点一次 ✕，点后重新 dump）。
    返回移除的个数；-1 = 详情没到位"""
    n = 0
    for _ in range(8):
        rows = user_dir_rows(dump.fresh_dump(workdir, f'{tag}_rm{n}'))
        if rows is None:
            return -1
        target = next((r for r in rows if r and needle in r), None)
        if target is None:
            return n
        if not path_row_action(dev, workdir, f'{tag}_rm{n}', target, '✕'):
            return n
        n += 1
    return n


def move_entry_until(dev, workdir, tag, entry, glyph, check, tries=3) -> bool:
    """点 entry 那一行的 ↑ / ↓ 直到 check(dump) 成立（点击被吞时重试）"""
    for i in range(tries):
        if check(dump.fresh_dump(workdir, f'{tag}_ck{i}')):
            return True
        if not path_row_action(dev, workdir, f'{tag}_a{i}', entry, glyph):
            return False
    return bool(check(dump.fresh_dump(workdir, f'{tag}_ck9')))


def save_env(dev, workdir, tag) -> bool:
    """点右下角编辑区的「保存」，直到未保存标记消失（点击被吞时重试）。
    ⚠ 保存被落盘前对账拦下时标记不会消失——那种场景不能用这个（见 B3c-对账）"""
    for i in range(3):
        if not env_dirty(workdir, f'{tag}_d{i}'):
            return True
        if not file_row_button(dev, workdir, f'{tag}_s{i}', '保存', settle=2.5):
            return False
    return not env_dirty(workdir, f'{tag}_d9')


def undo_env(dev, workdir, tag) -> bool:
    """点右下角编辑区的「撤销」（按磁盘内容重新加载），直到未保存标记消失"""
    for i in range(3):
        if not env_dirty(workdir, f'{tag}_d{i}'):
            return True
        if not file_row_button(dev, workdir, f'{tag}_u{i}', '撤销', settle=1.5):
            return False
    return not env_dirty(workdir, f'{tag}_d9')


def toggle_env_switch(dev, workdir, tag, want_state, mcp) -> tuple:
    """点环境页 PATH 详情里的「brew 优先」开关，用 MCP 真值核对（首击被吞时重试）。
    调用前提：~/.zshrc 没有未保存修改（有修改时开关会先弹"请先保存"）。
    返回 (ok, 尝试次数, 描述, 开关生效那一下之后屏幕上的提示里是否有「已开启：brew 固定排在最前」)"""
    desc = ''
    for i in range(3):
        root = dump.fresh_dump(workdir, f'{tag}_sw{i}')
        lab = _node(root, 'brew 优先', DETAIL)
        if lab is None:
            return False, i + 1, '开关行未定位', False
        tip = _node(root, PATH_TIP, DETAIL)
        sx = (tip[2] - 24) if tip else SWITCH_X      # 开关右缘与卡片内缘对齐（20vp 宽）
        x, y = _p(sx, _center(lab)[1])
        dev.click(x, y, settle=0.3)
        # 开关开启时页面弹一条提示「已开启：brew 固定排在最前」。同一处要说的几件事必须合成一条：界面库的
        # 提示组件在上一条还没弹完时直接丢掉下一条。toast 约 1.8 秒即逝，点完马上连续取屏，直到看到
        seen = False
        for k in range(4):
            shot = dump.fresh_dump(workdir, f'{tag}_swt{i}_{k}')
            seen = has_text_containing(shot, TOAST_ON)
            if seen:
                break
            time.sleep(0.3)
        ok, desc = env_ok(mcp, want_state)
        if ok:
            return True, i + 1, desc, seen
    return False, 3, desc, False


def zshrc_probes(dev, workdir, mcp, tag, checks, tries=3):
    """~/.zshrc 文件实况探针。设备 → 主机只有一条只读通道：探针结果写成 export 行，经 get_env_info
    的变量名读回（它只回文件里前 40 个 export 名），所以结果行写在文件开头。
    每次先滤掉上一轮的结果行再写，结果行不会越积越多、也不会挤占这 40 个名额。
    checks: {KEY: zsh 条件表达式} → (成立的 KEY, 不成立的 KEY)；终端未到位返回 None。
    ⚠ 探针改写了 ~/.zshrc（只在开头增删结果行）→ 页面的快照随之过期，之后要在页面上保存得先
    reload_env_page"""
    parts = [f"grep -v -e '^export DEVBOX_[A-Za-z0-9]*_OK=1$' -e '^export DEVBOX_[A-Za-z0-9]*_BAD=1$' "
             f"~/.zshrc > {PROBE_CLEAN}\n: > {PROBE_TMP}"]
    for k, cond in checks.items():
        parts.append(f"if {cond}; then echo 'export DEVBOX_{k}_OK=1' >> {PROBE_TMP}; "
                     f"else echo 'export DEVBOX_{k}_BAD=1' >> {PROBE_TMP}; fi")
    # 结果行连同原文件先拼进临时文件，再整份换上去（写一半失败时 ~/.zshrc 还是原来那份）
    parts.append(f'cat {PROBE_CLEAN} >> {PROBE_TMP} && {replace_file_script(PROBE_TMP, "~/.zshrc")} '
                 f'&& rm -f {PROBE_TMP} {PROBE_CLEAN}')
    script = '\n'.join(parts) + '\n'
    for _attempt in range(max(1, tries)):
        if not run_script(dev, workdir, script, 3.0 + 0.5 * len(checks)):
            return None
        time.sleep(1.0)
        names = zshrc_vars(mcp)
        ok = [k for k in checks if f'DEVBOX_{k}_OK' in names]
        bad = [k for k in checks if f'DEVBOX_{k}_BAD' in names]
        if ok or bad or not checks:
            return (ok, bad)
        time.sleep(2.0)
    return ([], [])


def path_pos_probes(dev, workdir, mcp, tag, pats) -> dict:
    """用户 PATH 行在 ~/.zshrc 里的位置（文件实况）。pats: {KEY: grep 固定串}
    → {KEY: 'above' | 'below' | None}：above = 在托管块之后（生效顺序上排在 Homebrew 之前），
    below = 在托管块之前。None = 这一行不在文件里，或探针没读回"""
    checks = {}
    for k, pat in pats.items():
        line = f'"$(grep -nF \'{pat}\' ~/.zshrc | head -n 1 | cut -d: -f1)"'
        end = f'"$(grep -nF \'{BLOCK_END}\' ~/.zshrc | head -n 1 | cut -d: -f1)"'
        start = f'"$(grep -nF \'{BLOCK_START}\' ~/.zshrc | head -n 1 | cut -d: -f1)"'
        # 行号取不到时是空串：拿空串比大小 shell 会报错（结果落进 else 分支只是碰巧对）→ 先判非空
        checks[f'{k}A'] = f'[ -n {line} ] && [ -n {end} ] && [ {line} -gt {end} ]'
        checks[f'{k}B'] = f'[ -n {line} ] && [ -n {start} ] && [ {line} -gt 0 ] && [ {line} -lt {start} ]'
    got = zshrc_probes(dev, workdir, mcp, tag, checks)
    if got is None:
        return {k: None for k in pats}
    ok, _bad = got
    return {k: ('above' if f'{k}A' in ok else ('below' if f'{k}B' in ok else None)) for k in pats}


def text_in_zshrc(dev, workdir, mcp, tag, pats) -> dict:
    """~/.zshrc 里是否含某些固定串（文件实况）。pats: {KEY: grep 固定串} → {KEY: True / False / None}"""
    checks = {f'{k}Y': f'grep -qF \'{p}\' ~/.zshrc' for k, p in pats.items()}
    got = zshrc_probes(dev, workdir, mcp, tag, checks)
    if got is None:
        return {k: None for k in pats}
    ok, _bad = got
    return {k: (f'{k}Y' in ok) for k in pats}


def until_text(dev, workdir, tag, click_fn, sub, tries=3) -> bool:
    """反复点（click_fn(标签) 做一次点击）直到屏幕上出现包含 sub 的文字。toast 约 2 秒即逝，
    点完马上 dump；点击被吞时文字不出现、状态不变，重点安全。返回文字是否出现"""
    for i in range(tries):
        if not click_fn(f'{tag}_c{i}'):
            return False
        if has_any_text(dump.fresh_dump(workdir, f'{tag}_t{i}'), sub):
            return True
        time.sleep(1.0)
    return False


def has_any_text(root, subs) -> bool:
    """dump 里是否有文字包含 subs 里的任意一个（subs 是一个串，或者几个串组成的元组）"""
    if isinstance(subs, str):
        subs = (subs,)
    return any(has_text_containing(root, s) for s in subs)


# ─── 变量的增 / 改 / 删（左侧列表 + 右侧详情 + 编辑弹窗）──────────

def select_var(dev, workdir, tag, name) -> bool:
    """左侧列表里选中变量（先按名字搜索，变量多、排在列表末尾时也看得到）→ 右侧是它的详情"""
    if not search_var(dev, workdir, f'{tag}_s', name):
        return False
    root = dump.fresh_dump(workdir, f'{tag}_sv')
    p = _node(root, name, LEFT_LIST)
    if not p:
        return False
    _click_r(dev, p)
    return _node(dump.fresh_dump(workdir, f'{tag}_sv2'), name, DETAIL) is not None


def detail_button(dev, workdir, tag, txt, settle=1.8) -> bool:
    """点变量详情底部的按钮（编辑 / 上移 / 下移 / 删除 / 新增自己的定义）"""
    root = dump.fresh_dump(workdir, f'{tag}_db')
    p = _node(root, txt, DETAIL)
    if not p:
        return False
    _click_r(dev, p, settle)
    return True


def dialog_buttons(root, txt):
    """屏幕中部、弹窗横向范围内的精确文字（标定系 bounds，按 y 再按 x 升序）"""
    out = []
    for a in dump.texts(root):
        if _is_input(a) or a['text'].strip() != txt:
            continue
        b = _bounds(a)
        if not b:
            continue
        r = _rb(b)
        c = _center(r)
        if DIALOG_X[0] <= c[0] <= DIALOG_X[1] and c[1] > 700:
            out.append(r)
    out.sort(key=lambda r: (r[1], r[0]))
    return out


def remember_buttons(workdir, tag) -> dict:
    """记下此刻页面中部「保存 / 添加 / 删除 / 取消」的位置——打开弹窗之前调。
    弹窗盖在页面上，页面里同名的按钮（详情底部的「删除」等）也还在 dump 里，
    之后只认"打开之后新出现"的那一个"""
    root = dump.fresh_dump(workdir, f'{tag}_mem')
    return {t: dialog_buttons(root, t) for t in ('保存', '添加', '删除', '取消')}


def dialog_click(dev, workdir, tag, before, txt, settle=1.5) -> bool:
    """点弹窗里的按钮 txt（before = remember_buttons 的结果；同一文字取新出现的第一个）"""
    old = {(r[0] // 12, r[1] // 12) for r in before.get(txt, [])}
    for r in dialog_buttons(dump.fresh_dump(workdir, f'{tag}_sub'), txt):
        if (r[0] // 12, r[1] // 12) not in old:
            _click_r(dev, r, settle)
            return True
    return False


def dialog_inputs(root):
    """编辑弹窗里的输入框中心（实际坐标，按 y 升序）：第 0 个是变量名，其余是值（一段一个）。
    弹窗居中、不宽：输入框左缘落在屏幕中线左侧一带（旧弹窗 x≈1095 / 1143）。页面自己的
    两个输入框不在这一带——搜索框在最左边，添加目录的输入框很宽、左缘紧贴详情区左边"""
    pts = []
    for a in dump.nodes_by_type(root, 'TextInput'):
        b = _bounds(a)
        if not b:
            continue
        c = _center(b)
        r = _rb(b)
        if 900 <= r[0] <= 1300 and (r[2] - r[0]) < 1300 and c[1] > 700 * _SY:
            pts.append((c[1], c))
    if not pts:
        # 兜底（弹窗的几何与预期不同时）：中部靠下的输入框，排除最左的搜索框和很宽的添加目录框
        for a in dump.nodes_by_type(root, 'TextInput'):
            b = _bounds(a)
            if not b:
                continue
            c = _center(b)
            r = _rb(b)
            if r[0] > 600 and (r[2] - r[0]) < 1800 and c[1] > 700 * _SY:
                pts.append((c[1], c))
    pts.sort()
    return [p for _, p in pts]


def type_into(dev, c, text):
    """输入框清空后输入（inputText 是追加语义——必须主动清）"""
    clear_input(dev, *c)
    input_at(dev, *c, text)


def add_variable(dev, workdir, tag, name, value) -> bool:
    """当前文件那一行「新增变量」→ 弹窗填名字和值 →「添加」。改动记在页面上（保存才写文件）"""
    before = remember_buttons(workdir, f'{tag}_m')
    if not file_row_button(dev, workdir, f'{tag}_nb', '新增变量', settle=1.8):
        return False
    pts = dialog_inputs(dump.fresh_dump(workdir, f'{tag}_dlg'))
    if len(pts) < 2:
        return False
    type_into(dev, pts[0], name)
    type_into(dev, pts[1], value)
    time.sleep(0.6)
    return dialog_click(dev, workdir, f'{tag}_ok', before, '添加')


def open_edit_dialog(dev, workdir, tag, name) -> dict:
    """选中变量 →「编辑」。返回打开弹窗之前的按钮快照（空字典 = 没打开）"""
    if not select_var(dev, workdir, tag, name):
        return {}
    before = remember_buttons(workdir, f'{tag}_m')
    if not detail_button(dev, workdir, f'{tag}_ed', '编辑'):
        return {}
    return before if len(dialog_inputs(dump.fresh_dump(workdir, f'{tag}_dlg'))) >= 2 else {}


def edit_variable(dev, workdir, tag, name, value, new_name=None, submit=True) -> bool:
    """选中变量 →「编辑」→ 填名字和值 → 弹窗「保存」。改动记在页面上（保存才写文件）"""
    before = open_edit_dialog(dev, workdir, tag, name)
    if not before:
        return False
    pts = dialog_inputs(dump.fresh_dump(workdir, f'{tag}_dlg2'))
    type_into(dev, pts[0], new_name if new_name is not None else name)
    type_into(dev, pts[1], value)
    time.sleep(0.6)
    return dialog_click(dev, workdir, f'{tag}_ds', before, '保存') if submit else True


def delete_variable(dev, workdir, tag, name) -> bool:
    """选中变量 →「删除」→ 确认弹窗的「删除」。改动记在页面上（保存才写文件）"""
    if not select_var(dev, workdir, tag, name):
        return False
    before = remember_buttons(workdir, f'{tag}_m')
    if not detail_button(dev, workdir, f'{tag}_del', '删除'):
        return False
    return dialog_click(dev, workdir, f'{tag}_dc', before, '删除')


def make_dirty(dev, workdir, tag) -> bool:
    """把探针变量的值改一下，造出未保存态（值不落盘）"""
    return edit_variable(dev, workdir, tag, PROBE, 'dirty') and env_dirty(workdir, f'{tag}_d')


def guard_shown(workdir, tag) -> bool:
    """未保存守卫的确认弹窗在屏幕上"""
    return find_exact_in(dump.fresh_dump(workdir, f'{tag}_g'), GUARD_TITLE, (500, 300, 3120, 1800)) is not None


# 页面级通用点击 / 输入（brew 页与环境页共用）

def click_button(dev, workdir, tag, txt, region, settle=1.5) -> bool:
    # dump 文件名只留安全字符（按钮文案含全角括号/空格会让 dump 落盘失败）
    safe = re.sub(r'[^\w一-鿿]', '_', txt)
    p = find_exact_in(dump.fresh_dump(workdir, f'{tag}_{safe}'), txt, region)
    if not p:
        return False
    dev.click(*p, settle=settle)
    return True


def clear_input(dev, x, y):
    """Ctrl+A 全选 + DEL 清空（inputText 追加语义——必须主动清）"""
    _sh(f'hdc shell "uitest uiInput click {x} {y}"')
    time.sleep(0.4)
    _sh('hdc shell "uinput -K -d 2072 -d 2017 -u 2017 -u 2072 -i 80"', timeout=15)
    time.sleep(0.3)
    _sh('hdc shell "uitest uiInput keyEvent 2055"', timeout=10)
    time.sleep(0.5)


def input_at(dev, x, y, text):
    _sh(f'hdc shell "uitest uiInput inputText {x} {y} \'{text}\'"')
    time.sleep(0.8)


# ─── brew 页 ───────────────────────────────────────────────

def brew_page_switch(dev, workdir):
    """brew 页 'PATH 优先' 行中心 y（None=行不存在/页面未到位）"""
    if not goto_page(dev, workdir, 'HarmonyBrew', 'PATH 优先', 'bp'):
        return None
    for a in dump.texts(dump.fresh_dump(workdir, 'bp_row')):
        if a['text'].strip() == 'PATH 优先':
            b = _bounds(a)
            if b:
                return (b[1] + b[3]) // 2
    return None


def toggle_and_verify(dev, workdir, mcp, want_state, tag):
    """点开关并用 MCP 真值验证（首击被吞——窗口焦点瞬态——重试）。
    返回 (ok, 尝试次数, 描述)"""
    desc = ''
    for i in range(3):
        cy = brew_page_switch(dev, workdir)
        if cy is None:
            return False, i + 1, '开关行未定位'
        dev.click(_p(SWITCH_X, cy)[0], cy, settle=2.5)
        ok, desc = env_ok(mcp, want_state)
        if ok:
            return True, i + 1, desc
    return False, 3, desc


def restore(dev, workdir, mcp, record, initial_on, initial) -> None:
    """结束时还原（finally 调用；任何一步抛错都不能盖掉原始失败）"""
    # ① 开关拨回运行前状态（MCP 下发——与 UI 状态无关；运行前读不到开关位就不动）。文件随后整份还原
    if initial_on is not None:
        try:
            mcp_text(mcp, 'brew_priority', {'on': 'true' if initial_on else 'false'})
        except Exception as e:
            print(f'RESTORE: 开关拨回失败（{e}）')
    # ② ~/.zshrc ← 运行前备份 + 逐字节核对。终端不可用时不经 UI 去删"看起来像本轮残留"的
    #    行：PATH 用户行里可能同时有用户自己的段，删整行就连用户的配置一起删了
    restored, verified = False, False
    try:
        restored, verified = restore_verified(dev, workdir, mcp)
    except Exception as e:
        print(f'RESTORE: 终端通道异常（{e}）')
    restore_ok = False
    if not restored:
        record('RESTORE', False, restore_unfinished_text() +
                                 f'（本轮可能留下：用户 PATH 行里的 brewtest 段、探针变量 {PROBE}/{PROBE2}）')
    else:
        try:
            after = brew_env(mcp)
            restore_ok = verified and after == initial
            record('RESTORE', restore_ok,
                   f'~/.zshrc 已从备份还原{"并逐字节核对一致" if verified else "，但逐字节核对未通过/读不回"}；'
                   f'state={after[0]} evalLines={after[1]} legacy={after[2]}（运行前 {initial}）')
        except Exception as e:
            record('RESTORE', False, f'~/.zshrc 已从备份还原，但终态核对失败（MCP: {e}）')
    # ③ 应用备份挪回原位 + 清临时文件（总是执行）
    try:
        cleaned = run_script(dev, workdir, UNASIDE_SCRIPT, 4.0)
    except Exception as e:
        print(f'RESTORE: 清理异常（{e}）')
        cleaned = False
    if not cleaned:
        record('RESTORE-清理', False, f'终端未到位——手工：把 *.devtest-pre-* 改回原名（去掉后缀）；'
                                       f'删除 ~/.zshrc.devbox-tmp ~/.devtest_probe.sh')
    # ④ 备份只在"已还原、逐字节核对通过、终态一致"后删除；否则留在设备上——它是用户文件的原貌
    if restore_ok:
        try:
            run_script(dev, workdir, f'rm -f {BACKUP}\n', 1.5)
        except Exception as e:
            print(f'RESTORE: 备份删除异常（{e}）')
    elif restored:
        record('RESTORE-备份', False, f'还原未能确认，备份保留在 {BACKUP}——核对后手工删除')
    # 测试期间新开的终端标签页关掉（只影响整洁，不计入结论）
    try:
        terminal.finish(dev, workdir)
    except Exception:
        pass


def main(workdir: str) -> int:
    # 默认不跑（见文件头的 ⚠）：本用例改写设备上真实的 ~/.zshrc——这个判断排在启动应用、连设备、
    # 连 MCP 之前，没开启时设备上的任何东西都不碰（全量回归 run_all.py 默认会跑到本用例）
    if MODE != '1':
        note = '默认不跑（会改写设备上真实的 ~/.zshrc，托管块里没有静态 PATH 行时还会临时安装 / 卸载夹具）。开启：DEVBOX_BREW_PRIORITY=1'
        print(f'PRE: SKIP {note}')
        return report([('PRE', 'SKIP', note)])
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note):
        results.append((aid, 'PASS' if ok else 'FAIL', note))
        print(f'{aid}: {"PASS" if ok else "FAIL"} {note}')

    def skip(note):
        results.append(('PRE', 'SKIP', note))
        print(f'PRE: SKIP {note}')
        return report(results)

    # PRE：先启动应用（托盘进程随持久化 MCP 开关拉起——刚装机时必经）
    dev.restart_app(wait=9.0, test_mode=True)
    time.sleep(2)
    dismiss_overlays(dev, workdir, 'pre')
    mcp = McpClient()
    if not mcp.connect(retries=5):
        record('PRE', False, 'MCP 未连接（应用未启动/开关关）')
        return report(results)
    bl = mcp_text(mcp, 'brew_list').strip().lower()
    if not bl:
        record('PRE', False, 'brew_list 回执为空——本体状态不明，中止（未改动任何文件）')
        return report(results)
    if 'not installed' in bl:
        return skip('HarmonyBrew 本体未装（brew_install 前置）')
    st0 = brew_env(mcp)
    if st0[0] == 'user':
        # 2.0.1 起查询不再返回这一态；真遇到了说明被测版本不对，按失败处理而不是跳过
        record('PRE', False, 'brew_priority 查询返回已废弃的 user 态（被测的应用不是 2.0.1 及以后的版本）')
        return report(results)
    initial = st0
    head = mcp_text(mcp, 'brew_priority').split('\n')[0]
    # 托管块里只有 eval 行、没有静态 PATH 行时开关位读不出（"暂无作用对象"）——不是异常态：
    # B0-清理之后装夹具垫出 PATH 行再读（见 ensure_path_line）
    initial_on = True if '已开启' in head else (False if '已关闭' in head else None)
    if initial_on is None and '暂无作用对象' not in head:
        record('PRE', False, f'开关位读不到（brew_priority 回执: {head[:60]}）——运行前状态不明，'
                             '中止（未改动任何文件）')
        return report(results)
    leftovers = [v for v in zshrc_vars(mcp) if v.startswith('DEVBOX_PROBE')]
    if leftovers:
        print(f'提示：设备上已有探针样式的变量 {leftovers}（上一轮中断的残留？）——本轮探针名 {PROBE}/{PROBE2} 不与之冲突')

    def term(script: str, wait: float = 3.0) -> bool:
        """终端执行一段脚本（落文件 → zsh 执行），异常不外抛"""
        try:
            return run_script(dev, workdir, script, wait)
        except Exception as e:
            print(f'终端通道异常（{e}）')
            return False

    def abort_pre(msg: str, aside: bool, keep_backup: bool = False) -> int:
        """备份阶段中止。aside=True：应用备份已被挪开——挪回来，并删掉本轮备份文件（keep_backup=True
        时不删：备份校验没通过、.zshrc 开头可能留着校验标记行时，备份是用户原貌的逐字节副本）。
        这条路径上不拿备份去覆盖 .zshrc（备份校验没通过时它至多开头多了一行标记）"""
        record('PRE', False, msg)
        if aside and term(UNASIDE_SCRIPT, 3.0) and not keep_backup:
            term(f'rm -f {BACKUP}\n', 1.5)
        terminal.finish(dev, workdir)
        return report(results)

    # 备份（还原用）+ 应用备份挪到一旁 + 备份逐字节校验：本用例改写真实 ~/.zshrc，
    # 没有确认可用的还原通道就不开工
    if not term(f'cp ~/.zshrc {BACKUP}\n', 2.5):
        return abort_pre('终端未到位，~/.zshrc 未备份——中止（未改动任何文件）', aside=False)
    if not term(ASIDE_SCRIPT, 3.0):
        return abort_pre(f'已备份到 {BACKUP}，但终端未到位、应用备份未挪开——中止', aside=False)
    if not backup_ok(dev, workdir, mcp):
        return abort_pre(f'备份未落盘，或校验结果读不回——中止；{backup_abort_text()}',
                         aside=True, keep_backup=not backup_file_intact())

    fixture = ''   # 本用例装上的夹具版本号（空 = 没装）；结束时必须卸掉

    def confirmed(tool: str, args: dict, before: str) -> str:
        """L4 工具：首次调用返回预览并登记待确认 → 管理通道同意 → 等任务终态"""
        preview = mcp_text(mcp, tool, args)
        if '操作 ID' not in preview:
            return f'no-confirm: {preview[:80]}'
        admin.approve(preview)
        return wait_task_done(mcp, TASK_TIMEOUT, before)

    def ensure_path_line() -> bool:
        """托管块内没有静态 PATH 行（brew_priority 查询首行"暂无作用对象"）时装夹具垫出一行——
        开关要有静态 PATH 行才挪得动 eval 行，B2/B3 才有东西可断言。返回 False = 没垫出来，调用方收工"""
        nonlocal fixture, initial_on
        head_now = mcp_text(mcp, 'brew_priority').split('\n')[0]
        if '暂无作用对象' not in head_now:
            return True
        before = mcp_text(mcp, 'get_task_progress')
        ver = ''
        try:
            avail, inst = fixture_version(mcp)
            if inst:
                # 已装却块内没有 PATH 行：不是本用例该修的状态（装着 lua 的行丢了段），不拿它当夹具
                final = f'设备上已装 {FIXTURE_LANG} {inst} 但托管块内没有它的 PATH 行'
            elif not avail:
                final = f'目录里没有 {FIXTURE_LANG} 的可装版本'
            else:
                ver = avail[0]
                mcp_text(mcp, 'install_runtime', {'lang': FIXTURE_LANG, 'ver': ver}, idempotent=False)
                final = wait_task_done(mcp, TASK_TIMEOUT, before)
        except Exception as e:
            final = f'异常: {e}'
        if 'last: done:' in final and ver != '':
            fixture = ver
        head_f = mcp_text(mcp, 'brew_priority').split('\n')[0]
        okf = fixture != '' and '暂无作用对象' not in head_f
        record('FIXTURE', okf, f'托管块内没有静态 PATH 行 → 装 {FIXTURE_LANG} 垫出 PATH 行；终态: {final[:60]}；查询: {head_f[:50]}')
        if okf:
            # 运行前读不到开关位（当时没有可作用的行）：以垫出 PATH 行后的实况为准，结束时拨回去
            initial_on = True if '已开启' in head_f else (False if '已关闭' in head_f else initial_on)
        return okf

    try:
        # B0 状态归零（上一轮残留清偿——用例幂等性）：开关归 OFF（MCP 下发）
        q = mcp_text(mcp, 'brew_priority', {'on': 'false'})
        ok0, desc0 = env_ok(mcp, 'managed-before')
        record('B0', ok0, f'开关归零（MCP 下发）→ {desc0}；回执: {q[:60]}')
        if not ok0:
            return report(results)

        # B0-ON 块里没有静态 PATH 行时（设备上没装工具）经 MCP 开启：必须如实回报"暂无作用对象"、
        #    不报"未完成"、注册态不变。这个形态只在装夹具之前出现（卸载会把全局 bin 段留在块里，
        #    B8 多半回不到它），所以单独在这里验；块里有静态 PATH 行时本步不适用
        if switch_on(mcp) is None:
            r0on = mcp_text(mcp, 'brew_priority', {'on': 'true'})
            ok0n, desc0n = env_ok(mcp, 'managed-before')
            r0off = mcp_text(mcp, 'brew_priority', {'on': 'false'})
            record('B0-ON', ok0n and '已开启' in r0on and '暂无作用对象' in r0on and '未完成' not in r0on
                   and '暂无作用对象' in r0off,
                   f'块内无静态 PATH 行时经 MCP 开启: {r0on[:56]}；→ {desc0n}；关闭回执: {r0off[:30]}')
        else:
            record('B0-ON', True, '块内有静态 PATH 行（设备上装着工具）——"暂无作用对象"形态本步不适用')

        # B0-清理：上一轮可能遗留的用户 PATH 目录（brewtest / brewm）——有则逐个移除并保存。
        # 环境页的 ✕ 只移除那一个目录，同一行里用户自己的其他目录不受影响
        cl_open = open_env_page(dev, workdir, 'b0cl')
        cl_t = remove_path_dirs(dev, workdir, 'b0cl', 'brewtest') if cl_open else -1
        cl_m = remove_path_dirs(dev, workdir, 'b0cl', 'brewm') if cl_open else -1
        cl_n = max(cl_t, 0) + max(cl_m, 0)
        cl_sv = save_env(dev, workdir, 'b0cl_sv') if cl_open else False
        cl_txt = text_in_zshrc(dev, workdir, mcp, 'b0cl', {'T': 'brewtest', 'M': 'brewm'}) if cl_open else {}
        cl_clean = cl_open and cl_t >= 0 and cl_m >= 0 and cl_sv
        # 删完没有自己的目录也是干净的：设备上的工具全卸了时托管块里只有 eval 行
        ok0c, desc0c = env_ok(mcp, 'managed-before')
        record('B0-清理', cl_clean and cl_txt.get('T') is False and cl_txt.get('M') is False and ok0c,
               f"残留目录本次移除 {cl_n} 个；~/.zshrc 里无 brewtest / brewm={cl_txt}；没有未保存的修改={cl_clean}；归零后 {desc0c}")
        if not ok0c:
            return report(results)
        # 夹具：残留目录删掉之后（或设备上的工具本就全卸了）托管块里可能只剩 eval 行——垫出一行
        if not ensure_path_line():
            return report(results)

        # B1 开关行就位 + 默认副标题
        cy = brew_page_switch(dev, workdir)
        root = dump.fresh_dump(workdir, 'b1_sub')
        subs = [a['text'].strip() for a in dump.texts(root)
                if a['text'].strip() == SUBTITLE_DEFAULT]
        record('B1', cy is not None and SUBTITLE_DEFAULT in subs,
               f"'PATH 优先' 行 y={cy}；副标题={subs or '未找到'}")

        # B2 UI 开启 → MCP 真值
        ok2, n2, desc2 = toggle_and_verify(dev, workdir, mcp, 'managed-after', 'b2on')
        q2 = mcp_text(mcp, 'brew_priority')
        record('B2', ok2 and '已开启' in q2 and 'PATH 行之后' in q2,
               f'开启 → {desc2}（{n2} 次点击落地）；查询: {q2.splitlines()[0] if q2 else "?"}')

        # B3 UI 关闭恢复
        ok3, n3, desc3 = toggle_and_verify(dev, workdir, mcp, 'managed-before', 'b3off')
        q3 = mcp_text(mcp, 'brew_priority')
        record('B3', ok3 and '已关闭' in q3 and 'PATH 行之前' in q3,
               f'关闭 → {desc3}（{n3} 次点击，往返恢复）')

        # B3b MCP 切换（托盘进程静态位独立水化——不水化会把 eval 行写回错误一侧）：
        #     "开"在这里下发，"关"并入下面的 B3c-对账（页面快照取自开启后的文件）
        r_on = mcp_text(mcp, 'brew_priority', {'on': 'true'})
        ok3b1, desc3b1 = env_ok(mcp, 'managed-after')

        # B3c-对账：环境页打开后 ~/.zshrc 被托盘进程改写（MCP 开关）→ 页面保存必须被落盘前对账拦下：
        # 不整文件覆盖写（否则 MCP 刚写入的开关位被页面的旧快照冲掉），未保存的修改保留。
        # 对账提示是约 2 秒即逝的 toast，是"保存确实被受理并被拦下"的唯一证据（点击被吞时同样
        # "没弹窗 + 修改还在"），所以判据必须包含它；文件实况另行核对
        # （上一步停在 brew 页，这里进环境页取到的快照 = 开启后的文件）
        st_add = open_env_page(dev, workdir, 'b3cs') and add_path_dir(dev, workdir, 'b3cs', '$HOME/brewm')
        st_d0 = st_add and env_dirty(workdir, 'b3cs_d0')
        r_off = mcp_text(mcp, 'brew_priority', {'on': 'false'})
        toast_st = until_text(dev, workdir, 'b3cs_ms', lambda t: file_row_button(dev, workdir, t, '保存', settle=0.2), TOAST_RECONCILE)
        kept = env_dirty(workdir, 'b3cs_kept')
        no_dlg = not guard_shown(workdir, 'b3cs_cf')
        st_ok, st_desc = env_ok(mcp, 'managed-before')
        ok3b2, desc3b2 = st_ok, st_desc
        st_txt = text_in_zshrc(dev, workdir, mcp, 'b3cs', {'M': '$HOME/brewm'})
        record('B3b', ok3b1 and ok3b2 and '已重写' in r_on and '已重写' in r_off,
               f'MCP 开→{desc3b1}；MCP 关→{desc3b2}')
        record('B3c-对账', st_d0 and toast_st and no_dlg and kept and st_ok and st_txt.get('M') is False,
               f'添加目录后有未保存的修改={st_d0}；磁盘被改后保存被拦：对账 toast={toast_st}；没有弹别的确认={no_dlg}；'
               f'未保存的修改保留={kept}；MCP 写入的开关位未被冲掉={st_ok}（{st_desc}）；目录没有写进文件={st_txt.get("M") is False}')
        undo_env(dev, workdir, 'b3cs_undo')

        # B3c 位置：Homebrew 优先关闭时，自己的目录可以排到 Homebrew 前面。新目录先排在最后
        #      （托管块之前那一行），上移一次跨过 Homebrew 和 DevBox 工具目录，落到托管块之后
        c_open = reload_env_page(dev, workdir, 'b3c')
        c_add = c_open and add_path_dir(dev, workdir, 'b3c', '$HOME/brewm')
        c_last = c_add and user_dir_rows(dump.fresh_dump(workdir, 'b3c_rows')) == ['$HOME/brewm']
        c_up = c_last and move_entry_until(dev, workdir, 'b3c_up', '$HOME/brewm', '↑',
                                           lambda root: brew_row_above(root, '$HOME/brewm') is True)
        c_above = brew_row_above(dump.fresh_dump(workdir, 'b3c_ab'), '$HOME/brewm')
        c_sv = c_up and save_env(dev, workdir, 'b3c_sv')
        c_pos = path_pos_probes(dev, workdir, mcp, 'b3c', {'M': BM_LINE})
        ok3c, desc3c = env_ok(mcp, 'managed-before')
        record('B3c-位置', c_last and c_sv and c_above is True and c_pos.get('M') == 'above' and ok3c,
               f'新目录先排在最后={c_last}；上移后排在 Homebrew 之前={c_above}；保存落盘={c_sv}；'
               f'文件里这一行在托管块之后={c_pos}；注册态不变={ok3c}（{desc3c}）')

        # B4 开启后保留原排法：环境页的开关开启时，先把排在 Homebrew 之前的目录改为排在它后面
        #    （记为未保存的修改）。撤销 = 放弃这次调整、按磁盘内容重新加载：用户的那一行原样留在
        #    托管块之后（仍排在 Homebrew 之前，页面标出来），托管块已按开关改写
        # （上一步的文件探针改过 ~/.zshrc 开头 → 先让页面重读，否则切换开关后的保存会被对账拦下）
        r4 = reload_env_page(dev, workdir, 'b4r')
        ok4on, n4on, desc4on, t4 = toggle_env_switch(dev, workdir, 'b4', 'managed-after', mcp) if r4 else (False, 0, '环境页未到位', False)
        d4 = env_dirty(workdir, 'b4_d')
        u4 = undo_env(dev, workdir, 'b4_undo')
        root4 = dump.fresh_dump(workdir, 'b4_keep')
        k4 = u4 and brew_row_above(root4, '$HOME/brewm') is True
        b4 = find_containing_in(root4, VIOL_BANNER, DETAIL) is not None
        p4 = path_pos_probes(dev, workdir, mcp, 'b4', {'M': BM_LINE})
        ok4e, desc4e = env_ok(mcp, 'managed-after')
        record('B4', ok4on and t4 and d4 and k4 and b4 and p4.get('M') == 'above' and ok4e,
               f'环境页开关开启 → {desc4on}（{n4on} 次点击）；开启时"已开启 brew 优先"和"已改为排在它后面，保存后生效"'
               f'两句都在屏幕上={t4}；'
               f'这一步先记为未保存的修改={d4}；撤销后目录仍排在 Homebrew 之前={k4}、页面标出={b4}；'
               f'文件里仍在托管块之后={p4}；注册态={ok4e}（{desc4e}）')

        # B5 一键调整：「移到 brew 之后」把排在它之前的目录改为排在它后面，保存后落盘
        b5_open = reload_env_page(dev, workdir, 'b5')
        b5_click = b5_open and until_text(dev, workdir, 'b5_fx',
                                          lambda t: click_button(dev, workdir, t, '移到 brew 之后', DETAIL, settle=0.2), TOAST_FIX)
        b5_d = env_dirty(workdir, 'b5_d')
        b5_sv = save_env(dev, workdir, 'b5_sv')
        p5 = path_pos_probes(dev, workdir, mcp, 'b5', {'M': BM_LINE})
        b5_banner = find_containing_in(dump.fresh_dump(workdir, 'b5_after'), VIOL_BANNER, DETAIL) is not None
        ok5e, desc5e = env_ok(mcp, 'managed-after')
        record('B5', b5_click and b5_d and b5_sv and p5.get('M') == 'below' and not b5_banner and ok5e,
               f'点「移到 brew 之后」有提示={b5_click}；先记为未保存的修改={b5_d}；保存={b5_sv}；'
               f'文件里这一行改到托管块之前={p5}；页面不再标出={not b5_banner}；注册态={ok5e}（{desc5e}）')

        # B5b 跨过 Homebrew 调整顺序（Homebrew 优先关闭）：新目录先排在最后（与 brewm 同在托管块之前的
        #     那一行），上移一次与同一行里的 brewm 互换，再上移跨过 Homebrew 和 DevBox 工具目录，落到托管块
        #     之后——PATH 被拆到 eval 行两侧：brewtest 排在 Homebrew 之前、brewm 排在之后
        mcp_text(mcp, 'brew_priority', {'on': 'false'})
        ok5o, desc5o = env_ok(mcp, 'managed-before')
        b_open = reload_env_page(dev, workdir, 'b5b')
        b_add = b_open and add_path_dir(dev, workdir, 'b5b', '$HOME/brewtest')
        r0 = user_dir_rows(dump.fresh_dump(workdir, 'b5b_r0')) if b_add else None
        b_up1 = r0 == ['$HOME/brewm', '$HOME/brewtest'] and move_entry_until(
            dev, workdir, 'b5b_u1', '$HOME/brewtest', '↑',
            lambda root: user_dir_rows(root) == ['$HOME/brewtest', '$HOME/brewm'] and brew_row_above(root, '$HOME/brewtest') is False)
        r1 = user_dir_rows(dump.fresh_dump(workdir, 'b5b_r1')) if b_up1 else None
        b_up2 = b_up1 and move_entry_until(
            dev, workdir, 'b5b_u2', '$HOME/brewtest', '↑',
            lambda root: brew_row_above(root, '$HOME/brewtest') is True)
        b_ba = brew_row_above(dump.fresh_dump(workdir, 'b5b_ba'), '$HOME/brewtest')
        b_bb = brew_row_above(dump.fresh_dump(workdir, 'b5b_bb'), '$HOME/brewm')
        b_sv = b_up2 and save_env(dev, workdir, 'b5b_sv')
        p5b = path_pos_probes(dev, workdir, mcp, 'b5b', {'T': BT_LINE, 'M': BM_LINE})
        ok5be, desc5be = env_ok(mcp, 'managed-before')
        record('B5b', r0 == ['$HOME/brewm', '$HOME/brewtest'] and r1 == ['$HOME/brewtest', '$HOME/brewm'] and
               b_ba is True and b_bb is False and b_sv and
               p5b.get('T') == 'above' and p5b.get('M') == 'below' and ok5be,
               f'新目录排在最后={r0}；上移一次与 brewm 互换={r1}；再上移跨过固定条目后 brewtest 在 Homebrew 之前={b_ba}、'
               f'brewm 在之后={b_bb}；保存={b_sv}；'
               f'文件里两行的位置={p5b}；注册态={ok5be}（{desc5be}）')

        # B5b' Homebrew 优先开启时，排在最前面的目录不能再往前：上移到头有说明，不产生修改
        mcp_text(mcp, 'brew_priority', {'on': 'true'})
        b_open2 = reload_env_page(dev, workdir, 'b5c')
        # 目录正排在 Homebrew 之前（开关刚打开、还没保存调整）时，提示说的是「请用「移到 brew 之后」调整」；
        # 它已经排在 Homebrew 之后、再往上要跨过 Homebrew 时才是「Homebrew 优先已开启…」
        t_up = b_open2 and until_text(dev, workdir, 'b5c_up',
                                      lambda t: path_row_action(dev, workdir, t, '$HOME/brewtest', '↑', settle=0.2),
                                      (TOAST_LIMIT, '请用「移到 brew 之后」调整'))
        b_still = brew_row_above(dump.fresh_dump(workdir, 'b5c_still'), '$HOME/brewtest') is True
        d5q = env_dirty(workdir, 'b5c_d')
        record("B5b'", t_up and b_still and not d5q,
               f'开启后再上移：提示"Homebrew 优先已开启…"={t_up}；目录仍在原位={b_still}；没有产生修改={not d5q}')

        # B5c 无关保存不动 PATH：只新增 / 删除别的变量，PATH 的两行必须原样
        #     （保存不得把合并模拟值写回用户行——否则 $PATH 被单引号冻结）
        mcp_text(mcp, 'brew_priority', {'on': 'false'})
        p_before = path_pos_probes(dev, workdir, mcp, 'b5c0', {'T': BT_LINE, 'M': BM_LINE})
        v_open = reload_env_page(dev, workdir, 'b5c')
        a5 = v_open and add_variable(dev, workdir, 'b5c', PROBE, 'x1')
        a5s = a5 and save_env(dev, workdir, 'b5c_sv')
        # 判定表达式整体放在单引号里，值两边的引号用 . 匹配（DevBox 写入的纯文本值带单引号）；
        # 判定表达式里不能带单引号：带上去之后引号配错，文件里有这一行也读回"没有"
        g5 = zshrc_probes(dev, workdir, mcp, 'b5c1', {'P': f"grep -q '^export {PROBE}=.x1.$' ~/.zshrc"})
        t5 = {'P': bool(g5 and 'P' in g5[0])} if g5 else {'P': None}
        p_after = path_pos_probes(dev, workdir, mcp, 'b5c2', {'T': BT_LINE, 'M': BM_LINE})
        ok5c = a5s and t5.get('P') is True and p_after == p_before and p_before.get('T') == 'above'
        record('B5c', ok5c, f"新增 {PROBE} 并保存：文件里有它={t5.get('P') is True}；PATH 两行的位置不变={p_after == p_before} {p_after}")

        # B5d 无改动确认不算修改：打开编辑弹窗、什么都不改直接「保存」→ 页面不进入未保存态
        #     （否则会标已修改 → 再点保存把同名多行合并重排：用户没改任何东西文件却被重写）
        d_open = reload_env_page(dev, workdir, 'b5d')
        before_d = open_edit_dialog(dev, workdir, 'b5d', PROBE) if d_open else {}
        d_clicked = bool(before_d) and dialog_click(dev, workdir, 'b5d_ds', before_d, '保存')
        closed = find_exact_in(dump.fresh_dump(workdir, 'b5d_after'), f'编辑 {PROBE}', (480, 380, 3120, 2000)) is None
        dirty5d = env_dirty(workdir, 'b5d_dirty')
        record('B5d', d_clicked and closed and not dirty5d,
               f'无改动直接确认：弹窗已关={closed}；{"出现（被误标修改）" if dirty5d else "未出现（未标修改）"}未保存标记')

        # B5e 改名撞名拒绝：把一个变量改名成另一个已存在的变量 → 弹窗内报「变量名已存在」、弹窗不关；
        #     关掉后页面没有未保存修改（若放行 → 保存时两个条目都算已修改，没动过的也被改写）
        a5e = reload_env_page(dev, workdir, 'b5e0') and add_variable(dev, workdir, 'b5e0', PROBE2, 'y2')
        a5es = a5e and save_env(dev, workdir, 'b5e0sv')
        before_e = open_edit_dialog(dev, workdir, 'b5e', PROBE) if a5es else {}
        if before_e:
            type_into(dev, dialog_inputs(dump.fresh_dump(workdir, 'b5e_dlg'))[0], PROBE2)
            dialog_click(dev, workdir, 'b5e_ds', before_e, '保存')
        ts5e = has_text_containing(dump.fresh_dump(workdir, 'b5e_err'), '变量名已存在')
        still = find_exact_in(dump.fresh_dump(workdir, 'b5e_err2'), f'编辑 {PROBE}', (480, 380, 3120, 2000)) is not None
        cancelled = dialog_click(dev, workdir, 'b5e_cx', before_e, '取消') if before_e else False
        dirty5e = env_dirty(workdir, 'b5e_after')
        record('B5e', a5es and ts5e and still and cancelled and not dirty5e,
               f'撞名报错={ts5e}；弹窗仍打开={still}；取消后{"出现" if dirty5e else "未出现"}未保存标记；取消点到={cancelled}')

        # B5f 未保存守卫：有未保存修改时点「刷新」先弹确认——「继续编辑」保留修改，「放弃修改」才重载
        #     （否则刷新 / 切换文件会静默丢弃修改）
        guard = kept_after = dropped = False
        f_dirty = reload_env_page(dev, workdir, 'b5f') and make_dirty(dev, workdir, 'b5f')
        if f_dirty:
            guard = until_text(dev, workdir, 'b5f', lambda t: click_button(dev, workdir, t, '刷新', TOOLBAR, settle=0.3), GUARD_TITLE)
            if guard and click_button(dev, workdir, 'b5f_stay', '继续编辑', CONFIRM_REGION, settle=1.5):
                kept_after = env_dirty(workdir, 'b5f_kept')
                dropped = kept_after and until_text(dev, workdir, 'b5f2', lambda t: click_button(dev, workdir, t, '刷新', TOOLBAR, settle=0.3), GUARD_TITLE) and \
                    click_button(dev, workdir, 'b5f_drop', '放弃修改', CONFIRM_REGION, settle=2.0) and \
                    not env_dirty(workdir, 'b5f_dropped')
        record('B5f', guard and kept_after and dropped,
               f'有修改点刷新弹确认={guard}；继续编辑后修改仍在={kept_after}；放弃修改后已清={dropped}')

        # B5g 侧栏切页守卫：环境页由 Index 的 if/else 链托管，切页即销毁——有未保存修改时
        #     点侧栏其他页面要先弹确认：「继续编辑」留在本页且修改仍在；「放弃修改」才切走
        #     （否则切页会直接丢修改，页面内的刷新 / 切换文件守卫拦不到侧栏导航）
        guard_g = stayed = left = clean_back = False
        g_dirty = reload_env_page(dev, workdir, 'b5g') and make_dirty(dev, workdir, 'b5g')
        if g_dirty:
            guard_g = until_text(dev, workdir, 'b5g', lambda t: click_button(dev, workdir, t, 'HarmonyBrew', SIDEBAR, settle=0.3), GUARD_TITLE)
            if guard_g and click_button(dev, workdir, 'b5g_stay', '继续编辑', CONFIRM_REGION, settle=1.5):
                root_stay = dump.fresh_dump(workdir, 'b5g_stayroot')
                # 仍在环境页（页面标记齐全）且修改还在
                stayed = page_reached(root_stay, ENV_PAGE) and env_dirty(workdir, 'b5g_stay2')
                if stayed:
                    left = until_text(dev, workdir, 'b5g2', lambda t: click_button(dev, workdir, t, 'HarmonyBrew', SIDEBAR, settle=0.3), GUARD_TITLE) and \
                        click_button(dev, workdir, 'b5g_drop', '放弃修改', CONFIRM_REGION, settle=3.0) and \
                        page_reached(dump.fresh_dump(workdir, 'b5g_left'), 'PATH 优先')
                    if left and open_env_page(dev, workdir, 'b5g_back'):
                        clean_back = not env_dirty(workdir, 'b5g_clean')
        record('B5g', guard_g and stayed and left and clean_back,
               f'有修改点侧栏先弹确认={guard_g}；继续编辑后留在本页且修改仍在={stayed}；'
               f'放弃修改后切到 brew 页={left}；回到环境页无未保存={clean_back}')

        # B5h 同步守卫：有未保存修改时点「同步」直接提示、不弹同步弹窗（同步的是文件内容；
        #     不拦下的话，要先选完源和目标才被告知不行，等于白填一遍表单）
        toast_h = no_dlg_h = kept_h = undone_h = False
        h_dirty = reload_env_page(dev, workdir, 'b5h') and make_dirty(dev, workdir, 'b5h')
        if h_dirty:
            # 提示 toast 是"同步被守卫拦下"的唯一证据（点击被吞时同样"没弹窗 + 修改还在"）
            toast_h = until_text(dev, workdir, 'b5h', lambda t: click_button(dev, workdir, t, '同步', TOOLBAR, settle=0.2), GUARD_TOAST)
            no_dlg_h = find_exact_in(dump.fresh_dump(workdir, 'b5h_dlg'), '同步环境变量', (480, 380, 3120, 2000)) is None
            kept_h = env_dirty(workdir, 'b5h_kept')
            # 撤销，给后续用例留干净态
            undone_h = undo_env(dev, workdir, 'b5h_undo')
        record('B5h', toast_h and no_dlg_h and kept_h and undone_h,
               f'有修改点同步提示 toast={toast_h}；不弹同步弹窗={no_dlg_h}；修改仍在={kept_h}；撤销后干净={undone_h}')

        # B6 清理：删除两个探针变量和两个测试目录 → 保存 → 文件里都没有了，页面没有未保存的修改
        b6_open = reload_env_page(dev, workdir, 'b6')
        b6_p = b6_open and delete_variable(dev, workdir, 'b6_p', PROBE)
        b6_q = b6_open and delete_variable(dev, workdir, 'b6_q', PROBE2)
        b6_sp = b6_open and show_path(dev, workdir, 'b6_sp')
        b6_t = remove_path_dirs(dev, workdir, 'b6_t', 'brewtest') if b6_sp else -1
        b6_m = remove_path_dirs(dev, workdir, 'b6_m', 'brewm') if b6_sp else -1
        b6_sv = save_env(dev, workdir, 'b6_sv')
        b6_txt = text_in_zshrc(dev, workdir, mcp, 'b6', {'T': 'brewtest', 'M': 'brewm', 'P': f'export {PROBE}=', 'Q': f'export {PROBE2}='})
        ok6e, desc6e = env_ok(mcp, 'managed-before')
        record('B6', b6_p and b6_q and b6_t == 1 and b6_m == 1 and b6_sv and
               all(v is False for v in b6_txt.values()) and ok6e,
               f"删除探针变量={b6_p and b6_q}；移除测试目录={b6_t}+{b6_m}；保存={b6_sv}；"
               f"文件里都不再出现={b6_txt}；{desc6e}")

        # B7 收尾：开关切回默认关
        ok7, n7, desc7 = toggle_and_verify(dev, workdir, mcp, 'managed-before', 'b7off')
        record('B7', ok7, f'收尾恢复默认关 → {desc7}（{n7} 次点击）')

        # B8 卸掉夹具后的回执，按块里的实况断言。夹具的 PATH 行里带着全局 bin 段，卸载按设计
        #    只摘本工具的目录段：块里通常还剩一条静态 PATH 行（开关位读得出）——此时 MCP 开 / 关
        #    照常重写块、注册态随之切换；只有块里真的只剩 eval 行（开关位读不出）时才该回报
        #    "暂无作用对象"。两种形态下都不能报"未完成"（没有静态
        #    PATH 行时 on=true 不能被报成未完成）。断言不能写死"只剩 eval 行"：块里还剩静态 PATH 行时
        #    回的是正常的"已重写"，写死了会把它判成失败
        if fixture:
            before = mcp_text(mcp, 'get_task_progress')
            final = confirmed('uninstall_runtime', {'lang': FIXTURE_LANG, 'ver': fixture}, before)
            if 'last: done:' in final:
                fixture = ''      # 已卸掉：finally 不必再管
            only_eval = switch_on(mcp) is None
            r8on = r8off = '(未执行)'
            try:
                r8on = mcp_text(mcp, 'brew_priority', {'on': 'true'})
                st8on = brew_env(mcp)[0]
                r8off = mcp_text(mcp, 'brew_priority', {'on': 'false'})
            except Exception as e:
                st8on = '?'
                r8off = f'异常: {e}'
            q8 = mcp_text(mcp, 'brew_priority').split('\n')[0]
            ok8b, desc8b = env_ok(mcp, 'managed-before')
            done8 = 'last: done:' in final and ok8b and '未完成' not in r8on and '未完成' not in r8off
            if only_eval:
                ok8 = done8 and '暂无作用对象' in r8on and '暂无作用对象' in r8off and '暂无作用对象' in q8
                form8 = '块里只剩 eval 行 → 开 / 关 / 查询都应回报"暂无作用对象"'
            else:
                ok8 = (done8 and '已开启' in r8on and st8on == 'managed-after'
                       and '暂无作用对象' not in r8on and '暂无作用对象' not in r8off)
                form8 = '块里还剩静态 PATH 行（全局 bin 段按设计保留）→ 开 / 关照常重写块'
            record('B8', ok8,
                   f'卸掉夹具: {final[:40]}；{form8}；开启回执: {r8on[:44]}（state={st8on}）；'
                   f'关闭回执: {r8off[:40]}；→ {desc8b}')

    except Exception as e:
        # 用例自身出错（驱动 / 断言代码抛异常）：记一条带调用栈尾部的 FAIL，报告照常落盘——
        # 否则异常直接冒出去，连一份报告都不留，只能从控制台日志倒查
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        restore(dev, workdir, mcp, record, initial_on, initial)
        if fixture:
            # 中途失败、夹具还装着：卸掉（.zshrc 已整份还原，这里只清运行时目录与命令链接）
            try:
                final = confirmed('uninstall_runtime', {'lang': FIXTURE_LANG, 'ver': fixture},
                                  mcp_text(mcp, 'get_task_progress'))
                record('FIXTURE-清理', 'last: done:' in final, f'收尾卸掉夹具 {FIXTURE_LANG} {fixture}: {final[:60]}')
            except Exception as e:
                record('FIXTURE-清理', False,
                       f'夹具 {FIXTURE_LANG} {fixture} 未卸掉（{e}）——手工：应用语言环境页卸载 {FIXTURE_LANG}')

    return report(results)


# 报告文件名的前缀和标题。case_path_order 复用这里的 report，把前缀换成自己的名字——
# 不换前缀的话两个用例的报告都叫 case_brew_priority_<时刻>.md，从文件名分不清是哪个用例的
REPORT_PREFIX = 'case_brew_priority'
REPORT_TITLE = 'brew PATH 优先用例'


def report(results) -> int:
    ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
    rp = f'{ROOT}/reports/{REPORT_PREFIX}_{ts}.md'
    os.makedirs(f'{ROOT}/reports', exist_ok=True)
    with open(rp, 'w', encoding='utf-8') as f:
        f.write(f'# {REPORT_TITLE} {ts}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
        for aid, st, note in results:
            f.write(f'| {aid} | {st} | {note} |\n')
    fails = sum(1 for _, st, _ in results if st == 'FAIL')
    skips = sum(1 for _, st, _ in results if st == 'SKIP')
    print(f'\n报告: {rp}\nPASS {len(results)-fails-skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
    return fails


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
