"""
case_var_order.py —— 环境变量页：PATH 以外的变量也按生效顺序管理（2.0.1）

被测的是 docs/产品需求文档.md §3.6「值的顺序」：PATH 以外的变量，详情和 PATH 同规格——
值一段一行、自上而下依次生效；DevBox 写入的值带安装包标签、只能调整顺序；自己的值可以
添加、删除、上移、下移；打开终端时原有的值（$变量名）排在它所在的位置，自己的值可以
挪到它的前面或后面。

本用例不改写设备上的任何文件：添加、调整顺序都只记在页面上，最后把自己的值删掉，
页面回到磁盘内容（没有未保存的修改）。全程不点「保存」。
保存之后的文件实况（写出来的是哪一行、先后对不对）由 case_env_manager.py 在备份、还原的
保护下验证。

操作走界面，断言走界面 dump。两点说明：
  · 布局 dump 里超过 40 个字符的文字会被截断，核对定义行时只比开头
  · 来源标签是带底色的小胶囊（高约 62 像素），普通文字高约 27 像素——按高度区分标签和文字

断言矩阵：
  V0  左侧列表里 LD_LIBRARY_PATH（python 写入的）带「python」标签：标签在名字下面一行，名字完整
  V1  详情：生效顺序 = [python $HOME/usr/local/python/current/lib]、[$LD_LIBRARY_PATH 末尾]
  V2  添加 $HOME/libtest → [python …]、[自己的 $HOME/libtest]、[$LD_LIBRARY_PATH 末尾]；
      右下角出现「未保存」和撤销、保存；左侧列表的标签是 python + 自己的，名字仍完整
  V3  自己的值上移 → [自己的 $HOME/libtest]、[python …]、[$LD_LIBRARY_PATH 末尾]；
      定义里是 export LD_LIBRARY_PATH="$HOME/libtest:$LD_LIBRARY_PATH"
  V4  自己的值下移 → 回到 V2 的顺序
  V5  自己的值再下移、越过原有的值 → [python …]、[$LD_LIBRARY_PATH 原有值]、[自己的 $HOME/libtest]；
      定义里是 export LD_LIBRARY_PATH="$LD_LIBRARY_PATH:$HOME/libtest"
  V6  删除自己的值 → [python …]、[$LD_LIBRARY_PATH 末尾]；右下角没有「未保存」、撤销、保存；
      左侧列表只剩「python」标签
  FIN 结束时页面没有未保存的修改（有则点「撤销」并记 FAIL）

前置：设备上装过 python（~/.zshrc 的托管块里有 python 写入 LD_LIBRARY_PATH）；没有时 V0–V6 记 SKIP。
      应用以最大化窗口启动（test_mode），坐标区域同 case_brew_priority.py。

用法：python cases/case_var_order.py [workdir]
"""

import sys, os, re, time, datetime, traceback
_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(_HERE))
sys.path.insert(0, _HERE)
from core.device import Device
from core import dump
# 页面定位、输入、未保存状态的判断和另两个环境变量页用例同一套
import case_brew_priority as bp

ROOT = os.path.dirname(_HERE)
VAR = 'LD_LIBRARY_PATH'
TOOL = 'python'                                   # 写入这个变量的安装包（按路径 ~/usr/local/python/… 认出）
MANAGED_VALUE = '$HOME/usr/local/python/current/lib'
OWN_VALUE = '$HOME/libtest'
CHIP_OWN = '自己的'
NOTE_TAIL = '末尾'          # 原有的值排在最后时
NOTE_BASE = '原有值'        # 原有的值不在最后时
GLYPHS = ('↑', '↓', '✕')
CHIP_MIN_H = 50             # 来源标签（胶囊）的高度下限（标定系像素）；普通文字约 27
# 新值所在的定义行（布局 dump 的文字最多 40 个字符，只比开头）
PREFIX_HEAD = f'export {VAR}="{OWN_VALUE}:'          # 新值排在最前
SUFFIX_HEAD = f'export {VAR}="${VAR}'                # 新值排在最后
NAME_MIN_WIDTH = 300        # 名字完整的宽度下限（标定系像素）：LD_LIBRARY_PATH 约 380–490，被挤成省略号时约 160
CHIP_BAND = 130             # 名字下面一行标签带的高度（名字底边往下这么多像素以内）


def _is_chip(b) -> bool:
    return b[3] - b[1] >= CHIP_MIN_H


def order_rows(root):
    """详情里生效顺序的各行（按 y 排序）：[(来源标签, 值, 行尾注记)]。
    行以序号打头；序号右边最宽的文字是值，带底色的胶囊是来源标签（没有标签时为空串），
    行尾的「末尾 / 原有值」是注记"""
    texts = [a for a in dump.texts(root) if not bp._is_input(a)]
    nums = []
    for a in texts:
        t = a['text'].strip()
        b = bp._bounds(a)
        if re.fullmatch(r'[1-9][0-9]?', t) and b and not _is_chip(bp._rb(b)) and bp._in(bp._center(b), bp.DETAIL):
            nums.append((bp._center(b)[1], bp._rb(b)))
    out = []
    for y, nb in sorted(nums, key=lambda p: p[0]):
        chip, value, note, vw = '', '', '', 0
        for a in texts:
            t = a['text'].strip()
            if t in GLYPHS:
                continue
            b = bp._bounds(a)
            if not b:
                continue
            q = bp._rb(b)
            if abs(bp._center(b)[1] - y) > bp.ROW_TOL or q[0] < nb[2] or not bp._in(bp._center(b), bp.DETAIL):
                continue
            if t in (NOTE_TAIL, NOTE_BASE):
                note = t
            elif _is_chip(q):
                chip = t
            elif q[2] - q[0] > vw:
                value, vw = t, q[2] - q[0]
        out.append((chip, value, note))
    return out


def row_glyph(root, value, glyph):
    """值 value 所在那一行行尾的 ↑ / ↓ / ✕ 的中心（标定系）；这一行没有这个按钮时返回 None"""
    vr = None
    for a in dump.texts(root):
        if bp._is_input(a) or a['text'].strip() != value:
            continue
        b = bp._bounds(a)
        if b and bp._in(bp._center(b), bp.DETAIL):
            vr = bp._rb(b)
            break
    if vr is None:
        return None
    cy = bp._center(vr)[1]
    hits = []
    for a in dump.texts(root):
        if a['text'].strip() != glyph:
            continue
        b = bp._bounds(a)
        if not b:
            continue
        q = bp._rb(b)
        if q[0] >= vr[2] and abs(bp._center(q)[1] - cy) <= bp.ROW_TOL and bp._in(bp._center(b), bp.DETAIL):
            hits.append(bp._center(q))
    return min(hits) if hits else None


def list_item(root):
    """左侧列表里这个变量的一行：名字的 bounds、名字下面一行的来源标签（按从左到右）、名字的宽度"""
    name = bp._node(root, VAR, bp.LEFT_LIST)
    chips = []
    if name:
        for a in dump.texts(root):
            b = bp._bounds(a)
            if not b or bp._is_input(a) or not _is_chip(bp._rb(b)):
                continue
            c = bp._center(b)
            q = bp._rb(b)
            if bp._in(c, bp.LEFT_LIST) and q[0] >= name[0] - 10 and name[3] < c[1] <= name[3] + CHIP_BAND:
                chips.append((q[0], a['text'].strip()))
    chips.sort()
    return {'name': name, 'chips': [t for _x, t in chips], 'width': (name[2] - name[0]) if name else 0}


def add_input(root):
    """详情里「添加一个值」输入框的中心（实际屏幕坐标，type_into 收的是这个）；没有返回 None"""
    boxes = []
    for a in dump.nodes_by_type(root, 'TextInput'):
        b = bp._bounds(a)
        if b and bp._in(bp._center(b), bp.DETAIL):
            boxes.append(b)
    return bp._center(min(boxes, key=lambda r: r[1])) if boxes else None


def click_glyph(dev, p, settle):
    """点标定系的一个点：按 20×20 的小方块取中心（_click_r 收的是 bounds）"""
    bp._click_r(dev, [p[0] - 10, p[1] - 10, p[0] + 10, p[1] + 10], settle)


def main(workdir: str) -> int:
    os.makedirs(workdir, exist_ok=True)
    dev = Device(workdir)
    results = []

    def record(aid, ok, note, status=None):
        st = status or ('PASS' if ok else 'FAIL')
        results.append((aid, st, note))
        print(f'{aid}: {st} {note}')

    def skip_all(note):
        for aid in ('V0', 'V1', 'V2', 'V3', 'V4', 'V5', 'V6'):
            record(aid, False, note, status='SKIP')
        return report(results)

    # PRE：冷启（最大化窗口）→ 首启提示只点「知道了」（不勾「不再提示」，不改设备上的设置）→ 进环境变量页
    dev.restart_app(wait=9.0, test_mode=True)
    time.sleep(2)
    root = dump.fresh_dump(workdir, 'vo_pre')
    p = bp.find_exact_in(root, '允许', (1500, 1100, 1950, 1250))
    if p:
        dev.click(*p, settle=1.5)
        root = dump.fresh_dump(workdir, 'vo_pre2')
    p = bp.find_exact_in(root, '知道了')
    if p:
        dev.click(*p, settle=1.5)
    if not bp.goto_page(dev, workdir, '环境变量', bp.ENV_PAGE, 'vo_nav'):
        record('PRE', False, '环境变量页没到位')
        return report(results)
    if not bp.select_var(dev, workdir, 'vo_sel', VAR):
        return skip_all(f'环境变量页的列表里找不到 {VAR}（设备上没有装 python？）')
    root = dump.fresh_dump(workdir, 'vo_seld')
    if bp._node_has(root, '自上而下，依次生效', bp.DETAIL) is None or add_input(root) is None:
        # 详情只展示、不能在这里增删和调整顺序时（定义里有 DevBox 不解析的写法）
        return skip_all(f'{VAR} 的详情不能调整顺序（设备上的定义里有 DevBox 不解析的写法）')

    def step(aid, fn) -> bool:
        """一步一隔离：fn 返回 (状态, 说明)，状态是 PASS / FAIL / SKIP；fn 抛异常记 FAIL，后面的步骤照跑"""
        try:
            st, note = fn()
        except Exception as e:
            st, note = 'FAIL', (f'步骤异常：{e.__class__.__name__}: {str(e)[:140]} ← '
                                f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
        record(aid, st == 'PASS', note, status=st)
        return st == 'PASS'

    def rows_text(rows):
        return '；'.join(f'[{c} {v} {n}]'.strip() for c, v, n in rows)

    base = ('', f'${VAR}', NOTE_TAIL)
    base_mid = ('', f'${VAR}', NOTE_BASE)
    managed = (TOOL, MANAGED_VALUE, '')
    own = (CHIP_OWN, OWN_VALUE, '')
    state = {'ready': False}     # V2 没走完时，后面的步骤没有自己的值可动：如实记 SKIP

    def v0():
        item = list_item(dump.fresh_dump(workdir, 'vo_v0'))
        ok = item['chips'] == [TOOL] and item['width'] >= NAME_MIN_WIDTH
        return ('PASS' if ok else 'FAIL'), f'标签 {item["chips"]}；名字宽度 {item["width"]}（完整时不少于 {NAME_MIN_WIDTH}）'

    def v1():
        rows = order_rows(dump.fresh_dump(workdir, 'vo_v1'))
        ok = rows == [managed, base]
        return ('PASS' if ok else 'FAIL'), f'生效顺序 {rows_text(rows)}'

    def v2():
        root = dump.fresh_dump(workdir, 'vo_v2a')
        box = add_input(root)
        if box is None:
            return 'FAIL', '详情里没有添加值的输入框'
        bp.type_into(dev, box, OWN_VALUE)
        if not bp.click_button(dev, workdir, 'vo_v2add', '添加', bp.DETAIL, settle=1.5):
            return 'FAIL', '详情里的「添加」没有点上'
        root = dump.fresh_dump(workdir, 'vo_v2b')
        rows = order_rows(root)
        want = [managed, own, base]
        dirty = bp.env_dirty(workdir, 'vo_v2d')
        item = list_item(root)
        ok = rows == want and dirty and item['chips'] == [TOOL, CHIP_OWN] and item['width'] >= NAME_MIN_WIDTH
        state['ready'] = rows == want
        return ('PASS' if ok else 'FAIL'), (f'生效顺序 {rows_text(rows)}；右下角未保存状态={dirty}；'
                                            f'列表标签 {item["chips"]}，名字宽度 {item["width"]}')

    def move(aid, glyph, want, head):
        """点自己的值那一行行尾的 glyph → 核对新的顺序和定义行"""
        root = dump.fresh_dump(workdir, f'vo_{aid}a')
        p = row_glyph(root, OWN_VALUE, glyph)
        if p is None:
            return 'FAIL', f'{OWN_VALUE} 这一行没有「{glyph}」'
        click_glyph(dev, p, 1.2)
        root = dump.fresh_dump(workdir, f'vo_{aid}b')
        rows = order_rows(root)
        line = bp._node_has(root, head, bp.DETAIL) is not None
        ok = rows == want and line
        return ('PASS' if ok else 'FAIL'), f'生效顺序 {rows_text(rows)}；定义里{"有" if line else "没有"} {head}…'

    def not_ready(aid):
        return 'SKIP', f'V2 没有添加成自己的值，{aid} 没有执行'

    def v3():
        return move('v3', '↑', [own, managed, base], PREFIX_HEAD) if state['ready'] else not_ready('V3')

    def v4():
        return move('v4', '↓', [managed, own, base], PREFIX_HEAD) if state['ready'] else not_ready('V4')

    def v5():
        return move('v5', '↓', [managed, base_mid, own], SUFFIX_HEAD) if state['ready'] else not_ready('V5')

    def v6():
        if not state['ready']:
            return not_ready('V6')
        root = dump.fresh_dump(workdir, 'vo_v6a')
        p = row_glyph(root, OWN_VALUE, '✕')
        if p is None:
            return 'FAIL', f'{OWN_VALUE} 这一行没有「✕」'
        click_glyph(dev, p, 1.5)
        root = dump.fresh_dump(workdir, 'vo_v6b')
        rows = order_rows(root)
        dirty = bp.env_dirty(workdir, 'vo_v6d')
        item = list_item(root)
        # 自己的那一行定义两种写法都不在了（文字被截断，只比开头）
        gone = (bp._node_has(root, f'="{OWN_VALUE}:', bp.DETAIL) is None
                and bp._node_has(root, f'="${VAR}:', bp.DETAIL) is None)
        ok = (rows == [managed, base] and not dirty and item['chips'] == [TOOL] and gone)
        return ('PASS' if ok else 'FAIL'), (f'生效顺序 {rows_text(rows)}；右下角未保存状态={dirty}；'
                                            f'列表标签 {item["chips"]}；定义里{"已没有" if gone else "还有"}自己的那一行')

    try:
        step('V0', v0)
        step('V1', v1)
        step('V2', v2)
        step('V3', v3)
        step('V4', v4)
        step('V5', v5)
        step('V6', v6)
    except Exception as e:
        record('EXC', False, f'用例执行中断：{e.__class__.__name__}: {str(e)[:160]} ← '
                             f'{" | ".join(traceback.format_exc().strip().splitlines()[-3:])}')
    finally:
        # 收尾：页面上不能留下未保存的修改（本用例全程不点保存）。有就点「撤销」，并如实记 FAIL
        try:
            left = bp.env_dirty(workdir, 'vo_fin')
            if left:
                bp.undo_env(dev, workdir, 'vo_undo')
                left = bp.env_dirty(workdir, 'vo_fin2')
            record('FIN', not left, '页面没有未保存的修改' if not left
                   else '撤销之后右下角仍有未保存的修改——请手工点「撤销」（不要点保存）')
            bp.search_var(dev, workdir, 'vo_clr', '')
        except Exception as e:
            record('FIN', False, f'收尾异常（{e}）——请到环境变量页确认右下角没有「未保存」；有的话点「撤销」')

    return report(results)


def report(results) -> int:
    ts = datetime.datetime.now().strftime('%Y%m%d_%H%M%S')
    rp = f'{ROOT}/reports/case_var_order_{ts}.md'
    os.makedirs(f'{ROOT}/reports', exist_ok=True)
    with open(rp, 'w', encoding='utf-8') as f:
        f.write(f'# 变量值顺序用例 {ts}\n\n| 断言 | 结果 | 详情 |\n|---|---|---|\n')
        for aid, st, note in results:
            f.write(f'| {aid} | {st} | {note} |\n')
    fails = sum(1 for _, st, _ in results if st == 'FAIL')
    skips = sum(1 for _, st, _ in results if st == 'SKIP')
    print(f'\n报告: {rp}\nPASS {len(results)-fails-skips} / FAIL {fails}' + (f' / SKIP {skips}' if skips else ''))
    return fails


if __name__ == '__main__':
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else '.'))
