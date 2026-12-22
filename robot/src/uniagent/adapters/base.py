"""机器人适配器接口（异步）。

新增机型 / 执行层只需实现 RobotBackend。所有方法都可能抛 AdapterError，
错误信息会通过 ack.error 回传服务器并显示在前端指令日志里。
"""

from abc import ABC, abstractmethod
from dataclasses import dataclass
from typing import Any, ClassVar

from ..protocol import Telemetry


class AdapterError(Exception):
    """硬件 / 技能执行失败。"""


@dataclass(frozen=True)
class VelocityLimits:
    """后端自身的速度上限（应用限制，不是硬件极限）。"""

    forward_m_s: float = 1.5
    lateral_m_s: float = 1.5
    yaw_rad_s: float = 2.0


@dataclass(frozen=True)
class CameraFrame:
    """最新相机帧；stamp 使用 monotonic 秒，消费者必须拒绝过期帧。"""

    seq: int
    stamp: float
    jpeg: bytes


class RobotBackend(ABC):
    capabilities: ClassVar[tuple[str, ...]] = ()
    default_estop_mode: ClassVar[str] = "stop"
    limits: VelocityLimits = VelocityLimits()

    @abstractmethod
    async def connect(self) -> None:
        """初始化通信；不得发出任何运动指令。"""

    async def close(self) -> None:
        """释放通信资源；不负责停止（停止由 Controller 在关闭前完成）。"""

    @abstractmethod
    def info(self) -> dict[str, Any]:
        """{model, firmware, sn, ip}"""

    def set_velocity_cap(self, forward_m_s: float, lateral_m_s: float, yaw_rad_s: float) -> None:
        """当前生效的速度上限。技能内部会自行发速度的适配器必须在下发前按它限幅。"""

    async def prepare_move(self) -> None:
        """遥控接管前的准备（例如取消正在执行的技能）。

        Controller 在它返回之后、`move` 之前再核对一次停止 / 急停，所以耗时的等待要放在这里，
        不要放进 `move`。
        """

    async def move(self, vx: float, vy: float, wz: float) -> None:
        """立即发送一次速度指令（调用方负责持续刷新与停止），与 stop / damp 按调用顺序到达硬件。"""
        raise AdapterError("设备不支持速度控制")

    @abstractmethod
    async def stop(self) -> None:
        """停止运动并取消正在执行的技能。"""

    async def damp(self) -> None:
        """可选阻尼急停。默认执行适配器的安全停止。"""
        await self.stop()

    async def emergency_stop(self, mode: str) -> None:
        if (mode or self.default_estop_mode) == "damp":
            await self.damp()
        else:
            await self.stop()

    async def set_mode(self, mode: str) -> None:
        raise AdapterError(f"设备不支持运动模式 {mode}")

    async def set_speed_level(self, level: str) -> None:
        """可选：机器人自带速度档位。默认只由 Controller 限幅。"""

    async def action(self, name: str, params: dict[str, Any]) -> None:
        """执行一个技能 / 预置动作。"""
        raise AdapterError(f"设备不支持动作 {name}")

    def skills(self) -> list[dict[str, Any]]:
        """上报技能目录 [{name, description, tags, motion, control?}]，字段定义见 API 文档。"""
        return []

    def sensors(self) -> dict[str, Any] | None:
        """传感器描述。可播放的 cameras 项有 id、name、detail、health、hz；第一项为默认视频。"""
        return None

    def camera_stream_ids(self) -> tuple[str, ...]:
        if "webrtc" not in self.capabilities:
            return ()
        sensors = self.sensors() or {}
        return tuple(camera["id"] for camera in sensors.get("cameras", ()) if camera.get("id"))

    async def pointcloud(self) -> list[tuple[float, float]] | None:
        """当前点云的二维投影（米，机器人坐标系 +y 朝前、+x 朝右）；不支持返回 None。"""
        return None

    def camera_frame(self, stream: str) -> CameraFrame | None:
        """非阻塞读取指定相机已采集的最新 JPEG。"""
        return None

    def lidar_info(self) -> dict[str, Any] | None:
        return None

    @abstractmethod
    async def telemetry(self) -> Telemetry: ...
