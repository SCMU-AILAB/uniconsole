"""停止 / 急停在并发、硬件报错和状态分叉时的行为。"""

import asyncio
import json

import pytest
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from uniagent.adapters import AdapterError
from uniagent.adapters.mock import MockBackend
from uniagent.config import Settings
from uniagent.controller import CommandRejected, Controller
from uniagent.link import ServerLink
from uniagent.protocol import ActionCmd, EstopCmd, MoveCmd, ReleaseEstopCmd, SetModeCmd, StopCmd

FWD = MoveCmd(vx=0.2, vy=0, wz=0)
ZERO = MoveCmd(vx=0, vy=0, wz=0)


class FlakyBackend(MockBackend):
    """前 n 次停止 / 卸力报错。"""

    def __init__(self, stop_failures=0, damp_failures=0):
        super().__init__()
        self.stop_failures, self.damp_failures = stop_failures, damp_failures

    async def stop(self):
        if self.stop_failures:
            self.stop_failures -= 1
            self.calls.append(("stop_failed",))
            raise AdapterError("SDK 3104")
        await super().stop()

    async def damp(self):
        if self.damp_failures:
            self.damp_failures -= 1
            self.calls.append(("damp_failed",))
            raise AdapterError("SDK 3104")
        await super().damp()


async def with_watchdog(c, secs):
    wd = asyncio.create_task(c.watchdog())
    await asyncio.sleep(secs)
    wd.cancel()
    await asyncio.gather(wd, return_exceptions=True)


def names(c):
    return [call[0] for call in c.backend.calls]


def test_failed_stop_is_retried_until_accepted():
    async def scenario():
        c = Controller(FlakyBackend(stop_failures=3), Settings())
        await c.handle(FWD)
        with pytest.raises(AdapterError):
            await c.handle(StopCmd())
        assert c.halt_pending and c.moving
        with pytest.raises(CommandRejected):
            await c.handle(FWD)  # 停止未确认前不接受新的运动
        await with_watchdog(c, 1.2)
        assert names(c)[-1] == "stop" and not c.halt_pending and not c.moving
        await c.handle(FWD)

    asyncio.run(scenario())


def test_watchdog_retries_its_own_failed_stop():
    async def scenario():
        c = Controller(FlakyBackend(stop_failures=1), Settings(watchdog_ms=100))
        await c.handle(FWD)
        await with_watchdog(c, 0.6)
        assert names(c) == ["move", "stop_failed", "stop"]

    asyncio.run(scenario())


def test_failed_estop_is_retried_with_plain_stop_as_fallback():
    async def scenario():
        events = []

        async def on_event(e):
            events.append(e.code)

        c = Controller(FlakyBackend(damp_failures=4), Settings(), on_event)
        with pytest.raises(AdapterError):
            await c.handle(EstopCmd())
        assert c.estop
        await with_watchdog(c, 2.5)
        assert "stop" in names(c) and names(c)[-1] == "damp"
        assert c.estop and not c.halt_pending
        assert events == ["stop_failed"]

    asyncio.run(scenario())


def test_cancelled_stop_is_finished_by_watchdog():
    async def scenario():
        gate = asyncio.Event()

        class Slow(MockBackend):
            async def stop(self):
                if not gate.is_set():
                    await gate.wait()
                await super().stop()

        c = Controller(Slow(), Settings())
        await c.handle(FWD)
        t = asyncio.create_task(c.handle(StopCmd()))
        await asyncio.sleep(0.01)
        t.cancel()
        await asyncio.gather(t, return_exceptions=True)
        assert c.halt_pending
        gate.set()
        await with_watchdog(c, 0.3)
        assert not c.halt_pending and names(c)[-1] == "stop"

    asyncio.run(scenario())


@pytest.mark.parametrize("action", ["no_such_skill", "hello"])
def test_action_stops_teleop_first(action):
    async def scenario():
        c = Controller(MockBackend(), Settings())
        await c.handle(FWD)
        try:
            await c.handle(ActionCmd(name=action))
        except AdapterError:
            pass
        assert names(c)[:2] == ["move", "stop"]

    asyncio.run(scenario())


@pytest.mark.parametrize("halt", [StopCmd(), EstopCmd()])
def test_move_waiting_for_skill_never_follows_a_halt(halt):
    async def scenario():
        gate = asyncio.Event()

        class Slow(MockBackend):
            async def prepare_move(self):
                await gate.wait()

        c = Controller(Slow(), Settings())
        move = asyncio.create_task(c.handle(FWD))
        await asyncio.sleep(0.01)
        await c.handle(halt)
        gate.set()
        await move
        assert "move" not in names(c)

    asyncio.run(scenario())


def test_moves_are_coalesced_to_the_latest():
    async def scenario():
        class Slow(MockBackend):
            async def move(self, *v):
                await asyncio.sleep(0.05)
                await super().move(*v)

        c = Controller(Slow(), Settings())
        moves = []
        for i in range(20):
            moves.append(asyncio.create_task(c.handle(MoveCmd(vx=0.01 * (i + 1), vy=0, wz=0))))
            await asyncio.sleep(0)
        await asyncio.gather(*moves)
        assert [call[1] for call in c.backend.calls] == [0.01, 0.2]

    asyncio.run(scenario())


def test_motion_needs_neutral_after_release():
    async def scenario():
        c = Controller(MockBackend(), Settings())
        await c.handle(EstopCmd())
        for _ in range(3):  # 摇杆一直推着
            with pytest.raises(CommandRejected):
                await c.handle(FWD)
        await c.handle(ReleaseEstopCmd())
        c.backend._mode = "stand"
        with pytest.raises(CommandRejected):
            await c.handle(FWD)
        await c.handle(ZERO)
        await c.handle(FWD)

    asyncio.run(scenario())


def test_stop_like_actions_and_down_allowed_in_estop():
    async def scenario():
        c = Controller(MockBackend(), Settings(estop_mode="stop"))
        await c.handle(EstopCmd())
        for name in ("stop", "stop_move", "damp"):
            await c.handle(ActionCmd(name=name))
        await c.handle(SetModeCmd(mode="down"))
        assert c.backend.calls[-1] == ("mode", "down") and c.estop
        with pytest.raises(CommandRejected):
            await c.handle(SetModeCmd(mode="stand"))

        # 已经卸力时不再重新上力
        damped = Controller(MockBackend(), Settings(estop_mode="damp"))
        await damped.handle(EstopCmd())
        await damped.handle(SetModeCmd(mode="down"))
        assert names(damped) == ["damp"]

    asyncio.run(scenario())


def test_local_estop_and_release_are_reported():
    async def scenario():
        events = []

        async def on_event(e):
            events.append(e.code)

        c = Controller(MockBackend(), Settings(), on_event)
        await c.handle(EstopCmd(), source="local_api")
        assert c.estop_source == "local_api"
        await c.handle(EstopCmd())  # 服务器重复急停不改变来源
        assert c.estop_source == "local_api"
        await c.handle(ReleaseEstopCmd(), source="local_api")
        assert events == ["estop", "estop_released"]

    asyncio.run(scenario())


# ───────── 与服务器的会话 ─────────


def welcome(**kw):
    return json.dumps(
        {
            "type": "welcome",
            "protocol": 1,
            "server_time": "2026-11-13T00:00:00Z",
            "estop": False,
            "telemetry_hz": 50,
            "max_speed_mps": 0.3,
            "max_yaw_rate": 0.6,
            "heartbeat_timeout_ms": 1000,
            **kw,
        }
    )


async def session(backend, server, controller=None):
    """连接本地假服务器并跑一次会话，返回 controller。"""
    c = controller or Controller(backend, Settings())
    link = ServerLink(c)
    c.on_event = link.emit_event
    async with serve(server, "127.0.0.1", 0) as srv:
        port = srv.sockets[0].getsockname()[1]
        async with connect(f"ws://127.0.0.1:{port}") as ws:
            link._ws = ws
            try:
                await asyncio.wait_for(link._session(ws), 5)
            except (TimeoutError, ConnectionClosed):
                pass
    return c


def test_hello_reports_estop_and_welcome_does_not_unlock():
    async def scenario():
        got = {}

        async def server(ws):
            got.update(json.loads(await ws.recv()))
            await ws.send(welcome(estop=False))
            await asyncio.sleep(0.1)

        c = Controller(MockBackend(), Settings())
        await c.trigger_estop("local_api")
        await session(c.backend, server, c)
        assert got["estop"] is True and got["estop_source"] == "local_api"
        assert c.estop

    asyncio.run(scenario())


def test_telemetry_survives_unexpected_error_and_policy_is_applied():
    async def scenario():
        class Broken(MockBackend):
            n = 0

            async def telemetry(self):
                self.n += 1
                if self.n == 1:
                    raise ValueError("坏帧")
                return await super().telemetry()

        seen = asyncio.Event()

        async def server(ws):
            await ws.recv()
            await ws.send(welcome(heartbeat_timeout_ms=3000))
            await ws.send(
                json.dumps(
                    {
                        "type": "policy",
                        "max_speed_mps": 0.1,
                        "max_yaw_rate": 0.2,
                        "lost_link_action": "down",
                        "heartbeat_timeout_ms": 3000,
                    }
                )
            )
            async for raw in ws:
                if isinstance(raw, str) and json.loads(raw)["type"] == "telemetry":
                    seen.set()
                    return

        c = await session(Broken(), server)
        assert seen.is_set()
        assert c.speed_limit == 0.1 and c.lost_link_action == "down"

    asyncio.run(scenario())
