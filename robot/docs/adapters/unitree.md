# 宇树 Go2 适配器

`ADAPTER=unitree` 选择宇树 Go2 适配器。它通过 Go2Agent 的 Skill Runtime 执行动作，共享已有 DDS 连接采集相机与雷达。

## 配置

将以下适配器配置填入 `robot/.env`，并按通用文档填写设备接入参数。

```dotenv
ADAPTER=unitree
UNITREE_NETWORK_INTERFACE=eth0
UNITREE_DOMAIN_ID=0
UNITREE_SIMULATED=0
UNITREE_MAX_FORWARD=0.3
UNITREE_MAX_LATERAL=0.3
UNITREE_MAX_YAW=0.6
# 可选：留空采用适配器的默认阻尼急停，也可显式填写 damp 或 stop。
ESTOP_MODE=
```

原有 `ADAPTER=go2agent`、`NETWORK_INTERFACE`、`DOMAIN_ID`、`GO2AGENT_SIMULATED`、`GO2_MAX_FORWARD`、
`GO2_MAX_LATERAL` 和 `GO2_MAX_YAW` 仍可使用。若新旧字段同时配置，优先读 `UNITREE_*`。

## 真机（Go2）

```bash
uv sync --extra go2              # 拉取 Go2Agent（git 依赖）
# 另需在狗端安装 Go2Agent 依赖的原生 unitree_sdk2_cpp bindings（同级项目 unitree_sdk2_bindings）
ADAPTER=unitree UNITREE_NETWORK_INTERFACE=eth0 uv run uniagent
```

开发机上可用 `ADAPTER=unitree UNITREE_SIMULATED=1` 走 Go2Agent 的 `SimulatedRobotAdapter`，
验证技能目录与指令映射而不连接 DDS。

注意：

- 同一台狗上 **只能有一个 DDS 所有者**。uniagent 以 `unitree` 模式运行时，不要同时启动 Go2Agent 的
  `app.api` / `app.main` / `app.perception`。
- Go2Agent 默认应用限速前后 / 横移 0.3 m/s、转向 0.6 rad/s，且越界直接拒绝；Controller 会把速度限幅到
  `min(服务器策略, 速度档位, UNITREE_MAX_*)`，可通过 `.env` 中的 `UNITREE_MAX_FORWARD` 等放宽。
- 电量、电压、电流、关节温度、足端力和角速度来自只读订阅 `rt/lowstate`（`UNITREE_LOWSTATE=0` 可关闭）。
  bindings 没有 `idl.go2.LowState` 时自动跳过，对应字段为空并列在 `extra.unavailable`。**尚未在真机验证。**
- 单次 SDK 调用无法中断，急停最多等待一次正在执行的调用（上限 `UNITREE_SDK_TIMEOUT`，默认 2 秒）。
- 遥测不含 `map_id`：位置是里程计坐标，不是地图坐标，因此电子围栏和地图任务对 Go2 不生效。
- SDK 返回 0 只表示命令被接受，不代表动作物理完成。软件急停（`damp` / `stop_move`）不是物理急停，现场必须备好遥控器。

## 已有 Go2Agent 环境的部署

狗端已有可用的 Go2Agent 与原生 bindings 时，优先复用该环境（不会更新 Go2Agent 或覆盖其本地修改）：

1. 将 `robot/` 同步到狗端 `~/uniconsole/robot`，排除 `.env`、`.venv` 和缓存。
2. 创建权限为 `600` 的 `.env`，填写服务器注册设备返回的 `DEVICE_ID` / `DEVICE_TOKEN`。
   使用 `ADAPTER=unitree`、`UNITREE_NETWORK_INTERFACE=eth0`、`API_HOST=127.0.0.1`、`API_PORT=18000`。
   `ESTOP_MODE=stop` 使用 StopMove；若现场选择阻尼卸力，则配置 `damp`。
3. 确认没有其他 Go2Agent / DDS 控制进程，然后运行：

   ```bash
   cd ~/uniconsole/robot
   bash deploy/install-local-go2.sh ~/Go2Agent
   loginctl enable-linger "$USER"  # 使用户服务在退出 SSH 后及开机时继续运行
   systemctl --user status uniagent
   journalctl --user -u uniagent -n 50
   curl http://127.0.0.1:18000/health
   ```

安装脚本使用 Go2Agent 同版本 Python，在独立 uv 环境中引用原有 site-packages 和源码。
日常更新后使用 `systemctl --user restart uniagent`，停止使用 `systemctl --user stop uniagent`。
不要同时手动启动第二个 uniagent。

长连接在服务端指定的心跳超时后立即清理指令任务并停止；重连不会重放旧指令。
服务退出会等待网络任务结束、执行停止，再关闭 DDS。遥测缺失时不发送模拟帧。

2026-11-13 真机联调：ARM64 狗端、eth0 DDS、设备 `go2-cf-01`，验证真实姿态/位置上传、
StopMove 回执和急停演练回执。回执表示 SDK 接受命令，走动/起身未在本次联调中执行。
前置相机和真实雷达点云现已接入。

本次部署的后端与狗端同网段：狗端 `192.168.31.74`，后端 `192.168.31.144:8800`。
代理使用 `ws://192.168.31.144:8800/api/v1/robot/ws`，避免经过公网 FRP 转发。
现场网络仍可能丢包，触发停止与重连。`extra.unavailable` 标明没有数据的字段；实际模式未知时 `mode=null`。
前端联调步骤与验证范围见 [宇树实机联调](../../../frontend/docs/adapters/unitree.md)。

## 前置相机

采集复用 Go2Agent 的 `perception.go2_front.Go2FrontCamera`，其工作线程只使用已有 DDS 连接，
不会初始化或释放 DDS，也不会执行动作。旧版 Go2Agent 需要包含 `a080029` 提交
（`feat/uniconsole-front-camera` 分支）；本次狗端已补入该模块，保留原有其他修改。

```bash
uv sync --extra video
# 在 .env 设置（部署脚本已安装 video 可选依赖）：
# VIDEO_ENABLED=1
# VIDEO_FPS=10
# VIDEO_WIDTH=640
# VIDEO_MAX_SESSIONS=2
systemctl --user restart uniagent
```

`front` 是目前唯一真实相机流。默认输出 640 像素宽、10 帧/秒，最多两位观看者共享采集和解码。
JPEG 解码和视频编码在工作线程执行；发送端丢弃积压帧，控制心跳与 Stop 不等待视频协商。
相机 5 秒没有新帧会关闭视频并返回原因，信令断开会关闭所有媒体连接。普通关页也会释放该观看会话。
`/health` 的 `video_sessions` 和 `camera_frame_age_ms` 用于检查观看会话与采集新鲜度。

WebRTC 信令沿用后端鉴权，媒体直接连接狗端；跨网段且无法直连时，需要在后端配置可达的 TURN
（`TURN_URLS` / `TURN_SECRET`），仅转发 HTTP/WebSocket 的 FRP 不会转发视频 UDP。
公网 TURN 已部署，配置和端口说明见 [TURN 部署](../../../server/deploy/turn.md)。

视频回归测试：`uv run --extra video pytest`。本地测试用生成图像和假相机，不连接真实 DDS。

## 雷达点云

设置 `LIDAR_ENABLED=1`，并先安装 Go2Agent 的 `perception.go2_lidar.Go2Lidar` 模块。
旧版布局对应 `feat/uniconsole-front-camera` 分支提交 `6e47beb`，本次狗端已部署。
它共享已有 DDS，优先订阅 `rt/utlidar/cloud_deskewed`，其次为 `rt/utlidar/cloud`；
缺失原始点云时可使用 `rt/utlidar/height_map_array`，界面会明确标注为「高程图障碍投影」。
`odom` 数据使用新鲜且同坐标系的 `rt/utlidar/robot_pose` 转为机器人坐标，+x 朝右、+y 朝前，单位米。
未知坐标系或数据超过 1 秒不发送；解析在工作线程执行，不创建第二个 DDS 所有者。

目前输出二维俯视投影，保留原始点云中的地面点，不代表避障判断，也不包含三维建图。
最多每秒 5 帧、每帧 6,000 点，使用已鉴权 WebSocket，经公网后端转发，无需单独开放雷达端口。
前端仅在有人观看时订阅，断线或 2 秒无新帧后清空旧点；狗端短暂缺帧后自动恢复发送。
`/health` 和遥测 `extra.lidar` 提供 source、age_ms、points、DDS 话题计数与错误状态。
本次真机实际来源为去畸变 PointCloud2，每帧约 5,600 点。
