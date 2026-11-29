from importlib.metadata import entry_points

from ..config import Settings
from .base import AdapterError, RobotBackend, VelocityLimits


def create_backend(settings: Settings) -> RobotBackend:
    adapters = entry_points(group="uniagent.adapters")
    matches = adapters.select(name=settings.adapter)
    if not matches:
        names = "、".join(sorted(adapters.names))
        raise AdapterError(f"未安装适配器 {settings.adapter!r}（已安装：{names or '无'}）")
    if len(matches) != 1:
        raise AdapterError(f"适配器名称重复：{settings.adapter!r}")
    factory = next(iter(matches)).load()
    backend = factory(settings)
    if not isinstance(backend, RobotBackend):
        raise AdapterError(f"适配器 {settings.adapter!r} 必须返回 RobotBackend")
    return backend


__all__ = ["AdapterError", "RobotBackend", "VelocityLimits", "create_backend"]
