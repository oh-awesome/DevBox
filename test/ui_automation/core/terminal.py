"""
terminal.py —— HiShell 终端输入层

为什么需要：~/.zshrc 在 FUSE 用户卷（/storage/Users/currentUser），hdc shell 看不到
该卷——给 .zshrc 铺夹具、备份、还原只能经真实终端敲命令。

要点：
- inputText 的文本必须整体单引号包住：设备侧 shell 按空格切参，不包引号只送达第一个词
- inputText 返回 ≠ 字符已送达 PTY：须按字符数等待后再发回车（否则回车先到，
  命令文本落到下一行）
- inputText 会丢弃双引号：含 " 的内容（官方 eval 行）走 base64 落盘
- 任务栏终端图标是切换键：终端已在前台时再点会最小化它——点之前必须确认不在前台
- 前台判定走 dumpLayout 顶层窗口序（= Z 序）：首窗口是终端（bundleName
  com.huawei.hmos.hishell）即在前台；DevBox 全屏在前时终端窗口根本不出现在 dump 里
- 终端 shell 是 zsh；$ ' ~ | > # 可原样键入（$ 由终端 zsh 展开）
- 从 Git Bash 传含 ~ 或 $ 的参数要单引号包住（否则 ~ 被展开成 C:/Users/rs）

补充要点：
- **把终端调到前台首选 `aa start -b <包名> -a <能力名>`**（已在运行 = 切到前台），不依赖
  任务栏：DevBox 测试模式最大化时铺满整屏，任务栏不显示、布局 dump 里也没有它。退而
  其次才点任务栏图标，且图标坐标**按包名从布局 dump 实时取**——任务栏随固定/运行中的
  应用变化整体平移，写死的坐标会落到别的图标上（例如应用市场），每次"夺焦"就变成在点别的应用。
- **恢复出来的标签页里的 shell 可能已退出**（终端被关过再打开：标签页还在，内容停在
  `[Process completed]`，敲命令没有反应）。首次使用时新开一个标签页拿干净的登录 zsh，
  用完关掉；不依赖任何既有标签页。窗口位置/大小同样会变，输入落点按窗口边界算。
- 夺焦失败时**不强停 DevBox**：托盘进程（MCP 服务）与主进程同属一个包，`aa force-stop`
  会把 MCP 一起杀掉——依赖 MCP 真值的用例等于自毁。失败就如实返回 False，由调用方在
  改动任何文件之前中止。

本层只负责"把命令送进终端"，不读回输出——断言一律走 MCP 真值（get_env_info）。
"""

import base64
import sys
import time
import os
import re

_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if _ROOT not in sys.path:
    sys.path.insert(0, _ROOT)
from core.device import Device, _sh, PKG  # noqa: E402
from core import dump  # noqa: E402

TERM_BUNDLE = 'com.huawei.hmos.hishell'   # HiShell 终端的包名（任务栏图标 / 顶层窗口都按它认）
TERM_ABILITY = 'EntryAbility'              # 终端主入口（aa start 拉起 / 切到前台用）
Q = chr(39)
TYPE_RATE = 150.0          # 字符/秒：inputText 返回后按此补等再回车。inputText
                           # 调用本身约 5 秒、与长度无关（200 / 600 / 1200 字符都是），调用返回后只等
                           # 0.3 秒就回车，300 / 800 / 1600 字符的命令都完整送达（按字节数读回核对）。
                           # 按 12 字符/秒补等的话，一条 1600 字符的探针脚本要白等两分多钟

# 本进程新开的测试标签页在标签栏里的序号（None = 还没开）
_TAB = {'index': None}


def _b(a: dict) -> tuple | None:
    m = re.findall(r'-?\d+', str(a.get('bounds', '')))
    return (int(m[0]), int(m[1]), int(m[2]), int(m[3])) if len(m) == 4 else None


def _center(b: tuple) -> tuple:
    return (b[0] + b[2]) // 2, (b[1] + b[3]) // 2


def _top_window(workdir: str) -> dict | None:
    """布局 dump 的首个顶层窗口（= Z 序顶）；dump 失败返回 None"""
    try:
        root = dump.fresh_dump(workdir, '_term_probe')
    except Exception:
        return None
    kids = root.get('children', []) or []
    return kids[0] if kids else None


def in_front(workdir: str) -> bool:
    """终端是否在前台（dump 首窗口 = Z 序顶：包名是终端，或其文本含「终端/HiShell」）"""
    win = _top_window(workdir)
    if win is None:
        return False
    if (win.get('attributes', {}) or {}).get('bundleName') == TERM_BUNDLE:
        return True
    texts = [t.get('text', '') for t in dump.texts(win)]
    return any(t in ('终端', 'HiShell') for t in texts)


def dock_icon(workdir: str) -> tuple | None:
    """任务栏终端图标的中心坐标。任务栏图标在布局里是 key 形如
    ResidentLayoutForPC_AppItem_<包名><能力名>… 的 ListItem，按包名实时取——坐标不写死。
    终端没固定到任务栏 / dump 失败时返回 None"""
    try:
        root = dump.fresh_dump(workdir, '_dock_probe')
    except Exception:
        return None
    hits: list[tuple] = []

    def walk(n: dict) -> None:
        a = n.get('attributes', {}) or {}
        if a.get('type') == 'ListItem' and TERM_BUNDLE in str(a.get('key', '')) \
                and str(a.get('key', '')).startswith('ResidentLayoutForPC_AppItem_'):
            b = _b(a)
            if b:
                hits.append(_center(b))
        for c in n.get('children', []) or []:
            walk(c)

    walk(root)
    return hits[0] if hits else None


def tab_bar(workdir: str) -> dict | None:
    """终端标签栏几何：{'new_tab': (x, y), 'close': [(x, y), ...]}（close 按标签顺序）。
    标签栏 = 这样一个 List：直接子节点都是 ListItem、每个 ListItem 里恰有一个 Button
    （关闭按钮）；「新建标签」= 同一父 Row 里紧随该 List 之后的第一个可点击 Button。
    终端不在前台或结构对不上时返回 None"""
    win = _top_window(workdir)
    if win is None or (win.get('attributes', {}) or {}).get('bundleName') != TERM_BUNDLE:
        return None
    win_b = _b(win.get('attributes', {}) or {})
    found: list[dict] = []

    def walk(n: dict) -> None:
        a = n.get('attributes', {}) or {}
        kids = n.get('children', []) or []
        lb = _b(a)
        # 标签栏在窗口顶部（紧贴标题栏下方）；页面深处的列表即使结构相同也不算
        if a.get('type') == 'List' and kids and lb is not None and win_b is not None \
                and 0 <= lb[1] - win_b[1] <= 260:
            items = [k for k in kids if (k.get('attributes', {}) or {}).get('type') == 'ListItem']
            closes: list[tuple] = []
            for it in items:
                btns: list[tuple] = []

                def collect(m: dict) -> None:
                    ma = m.get('attributes', {}) or {}
                    if ma.get('type') == 'Button':
                        b = _b(ma)
                        if b:
                            btns.append(_center(b))
                    for c in m.get('children', []) or []:
                        collect(c)

                collect(it)
                if len(btns) != 1:
                    break
                closes.append(btns[0])
            if len(items) == len(kids) and len(items) >= 1 and len(closes) == len(items):
                found.append({'node': n, 'close': closes})
        for c in kids:
            walk(c)

    walk(win)
    if not found:
        return None
    tab_list = found[0]
    # 「新建标签」按钮：标签 List 可能还包着一层容器（如 Column → List），
    # 所以沿祖先链向上，在每一层里找排在标签区之后、与标签行纵向重叠的可点击 Button
    # （纵向重叠排除标题栏右侧的窗口按钮）
    new_tab = None
    lb = _b(tab_list['node'].get('attributes', {}))
    trail: list[dict] = []

    def ancestors(n: dict) -> bool:
        if n is tab_list['node']:
            return True
        for c in n.get('children', []) or []:
            trail.append(n)
            if ancestors(c):
                return True
            trail.pop()
        return False

    if lb is not None and ancestors(win):
        cur = tab_list['node']
        for parent in reversed(trail):
            sibs = parent.get('children', []) or []
            at = next((i for i, c in enumerate(sibs) if c is cur), len(sibs))
            for c in sibs[at + 1:]:
                ca = c.get('attributes', {}) or {}
                cb = _b(ca)
                if cb is None:
                    continue
                if cb[0] < lb[2] - 2 or cb[3] <= lb[1] or cb[1] >= lb[3]:
                    continue
                if ca.get('type') == 'Button' and ca.get('clickable') == 'true':
                    new_tab = _center(cb)
                    break
            if new_tab is not None:
                break
            cur = parent
    if new_tab is None:
        return None
    return {'new_tab': new_tab, 'close': tab_list['close']}


def open_tab(dev: Device, workdir: str) -> bool:
    """新开一个标签页（干净的登录 zsh）并记下它的序号。返回标签数是否 +1"""
    geo = tab_bar(workdir)
    if geo is None:
        return False
    before = len(geo['close'])
    dev.click(*geo['new_tab'], settle=3.0)
    geo2 = tab_bar(workdir)
    if geo2 is None or len(geo2['close']) != before + 1:
        return False
    _TAB['index'] = before
    body = body_point(workdir)
    if body is not None:
        dev.click(*body, settle=1.0)
    return True


def body_point(workdir: str) -> tuple | None:
    """终端窗口内的输入落点（窗口下半部分的中间）——窗口位置/大小会变，不写死"""
    win = _top_window(workdir)
    if win is None:
        return None
    b = _b(win.get('attributes', {}) or {})
    if b is None or b[2] <= b[0] or b[3] <= b[1]:
        return None
    return (b[0] + b[2]) // 2, b[1] + (b[3] - b[1]) * 3 // 5


def close_tab(dev: Device, workdir: str) -> bool:
    """关掉本进程新开的那个标签页（没开过 = 无事可做，返回 True）"""
    idx = _TAB['index']
    _TAB['index'] = None
    if idx is None:
        return True
    geo = tab_bar(workdir)
    if geo is None or len(geo['close']) <= idx:
        return False
    dev.click(*geo['close'][idx], settle=2.0)
    geo2 = tab_bar(workdir)
    return geo2 is not None and len(geo2['close']) < len(geo['close'])


def focus(dev: Device, workdir: str) -> bool:
    """保证终端在前台、持有输入焦点，且当前标签页里有活着的 shell。返回是否确认到位。"""
    if not in_front(workdir):
        # 首选按包名拉起（已在运行 = 切到前台），不依赖任务栏：DevBox 测试模式最大化时
        # 铺满整屏，任务栏不显示、布局 dump 里也没有它。DevBox 留在后台（MCP 不受影响）
        _sh(f'hdc shell "aa start -b {TERM_BUNDLE} -a {TERM_ABILITY}"', 30)
        time.sleep(3.0)
        if not in_front(workdir):
            # 兜底：任务栏图标（图标是切换键——只在确认不在前台时才点）
            icon = dock_icon(workdir)
            if icon is not None:
                dev.click(*icon, settle=2.5)
        if not in_front(workdir):
            # 冷启动慢：再等一下
            time.sleep(2.5)
    if not in_front(workdir):
        return False
    if _TAB['index'] is None and not open_tab(dev, workdir):
        return False
    body = body_point(workdir)
    if body is not None:
        dev.click(*body, settle=0.8)
    return True


def type_cmd(cmd: str, workdir: str, settle: float = 0.0) -> None:
    x, y = body_point(workdir) or (700, 500)
    _sh('hdc shell "uitest uiInput inputText %d %d %s%s%s"'
        % (x, y, Q, cmd, Q), timeout=180)
    time.sleep(settle if settle else max(1.5, len(cmd) / TYPE_RATE))


def enter(wait: float = 3.0) -> None:
    _sh('hdc shell "uitest uiInput keyEvent 2054"')
    time.sleep(wait)


def ctrl_c() -> None:
    """清掉残留输入/挂起的前台进程，拿到干净提示符"""
    _sh('hdc shell "uitest uiInput keyEvent 2072 2019"')
    time.sleep(0.8)


def run(dev: Device, workdir: str, cmd: str, wait: float = 3.0) -> bool:
    """终端执行一条命令：夺焦 → Ctrl+C 清行 → 键入 → 等字符送达 → 回车。
    返回终端是否到位（False = 命令没送进去，调用方必须按失败处理）。"""
    if not focus(dev, workdir):
        return False
    ctrl_c()
    type_cmd(cmd, workdir)
    enter(wait)
    return True


def finish(dev: Device, workdir: str) -> bool:
    """用例收尾：关掉测试期间新开的标签页。失败不影响用例结论（只影响整洁）"""
    try:
        return close_tab(dev, workdir)
    except Exception:
        return False


def put(dev: Device, workdir: str, data: bytes, remote: str, wait: float = 2.5) -> bool:
    """字节数据 → 设备文件（经终端 base64 解码落盘；绕开 inputText 丢双引号）。
    remote 用 ~ 或绝对路径，不要带空格。"""
    b64 = base64.b64encode(data).decode('ascii')
    return run(dev, workdir, 'echo %s | base64 -d > %s' % (b64, remote), wait)
