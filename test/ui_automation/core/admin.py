"""
admin.py —— DevBox 管理通道客户端（AdminServer :18766，fport 转发）

L4 危险工具（卸载 / 切换 / 包卸载）是服务端强制确认：调用即返回预览并登记一次待确认
操作，用户在设备上同意后才执行。自动化里用管理通道代为同意——相当于替用户点
"确认"，所以只用于**本用例自己刚装上去的东西**。

通道事实：
- token 在应用沙箱 files/admin_token，hdc shell 可直读；只在内存里用，不打印、不落盘
- POST /admin 的 body 必须是 JSON（{"cmd": "..."}），header X-Admin-Token
- 服务端连续快请求偶发 RemoteDisconnected（命令已处理、响应被吞）→ 重试
- GET /status 免 token
"""

import json
import subprocess
import time
import urllib.request

ADMIN_URL = 'http://127.0.0.1:18766/admin'
STATUS_URL = 'http://127.0.0.1:18766/status'
TOKEN_PATH = '/data/app/el2/100/base/com.develop.opensource.devbox/haps/entry/files/admin_token'


def _token() -> str:
    r = subprocess.run(f'hdc shell cat {TOKEN_PATH}', shell=True, capture_output=True, timeout=30)
    return r.stdout.decode('utf-8', errors='replace').strip()


def _post(cmd: str, timeout: float = 15) -> str:
    subprocess.run('hdc fport tcp:18766 tcp:18766', shell=True, capture_output=True)
    req = urllib.request.Request(ADMIN_URL, data=json.dumps({'cmd': cmd}).encode(),
                                 headers={'Content-Type': 'application/json',
                                          'X-Admin-Token': _token()})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read().decode('utf-8', errors='replace')


def pending() -> int:
    """待确认操作数（确认链排障用）。读不出来返回 -1——调用方要把 -1 当"没有证据"，不能当成 0。
    查询是只读的：连接被吞（RemoteDisconnected）时重试"""
    last: Exception = RuntimeError('pending 无回执')
    for _ in range(3):
        try:
            req = urllib.request.Request(ADMIN_URL, data=json.dumps({'cmd': 'confirm.pending'}).encode(),
                                         headers={'Content-Type': 'application/json',
                                                  'X-Admin-Token': _token()})
            with urllib.request.urlopen(req, timeout=15) as resp:
                return json.loads(resp.read().decode('utf-8', errors='replace')).get('pending', -1)
        except Exception as e:  # noqa: BLE001 —— RemoteDisconnected 等，重试
            last = e
            time.sleep(1.0)
    print(f'管理通道待确认操作数读不出来（{last}）')
    return -1


def op_id(preview: str) -> str:
    """从 L4 工具的首次回执里取操作 ID（"该操作已提交设备确认（操作 ID <opId>）"）；取不到返回 ''"""
    m = __import__('re').search(r'操作 ID ([A-Za-z0-9_]+)', preview)
    return m.group(1) if m else ''


def approve(preview_or_id: str, tries: int = 3) -> str:
    """同意一次待确认操作。入参可以是工具回执原文（自动取操作 ID）或操作 ID 本身。
    返回管理通道的回执 JSON 文本；重试完仍失败抛异常"""
    oid = op_id(preview_or_id) or preview_or_id.strip()
    if not oid:
        raise RuntimeError('回执里没有操作 ID——该调用可能没有进入确认流程')
    last: Exception = RuntimeError('approve 无回执')
    for _ in range(tries):
        try:
            return _post(f'confirm.approve:{oid}')
        except Exception as e:  # noqa: BLE001 —— RemoteDisconnected 等，重试
            last = e
            time.sleep(1.0)
    raise RuntimeError(f'管理通道同意失败（opId={oid}）: {last}') from last
