"""UnitreeAdapter：用 Go2Agent 的 SimulatedRobotAdapter 验证技能映射（不连接 DDS）。

需要 `uv sync --extra go2`；未安装时跳过。
"""

import asyncio
import time

import pytest

pytest.importorskip("core.runtime", reason="Go2Agent 未安装（uv sync --extra go2）")

from uniagent.adapters import AdapterError, create_backend
from uniagent.adapters.unitree import UnitreeAdapter
from uniagent.config import Settings
from uniagent.controller import Controller
from uniagent.protocol import ActionCmd, EstopCmd, MoveCmd, SetModeCmd, StopCmd


def run(coro):
    return asyncio.new_event_loop().run_until_complete(coro)


@pytest.fixture
def backend():
    return UnitreeAdapter(simulated=True)


def test_skill_catalog_from_go2agent(backend):
    skills = {skill["name"]: skill for skill in backend.skills()}
    assert {"stop", "hello", "heart", "stand_up", "damp"} <= skills.keys()
    assert skills["switch_avoid_mode"]["control"] == {"role": "obstacle_avoidance", "interaction": "button"}


def test_mode_maps_to_skill(backend):
    run(backend.set_mode("stand"))
    assert ("loco_action", ("stand_up", {})) in backend.robot.events


def test_action_and_unknown_skill(backend):
    run(backend.action("heart", {}))
    assert ("loco_action", ("heart", {})) in backend.robot.events
    with pytest.raises(AdapterError):
        run(backend.action("backflip_xxx", {}))


def test_controller_clamps_to_go2agent_limits(backend):
    c = Controller(backend, Settings())
    run(c.handle(SetModeCmd(mode="balance")))
    run(c.handle(MoveCmd(vx=0.8, vy=0.0, wz=-2.0)))  # normal 档 0.8，但 Go2Agent 上限 0.3 / 0.6
    assert backend.robot.events[-1] == ("move_velocity", (0.3, 0.0, -0.6))
    run(c.handle(StopCmd()))
    assert backend.robot.events[-1][0] == "stop"
    run(c.handle(ActionCmd(name="hello")))


def test_telemetry_simulated(backend):
    t = run(backend.telemetry())
    assert t.battery is None and t.extra["hardware"] is False


def test_legacy_adapter_settings_and_current_override(monkeypatch):
    monkeypatch.setenv("GO2AGENT_SIMULATED", "1")
    monkeypatch.setenv("GO2_MAX_FORWARD", "0.2")
    old = create_backend(Settings(adapter="go2agent"))
    assert isinstance(old, UnitreeAdapter)
    assert old.limits.forward_m_s == 0.2
    assert old.default_estop_mode == "damp"

    monkeypatch.setenv("UNITREE_SIMULATED", "1")
    monkeypatch.setenv("UNITREE_MAX_FORWARD", "0.1")
    current = create_backend(Settings(adapter="unitree"))
    assert current.limits.forward_m_s == 0.1


# ───────── 真实 UnitreeGo2Adapter + 假 SDK ─────────


class FakeSport:
    """记录原生调用；delays 为阻塞秒数。"""

    def __init__(self):
        self.calls, self.delays = [], {}

    def set_timeout(self, seconds): ...

    def init(self): ...

    def __getattr__(self, name):
        if name.startswith("_"):
            raise AttributeError(name)

        def call(*args):
            self.calls.append((name, args))
            time.sleep(self.delays.get(name, 0))
            return 0

        return call


async def hardware():
    from types import SimpleNamespace

    from robot import Go2Bindings, UnitreeGo2Adapter, UnitreeGo2Config

    sport = FakeSport()
    channel = SimpleNamespace(initialize=lambda *a, **k: None, release=lambda: None)
    backend = UnitreeAdapter(simulated=True)
    backend.robot = UnitreeGo2Adapter(UnitreeGo2Config(), bindings=Go2Bindings(channel, lambda: sport))
    await backend.robot.connect()
    return Controller(backend, Settings()), sport


def test_estop_is_not_queued_behind_slow_moves():
    async def scenario():
        c, sport = await hardware()
        sport.delays["move"] = 0.1
        moves = []
        for _ in range(20):  # 约 50 Hz，远快于 SDK
            moves.append(asyncio.create_task(c.handle(MoveCmd(vx=0.3, vy=0, wz=0))))
            await asyncio.sleep(0.02)
        started = time.monotonic()
        await c.handle(EstopCmd())
        elapsed = time.monotonic() - started
        await asyncio.gather(*moves, return_exceptions=True)
        assert sport.calls[-1][0] == "damp"
        assert elapsed < 0.25  # 最多等一次正在执行的 move

    asyncio.run(scenario())


def test_move_never_reaches_sdk_after_halt():
    async def scenario():
        c, sport = await hardware()
        for i in range(60):
            sport.calls.clear()
            sport.delays["hello"] = 0.004
            skill = asyncio.create_task(c.handle(ActionCmd(name="hello")))
            await asyncio.sleep(0.001)
            moves = [asyncio.create_task(c.handle(MoveCmd(vx=0.3, vy=0, wz=0))) for _ in range(3)]
            await asyncio.sleep(i % 12 * 0.0005)
            await c.handle(StopCmd())
            await asyncio.gather(skill, *moves, return_exceptions=True)
            order = [n for n, _ in sport.calls]
            assert order[-1] == "stop_move", order

    asyncio.run(scenario())


def test_stop_is_not_overtaken_by_a_new_skill():
    async def scenario():
        c, sport = await hardware()
        sport.delays["hello"] = 0.05
        first = asyncio.create_task(c.handle(ActionCmd(name="hello")))
        await asyncio.sleep(0.01)
        started = time.monotonic()
        stop = asyncio.create_task(c.handle(StopCmd()))
        await asyncio.sleep(0.005)
        late = asyncio.create_task(
            c.handle(ActionCmd(name="move", params={"forward_m_s": 0.3, "duration_s": 2.0}))
        )
        await stop
        assert time.monotonic() - started < 0.5
        await asyncio.gather(first, late, return_exceptions=True)
        assert "move" not in [n for n, _ in sport.calls]

    asyncio.run(scenario())


def test_skill_speed_respects_policy():
    async def scenario():
        c, sport = await hardware()
        c.apply_server_limits(0.1, 0.2)
        await c.handle(
            ActionCmd(name="move", params={"forward_m_s": 0.3, "yaw_rad_s": 0.6, "duration_s": 0.1})
        )
        assert next(a for n, a in sport.calls if n == "move") == (0.1, 0.0, 0.2)

    asyncio.run(scenario())


def test_parse_lowstate():
    from types import SimpleNamespace as NS

    from uniagent.adapters.unitree_lowstate import parse_lowstate

    msg = NS(
        bms_state=NS(soc=73, cycle=12, bq_ntc=(30, 31)),
        power_v=29.41,
        power_a=1.234,
        motor_state=[NS(temperature=i) for i in range(20)],
        foot_force=(10, 20, 30, 40),
        imu_state=NS(gyroscope=(0.1, 0.2, 0.3), accelerometer=(0.0, 0.1, 9.8)),
    )
    d = parse_lowstate(msg)
    assert (d["battery"], d["voltage"], d["current"], d["battery_temp"]) == (73, 29.41, 1.23, 31)
    assert d["joint_temps"] == [[3, 4, 5], [0, 1, 2], [9, 10, 11], [6, 7, 8]]  # FL FR RL RR
    assert d["foot_forces"] == [20, 10, 40, 30] and d["wz"] == 0.3
    # 字段缺失或还没有电池数据时留空，不能报 0%
    assert "battery" not in parse_lowstate(NS(bms_state=NS(soc=0), power_v=0.0))
    assert parse_lowstate(NS()).get("battery") is None
