import 'dart:math' as math;

import '../models/models.dart';
import '../repositories/repositories.dart';
import 'live_robot_repository.dart';

const _every = Duration(seconds: 15);

EventTone toneFromJson(Object? v) =>
    enumOr(EventTone.values, v, EventTone.neutral);

/// 触发条件「> 60 °C 持续 10 秒」。
String ruleCondition({
  required String op,
  required double threshold,
  required String unit,
  required int seconds,
}) {
  final v = threshold == threshold.roundToDouble()
      ? threshold.toStringAsFixed(0)
      : '$threshold';
  final hold = seconds == 0
      ? ''
      : seconds % 60 == 0
      ? ' 持续 ${seconds ~/ 60} 分钟'
      : ' 持续 $seconds 秒';
  final gap = unit.isEmpty || unit == '%' || unit == '°' ? '' : ' ';
  return '$op $v$gap$unit$hold';
}

class LiveAlertRepository implements AlertRepository {
  LiveAlertRepository(this.robot);
  final LiveRobotRepository robot;

  /// 这些指标在协议里是弧度，界面用角度。
  static const _angles = {'pitch', 'roll'};

  static const _actions = {
    'slow': '自动降速',
    'stop': '自动停止',
    'dock': '自动回桩',
    'notify': '通知管理者',
  };

  String _path(String id) => '/alerts/${Uri.encodeComponent(id)}';

  @override
  Stream<List<Alert>> watchAlerts() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/alerts')))
        Alert(
          id: j['id'],
          severity: enumOr(
            AlertSeverity.values,
            j['severity'],
            AlertSeverity.warning,
          ),
          state: enumOr(AlertState.values, j['state'], AlertState.open),
          title: j['title'],
          deviceId: j['device_id'],
          metric: j['metric_label'] ?? j['metric'] ?? '',
          createdAt: DateTime.parse(j['created_at']).toLocal(),
          location: j['location'] ?? '',
          assigneeId: j['assignee_id'],
          silencedUntil: jsonTime(j['silenced_until']),
          recordingId: j['recording_id'],
        ),
    ],
    events: {'alert'},
    resources: {'alerts'},
    every: _every,
  );

  @override
  Stream<List<AlertEvent>> watchTimeline(String alertId) => robot.poll(
    () async {
      final j = jsonMap(await robot.api.get(_path(alertId)));
      return [
        for (final e in jsonRows(j['events']))
          AlertEvent(
            at: DateTime.parse(e['at']).toLocal(),
            message: e['message'],
            tone: toneFromJson(e['tone']),
          ),
      ];
    },
    events: {'alert'},
    resources: {'alerts'},
    every: _every,
  );

  @override
  Future<AlertHistory> history(String alertId) async {
    final j = jsonMap(await robot.api.get('${_path(alertId)}/history'));
    return AlertHistory(
      values: [
        for (final p in jsonRows(j['values']))
          if (p['v'] is num) number(p['v']),
      ],
      threshold: number(j['threshold']),
      minY: number(j['min_y']),
      maxY: number(j['max_y'], 100),
    );
  }

  Future<void> _patch(String id, Map<String, Object?> body) async {
    await robot.api.patch(_path(id), body);
    robot.notifyLocal('alert');
  }

  @override
  Future<void> acknowledge(String alertId) =>
      _patch(alertId, {'state': 'doing'});

  @override
  Future<void> assign(String alertId, String memberId) =>
      _patch(alertId, {'assignee_id': memberId});

  @override
  Future<void> close(String alertId, {required String note}) =>
      _patch(alertId, {'state': 'closed', 'note': note});

  @override
  Future<void> reopen(String alertId) => _patch(alertId, {'state': 'open'});

  @override
  Future<void> addNote(String alertId, String message) async {
    await robot.api.post('${_path(alertId)}/events', {'message': message});
    robot.notifyLocal('alert');
  }

  @override
  Future<void> silence(String alertId, Duration? duration) => _patch(alertId, {
    'silenced_until': duration == null
        ? null
        : DateTime.now().add(duration).toUtc().toIso8601String(),
  });

  @override
  Future<void> remoteDown(String alertId) async {
    final j = jsonMap(await robot.api.post('${_path(alertId)}/remote-down'));
    robot
      ..notifyLocal('alert')
      ..notifyLocal('estop');
    if (j['ok'] != true) {
      throw StateError('机器人没有确认趴下：${j['message'] ?? j['error'] ?? '没有回执'}');
    }
  }

  @override
  Stream<List<AlertRule>> watchRules() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/alert-rules')))
        AlertRule(
          id: j['id'],
          name: j['name'],
          condition: ruleCondition(
            op: j['op'],
            threshold: _angles.contains(j['metric'])
                ? (number(j['threshold']) * 1800 / math.pi).round() / 10
                : number(j['threshold']),
            unit:
                AlertMetric.values
                    .where((m) => m.key == j['metric'])
                    .firstOrNull
                    ?.unit ??
                '',
            seconds: number(j['duration_secs']).round(),
          ),
          severity: enumOr(
            AlertSeverity.values,
            j['severity'],
            AlertSeverity.warning,
          ),
          autoAction: _actions[j['auto_action']] ?? j['auto_action'],
          enabled: j['enabled'] == true,
        ),
    ],
    resources: {'alert_rules'},
    every: _every,
  );

  @override
  Future<void> setRuleEnabled(String ruleId, {required bool enabled}) async {
    await robot.api.patch('/alert-rules/${Uri.encodeComponent(ruleId)}', {
      'enabled': enabled,
    });
    robot.notifyLocal('changed', 'alert_rules');
  }

  @override
  Future<String> addRule({
    required String name,
    required AlertMetric metric,
    required String op,
    required double threshold,
    required Duration duration,
    required AlertSeverity severity,
    String? autoAction,
  }) async {
    final angle = _angles.contains(metric.key);
    final j = jsonMap(
      await robot.api.post('/alert-rules', {
        'name': name,
        'metric': metric.key,
        'metric_label': metric.unit.isEmpty
            ? metric.label
            : '${metric.label}（${angle ? 'rad' : metric.unit}）',
        'op': op,
        'threshold': angle ? threshold * math.pi / 180 : threshold,
        'duration_secs': duration.inSeconds,
        'severity': severity.name,
        'auto_action': _actions.entries
            .where((e) => e.value == autoAction)
            .firstOrNull
            ?.key,
      }),
    );
    robot.notifyLocal('changed', 'alert_rules');
    return '${j['id']}';
  }

  @override
  Stream<List<NotifyChannel>> watchChannels() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/alert-channels')))
        NotifyChannel(j['name'], switch (j['min_severity']) {
          'critical' => '仅严重',
          'warning' => '警告及以上',
          _ => '全部',
        }, kind: _kind(j['kind'])),
    ],
    resources: {'alert_channels'},
    every: _every,
  );

  static NotifyChannelKind _kind(Object? v) => switch (v) {
    'webhook' => NotifyChannelKind.webhook,
    'email' => NotifyChannelKind.email,
    _ => NotifyChannelKind.inApp,
  };

  /// 服务端只提供整表替换：先读最新的再改，避免丢掉别人刚加的。
  Future<void> _editChannels(
    List<Map<String, dynamic>> Function(List<Map<String, dynamic>>) edit,
  ) async {
    final now = jsonRows(await robot.api.get('/alert-channels'));
    await robot.api.put('/alert-channels', edit(now));
    robot.notifyLocal('changed', 'alert_channels');
  }

  @override
  Future<void> addChannel(NotifyChannelDraft d) => _editChannels(
    (list) => [
      ...list,
      {
        'name': d.name,
        'min_severity': d.minSeverity.name,
        ...switch (d.kind) {
          NotifyChannelKind.inApp => const {'kind': 'in_app'},
          NotifyChannelKind.webhook => {
            'kind': 'webhook',
            'url': d.url,
            'format': d.format.name,
          },
          NotifyChannelKind.email => {'kind': 'email', 'to': d.to},
        },
      },
    ],
  );

  @override
  Future<void> removeChannel(String name) => _editChannels(
    (list) => [
      for (final c in list)
        if (c['name'] != name) c,
    ],
  );

  @override
  Future<void> testChannel(String name) =>
      robot.api.post('/alert-channels/test', {'name': name});

  @override
  Stream<OnCallRoster> watchRoster() => robot.poll(
    () async {
      final j = jsonMap(await robot.api.get('/on-call'));
      return OnCallRoster(
        weeks: (j['weeks'] as List? ?? const []).cast<String>(),
        escalateAfter: Duration(
          seconds: number(j['escalate_after_secs']).round(),
        ),
        escalateToId: j['escalate_to_id'],
      );
    },
    resources: {'on_call'},
    every: _every,
  );
}
