# UniConsole 控制台

机器人管理与联控的跨平台客户端（macOS / Windows / Linux / iOS / Android），Flutter + Riverpod。

```bash
flutter pub get
flutter run -d macos        # 或 linux / windows / 手机
```

登录页填写服务器地址：域名和公网 IP 默认走 https，内网地址默认走 http。公网明文地址会显示警告，
启用 HTTPS 的方法见 [`../server/deploy/https.md`](../server/deploy/https.md)。

## 结构

| 目录 | 内容 |
|---|---|
| `lib/core/` | 主题 tokens、通用控件、布局 |
| `lib/features/` | 按页面划分的界面与页面状态 |
| `lib/data/repositories/` | 数据接口（界面只依赖这一层） |
| `lib/data/api/` | 真实后端实现（登录后使用） |
| `lib/data/mock/` | 演示数据（测试与截图使用） |
| `design/` | 设计稿与 `HANDOFF.md` |

`lib/data/providers.dart` 决定用哪套实现：有真实会话就**全部**走真实后端，不会混入演示数据。
后端还不支持的能力由 Repository 上的开关声明，界面据此隐藏按钮或标注「尚未接入」：
`remoteOps`（升级 / 重启 / 终端）、`canRemap`（重新建图）、`supportsFormationMotion`（编队运动）、
`unavailable`（智能体）、`audioSupported`（实时对讲）、`supportsGamepad`（实体手柄）。

操作失败必须让人看到：在界面里用 `ref.guard(() => repo.xxx())`，失败时弹出服务器给的原因。

## 测试

```bash
dart format lib test && flutter analyze
flutter test
tool/console_e2e.sh         # 对着真服务端走一遍：临时数据库 + 模拟机器人，只用本机
```

`test/features/live_pages_test.dart` 用真实会话打开每个页面，覆盖空服务器、字段缺省、服务器出错三种情况。

## 发布

- Android：在 `android/key.properties` 写 `storeFile`、`storePassword`、`keyAlias`、`keyPassword`（不进仓库）。
  没有这个文件时 release 会用调试签名，只能本机试跑。
- 深链：`uniconsole://invite/<token>` 打开邀请，`uniconsole://replay/<录制 id>?t=<秒>` 打开回放。
