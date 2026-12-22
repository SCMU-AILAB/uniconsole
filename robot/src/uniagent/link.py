"""与服务器的长连接：机器人主动外连（适配 NAT / 4G），断线指数退避重连。

上行：hello → telemetry（按服务器要求的频率）/ ack / event / pong
下行：welcome → command / ping
"""

import asyncio
import logging
import struct
import time

from pydantic import BaseModel, ValidationError
from websockets.asyncio.client import ClientConnection, connect
from websockets.exceptions import ConnectionClosed, InvalidStatus

from .adapters import AdapterError
from .controller import CommandRejected, Controller
from .protocol import (
    Ack,
    CommandMsg,
    Event,
    Hello,
    MoveCmd,
    Ping,
    PolicyMsg,
    Pong,
    ServerMessageAdapter,
    StateMsg,
    TelemetryMsg,
    WebrtcClose,
    WebrtcCloseUp,
    WebrtcIce,
    WebrtcOffer,
    Welcome,
    ZonesMsg,
)

log = logging.getLogger(__name__)

# 上行发送超过这么久说明链路已堵死：断开连接，按断线处理（停止运动）
SEND_TIMEOUT_S = 1.0


class ServerLink:
    def __init__(self, controller: Controller) -> None:
        self.controller = controller
        self.settings = controller.settings
        self.connected = False
        self.last_error: str | None = None
        self._ws: ClientConnection | None = None
        self._send_lock = asyncio.Lock()
        self._telemetry_hz = self.settings.telemetry_hz
        self._heartbeat_s = 1.5
        self._commands: set[asyncio.Task] = set()
        self._pong: asyncio.Task | None = None
        self.video = None
        if self.settings.video_enabled:
            try:
                from .video import VideoSessions

                self.video = VideoSessions(controller.backend, self.settings, self.send)
            except ImportError:
                log.error("未安装视频依赖：uv sync --extra video")

    async def send(self, msg: BaseModel) -> None:
        ws = self._ws
        if ws is None:
            return
        await self._send_raw(ws, msg.model_dump_json())

    async def _send_raw(self, ws, data: str | bytes) -> None:
        try:
            async with asyncio.timeout(SEND_TIMEOUT_S), self._send_lock:
                await ws.send(data)
        except TimeoutError:
            log.error("上行发送超过 %.1f 秒未完成，断开重连", SEND_TIMEOUT_S)
            transport = getattr(ws, "transport", None)
            if transport is not None:
                transport.abort()  # 接收循环随即退出并停止运动
            raise

    async def emit_event(self, event: Event) -> None:
        """供 Controller 回调：本地事件上报（断线时丢弃）。"""
        try:
            await self.send(event)
        except (ConnectionClosed, TimeoutError):
            pass

    async def run_forever(self) -> None:
        if not (self.settings.device_id and self.settings.device_token):
            log.error("未配置 DEVICE_ID / DEVICE_TOKEN，不连接服务器（仅本地 API 可用）")
            return
        backoff = 1.0
        headers = {
            "Authorization": f"Bearer {self.settings.device_token}",
            "X-Device-Id": self.settings.device_id,
        }
        while True:
            try:
                async with connect(
                    self.settings.server_url,
                    additional_headers=headers,
                    ping_interval=None,  # 使用应用层 ping
                    open_timeout=5,
                    close_timeout=2,
                    max_queue=64,
                ) as ws:
                    self._ws = ws
                    backoff = 1.0
                    await self._session(ws)
            except InvalidStatus as e:
                self.last_error = f"服务器拒绝连接：HTTP {e.response.status_code}"
                log.error(self.last_error)
            except (TimeoutError, OSError, ConnectionClosed) as e:
                self.last_error = f"连接中断：{e!r}"
                log.warning(self.last_error)
            except Exception as e:
                self.last_error = f"未知错误：{e!r}"
                log.exception("服务器连接异常")
            finally:
                was_connected = self.connected
                self._ws = None
                self.connected = False
                if was_connected:
                    await self.controller.on_link_lost()
            await asyncio.sleep(backoff)
            backoff = min(backoff * 2, 30.0)

    async def _session(self, ws: ClientConnection) -> None:
        backend = self.controller.backend
        can_stream_video = self.video is not None and bool(backend.camera_stream_ids())
        await self.send(
            Hello(
                capabilities=[c for c in backend.capabilities if c != "webrtc" or can_stream_video],
                skills=backend.skills(),
                sensors=backend.sensors(),
                estop=self.controller.estop,
                estop_source=self.controller.estop_source,
                **backend.info(),
            )
        )

        welcome = ServerMessageAdapter.validate_json(await asyncio.wait_for(ws.recv(), timeout=5))
        if not isinstance(welcome, Welcome):
            raise TypeError(f"期望 welcome，收到 {welcome!r}")
        self._apply_policy(welcome)
        # welcome.estop = false 不代表可以解锁：是否解除由服务器核对 hello 里的急停状态后，
        # 用 release_estop 指令明确下发
        if welcome.estop and not self.controller.estop:
            try:
                await self.controller.trigger_estop(source="server")
            except AdapterError:
                pass  # 标志已置，看门狗会继续重试；仍要保持连接
        self._telemetry_hz = max(1, min(welcome.telemetry_hz, 50))
        self.connected = True
        self.last_error = None
        log.info("已连接服务器 %s（遥测 %d Hz）", self.settings.server_url, self._telemetry_hz)

        telemetry = asyncio.ensure_future(self._telemetry_loop())
        cloud = asyncio.ensure_future(self._pointcloud_loop())
        try:
            await self.send(StateMsg(status="online"))
            while True:
                # TCP 半开连接不会触发 close；按服务端心跳策略主动断开并停止。
                raw = await asyncio.wait_for(ws.recv(), self._heartbeat_s)
                await self._on_message(raw)
        finally:
            self.connected = False
            self._ws = None
            pending = [telemetry, cloud, *self._commands, *([self._pong] if self._pong else [])]
            for task in pending:
                task.cancel()
            await asyncio.gather(*pending, return_exceptions=True)
            self._commands.clear()
            # 在 WebSocket close 握手之前停止，不能让网络超时延迟硬件停止。
            try:
                await self.controller.on_link_lost()
            finally:
                if self.video is not None:
                    await self.video.close_all()

    def _apply_policy(self, p: Welcome | PolicyMsg) -> None:
        self.controller.apply_server_limits(p.max_speed_mps, p.max_yaw_rate)
        self.controller.lost_link_action = p.lost_link_action
        self._heartbeat_s = max(0.1, p.heartbeat_timeout_ms / 1000)

    async def _pointcloud_loop(self, hz: float = 5.0) -> None:
        """点云二进制帧：[ts i64 LE][N × (f32 x, f32 y) LE]，后端不支持时直接退出。"""
        while True:
            try:
                pts = await self.controller.backend.pointcloud()
            except Exception:
                log.exception("读取点云失败")
                await asyncio.sleep(1.0)
                continue
            if pts is None:
                if "pointcloud" not in self.controller.backend.capabilities:
                    return
                await asyncio.sleep(1.0 / hz)
                continue
            ws = self._ws
            if ws is not None:
                frame = struct.pack("<q", int(time.time() * 1000)) + b"".join(
                    struct.pack("<ff", x, y) for x, y in pts
                )
                await self._send_raw(ws, frame)
            await asyncio.sleep(1.0 / hz)

    async def _telemetry_loop(self) -> None:
        period = 1.0 / self._telemetry_hz
        while True:
            try:
                t = await self.controller.backend.telemetry()
                await self.send(TelemetryMsg(**t.model_dump()))
            except (ConnectionClosed, TimeoutError):
                return  # 连接已断，由会话收尾
            except AdapterError as e:
                log.debug("读取遥测失败：%s", e)
            except Exception:
                # 单帧异常不能让遥测永久停掉，否则设备仍显示在线但数据不再更新
                log.exception("遥测异常，跳过本帧")
                await asyncio.sleep(1.0)
            await asyncio.sleep(period)

    async def _on_message(self, raw) -> None:
        try:
            msg = ServerMessageAdapter.validate_json(raw)
        except ValidationError as e:
            log.warning("无法解析服务器消息：%s", e)
            return

        if isinstance(msg, Ping):
            # 不在接收循环里等发送：上行堵塞时仍要能收到停止 / 急停
            if self._pong is None or self._pong.done():
                self._pong = asyncio.create_task(self._reply_pong(msg.nonce))
        elif isinstance(msg, CommandMsg):
            # 不阻塞接收循环：SDK 调用可能耗时，急停必须能及时进来
            task = asyncio.create_task(self._execute(msg))
            self._commands.add(task)
            task.add_done_callback(self._commands.discard)
        elif isinstance(msg, PolicyMsg):
            self._apply_policy(msg)
            log.info("安全策略更新：限速 %.2f m/s", msg.max_speed_mps)
        elif isinstance(msg, ZonesMsg):
            self.controller.zones = msg.zones
            log.info("收到电子围栏 %d 个", len(msg.zones))
        elif isinstance(msg, WebrtcOffer):
            if self.video is not None:
                await self.video.offer(msg)
            else:
                self._spawn_send(WebrtcCloseUp(session_id=msg.session_id, reason="机器人端相机未启用"))
        elif isinstance(msg, WebrtcIce) and self.video is not None:
            self.video.ice(msg)
        elif isinstance(msg, WebrtcClose) and self.video is not None:
            # close 可能等待媒体线程；不得阻塞心跳与 Stop 接收。
            self.video.request_close(msg.session_id)

    def _spawn_send(self, msg: BaseModel) -> None:
        task = asyncio.create_task(self._send_quietly(msg))
        self._commands.add(task)
        task.add_done_callback(self._commands.discard)

    async def _send_quietly(self, msg: BaseModel) -> None:
        try:
            await self.send(msg)
        except (ConnectionClosed, TimeoutError, OSError):
            pass

    async def _reply_pong(self, nonce: int) -> None:
        await self._send_quietly(Pong(nonce=nonce))

    async def _execute(self, msg: CommandMsg) -> None:
        cmd = msg.command
        try:
            await self.controller.handle(cmd)
            ok, error = True, None
        except (CommandRejected, AdapterError) as e:
            ok, error = False, str(e)
        except Exception as e:
            log.exception("执行指令失败")
            ok, error = False, f"内部错误：{e}"
        # 高频 move 不回执（服务器也不等待），失败时才上报
        if isinstance(cmd, MoveCmd) and ok:
            return
        await self._send_quietly(Ack(cmd_id=msg.cmd_id, ok=ok, error=error))
