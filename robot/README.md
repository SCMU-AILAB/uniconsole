# UniConsole Robot Agent（uniagent）

机器人代理通过 WebSocket 主动连接 UniConsole 服务端，负责命令回执、遥测、看门狗和断线停止。硬件适配器实现运动、技能和传感器接口。控制器统一执行急停和速度限制。

```bash
uv sync
cp .env.example .env             # 填 DEVICE_ID / DEVICE_TOKEN（注册设备时返回）
uv run uniagent                  # 默认 ADAPTER=mock，可在无硬件环境联调
uv run --extra video pytest      # 包含 WebRTC 测试
uv run ruff check src tests
```

服务端和本地 API 下发的指令都经 Controller 执行。本地 `/health`、`/info`、`/telemetry` 和 `/skills` 可用于调试。普通本地控制需配置 `LOCAL_API_TOKEN`。看门狗默认 300 ms，掉线后停止运动，重连后重新上报设备能力。

停止类指令的保证：

- 停止和急停一到，尚未发出的 move 全部作废；move 只保留最新一帧，不会排队。
- 硬件拒绝停止或急停时持续重试，期间不接受新的运动，并上报 `stop_failed` 事件。
- 遥控行走中收到姿态或技能指令，先停下再执行。
- 解除急停后须先松开摇杆（零速，或 300 ms 无 move）才能再次运动。
- 急停状态随 `hello` 上报；重连后是否解除由服务器核对后明确下发，不会因为 `welcome` 自动解锁。

真实设备的接入和 SDK 安装见 [适配器文档](docs/adapters/)。

## 接入新的机器人

1. 实现 `uniagent.adapters.RobotBackend`。适配器实现 `connect`、`info`、`stop` 和 `telemetry`，按设备能力实现 `move`、`set_mode`、`action` 和传感器接口。`stop` 应能中断普通动作，且可以被重复调用。接管遥控前需要等待的工作（如取消技能）放在 `prepare_move`，`move` 本身必须立即下发。技能内部会自行发速度的适配器需按 `set_velocity_cap` 限幅。适配器可提供硬件对应的 `emergency_stop`，默认调用自身的 `stop`。
2. 提供一个接收 `Settings`、返回 `RobotBackend` 的工厂。设备 SDK、单位转换、动作映射和厂商配置放在该适配器中。可从 `Settings.model` 读取可选的显示机型覆盖值。
3. 在适配器所在的 Python 包中注册入口。将包安装到与 `uniagent` 相同的 Python 环境，再设置 `ADAPTER=my_robot`。项目内的适配器也使用相同的注册方式。

   ```toml
   [project.entry-points."uniagent.adapters"]
   my_robot = "my_robot.adapter:create"
   ```

4. `capabilities`、`skills()` 和 `sensors()` 描述该设备实际提供的能力。WebRTC 适配器声明 `webrtc`，在 `sensors().cameras` 中给可播放相机设置稳定的 `id`，并实现 `camera_frame(stream)` 读取其最新 JPEG。可用相机按上报顺序排列，第一路作为默认，单个会话播放一路。开启视频需 `uv sync --extra video` 和 `VIDEO_ENABLED=1`。雷达适配器声明 `pointcloud` 并实现 `pointcloud()` 返回以米为单位的二维点，+x 向右，+y 向前。

以注册设备时指定的 ID、型号和类型作为平台信息。适配器和服务器之间的数据格式见 [API 与实时协议](../server/docs/API.md)。
