import 'dart:io' show Directory;

import '../models/models.dart';
import '../repositories/repositories.dart';
import 'download.dart';
import 'live_robot_repository.dart';

const _every = Duration(seconds: 15);

class LiveMaintenanceRepository implements MaintenanceRepository {
  LiveMaintenanceRepository(this.robot, {this.downloads});
  final LiveRobotRepository robot;

  /// 导出文件存放的目录，默认是系统的「下载」。
  final Directory? downloads;

  /// 升级、回滚、重启和终端需要机器人端支持，服务端目前返回 501。
  @override
  bool get remoteOps => false;

  @override
  Stream<List<FirmwareStatus>> watchFirmware() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/firmware')))
        FirmwareStatus(
          deviceId: j['device_id'],
          current: j['current'] ?? '未上报',
          target: j['target'] ?? '—',
          state: switch (j['state']) {
            'available' => FirmwareState.available,
            'waiting_online' => FirmwareState.waitingOnline,
            _ => FirmwareState.latest,
          },
        ),
    ],
    events: {'device_status'},
    resources: {'firmware', 'devices'},
    every: _every,
  );

  @override
  Stream<FirmwareRelease> watchRelease() => robot.poll(
    () async {
      final j = jsonMap(await robot.api.get('/firmware/release'));
      return FirmwareRelease(
        latest: {
          for (final e in jsonMap(j['latest'] ?? const {}).entries)
            e.key: '${e.value}',
        },
        agentVersion: j['agent_version'] ?? '',
        notes: (j['notes'] as List? ?? const []).cast<String>(),
      );
    },
    resources: {'firmware'},
    every: const Duration(minutes: 1),
  );

  @override
  Stream<List<BatteryHealth>> watchBattery() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/battery-health')))
        if (j['cycles'] != null || (j['monthly'] as List).isNotEmpty)
          BatteryHealth(
            deviceId: j['device_id'],
            cycles: j['cycles'] == null ? null : number(j['cycles']).round(),
            monthly: [for (final v in j['monthly'] as List) number(v)],
          ),
    ],
    every: const Duration(minutes: 1),
  );

  @override
  Stream<List<DeviceLogEntry>> watchLogs() => robot.poll(
    () async => [
      for (final j in jsonRows(
        await robot.api.get('/logs', query: {'limit': '200'}),
      ))
        DeviceLogEntry(
          at: DateTime.parse(j['at']).toLocal(),
          level: enumOr(LogSeverity.values, j['level'], LogSeverity.info),
          deviceId: j['device_id'],
          message: j['message'] ?? '',
        ),
    ],
    events: {'robot_event'},
    every: _every,
  );

  @override
  Stream<MaintenanceWindow> watchWindow() => robot.poll(
    () async {
      final j = jsonMap(await robot.api.get('/maintenance-window'));
      final start = number(j['start_min']).round();
      final end = number(j['end_min']).round();
      return MaintenanceWindow(
        Duration(minutes: start),
        // 跨零点时结束时刻在次日，保证时长为正。
        Duration(minutes: end > start ? end : end + 24 * 60),
      );
    },
    resources: {'maintenance_window'},
    every: const Duration(minutes: 1),
  );

  @override
  Future<void> setWindow(MaintenanceWindow window) async {
    await robot.api.put('/maintenance-window', {
      'start_min': window.start.inMinutes % (24 * 60),
      'end_min': window.end.inMinutes % (24 * 60),
    });
    robot.notifyLocal('changed', 'maintenance_window');
  }

  @override
  Future<ExportedFile> exportDiagnostics(List<String> deviceIds) async =>
      saveDownload(
        robot.api,
        jsonMap(
          await robot.api.post('/diagnostics', {'device_ids': deviceIds}),
        ),
        directory: downloads,
      );

  @override
  Future<void> upgrade(List<String> deviceIds) =>
      robot.api.post('/firmware/upgrade', {'device_ids': deviceIds});

  @override
  Future<void> schedule(List<String> deviceIds) =>
      robot.api.post('/firmware/schedule', {'device_ids': deviceIds});

  String _device(String id) => '/devices/${Uri.encodeComponent(id)}';

  @override
  Future<void> rollback(String deviceId) =>
      robot.api.post('${_device(deviceId)}/rollback');

  @override
  Future<void> reboot(String deviceId) =>
      robot.api.post('${_device(deviceId)}/reboot');

  @override
  Future<List<TerminalLine>> run(String deviceId, String command) async {
    await robot.api.post('${_device(deviceId)}/terminal', {'command': command});
    return const [];
  }
}
