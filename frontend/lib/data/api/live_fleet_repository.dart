import '../models/models.dart';
import '../repositories/repositories.dart';
import 'api_client.dart';
import 'live_robot_repository.dart';

const _every = Duration(seconds: 15);

Duration _ms(Object? v) => Duration(milliseconds: number(v).round());

CommandError commandErrorFromJson(Object? code) => switch (code) {
  'forbidden' || 'lease_required' => CommandError.forbidden,
  'estop_active' => CommandError.estopActive,
  'robot_offline' || 'network' => CommandError.robotOffline,
  'timeout' => CommandError.timeout,
  _ => CommandError.rejected,
};

class LiveFleetRepository implements FleetRepository {
  LiveFleetRepository(this.robot);
  final LiveRobotRepository robot;

  /// 编队跟随、保持队形需要机器人之间互相定位，没有适配器提供。
  @override
  bool get supportsFormationMotion => false;

  String _path(String id) => '/fleet-sessions/${Uri.encodeComponent(id)}';

  Future<T> _call<T>(Future<T> Function() f, [String? changed]) async {
    try {
      final r = await f();
      robot.notifyLocal('changed', changed ?? 'fleet_sessions');
      return r;
    } on ApiException catch (e) {
      throw FleetException(e.message, deviceIds: e.deviceIds);
    }
  }

  FleetReceipt _receipt(Map<String, dynamic> j) => FleetReceipt(
    label: j['label'] ?? '',
    sentAt: DateTime.parse(j['sent_at']).toLocal(),
    scheduleOffset: _ms(j['schedule_offset_ms']),
    acks: [
      for (final a in jsonRows(j['acks'] ?? const []))
        FleetAck(
          deviceId: a['device_id'],
          ok: a['ok'] == true,
          latency: a['latency_ms'] == null ? null : _ms(a['latency_ms']),
          error: a['ok'] == true ? null : commandErrorFromJson(a['error']),
          message: a['ok'] == true ? null : a['message'],
        ),
    ],
  );

  FleetSession _session(Map<String, dynamic> j) => FleetSession(
    id: j['id'],
    number: number(j['number']).round(),
    title: j['title'],
    initiatorId: j['initiator_id'] ?? '',
    startedAt: DateTime.parse(j['started_at'] ?? j['created_at']).toLocal(),
    deviceIds: (j['device_ids'] as List).cast<String>(),
    formation: enumOr(Formation.values, j['formation'], Formation.v),
    spacing: number(j['spacing'], 1.2),
    presetId: j['preset_id'],
    controlMode: j['control_mode'] ?? '',
    // 服务端只存了这个名字，没有真正的时钟同步。
    clockSync: j['clock_skew_ms'] == null ? '未接入' : j['clock_sync'] ?? '',
    lostLinkAction: j['lost_link_action'] ?? '',
    clockSkew: j['clock_skew_ms'] == null ? null : _ms(j['clock_skew_ms']),
    timeline: [
      for (final a in jsonRows(j['timeline'] ?? const []))
        TrackAction(
          deviceId: a['device_id'],
          start: _ms(a['start_ms']),
          end: _ms(a['end_ms']),
          action: a['action'] ?? '',
          kind: enumOr(TrackActionKind.values, a['kind'], TrackActionKind.act),
          command: a['command'] is Map ? jsonMap(a['command']) : null,
        ),
    ],
    timelineLength: _ms(j['timeline_length_ms']),
    lastReceipt: j['last_receipt'] == null
        ? null
        : _receipt(jsonMap(j['last_receipt'])),
    paused: j['paused'] == true,
    playbackStartedAt: j['playback_started_at'] == null
        ? null
        : DateTime.parse(j['playback_started_at']).toLocal(),
  );

  @override
  Stream<List<FleetSession>> watchSessions() => robot.poll(
    () async => jsonRows(
      await robot.api.get('/fleet-sessions', query: {'active': 'true'}),
    ).map(_session).toList(),
    events: {'estop'},
    resources: {'fleet_sessions'},
    every: _every,
  );

  @override
  Stream<List<FleetPreset>> watchPresets() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/fleet-presets')))
        FleetPreset(
          id: j['id'],
          name: j['name'],
          deviceIds: (j['device_ids'] as List).cast<String>(),
          formation: enumOr(Formation.values, j['formation'], Formation.v),
          spacing: number(j['spacing'], 1.2),
        ),
    ],
    resources: {'fleet_presets'},
    every: _every,
  );

  @override
  Future<String> start({String? presetId, List<String> deviceIds = const []}) =>
      _call(
        () async => jsonMap(
          await robot.api.post(
            '/fleet-sessions',
            {
              'preset_id': ?presetId,
              if (deviceIds.isNotEmpty) 'device_ids': deviceIds,
            },
            {'start': 'true'},
          ),
        )['id'],
      );

  @override
  Future<void> setParticipant(
    String sessionId,
    String deviceId, {
    required bool joined,
  }) => _call(() async {
    final ids =
        (jsonMap(await robot.api.get(_path(sessionId)))['device_ids'] as List)
            .cast<String>();
    await robot.api.patch(_path(sessionId), {
      'device_ids': joined
          ? [...ids, if (!ids.contains(deviceId)) deviceId]
          : [
              for (final id in ids)
                if (id != deviceId) id,
            ],
    });
  });

  @override
  Future<void> setFormation(String sessionId, Formation formation) => _call(
    () => robot.api.patch(_path(sessionId), {'formation': formation.name}),
  );

  @override
  Future<void> setTimeline(String sessionId, List<TrackAction> timeline) =>
      _call(
        () => robot.api.patch(_path(sessionId), {
          'timeline': [
            for (final a in timeline)
              {
                'device_id': a.deviceId,
                'start_ms': a.start.inMilliseconds,
                'end_ms': a.end.inMilliseconds,
                'action': a.action,
                'kind': a.kind.name,
                'command': ?a.command,
              },
          ],
        }),
      );

  @override
  Future<void> play(String sessionId) =>
      _call(() => robot.api.post('${_path(sessionId)}/play'));

  @override
  Future<void> stopPlay(String sessionId) =>
      _call(() => robot.api.post('${_path(sessionId)}/play/stop'));

  @override
  Future<void> resume(String sessionId) =>
      _call(() => robot.api.patch(_path(sessionId), {'paused': false}));

  @override
  Future<FleetReceipt> send(
    String sessionId,
    DeviceCommand command, {
    required String label,
  }) => _call(
    () async => _receipt(
      jsonMap(
        await robot.api.post('${_path(sessionId)}/commands', {
          'command': command.toJson(),
          'label': label,
        }),
      ),
    ),
  );

  @override
  Future<void> savePreset(String sessionId, String name) => _call(
    () => robot.api.post('/fleet-presets', {
      'name': name,
      'session_id': sessionId,
    }),
    'fleet_presets',
  );

  @override
  Future<void> end(String sessionId) =>
      _call(() => robot.api.post('${_path(sessionId)}/stop'));
}
