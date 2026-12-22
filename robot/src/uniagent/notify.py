"""systemd 通知（sd_notify）：看门狗心跳。未由 systemd 托管时什么都不做。"""

import os
import socket
import time

_last = 0.0


def sd_notify(state: str, min_interval: float = 1.0) -> None:
    global _last
    path = os.environ.get("NOTIFY_SOCKET")
    if not path:
        return
    now = time.monotonic()
    if now - _last < min_interval:
        return
    _last = now
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM | socket.SOCK_NONBLOCK) as s:
            s.connect("\0" + path[1:] if path.startswith("@") else path)
            s.sendall(state.encode())
    except OSError:
        pass
