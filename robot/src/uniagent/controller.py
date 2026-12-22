"""机器人端安全控制核心。

无论指令来自服务器还是本地 API，都经过这里：
- 急停状态下拒绝一切运动指令；
- 按 min(服务器策略, 速度档位, 后端上限) 限幅，技能内部的速度也受同一上限约束；
- 看门狗：持续 move 中断超过 WATCHDOG_MS（默认 300 ms）自动停止；
- 停止 / 急停执行失败时持续重试，直到硬件接受；
- 与服务器断线时立即停止。

并发约定：每条指令在独立任务里执行，因此停止类指令一到就让 `_epoch` 前进并清空待发 move。
move 只保留最新一帧，由正在发送的那个任务取走；真正下发前再核对一次 epoch，
过期的 move 永远不会排在停止之后到达硬件。
"""

import asyncio
import logging
import math
import time
from collections.abc import Awaitable, Callable

from .adapters import AdapterError, RobotBackend
from .config import Settings
from .notify import sd_notify
from .protocol import (
    ActionCmd,
    EstopCmd,
    Event,
    MoveCmd,
    ReleaseEstopCmd,
    SetModeCmd,
    SetSpeedCmd,
    StopCmd,
    is_motion,
)

log = logging.getLogger(__name__)

SPEED_LIMITS = {"slow": 0.3, "normal": 0.8, "fast": 1.5}  # Control.dc.html 速度档位

STOP_ACTIONS = frozenset({"stop", "stop_move"})
RETRY_FIRST_S = 0.1
RETRY_MAX_S = 1.0
# 急停连续失败这么多次后，每次重试再补发一次普通停止
ESTOP_FALLBACK_AFTER = 2


class CommandRejected(Exception):
    pass


def _clamp(v: float, limit: float) -> float:
    if math.isnan(v):
        return 0.0
    return max(-limit, min(limit, v))


class Controller:
    def __init__(
        self,
        backend: RobotBackend,
        settings: Settings,
        on_event: Callable[[Event], Awaitable[None]] | None = None,
    ) -> None:
        self.backend = backend
        self.settings = settings
        self.on_event = on_event
        self.estop = False
        self.estop_source: str | None = None  # server | 本地来源（local_api 等）
        self.speed_level = "normal"
        self.max_speed = settings.max_speed_mps
        self.max_yaw = settings.max_yaw_rate
        self.lost_link_action = "stop"
        # 服务器下发的电子围栏（服务端按遥测执行；这里保存供本地执行）
        self.zones: list[dict] = []

        self._moving = False
        self._last_move = 0.0  # 最近一次被接受的 move
        self._last_move_rx = 0.0  # 最近一次收到的 move（含被拒绝的）
        self._need_neutral = False  # 解除急停后，须先松开摇杆
        self._epoch = 0
        self._slot: tuple[float, float, float] | None = None
        self._sending = False
        # 未被硬件确认的停止：None | "stop" | "estop"
        self._halt: str | None = None
        self._halt_failures = 0
        self._halt_retry_at = 0.0
        self._push_limits()

    # ───────── 限速 ─────────

    def apply_server_limits(self, max_speed: float, max_yaw: float) -> None:
        self.max_speed = min(self.settings.max_speed_mps, max_speed)
        self.max_yaw = min(self.settings.max_yaw_rate, max_yaw)
        self._push_limits()

    def _push_limits(self) -> None:
        self.backend.set_velocity_cap(*self._limits())

    def _limits(self) -> tuple[float, float, float]:
        lim = self.backend.limits
        return (
            min(self.speed_limit, lim.forward_m_s),
            min(self.speed_limit, lim.lateral_m_s),
            min(self.max_yaw, lim.yaw_rad_s),
        )

    @property
    def speed_limit(self) -> float:
        return min(self.max_speed, SPEED_LIMITS[self.speed_level])

    # ───────── 状态 ─────────

    @property
    def moving(self) -> bool:
        return self._moving

    @property
    def halt_pending(self) -> bool:
        """已要求停止，但硬件还没有确认。"""
        return self._halt is not None

    # ───────── 指令 ─────────

    async def handle(self, cmd, source: str = "server") -> None:
        """执行一条指令；失败抛 CommandRejected / AdapterError。"""
        if isinstance(cmd, EstopCmd):
            if cmd.drill:
                log.info("急停演练：链路正常（未驱动硬件）")
                return
            await self.trigger_estop(source=source)
            return
        if isinstance(cmd, ReleaseEstopCmd):
            await self.release_estop(source)
            return
        if isinstance(cmd, StopCmd) or (isinstance(cmd, ActionCmd) and cmd.name in STOP_ACTIONS):
            await self.stop()
            return
        if isinstance(cmd, SetModeCmd) and cmd.mode == "damp":
            await self._damp()
            return
        if isinstance(cmd, ActionCmd) and cmd.name == "damp":
            await self._damp()
            return
        if isinstance(cmd, MoveCmd):
            await self._move(cmd)
            return
        if isinstance(cmd, SetModeCmd) and cmd.mode == "down" and self.estop:
            await self._down_in_estop()
            return
        if is_motion(cmd):
            self._check_can_move()

        if isinstance(cmd, SetModeCmd):
            await self._halt_before_motion()
            await self.backend.set_mode(cmd.mode)
        elif isinstance(cmd, SetSpeedCmd):
            self.speed_level = cmd.level
            self._push_limits()
            await self.backend.set_speed_level(cmd.level)
        elif isinstance(cmd, ActionCmd):
            if is_motion(cmd):
                await self._halt_before_motion()
            await self.backend.action(cmd.name, cmd.params or {})
        else:  # pragma: no cover
            raise CommandRejected(f"未知指令 {cmd!r}")

    def _check_can_move(self) -> None:
        if self.estop:
            raise CommandRejected("急停中，拒绝运动指令")
        if self._halt is not None:
            raise CommandRejected("上一次停止尚未被机器人确认，正在重试")

    async def _halt_before_motion(self) -> None:
        """姿态 / 技能接管前先停下遥控运动，否则遥控中断后没有人再发停止。"""
        if not (self._moving or self._sending):
            return
        await self.stop()
        self._check_can_move()  # 等待期间可能已经急停

    async def _move(self, cmd: MoveCmd) -> None:
        now = time.monotonic()
        previous, self._last_move_rx = self._last_move_rx, now
        self._check_can_move()
        fwd, lat, yaw = self._limits()
        v = (_clamp(cmd.vx, fwd), _clamp(cmd.vy, lat), _clamp(cmd.wz, yaw))
        nonzero = any(abs(x) > 1e-3 for x in v)
        if self._need_neutral:
            if nonzero and now - previous <= self.settings.watchdog_ms / 1000.0:
                raise CommandRejected("急停刚解除，请先松开摇杆再操作")
            self._need_neutral = False

        self._last_move = now
        # 归零帧不清除 _moving：由看门狗补一次停止收尾，归零帧发送失败也不会漏停
        self._moving = self._moving or nonzero
        self._slot = v
        if self._sending:
            return  # 正在发送的任务会取走最新一帧，不排队
        self._sending = True
        try:
            while self._slot is not None:
                epoch = self._epoch
                await self.backend.prepare_move()
                if epoch != self._epoch or self._slot is None:
                    continue  # 等待期间已停止；若之后又有新 move，重新走一遍
                v, self._slot = self._slot, None
                await self.backend.move(*v)
        finally:
            self._sending = False

    async def _down_in_estop(self) -> None:
        """急停中的「远程趴下」。已经阻尼卸力时机身已瘫下，重新上力反而危险，不再驱动硬件。"""
        if (self.settings.estop_mode or self.backend.default_estop_mode) == "damp":
            log.info("急停已卸力，忽略趴下指令")
            return
        await self.backend.set_mode("down")

    # ───────── 停止 / 急停 ─────────

    def _invalidate(self) -> None:
        self._epoch += 1
        self._slot = None

    async def stop(self) -> None:
        self._invalidate()
        if self._halt is None:
            self._request_halt("stop")
        await self._drive_halt()

    async def _damp(self) -> None:
        self._invalidate()
        if self._halt is None:
            self._request_halt("stop")  # 卸力失败时由看门狗补发停止
        try:
            await self.backend.damp()
        except BaseException:
            self._halt_failed()
            raise
        if self._halt == "stop":
            self._halt_confirmed()

    async def trigger_estop(self, source: str) -> None:
        """急停：先置标志（之后的运动指令全部拒绝），再驱动硬件。"""
        self._invalidate()
        if not self.estop or source != "server":
            self.estop_source = source
        self.estop = True
        self._request_halt("estop")
        log.warning("急停触发（来源：%s）", source)
        try:
            await self._drive_halt()
        except AdapterError:
            log.exception("急停执行失败，将持续重试")
            raise
        finally:
            if source != "server":
                await self._emit("critical", "estop", f"本地急停触发（{source}）")

    async def release_estop(self, source: str = "server") -> None:
        if not self.estop:
            return
        self.estop = False
        self.estop_source = None
        self._need_neutral = True
        if self._halt == "estop":
            self._halt = "stop"  # 急停还没被硬件确认：至少保证停下
            self._halt_failures = max(1, self._halt_failures)
            self._halt_retry_at = 0.0
        log.warning("急停已解除（来源：%s）", source)
        if source != "server":
            await self._emit("warning", "estop_released", f"本地解除急停（{source}）")

    def _request_halt(self, kind: str) -> None:
        self._halt = kind
        self._halt_failures = 0
        self._halt_retry_at = 0.0

    def _halt_confirmed(self) -> None:
        self._halt = None
        self._halt_failures = 0
        self._moving = False

    def _halt_failed(self) -> None:
        self._halt_failures += 1
        delay = min(RETRY_MAX_S, RETRY_FIRST_S * 2 ** min(self._halt_failures - 1, 5))
        self._halt_retry_at = time.monotonic() + delay

    async def _drive_halt(self) -> None:
        """向硬件下发一次停止；失败保留待办，由看门狗重试。"""
        kind, epoch = self._halt, self._epoch
        if kind is None:
            return
        try:
            if kind == "estop":
                await self.backend.emergency_stop(self.settings.estop_mode)
            else:
                await self.backend.stop()
        except asyncio.CancelledError:
            self._halt_failed()  # 断线会取消指令任务；未确认的停止交给看门狗
            raise
        except Exception as e:
            self._halt_failed()
            if self._halt_failures == 1:
                await self._emit("critical", "stop_failed", f"机器人未执行停止，正在重试：{e}")
            if isinstance(e, AdapterError):
                raise
            raise AdapterError(f"停止失败：{e}") from e
        # 执行期间又来了更高级别的停止（stop → estop）时，不能替它确认
        if self._halt == kind and (kind == "estop" or epoch == self._epoch):
            self._halt_confirmed()

    async def _retry_halt(self) -> None:
        try:
            await self._drive_halt()
            log.warning("停止重试成功")
        except AdapterError as e:
            if self._halt_failures % 10 == 2:
                log.error("停止重试失败（第 %d 次）：%s", self._halt_failures, e)
            if self._halt == "estop" and self._halt_failures > ESTOP_FALLBACK_AFTER:
                try:
                    await self.backend.stop()
                except Exception:
                    log.debug("急停补发普通停止也失败", exc_info=True)

    async def _emit(self, level: str, code: str, message: str) -> None:
        """上报事件；上报失败或变慢不能影响停止。"""
        if self.on_event is None:
            return
        try:
            async with asyncio.timeout(1.0):
                await self.on_event(Event(level=level, code=code, message=message))
        except Exception:
            log.debug("事件上报失败", exc_info=True)

    async def on_link_lost(self) -> None:
        """与服务器断线：按服务器下发的策略处理（stop 原地停止 / down 趴下；dock 暂按 stop）。"""
        if self._moving:
            log.warning("与服务器断线，停止运动（策略 %s）", self.lost_link_action)
        try:
            await self.stop()
            if self.lost_link_action == "down" and not self.estop:
                await self.backend.set_mode("down")
        except AdapterError:
            log.exception("断线处理失败，停止将持续重试")

    async def watchdog(self) -> None:
        period = self.settings.watchdog_ms / 1000.0
        while True:
            await asyncio.sleep(0.05)
            sd_notify("WATCHDOG=1")
            try:
                now = time.monotonic()
                if self._halt is not None:
                    if now >= self._halt_retry_at and self._halt_failures:
                        await self._retry_halt()
                elif self._moving and now - self._last_move > period:
                    log.info("看门狗：%d ms 未收到 move，自动停止", self.settings.watchdog_ms)
                    await self.stop()
            except AdapterError as e:
                log.error("看门狗停止失败，将重试：%s", e)
            except Exception:
                log.exception("看门狗异常")
