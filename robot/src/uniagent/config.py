"""配置：全部来自环境变量（或 robot/.env）。"""

import os
from dataclasses import dataclass
from pathlib import Path


def _load_dotenv(path: Path) -> None:
    """极简 .env 读取，不覆盖已有环境变量。"""
    if not path.is_file():
        return
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def env(key: str, default: object = "") -> str:
    return os.environ.get(key, str(default))


def flag(key: str, default: bool = False) -> bool:
    return env(key, default).lower() in ("1", "true", "yes", "on")


@dataclass
class Settings:
    # 服务器接入
    server_url: str = "ws://127.0.0.1:8080/api/v1/robot/ws"
    device_id: str = ""
    device_token: str = ""

    # 执行后端
    adapter: str = "mock"
    model: str = ""  # 留空使用适配器报告的机型
    estop_mode: str = ""  # 留空使用适配器默认方式

    # 安全
    watchdog_ms: int = 300  # HANDOFF §8.4：输入松开 300 ms 自动停止
    max_speed_mps: float = 1.5
    max_yaw_rate: float = 2.0

    # 本地 FastAPI
    api_host: str = "127.0.0.1"
    api_port: int = 8000
    local_api_token: str = ""  # 为空则本地控制接口禁用

    telemetry_hz: int = 10
    video_enabled: bool = False
    video_fps: int = 10
    video_width: int = 640
    video_max_sessions: int = 2
    lidar_enabled: bool = False

    @classmethod
    def from_env(cls) -> "Settings":
        _load_dotenv(Path.cwd() / ".env")
        d = cls()
        return cls(
            server_url=env("SERVER_URL", d.server_url),
            device_id=env("DEVICE_ID"),
            device_token=env("DEVICE_TOKEN"),
            adapter=env("ADAPTER", d.adapter),
            model=env("ROBOT_MODEL", d.model),
            estop_mode=env("ESTOP_MODE", d.estop_mode),
            watchdog_ms=int(env("WATCHDOG_MS", d.watchdog_ms)),
            max_speed_mps=float(env("MAX_SPEED_MPS", d.max_speed_mps)),
            max_yaw_rate=float(env("MAX_YAW_RATE", d.max_yaw_rate)),
            api_host=env("API_HOST", d.api_host),
            api_port=int(env("API_PORT", d.api_port)),
            local_api_token=env("LOCAL_API_TOKEN"),
            telemetry_hz=int(env("TELEMETRY_HZ", d.telemetry_hz)),
            video_enabled=flag("VIDEO_ENABLED"),
            video_fps=max(1, min(30, int(env("VIDEO_FPS", d.video_fps)))),
            video_width=max(160, min(1280, int(env("VIDEO_WIDTH", d.video_width)))),
            video_max_sessions=max(1, min(4, int(env("VIDEO_MAX_SESSIONS", d.video_max_sessions)))),
            lidar_enabled=flag("LIDAR_ENABLED"),
        )
