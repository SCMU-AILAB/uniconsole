import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uniconsole/data/api/api_client.dart';
import 'package:uniconsole/data/api/live_agent_repository.dart';
import 'package:uniconsole/data/api/live_alert_repository.dart';
import 'package:uniconsole/data/api/live_fleet_repository.dart';
import 'package:uniconsole/data/api/live_maintenance_repository.dart';
import 'package:uniconsole/data/api/live_mission_repository.dart';
import 'package:uniconsole/data/api/live_preferences_repository.dart';
import 'package:uniconsole/data/api/live_recording_repository.dart';
import 'package:uniconsole/data/api/live_robot_repository.dart';
import 'package:uniconsole/data/api/live_safety_repository.dart';
import 'package:uniconsole/data/models/models.dart';
import 'package:uniconsole/features/fleet/choreography_editor.dart';

/// 告警、任务、联调、录制、运维、播报、设置的真实数据仓库对着真服务端走一遍。
///
/// 会新建数据、触发全局急停，**只能对着临时数据库和模拟机器人运行**：
/// `frontend/tool/console_e2e.sh` 会准备好这些再运行本测试。
void main() {
  final env = Platform.environment;
  final base = env['UNICONSOLE_E2E_CONSOLE_URL'];
  final device = env['UNICONSOLE_E2E_DEVICE'] ?? '';
  final skip = base == null ? '需要 frontend/tool/console_e2e.sh 准备环境' : null;

  late ApiClient api;
  late LiveRobotRepository robot;

  setUpAll(() async {
    if (base == null) return;
    HttpOverrides.global = null;
    // 测试环境默认是 Android（导出只给链接），这里验证桌面的直接下载。
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    api = ApiClient(base: apiBase(base)!, token: env['UNICONSOLE_E2E_TOKEN']);
    robot = LiveRobotRepository(api);
    await robot
        .watchDevices()
        .firstWhere((l) => l.any((d) => d.id == device && d.status.isOnline))
        .timeout(const Duration(seconds: 15));
  });
  tearDownAll(() {
    if (base == null) return;
    debugDefaultTargetPlatformOverride = null;
    robot.dispose();
    api.close();
  });

  Future<T> until<T>(Stream<T> s, bool Function(T) ok) =>
      s.firstWhere(ok).timeout(const Duration(seconds: 20));

  test('设备：注册后拿到令牌，重复注册报错', () async {
    const draft = DeviceDraft(
      id: 'spare-01',
      name: 'Spare',
      model: 'Test Dog',
      kind: DeviceKind.dog,
    );
    expect(await robot.addDevice(draft), isNotEmpty);
    await until(robot.watchDevices(), (l) => l.any((d) => d.id == 'spare-01'));
    await expectLater(robot.addDevice(draft), throwsA(isA<ApiException>()));
  }, skip: skip);

  test('任务：点位坐标往返不变，播报动作带技能参数', () async {
    final repo = LiveMissionRepository(robot);
    const draft = MapDraft(
      id: 'hall',
      name: '一层大厅',
      width: 40,
      height: 20,
      origin: Offset(-10, -5),
    );
    await repo.addMap(draft);
    await expectLater(repo.addMap(draft), throwsA(isA<ApiException>()));
    final map = (await until(repo.watchMaps(), (l) => l.isNotEmpty)).single;
    expect(map.origin, const Offset(-10, -5));
    expect(map.toMeters(const Offset(0, 100)), const Offset(-10, -5));
    await repo.addCharger(map.id, const Offset(25, 75));
    final charged = await until(
      repo.watchMaps(),
      (l) => l.single.chargers.isNotEmpty,
    );
    expect(charged.single.chargers.single, const Offset(25, 75));

    final id = await repo.addMission('巡检', map.id);
    await repo.configure(
      id,
      assignee: MissionAssignee(deviceId: device),
      schedule: '每天 23:59',
    );
    await repo.setWaypoints(id, const [
      Waypoint(
        name: '门口',
        position: Offset(30, 40),
        yaw: 90,
        stay: Duration(seconds: 1),
        actions: [
          WaypointAction('播报', '你好', skill: 'say', params: {'text': '你好'}),
        ],
      ),
    ]);
    final m = (await until(
      repo.watchMissions(),
      (l) => l.any((m) => m.waypoints.isNotEmpty),
    )).single;
    expect(m.assignee.deviceId, device);
    expect(m.schedule, '每天 23:59');
    final w = m.waypoints.single;
    expect(w.position.dx, closeTo(30, 0.01));
    expect(w.position.dy, closeTo(40, 0.01));
    expect(w.yaw, 90);
    expect(w.actions.single.skill, 'say');
    expect(w.actions.single.params, {'text': '你好'});
    await until(repo.watchSchedule(), (l) => l.any((b) => b.missionId == id));

    await repo.setState(id, MissionState.running);
    await repo.setState(id, MissionState.paused);
    await until(
      repo.watchMissions(),
      (l) => l.single.state == MissionState.paused,
    );
    await expectLater(repo.deleteMap(map.id), throwsA(isA<ApiException>()));
    await repo.deleteMission(id);
    await repo.deleteMap(map.id);
    await until(repo.watchMaps(), (l) => l.isEmpty);
  }, skip: skip);

  test('联调：选设备发起、播报、急停后恢复、结束', () async {
    final repo = LiveFleetRepository(robot);
    final safety = LiveSafetyRepository(robot);
    final id = await repo.start(deviceIds: [device]);
    Future<FleetSession> session(bool Function(FleetSession) ok) async =>
        (await until(
          repo.watchSessions(),
          (l) => l.any((s) => s.id == id && ok(s)),
        )).firstWhere((s) => s.id == id);
    final s = await session((_) => true);
    expect(s.deviceIds, [device]);
    expect(s.clockSkew, isNull);

    final receipt = await repo.send(
      id,
      const ActionCommand('say', {'text': '测试'}, false),
      label: '同步播报',
    );
    expect(receipt.acks.single.deviceId, device);
    expect(receipt.acks.single.ok, isTrue);

    await repo.setFormation(id, Formation.values.last);
    await session((s) => s.formation == Formation.values.last);
    await repo.savePreset(id, '单机');
    await until(repo.watchPresets(), (l) => l.any((p) => p.name == '单机'));

    TrackAction act(int from, int to, String action, TrackActionKind kind) =>
        TrackAction(
          deviceId: device,
          start: Duration(milliseconds: from),
          end: Duration(milliseconds: to),
          action: action,
          kind: kind,
        );
    await expectLater(
      repo.setTimeline(id, [act(0, 500, '不存在的动作', TrackActionKind.act)]),
      throwsA(isA<FleetException>()),
    );
    await repo.setTimeline(id, [
      act(0, 300, '站立', TrackActionKind.pose),
      act(300, 1000, MoveKind.forward.action(0.2), TrackActionKind.move),
      act(1000, 1500, MoveKind.turnLeft.action(15), TrackActionKind.move),
      act(1500, 2000, 'hello', TrackActionKind.act),
    ]);
    await repo.play(id);
    await session((s) => s.playing);
    final done = await session(
      (s) => !s.playing && s.lastReceipt?.label == '时间轴执行',
    );
    expect(
      done.lastReceipt!.acks.single.ok,
      isTrue,
      reason: done.lastReceipt!.acks.single.message,
    );

    final stopped = await safety.setGlobalEstop(active: true);
    expect(stopped.confirmed, contains(device));
    await session((s) => s.paused);
    await expectLater(repo.resume(id), throwsA(isA<FleetException>()));
    await safety.setGlobalEstop(active: false);
    await repo.resume(id);
    await session((s) => !s.paused);
    await repo.end(id);
    await until(repo.watchSessions(), (l) => l.every((s) => s.id != id));
  }, skip: skip);

  test('告警：新建规则触发告警，确认、备注、静默、关闭', () async {
    final repo = LiveAlertRepository(robot);
    final rule = await repo.addRule(
      name: '电量测试',
      metric: AlertMetric.values.firstWhere((m) => m.key == 'battery'),
      op: '<',
      threshold: 101,
      duration: Duration.zero,
      severity: AlertSeverity.warning,
    );
    final rules = await until(
      repo.watchRules(),
      (l) => l.any((r) => r.id == rule),
    );
    expect(rules.firstWhere((r) => r.id == rule).condition, '< 101%');
    final a = (await until(
      repo.watchAlerts(),
      (l) => l.any((a) => a.deviceId == device && a.title.contains('电量')),
    )).firstWhere((a) => a.title.contains('电量'));
    await repo.setRuleEnabled(rule, enabled: false);

    Future<List<Alert>> state(AlertState s) => until(
      repo.watchAlerts(),
      (l) => l.any((x) => x.id == a.id && x.state == s),
    );
    expect((await repo.history(a.id)).threshold, 101);
    await repo.acknowledge(a.id);
    await state(AlertState.doing);
    await repo.addNote(a.id, '现场已检查');
    await until(
      repo.watchTimeline(a.id),
      (l) => l.any((e) => e.message.contains('现场已检查')),
    );
    await repo.silence(a.id, const Duration(minutes: 30));
    await until(
      repo.watchAlerts(),
      (l) => l.any((x) => x.id == a.id && x.silencedUntil != null),
    );
    await repo.close(a.id, note: '已处理');
    await state(AlertState.closed);
    const hook = NotifyChannelDraft(
      name: '测试群',
      minSeverity: AlertSeverity.critical,
      kind: NotifyChannelKind.webhook,
      // 保留给文档的地址段，不会真的连到谁。
      url: 'http://192.0.2.1:9/hook',
    );
    await repo.addChannel(hook);
    final channels = await until(
      repo.watchChannels(),
      (l) => l.any((c) => c.name == '测试群'),
    );
    expect(channels.last.kind, NotifyChannelKind.webhook);
    // 没配置 SMTP 的服务器要拒绝邮件渠道。
    await expectLater(
      repo.addChannel(
        const NotifyChannelDraft(
          name: '邮件',
          minSeverity: AlertSeverity.warning,
          kind: NotifyChannelKind.email,
          to: ['a@example.com'],
        ),
      ),
      throwsA(isA<ApiException>()),
    );
    await repo.removeChannel('测试群');
    await until(repo.watchChannels(), (l) => l.every((c) => c.name != '测试群'));
    await repo.watchRoster().first;
  }, skip: skip);

  test('录制：存一段、读曲线、剪辑、导出文件', () async {
    final repo = LiveRecordingRepository(
      robot,
      downloads: Directory(env['UNICONSOLE_E2E_DOWNLOADS']!),
    );
    final now = DateTime.now();
    final id = await repo.create(
      name: '端到端',
      deviceIds: [device],
      start: now.subtract(const Duration(seconds: 6)),
      end: now,
    );
    final r = (await until(
      repo.watchRecordings(),
      (l) => l.any((r) => r.id == id),
    )).firstWhere((r) => r.id == id);
    expect(r.duration.inSeconds, 6);
    final samples = await repo.samples(id);
    expect(samples.velocity, isNotEmpty);
    expect(samples.trajectory, isNotEmpty);
    final clip = await repo.clip(
      id,
      const Duration(seconds: 1),
      const Duration(seconds: 3),
    );
    await until(repo.watchRecordings(), (l) => l.any((r) => r.id == clip));
    final file = await repo.export(id, ExportFormat.mcap);
    final bytes = await File(file.path!).readAsBytes();
    expect(String.fromCharCodes(bytes.sublist(1, 5)), 'MCAP');
    await repo.watchStorage().first;
  }, skip: skip);

  test('运维：固件、日志、维护窗口、诊断包', () async {
    final repo = LiveMaintenanceRepository(
      robot,
      downloads: Directory(env['UNICONSOLE_E2E_DOWNLOADS']!),
    );
    expect(
      (await repo.watchFirmware().first).map((f) => f.deviceId),
      contains(device),
    );
    await repo.watchRelease().first;
    await repo.watchBattery().first;
    await repo.watchLogs().first;
    await repo.setWindow(
      const MaintenanceWindow(Duration(hours: 23), Duration(hours: 26)),
    );
    final w = await until(
      repo.watchWindow(),
      (w) => w.start == const Duration(hours: 23),
    );
    expect(w.end, const Duration(hours: 26));
    final file = await repo.exportDiagnostics([device]);
    expect(await File(file.path!).length(), greaterThan(0));
  }, skip: skip);

  test('播报与设置：偏好保存、令牌新建与吊销、二次验证密钥', () async {
    final intercom = LiveIntercomRepository(robot);
    final all = (await intercom.watchTargets().first).firstWhere(
      (t) => t.deviceIds.contains(device),
    );
    await intercom.setTarget(all.id);
    expect((await intercom.broadcast('测试')).played, 1);
    intercom.dispose();

    final repo = LivePreferencesRepository(robot);
    await repo.update((p) => p.copyWith(deadzone: 0.2));
    final again = LivePreferencesRepository(robot);
    expect((await again.watchPreferences().first).deadzone, 0.2);
    again.dispose();
    expect(await repo.createToken('脚本'), isNotEmpty);
    final token = (await until(
      repo.watchTokens(),
      (l) => l.any((t) => t.name == '脚本'),
    )).firstWhere((t) => t.name == '脚本');
    await repo.revokeToken(token.id);
    await until(repo.watchTokens(), (l) => l.every((t) => t.id != token.id));
    expect((await repo.watchClients().first).any((c) => c.current), isTrue);
    expect((await repo.beginTwoFactor()).secret, isNotEmpty);
    await expectLater(
      repo.confirmTwoFactor('000000'),
      throwsA(isA<ApiException>()),
    );
    repo.dispose();
  }, skip: skip);
}
