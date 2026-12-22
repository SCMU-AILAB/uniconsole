import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Offset;

import '../models/models.dart';
import '../repositories/camera_signaling.dart';
import '../repositories/repositories.dart';
import 'api_client.dart';

Map<String, dynamic> jsonMap(Object? value) =>
    (value as Map).cast<String, dynamic>();
List<Map<String, dynamic>> jsonRows(Object? value) =>
    (value as List).map(jsonMap).toList();
EstopResult estopResultFromJson(Map<String, dynamic> j) {
  List<String> ids(String key) =>
      (j[key] as List? ?? const []).whereType<String>().toList();
  return EstopResult(
    confirmed: ids('confirmed'),
    unconfirmed: ids('unconfirmed'),
    stillStopped: ids('still_stopped'),
  );
}

DateTime? jsonTime(Object? value) => DateTime.tryParse('$value')?.toLocal();

/// Server envelope: id length u8, UTF-8 id, timestamp i64 LE, pairs f32 LE.
({String deviceId, PointCloudFrame frame})? decodePointCloud(List<int> raw) {
  if (raw.isEmpty || raw.length > 512 * 1024 + 256) return null;
  final idLength = raw[0], offset = 1 + raw[0];
  if (idLength == 0 ||
      raw.length < offset + 8 ||
      (raw.length - offset - 8) % 8 != 0) {
    return null;
  }
  try {
    final id = utf8.decode(raw.sublist(1, offset));
    final bytes = ByteData.sublistView(Uint8List.fromList(raw));
    final ts = DateTime.fromMillisecondsSinceEpoch(
      bytes.getInt64(offset, Endian.little),
    );
    final points = <Offset>[];
    for (var i = offset + 8; i < raw.length; i += 8) {
      final x = bytes.getFloat32(i, Endian.little),
          y = bytes.getFloat32(i + 4, Endian.little);
      if (x.isFinite && y.isFinite) points.add(Offset(x, y));
    }
    return (deviceId: id, frame: PointCloudFrame(ts: ts, points: points));
  } on Object {
    return null;
  }
}

/// 服务端新增枚举值时，旧客户端按 [fallback] 显示，不能整页报错。
T enumOr<T extends Enum>(List<T> values, Object? name, T fallback) =>
    values.where((v) => v.name == name).firstOrNull ?? fallback;

double number(Object? value, [double fallback = 0]) =>
    (value as num?)?.toDouble() ?? fallback;

Device deviceFromJson(Map<String, dynamic> j) {
  final meta = j['meta'] as Map?;
  final capabilities = meta?['capabilities'];
  final skills = meta?['skills'];
  final controls = <DeviceSkillControl>[];
  final catalog = <DeviceSkill>[];
  if (skills is List) {
    for (final skill in skills.whereType<Map>()) {
      final name = skill['name'];
      final control = skill['control'];
      if (name is String && name.isNotEmpty) {
        final text = skill['description'];
        catalog.add(
          DeviceSkill(name, text is String && text.isNotEmpty ? text : name),
        );
      }
      if (name is String && name.isNotEmpty && control is Map) {
        final role = control['role'];
        final interaction = control['interaction'];
        if (role is String && interaction is String) {
          controls.add(DeviceSkillControl(name, role, interaction));
        }
      }
    }
  }
  return Device(
    id: j['id'],
    name: j['name'],
    code: j['code'],
    model: j['model'],
    kind: enumOr(DeviceKind.values, j['kind'], DeviceKind.other),
    status: j['online'] == false
        ? DeviceStatus.offline
        : enumOr(DeviceStatus.values, j['status'], DeviceStatus.online),
    battery: (j['battery'] as num?)?.round(),
    latencyMs: (j['latency_ms'] as num?)?.round(),
    location: j['location'] ?? '',
    currentTask: j['current_task'] ?? '',
    groupId: j['group_id'] ?? '',
    ownerId: j['owner_id'] ?? '',
    userId: j['user_id'],
    sn: j['sn'] ?? '—',
    firmware: j['firmware'] ?? '—',
    ip: j['ip'] ?? '—',
    maxMotorTemp: (j['max_motor_temp'] as num?)?.round(),
    uptime: j['uptime_secs'] == null
        ? null
        : Duration(seconds: j['uptime_secs']),
    capabilities: capabilities is List
        ? capabilities.whereType<String>().toSet()
        : null,
    skillControls: controls,
    skills: catalog,
  );
}

Telemetry telemetryFromJson(Map<String, dynamic> j) {
  final pose = j['pose'] as Map? ?? {};
  final extra = j['extra'] as Map? ?? {};
  final unavailable = extra['unavailable'] as List? ?? [];
  double? optional(String key) =>
      unavailable.contains(key) ? null : (j[key] as num?)?.toDouble();
  List<double> values(Object? v) =>
      (v as List? ?? []).map((n) => number(n)).toList();
  return Telemetry(
    deviceId: j['device_id'],
    ts: DateTime.parse(j['ts']).toLocal(),
    latencyMs: (j['latency_ms'] as num?)?.round(),
    battery: (j['battery'] as num?)?.toDouble(),
    vx: number(j['vx']),
    vy: number(j['vy']),
    wz: number(j['wz']),
    roll: number(j['roll']) * 180 / math.pi,
    pitch: number(j['pitch']) * 180 / math.pi,
    yaw: number(j['yaw']) * 180 / math.pi,
    jointTemps: (j['joint_temps'] as List? ?? []).map(values).toList(),
    footForces: values(j['foot_forces']),
    voltage: optional('voltage'),
    current: optional('current'),
    batteryTemp: (extra['battery_temp'] as num?)?.toDouble(),
    pose: Pose(number(pose['x']), number(pose['y']), number(pose['yaw'])),
    mapId: j['map_id'],
    mode: j['mode'],
    accel: values(extra['acc']),
    locConfidence: (extra['loc_confidence'] as num?)?.toDouble(),
    unavailable: unavailable.map((e) => '$e').toSet(),
  );
}

Lease leaseFromJson(Map<String, dynamic> j) => Lease(
  deviceId: j['device_id'],
  holderKind: enumOr(
    LeaseHolderKind.values,
    j['holder_kind'],
    LeaseHolderKind.task,
  ),
  holderId: j['holder_id'],
  source: j['source'] ?? '',
  acquiredAt: jsonTime(j['acquired_at']),
  expiresAt: jsonTime(j['expires_at']),
  queue: [
    for (final q in jsonRows(j['queue'] ?? []))
      LeaseRequest(
        id: q['id'],
        userId: q['user_id'],
        reason: q['reason'] ?? '',
        expectedDuration: Duration(seconds: q['expected_secs'] ?? 300),
        createdAt: DateTime.parse(q['created_at']).toLocal(),
      ),
  ],
);

/// 一条已登录会话共用实时连接；REST 负责快照与普通指令，摇杆帧不缓存、不重放。
class LiveRobotRepository
    implements
        DeviceRepository,
        TelemetryRepository,
        ControlRepository,
        LeaseRepository,
        SensorRepository,
        CameraSignaling {
  LiveRobotRepository(this.api, {this.onAccessChanged}) {
    unawaited(_connect());
  }
  final ApiClient api;

  /// 服务端以 4001 断开（会话失效或权限变化）时调用。
  final Future<void> Function()? onAccessChanged;

  /// 会话失效或权限变化（API §2）。
  static const closeAccessChanged = 4001;
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final _latest = <String, Telemetry>{};
  final _localLogs = <String, List<CommandLogEntry>>{};
  final _driving = <String>{};
  final _cloudListeners = <String, int>{};
  final _cloudEvents =
      StreamController<({String deviceId, PointCloudFrame frame})>.broadcast();
  final _lidarInfo = <String, Map<String, dynamic>>{};
  WebSocket? _socket;
  HttpClient? _connectingClient;
  Timer? _retry;
  bool _disposed = false;
  String? connectionError;
  @override
  bool get connected => !_disposed && _socket?.readyState == WebSocket.open;

  @override
  Future<List<Map<String, dynamic>>> cameraIceServers() async =>
      jsonRows(await api.get('/webrtc/ice-servers'));

  @override
  Stream<Map<String, dynamic>> cameraSignals(
    String deviceId,
    String sessionId,
  ) => _events.stream.where((e) {
    // 旧服务端的错误不带 request / session_id，无法判断来源，仍然交给视频处理。
    if (e['type'] == 'error' && e['session_id'] == null) {
      return e['request'] == null;
    }
    return e['device_id'] == deviceId &&
        e['session_id'] == sessionId &&
        const {
          'webrtc_answer',
          'webrtc_ice',
          'webrtc_close',
          'error',
        }.contains(e['type']);
  });

  void _cameraSend(Map<String, dynamic> message) {
    if (!connected) throw StateError('实时连接已断开');
    _socket!.add(jsonEncode(message));
  }

  @override
  void cameraOffer(
    String deviceId,
    String sessionId,
    String sdp, {
    required String streamId,
  }) => _cameraSend({
    'type': 'webrtc_offer',
    'device_id': deviceId,
    'session_id': sessionId,
    'sdp': sdp,
    'streams': [streamId],
  });

  @override
  void cameraIce(
    String deviceId,
    String sessionId,
    Map<String, dynamic> candidate,
  ) => _cameraSend({
    'type': 'webrtc_ice',
    'device_id': deviceId,
    'session_id': sessionId,
    'candidate': candidate,
  });

  @override
  void cameraClose(String deviceId, String sessionId) {
    if (!connected) return;
    _cameraSend({
      'type': 'webrtc_close',
      'device_id': deviceId,
      'session_id': sessionId,
    });
  }

  @override
  Stream<bool> watchConnection() async* {
    yield connected;
    yield* _connection.stream;
  }

  Future<void> _connect() async {
    // 与 REST 的 IOClient 使用相同的连接方式；WebSocket.connect 默认会额外
    // 读取 shell 的 HTTP_PROXY，导致 REST 可达而实时升级被代理拒绝。
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    client.findProxy = (_) => 'DIRECT';
    _connectingClient = client;
    try {
      final uri = api.base.replace(
        scheme: api.base.scheme == 'https' ? 'wss' : 'ws',
        path: '${api.base.path}/ws',
      );
      final ws = await WebSocket.connect(
        uri.toString(),
        headers: {'Authorization': 'Bearer ${api.token}'},
        customClient: client,
      ).timeout(const Duration(seconds: 5));
      if (_disposed) {
        unawaited(ws.close());
        return;
      }
      _socket = ws;
      connectionError = null;
      ws.pingInterval = const Duration(seconds: 2);
      ws.add(jsonEncode({'type': 'subscribe', 'device_ids': <String>[]}));
      for (final id in _cloudListeners.keys) {
        ws.add(
          jsonEncode({'type': 'pointcloud', 'device_id': id, 'enable': true}),
        );
      }
      _connection.add(true);
      _events.add({'type': 'connected'});
      await for (final raw in ws) {
        if (_disposed) break;
        if (raw is List<int>) {
          final cloud = decodePointCloud(raw);
          if (cloud != null && _cloudListeners.containsKey(cloud.deviceId)) {
            _cloudEvents.add(cloud);
          }
          continue;
        }
        if (raw is! String) continue;
        final Map<String, dynamic> j;
        try {
          j = jsonMap(jsonDecode(raw));
        } on Object {
          continue; // 一条坏消息不能断开控制连接。
        }
        if (j['type'] == 'telemetry') {
          _latest[j['device_id']] = telemetryFromJson(j);
          final lidar = (j['extra'] as Map?)?['lidar'];
          if (lidar is Map) _lidarInfo[j['device_id']] = jsonMap(lidar);
        }
        if (j['type'] == 'error') _onError(ws, j);
        _events.add(j);
      }
    } catch (e) {
      connectionError = e.toString();
      // 网络断开由连接流显示；重连后重新订阅，不重放控制帧。
    } finally {
      client.close(force: true);
      if (_socket?.closeCode == closeAccessChanged && !_disposed) {
        unawaited(onAccessChanged?.call());
      }
      _socket = null;
      _latest.clear();
      _lidarInfo.clear();
      _driving.clear();
      if (!_disposed) {
        _connection.add(false);
        _retry = Timer(const Duration(seconds: 2), _connect);
      }
    }
  }

  /// 一条上行消息失败只影响它自己：移动被拒绝时让输入端清空按键，其余只记日志。
  void _onError(WebSocket ws, Map<String, dynamic> j) {
    final request = j['request'];
    if (request == null) {
      // 旧服务端：分不清来源，按最保守的方式断开，触发断线停止。
      for (final id in _driving.toList()) {
        _log(id, '${j['message']}');
      }
      unawaited(ws.close());
      return;
    }
    final id = j['device_id'];
    if (id is! String) return;
    if (request == 'move') {
      _driving.remove(id);
      _moveRejected.add(id);
    }
    if (request == 'move' || request == 'stop') _log(id, '${j['message']}');
  }

  final _moveRejected = StreamController<String>.broadcast();

  @override
  Stream<String> watchMoveRejected() => _moveRejected.stream;

  /// 触发急停。实时连接已经建立、不查数据库，最快；半秒没有结果就同时走 REST，
  /// 取先到的结果。重复触发对机器人无害。
  Future<EstopResult> triggerEstop(
    String? deviceId,
    Future<EstopResult> Function() rest,
  ) async {
    if (!connected) return rest();
    final done = Completer<EstopResult>();
    final sub = _events.stream
        .where((e) => e['type'] == 'estop_result' && e['device_id'] == deviceId)
        .listen((e) {
          if (!done.isCompleted) {
            done.complete(estopResultFromJson(e));
          }
        });
    try {
      _socket!.add(jsonEncode({'type': 'estop', 'device_id': deviceId}));
      return await done.future.timeout(
        const Duration(milliseconds: 500),
        onTimeout: () {
          unawaited(
            rest().then<void>(
              (r) {
                if (!done.isCompleted) done.complete(r);
              },
              onError: (Object e, StackTrace st) {
                if (!done.isCompleted) done.completeError(e, st);
              },
            ),
          );
          return done.future;
        },
      );
    } finally {
      unawaited(sub.cancel());
    }
  }

  /// 快照 + 事件失效通知 + 定时校准，取消监听时释放定时器。
  Stream<T> poll<T>(
    Future<T> Function() read, {
    Set<String> events = const {},

    /// `changed` 事件只关心这些资源；为空表示全部。
    Set<String> resources = const {},
    Duration every = const Duration(seconds: 3),
  }) => Stream<T>.multi((out) {
    var cancelled = false, busy = false, again = false;
    Future<void> refresh() async {
      if (cancelled || _disposed) return;
      if (busy) {
        again = true;
        return;
      }
      busy = true;
      try {
        final value = await read();
        if (!cancelled) out.add(value);
      } catch (e, st) {
        if (!cancelled) out.addError(e, st);
      } finally {
        busy = false;
        if (again) {
          again = false;
          unawaited(refresh());
        }
      }
    }

    final sub = _events.stream.listen((e) {
      final type = e['type'];
      if (type == 'connected' ||
          type == 'resync' ||
          events.contains(type) ||
          (type == 'changed' && resources.contains(e['resource']))) {
        unawaited(refresh());
      }
    });
    final timer = Timer.periodic(every, (_) => refresh());
    out.onCancel = () {
      cancelled = true;
      timer.cancel();
      unawaited(sub.cancel());
    };
    unawaited(refresh());
  });

  @override
  Stream<List<Device>> watchDevices() => poll(
    () async =>
        jsonRows(await api.get('/devices')).map(deviceFromJson).toList(),
    events: {'device_status', 'changed', 'lease_changed'},
  );
  @override
  Future<String> addDevice(DeviceDraft draft) async {
    final j = jsonMap(
      await api.post('/devices', {
        'id': draft.id,
        'code': draft.id.toUpperCase(),
        'name': draft.name,
        'model': draft.model,
        'kind': draft.kind.name,
      }),
    );
    notifyLocal('device_status');
    return j['token'];
  }

  /// 服务端发给本人的提示：控制权被收回、任务暂停、告警升级等。
  Stream<({bool warning, String text})> watchNotices() => _events.stream
      .where((e) => e['type'] == 'notice' && e['text'] is String)
      .map((e) => (warning: e['level'] == 'warning', text: e['text']));

  @override
  Stream<List<DeviceGroup>> watchGroups() => poll(
    () async => [
      for (final j in jsonRows(await api.get('/device-groups')))
        DeviceGroup(id: j['id'], name: j['name'], tone: j['tone'] ?? 'neutral'),
    ],
    events: {'changed'},
  );
  String _device(String id) => '/devices/${Uri.encodeComponent(id)}';
  @override
  Stream<List<DeviceEvent>> watchEvents(String deviceId) => poll(
    () async => [
      for (final j in jsonRows(await api.get('${_device(deviceId)}/events')))
        DeviceEvent(
          deviceId: deviceId,
          at: DateTime.parse(j['at']).toLocal(),
          text: j['text'],
          tone:
              EventTone.values.where((v) => v.name == j['tone']).firstOrNull ??
              EventTone.info,
        ),
    ],
    events: {'device_event'},
  );
  @override
  Stream<Telemetry> watch(String deviceId) async* {
    final cached = _latest[deviceId];
    if (cached != null) yield cached;
    yield* _events.stream
        .where((j) => j['type'] == 'telemetry' && j['device_id'] == deviceId)
        .map(telemetryFromJson);
  }

  @override
  void move(String deviceId, double vx, double vy, double wz) {
    if (!connected || ![vx, vy, wz].every((v) => v.isFinite)) return;
    _driving.add(deviceId);
    _socket!.add(
      jsonEncode({
        'type': 'move',
        'device_id': deviceId,
        'vx': vx,
        'vy': vy,
        'wz': wz,
      }),
    );
  }

  @override
  void stop(String deviceId) {
    _driving.remove(deviceId);
    if (connected) {
      _socket!.add(jsonEncode({'type': 'stop', 'device_id': deviceId}));
    } else {
      unawaited(send(deviceId, const StopCommand()));
    }
  }

  void _log(String id, String error) {
    final logs = _localLogs.putIfAbsent(id, () => []);
    logs.insert(
      0,
      CommandLogEntry(at: DateTime.now(), text: error, ok: false, error: error),
    );
    if (logs.length > 20) logs.removeLast();
    if (!_disposed) _events.add({'type': 'local_log'});
  }

  @override
  Future<CommandResult> send(String deviceId, DeviceCommand command) async {
    try {
      final j = jsonMap(
        await api.post('${_device(deviceId)}/commands', {
          'command': command.toJson(),
        }),
      );
      if (j['ok'] == true) return const CommandResult.ok();
      final message = '${j['message'] ?? j['error'] ?? '设备没有确认指令'}';
      _log(deviceId, message);
      return CommandResult.failed(_error(j['error']));
    } on ApiException catch (e) {
      _log(deviceId, e.message);
      return CommandResult.failed(_error(e.code));
    }
  }

  CommandError _error(Object? code) => switch (code) {
    'forbidden' || 'lease_required' => CommandError.forbidden,
    'estop_active' => CommandError.estopActive,
    'robot_offline' || 'network' => CommandError.robotOffline,
    'timeout' => CommandError.timeout,
    _ => CommandError.rejected,
  };
  @override
  Stream<List<CommandLogEntry>> watchLog(String deviceId) => poll(() async {
    final entries = [
      ...?_localLogs[deviceId],
      for (final j in jsonRows(await api.get('${_device(deviceId)}/commands')))
        CommandLogEntry(
          at: DateTime.parse(j['at']).toLocal(),
          text: jsonEncode(j['command']),
          ok: j['ok'] == true,
          error: j['message'] ?? j['error'],
        ),
    ]..sort((a, b) => b.at.compareTo(a.at));
    return entries;
  }, events: {'command_ack', 'local_log'});
  @override
  Stream<bool> watchEstop(String deviceId) => poll(
    () async => jsonMap(await api.get(_device(deviceId)))['estop'] == true,
    events: {'estop'},
  );
  @override
  Future<EstopResult> setEstop(String deviceId, {required bool active}) async {
    Future<EstopResult> rest() async {
      final j = jsonMap(
        await api.post('${_device(deviceId)}/estop', {'active': active}),
      );
      return j['confirmed'] == true
          ? EstopResult(confirmed: [deviceId])
          : EstopResult(unconfirmed: [deviceId]);
    }

    final r = active ? await triggerEstop(deviceId, rest) : await rest();
    notifyLocal('estop');
    return r;
  }

  /// 自己的操作完成后立即刷新对应数据，不等服务端推送。
  void notifyLocal(String type, [String? resource]) {
    if (!_disposed) _events.add({'type': type, 'resource': ?resource});
  }

  @override
  Stream<List<Lease>> watchLeases() => poll(
    () async => [
      for (final row in jsonRows(await api.get('/leases')))
        if (row['lease'] != null) leaseFromJson(jsonMap(row['lease'])),
    ],
    events: {'lease_changed', 'lease_requested'},
  );
  Future<T> _lease<T>(Future<T> Function() f) async {
    try {
      final value = await f();
      if (!_disposed) _events.add({'type': 'lease_changed'});
      return value;
    } on ApiException catch (e) {
      throw LeaseException(e.code, e.message);
    }
  }

  @override
  Future<LeaseRequestResult> acquire(String deviceId, {String? reason}) =>
      _lease(() async {
        final j = jsonMap(
          await api.post('${_device(deviceId)}/lease', {
            'reason': reason ?? '',
          }),
        );
        return j['result'] == 'granted'
            ? LeaseRequestResult.granted
            : LeaseRequestResult.queued;
      });
  @override
  Future<void> release(String deviceId) => _lease(() async {
    await api.delete('${_device(deviceId)}/lease');
  });
  @override
  Future<void> forceRelease(String deviceId, {required String reason}) =>
      _lease(() async {
        await api.delete(
          '${_device(deviceId)}/lease',
          query: {'force': 'true', 'reason': reason},
        );
      });
  @override
  Future<void> renew(String deviceId) => _lease(() async {
    await api.post('${_device(deviceId)}/lease/renew');
  });
  @override
  Future<void> transfer(String deviceId, LeaseTarget target, {String? note}) =>
      _lease(() async {
        await api.post('${_device(deviceId)}/lease/transfer', {
          'kind': target.kind.name,
          'id': target.id,
          'note': note,
        });
      });
  @override
  Future<void> approve(String deviceId, String requestId) => _lease(() async {
    await api.post('/lease-requests/${Uri.encodeComponent(requestId)}/approve');
  });
  @override
  Future<void> deny(String deviceId, String requestId) => _lease(() async {
    await api.post('/lease-requests/${Uri.encodeComponent(requestId)}/deny');
  });
  @override
  Stream<PointCloudFrame> watchPointCloud(String deviceId) =>
      Stream<PointCloudFrame>.multi((out) {
        if (_disposed) {
          out.close();
          return;
        }
        final count = _cloudListeners[deviceId] ?? 0;
        _cloudListeners[deviceId] = count + 1;
        if (count == 0 && connected) {
          _cameraSend({
            'type': 'pointcloud',
            'device_id': deviceId,
            'enable': true,
          });
        }
        Timer? expiry;
        void clear() => out.add(
          PointCloudFrame(
            ts: DateTime.now(),
            points: const [],
            available: false,
          ),
        );
        clear();
        final frames = _cloudEvents.stream
            .where((e) => e.deviceId == deviceId)
            .listen(
              (e) {
                expiry?.cancel();
                out.add(e.frame);
                expiry = Timer(const Duration(seconds: 2), clear);
              },
              onDone: () {
                expiry?.cancel();
                out.close();
              },
            );
        final connection = watchConnection().listen((online) {
          if (!online) {
            expiry?.cancel();
            clear();
          }
        });
        out.onCancel = () {
          expiry?.cancel();
          unawaited(frames.cancel());
          unawaited(connection.cancel());
          final remaining = (_cloudListeners[deviceId] ?? 1) - 1;
          if (remaining <= 0) {
            _cloudListeners.remove(deviceId);
            if (connected) {
              _cameraSend({
                'type': 'pointcloud',
                'device_id': deviceId,
                'enable': false,
              });
            }
          } else {
            _cloudListeners[deviceId] = remaining;
          }
        };
      });
  @override
  Stream<SensorStatus> watchStatus(String deviceId) => poll(() async {
    final j = jsonMap(await api.get(_device(deviceId)));
    final meta = j['meta'] as Map? ?? {};
    final sensors = meta['sensors'] as Map? ?? {};
    final capabilities = meta['capabilities'] as List?;
    final lidar = _lidarInfo[deviceId];
    List<SensorSource> sources(Object? list) => [
      for (final s in jsonRows(list ?? []))
        SensorSource(
          id: s['id'] as String?,
          name: s['name'] ?? s['id'] ?? '',
          detail: s['detail'] ?? '',
          health: s['health'] == 'warn'
              ? SourceHealth.degraded
              : SourceHealth.values
                        .where((h) => h.name == s['health'])
                        .firstOrNull ??
                    SourceHealth.idle,
          hz: (s['hz'] as num?)?.toDouble(),
        ),
    ];
    return SensorStatus(
      cameras: sources(sensors['cameras']),
      topics: sources(sensors['topics']),
      supportsWebrtc: capabilities?.contains('webrtc'),
      lidar: switch (lidar?['source']) {
        'pointcloud' => '实时点云',
        'height_map' => '高程图障碍投影',
        _ => sensors['lidar'] as String? ?? '尚未接入',
      },
    );
  });
  void dispose() {
    if (_disposed) return;
    final wasConnected = connected;
    _disposed = true;
    _retry?.cancel();
    _connectingClient?.close(force: true);
    if (wasConnected) {
      for (final id in _driving) {
        _socket!.add(jsonEncode({'type': 'stop', 'device_id': id}));
      }
    }
    unawaited(_socket?.close());
    _connection.add(false);
    unawaited(_events.close());
    unawaited(_cloudEvents.close());
    unawaited(_moveRejected.close());
    unawaited(_connection.close());
  }
}
