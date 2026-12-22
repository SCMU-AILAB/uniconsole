# UniConsole Robot Agent — Agent 指南

运行在机器人端的代理，采用 FastAPI 与 WebSocket，硬件通过独立适配器接入。Python 3.12，用 **uv** 管理。

> **一定不要将自己加入仓库的 contributor。** 不要在提交信息、作者字段、`pyproject.toml` 的 `authors`、
> README 或任何文件中添加 AI / Agent 的署名或 Co-Authored-By。

## 常用命令

```bash
uv sync                    # 安装通用依赖（含 dev 组）
uv run uniagent            # 读取当前目录 .env；默认 ADAPTER=mock
uv run pytest
uv run ruff check src tests && uv run ruff format src tests
uv add <pkg>               # 加依赖只用 uv，不要用 pip，不要手写 requirements.txt
```

## 结构

```
src/uniagent/
  protocol.py        与 server/crates/protocol/src/lib.rs 一一对应的消息模型（改动必须两边同步）
  config.py          环境变量配置
  controller.py      安全核心：急停、限幅、300 ms 看门狗、断线停止、停止失败重试 —— 所有指令必经
  notify.py          systemd 看门狗心跳
  link.py            外连服务器、hello / welcome、遥测循环、指令回执、指数退避重连
  api.py             FastAPI：/health /info /skills /telemetry /commands /estop
  adapters/
    base.py          RobotBackend 异步接口
    mock.py          模拟机器人
tests/
```

## 约定

- 厂商 SDK、动作转换、传感器读取和配置放在具体适配器内。新增适配器在 `uniagent.adapters` 入口组注册。
- 安全优先。急停和停止不能被普通指令阻塞。所有运动指令必经 Controller 的急停判断和限幅，保留看门狗与断线停止。
- Controller 按 `min(服务器策略, 速度档位, 适配器上限)` 限幅，各适配器负责单位与坐标转换。
- SDK 返回成功表示命令被接受。真机物理行为需要现场确认。
- 无硬件测试使用 mock 或适配器模拟器。
- 硬件专用部署与约定见对应适配器文档。
