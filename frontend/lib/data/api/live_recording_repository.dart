import 'dart:io' show Directory;
import 'dart:math' as math;
import 'dart:ui' show Offset;

import '../models/models.dart';
import '../repositories/repositories.dart';
import 'download.dart';
import 'live_alert_repository.dart' show toneFromJson;
import 'live_robot_repository.dart';
import 'map_geometry.dart';

class LiveRecordingRepository implements RecordingRepository {
  LiveRecordingRepository(this.robot, {this.downloads});
  final LiveRobotRepository robot;

  /// 导出文件存放的目录，默认是系统的「下载」。
  final Directory? downloads;

  @override
  List<ExportFormat> get exportFormats => const [ExportFormat.mcap];

  String _path(String id) => '/recordings/${Uri.encodeComponent(id)}';

  @override
  Stream<List<Recording>> watchRecordings() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/recordings')))
        Recording(
          id: j['id'],
          name: j['name'],
          deviceIds: (j['device_ids'] as List).cast<String>(),
          start: DateTime.parse(j['start']).toLocal(),
          end: DateTime.parse(j['end']).toLocal(),
          sizeBytes: number(j['size_bytes']).round(),
          tags: [
            for (final t in j['tags'] as List? ?? const [])
              ?RecordingTag.values.where((x) => x.name == t).firstOrNull,
          ],
          tracks: [
            for (final t in jsonRows(j['tracks'] ?? const []))
              if (TrackKind.values.where((k) => k.name == t['kind']).firstOrNull
                  case final kind?)
                RecordingTrack(kind, [
                  for (final s in t['segments'] as List? ?? const [])
                    (number(s[0]), number(s[1])),
                ]),
          ],
          events: [
            for (final e in jsonRows(j['events'] ?? const []))
              RecordingEvent(
                Duration(milliseconds: number(e['offset_ms']).round()),
                e['label'] ?? '',
                tone: toneFromJson(e['tone']),
              ),
          ],
          streams: j['streams'] ?? '',
          mapId: j['map_id'],
          sourceId: j['clip_of'],
        ),
    ],
    resources: {'recordings'},
    every: const Duration(seconds: 15),
  );

  @override
  Stream<RecordingStorage> watchStorage() => robot.poll(
    () async {
      final j = jsonMap(await robot.api.get('/recordings/storage'));
      return RecordingStorage(
        usedBytes: number(j['used_bytes']).round(),
        totalBytes: j['total_bytes'] == null
            ? null
            : number(j['total_bytes']).round(),
        retention: Duration(days: number(j['retention_days']).round()),
        autoRules: (j['auto_rules'] as List? ?? const []).cast<String>(),
      );
    },
    resources: {'recordings'},
    every: const Duration(minutes: 1),
  );

  @override
  Future<RecordingSamples> samples(String recordingId) async {
    final results = await Future.wait([
      robot.api.get('${_path(recordingId)}/samples'),
      robot.api.get(_path(recordingId)),
    ]);
    final j = jsonMap(results[0]);
    final mapId = jsonMap(results[1])['map_id'];
    final track = [
      for (final p in j['trajectory'] as List? ?? const [])
        p is List ? Offset(number(p[0]), number(p[1])) : null,
    ];
    final Offset Function(Offset) project;
    if (mapId is String) {
      final g = MapGeometry(
        jsonMap(await robot.api.get('/maps/${Uri.encodeComponent(mapId)}')),
      );
      project = (p) => g.percent(p.dx, p.dy);
    } else {
      project = _fit(track.nonNulls.toList());
    }
    return RecordingSamples(
      chartTitle: j['chart_title'] ?? '',
      temperature: _hold(j['temperature']),
      velocity: _hold(j['velocity']),
      trajectory: _holdPoints([
        for (final p in track) p == null ? null : project(p),
      ]),
      cloud: const [],
    );
  }

  /// 没有地图时按轨迹范围居中显示，两轴同比例（面板 16:9）。
  static Offset Function(Offset) _fit(List<Offset> pts) {
    if (pts.isEmpty) return (p) => p;
    final xs = pts.map((p) => p.dx), ys = pts.map((p) => p.dy);
    final x0 = xs.reduce(math.min), x1 = xs.reduce(math.max);
    final y0 = ys.reduce(math.min), y1 = ys.reduce(math.max);
    // 至少 1 m，静止时不把定位抖动放大成满屏。
    final span = [(x1 - x0) * 9 / 16, y1 - y0, 1.0].reduce(math.max);
    return (p) => Offset(
      50 + (p.dx - (x0 + x1) / 2) / span * 80 * 9 / 16,
      50 - (p.dy - (y0 + y1) / 2) / span * 80,
    );
  }

  /// 缺数据的点沿用前一个值，保持与时间轴对齐；全部缺失时为空。
  static List<double> _hold(Object? values) {
    final list = [
      for (final v in values as List? ?? const [])
        v is num ? v.toDouble() : null,
    ];
    var last = list.nonNulls.firstOrNull;
    if (last == null) return const [];
    return [for (final v in list) last = v ?? last!];
  }

  static List<Offset> _holdPoints(List<Offset?> list) {
    var last = list.nonNulls.firstOrNull;
    if (last == null) return const [];
    return [for (final v in list) last = v ?? last!];
  }

  @override
  Future<String> create({
    required String name,
    required List<String> deviceIds,
    required DateTime start,
    required DateTime end,
  }) async {
    final j = jsonMap(
      await robot.api.post('/recordings', {
        'name': name,
        'device_ids': deviceIds,
        'start': start.toUtc().toIso8601String(),
        'end': end.toUtc().toIso8601String(),
        'tags': ['manual'],
      }),
    );
    robot.notifyLocal('changed', 'recordings');
    return j['id'];
  }

  @override
  Future<String> clip(String recordingId, Duration from, Duration to) async {
    final j = jsonMap(
      await robot.api.post('${_path(recordingId)}/clip', {
        'from_ms': from.inMilliseconds,
        'to_ms': to.inMilliseconds,
      }),
    );
    robot.notifyLocal('changed', 'recordings');
    return j['id'];
  }

  @override
  Future<ExportedFile> export(String recordingId, ExportFormat format) async =>
      saveDownload(
        robot.api,
        jsonMap(
          await robot.api.post('${_path(recordingId)}/export', {
            'format': format.name,
          }),
        ),
        directory: downloads,
      );

  @override
  String shareLink(String recordingId, Duration at) =>
      'uniconsole://replay/$recordingId?t=${at.inSeconds}';
}
