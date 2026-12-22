import 'dart:async';

import '../models/models.dart';
import '../repositories/repositories.dart';
import 'live_robot_repository.dart';

Preferences preferencesFromJson(Map<String, dynamic> j) {
  const d = Preferences();
  return Preferences(
    sidebarIconSize: enumOr(
      SidebarIconSize.values,
      j['sidebar_icon_size'],
      d.sidebarIconSize,
    ),
    hudOpacity: number(j['hud_opacity'], d.hudOpacity).clamp(0, 1),
    darkWhileControlling: j['dark_while_controlling'] is bool
        ? j['dark_while_controlling']
        : d.darkWhileControlling,
    deadzone: number(j['deadzone'], d.deadzone).clamp(0, 0.3),
    curve: enumOr(ResponseCurve.values, j['curve'], d.curve),
    bindings: [
      for (final b in jsonRows(j['bindings'] ?? const []))
        GamepadBinding('${b['control']}', '${b['action']}'),
    ],
    videoQuality: enumOr(
      VideoQuality.values,
      j['video_quality'],
      d.videoQuality,
    ),
    weakNetwork: enumOr(
      WeakNetworkPolicy.values,
      j['weak_network'],
      d.weakNetwork,
    ),
    relay: enumOr(RelayServer.values, j['relay'], d.relay),
    notifyCritical: enumOr(
      NotifyStyle.values,
      j['notify_critical'],
      d.notifyCritical,
    ),
    notifyWarning: enumOr(
      NotifyStyle.values,
      j['notify_warning'],
      d.notifyWarning,
    ),
    notifyLease: enumOr(NotifyStyle.values, j['notify_lease'], d.notifyLease),
    dailyReportHour: j['daily_report_hour'] is int
        ? j['daily_report_hour']
        : null,
    twoFactor: j['two_factor'] == true,
  );
}

Map<String, Object?> preferencesToJson(Preferences p) => {
  'sidebar_icon_size': p.sidebarIconSize.name,
  'hud_opacity': p.hudOpacity,
  'dark_while_controlling': p.darkWhileControlling,
  'deadzone': p.deadzone,
  'curve': p.curve.name,
  'bindings': [
    for (final b in p.bindings) {'control': b.control, 'action': b.action},
  ],
  'video_quality': p.videoQuality.name,
  'weak_network': p.weakNetwork.name,
  'relay': p.relay.name,
  'notify_critical': p.notifyCritical.name,
  'notify_warning': p.notifyWarning.name,
  'notify_lease': p.notifyLease.name,
  'daily_report_hour': p.dailyReportHour,
};

class LivePreferencesRepository implements PreferencesRepository {
  LivePreferencesRepository(this.robot);
  final LiveRobotRepository robot;

  /// 拖动滑块时连续变化，停下来才保存一次。
  static const saveAfter = Duration(milliseconds: 500);

  final _changes = StreamController<Preferences>.broadcast();
  Preferences? _current;
  Timer? _timer;
  final _waiting = <Completer<void>>[];

  void dispose() {
    _timer?.cancel();
    if (_waiting.isNotEmpty) unawaited(_save());
    unawaited(_changes.close());
  }

  /// 没有接入手柄插件。
  @override
  bool get supportsGamepad => false;

  void _set(Preferences p) {
    _current = p;
    if (!_changes.isClosed) _changes.add(p);
  }

  Future<Preferences> _load() async =>
      preferencesFromJson(jsonMap(await robot.api.get('/me/preferences')));

  @override
  Stream<Preferences> watchPreferences() => Stream.multi((out) {
    if (_current case final p?) out.add(p);
    final local = _changes.stream.listen(out.add);
    final remote = robot.poll(_load, every: const Duration(minutes: 1)).listen((
      p,
    ) {
      // 有未保存的修改时以本机为准。
      if (_waiting.isEmpty) _set(p);
    }, onError: out.addError);
    out.onCancel = () {
      unawaited(local.cancel());
      unawaited(remote.cancel());
    };
  });

  @override
  Future<void> update(Preferences Function(Preferences) change) async {
    // 还没读到服务端的偏好就保存，会用默认值覆盖掉原来的设置。
    final before = _current ?? await _load();
    _set(change(before));
    final done = Completer<void>();
    _waiting.add(done);
    _timer?.cancel();
    _timer = Timer(saveAfter, _save);
    return done.future;
  }

  Future<void> _save() async {
    final waiting = [..._waiting];
    _waiting.clear();
    try {
      await robot.api.put('/me/preferences', preferencesToJson(_current!));
      for (final c in waiting) {
        c.complete();
      }
    } on Object catch (e, st) {
      // 只让最后一次修改报错，避免同一次拖动弹出一串提示。
      for (final (i, c) in waiting.indexed) {
        i == waiting.length - 1 ? c.completeError(e, st) : c.complete();
      }
    }
  }

  @override
  Future<TwoFactorSetup> beginTwoFactor() async {
    final j = jsonMap(await robot.api.post('/me/2fa/enable'));
    return TwoFactorSetup(secret: j['secret'], url: j['otpauth_url']);
  }

  @override
  Future<void> confirmTwoFactor(String code) async {
    await robot.api.post('/me/2fa/verify', {'code': code});
    _set((_current ?? await _load()).copyWith(twoFactor: true));
  }

  @override
  Future<void> disableTwoFactor(String code) async {
    await robot.api.post('/me/2fa/disable', {'code': code});
    _set((_current ?? await _load()).copyWith(twoFactor: false));
  }

  @override
  Stream<GamepadInfo?> watchGamepad() => Stream.value(null);

  @override
  Stream<List<SignedInClient>> watchClients() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/me/sessions')))
        SignedInClient(
          id: '${j['id']}',
          name: j['name'] ?? '',
          detail: j['detail'] ?? '',
          current: j['current'] == true,
        ),
    ],
    events: {'local_sessions'},
    every: const Duration(seconds: 30),
  );

  @override
  Future<void> signOut(String clientId) async {
    await robot.api.delete('/me/sessions/${Uri.encodeComponent(clientId)}');
    robot.notifyLocal('local_sessions');
  }

  @override
  Stream<List<ApiToken>> watchTokens() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/me/tokens')))
        ApiToken(
          id: '${j['id']}',
          name: j['name'] ?? '',
          detail: j['detail'] ?? '',
        ),
    ],
    events: {'local_sessions'},
    every: const Duration(seconds: 30),
  );

  @override
  Future<String> createToken(String name) async {
    final j = jsonMap(await robot.api.post('/me/tokens', {'name': name}));
    robot.notifyLocal('local_sessions');
    return j['token'];
  }

  @override
  Future<void> revokeToken(String id) async {
    await robot.api.delete('/me/tokens/${Uri.encodeComponent(id)}');
    robot.notifyLocal('local_sessions');
  }
}
