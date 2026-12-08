"""
burst.py —— 设备端连拍（提示这类一闪而过内容的取证）

为什么不用截图逐张拍：电脑很忙时（别的会话把 CPU 占满）每发一条 hdc 命令都要等一两秒，
而 DevBox 的提示只显示约 2 秒，取一次界面内容（dumpLayout）要 4 秒左右——提示早就没有了。
连拍写成一条命令，由设备自己一张接一张地拍，快慢不受电脑影响；点击在连拍开始之后下发。

用法：
    h = start('tag', 12)           # 先开拍（不等待）
    …点击…
    files = collect(h, 'out_dir', 'tag', 12)   # 等拍完、回收到 workdir、删掉设备上的临时文件
    diffs = frame_diffs(files)      # 每一张和第一张相差的像素数（缩到 1/4 比较）
"""

import os
import subprocess

from PIL import Image, ImageChops

DEV = '/data/local/tmp/ui_burst'
WIN = (76, 76, 2166, 1470)          # DevBox 主窗口（同 device.WIN）


def start(name: str, n: int):
    """在设备上连拍 n 张（不等待拍完），返回进程句柄"""
    cmd = '; '.join(f'snapshot_display -f {DEV}_{name}_{i}.jpeg' for i in range(n))
    return subprocess.Popen(f'hdc shell "{cmd}"', shell=True,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def collect(proc, workdir: str, name: str, n: int, timeout: float = 90.0) -> list:
    """等连拍结束，把 n 张图回收到 workdir，删掉设备上的临时文件。返回本地路径（拍到的那些，按先后）"""
    try:
        proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
    names = [f'{DEV}_{name}_{i}.jpeg' for i in range(n)]
    files = []
    for i, dev in enumerate(names):
        pc = f'{workdir}/{name}_b{i}.jpeg'
        try:
            r = subprocess.run(f'hdc file recv {dev} {pc}', shell=True, capture_output=True, timeout=40)
        except subprocess.TimeoutExpired:
            break
        if r.returncode == 0 and os.path.exists(pc):
            files.append(pc)
    subprocess.run(f'hdc shell "rm -f {" ".join(names)}"', shell=True, capture_output=True, timeout=40)
    return files


def frame_diffs(files: list) -> list:
    """每一张和第一张相差的像素数（只比主窗口；缩到 1/4 后，任一颜色通道相差超过 48 的算相差）。
    files[0] 是点击前的画面：之后的某一张和它差得多，说明屏幕上出现了原来没有的东西（提示）"""
    out = []
    if not files:
        return out
    base = Image.open(files[0]).convert('RGB').crop(WIN)
    base = base.resize((base.width // 4, base.height // 4))
    for p in files[1:]:
        img = Image.open(p).convert('RGB').crop(WIN)
        img = img.resize(base.size)
        d = ImageChops.difference(base, img)
        r, g, b = d.split()
        m = ImageChops.lighter(ImageChops.lighter(r, g), b)
        out.append(m.point(lambda v: 255 if v > 48 else 0).histogram()[255])
    return out
