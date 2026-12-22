"""Go2 低层状态（`rt/lowstate`）只读订阅：电量、电压、关节温度、足端力、角速度。

复用 Go2Agent 已初始化的 DDS 通道，不创建第二个所有者，也不发布任何低层控制。
原始频率约 500 Hz，回调只留最新一帧引用，读取时才解析。
bindings 没有 LowState 类型或字段缺失时，对应数据为空，不影响控制。
"""

import importlib
import math
import threading
import time
from typing import Any

STALE_S = 2.0
# 官方 motor_state 顺序 FR, FL, RR, RL（每腿 hip, thigh, calf）→ 协议顺序 FL, FR, RL, RR
LEG_ORDER = (1, 0, 3, 2)


def _num(value: Any) -> float | None:
    try:
        v = float(value)
    except (TypeError, ValueError):
        return None
    return v if math.isfinite(v) else None


def parse_lowstate(msg: Any) -> dict[str, Any]:
    out: dict[str, Any] = {}
    bms = getattr(msg, "bms_state", None)
    soc = _num(getattr(bms, "soc", None))
    # soc 0 且电压为 0 是尚未收到电池数据，不是真的没电
    voltage = _num(getattr(msg, "power_v", None))
    if soc is not None and 0 <= soc <= 100 and (soc > 0 or voltage):
        out["battery"] = soc
    out["voltage"] = round(voltage, 2) if voltage else None
    current = _num(getattr(msg, "power_a", None))
    out["current"] = round(current, 2) if current is not None and voltage else None
    out["cycles"] = getattr(bms, "cycle", None)
    ntc = [t for t in (_num(x) for x in tuple(getattr(bms, "bq_ntc", None) or ())) if t]
    out["battery_temp"] = max(ntc) if ntc else None

    motors = tuple(getattr(msg, "motor_state", None) or ())[:12]
    temps = [_num(getattr(m, "temperature", None)) for m in motors]
    if len(temps) == 12 and all(t is not None for t in temps) and any(temps):
        out["joint_temps"] = [temps[i * 3 : i * 3 + 3] for i in LEG_ORDER]
    feet = [_num(f) for f in tuple(getattr(msg, "foot_force", None) or ())[:4]]
    if len(feet) == 4 and all(f is not None for f in feet):
        out["foot_forces"] = [feet[i] for i in LEG_ORDER]

    imu = getattr(msg, "imu_state", None)
    gyro = tuple(getattr(imu, "gyroscope", None) or ())
    if len(gyro) >= 3:
        out["wz"] = _num(gyro[2])
    acc = [_num(a) for a in tuple(getattr(imu, "accelerometer", None) or ())[:3]]
    if len(acc) == 3 and all(a is not None for a in acc):
        out["acc"] = [round(a, 3) for a in acc]
    return out


class LowStateReader:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._msg: Any = None
        self._at = 0.0
        self._subscriber: Any = None

    def start(self) -> None:
        channel = importlib.import_module("unitree_sdk2_cpp.channel")
        idl = importlib.import_module("unitree_sdk2_cpp.idl.go2")
        self._subscriber = channel.ChannelSubscriber(
            "rt/lowstate", idl.LowState, self.on_message, queue_length=1
        )
        self._subscriber.init_channel()

    def close(self) -> None:
        if self._subscriber is not None:
            self._subscriber.close_channel()
            self._subscriber = None

    def on_message(self, msg: Any) -> None:
        with self._lock:
            self._msg, self._at = msg, time.monotonic()

    def latest(self) -> dict[str, Any] | None:
        with self._lock:
            msg, at = self._msg, self._at
        if msg is None or time.monotonic() - at > STALE_S:
            return None
        return parse_lowstate(msg)
