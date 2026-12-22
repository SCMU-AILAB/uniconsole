import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:uniconsole/app/destinations.dart';
import 'package:uniconsole/data/api/live_auth_repository.dart';
import 'package:uniconsole/data/api/token_store.dart';
import 'package:uniconsole/data/providers.dart';
import 'package:uniconsole/main.dart';

import 'helpers.dart' show close, settle, tapText;

const _member = {
  'id': 'm-1',
  'name': '测试员',
  'handle': 'tester',
  'initials': '测',
  'color': '#FF2D55',
  'role': 'admin',
  'status': 'active',
  'device_ids': null,
};

const _device = {
  'id': 'dog-1',
  'name': '一号机',
  'code': 'DOG-1',
  'model': 'Test Dog',
  'kind': 'dog',
  'status': 'online',
  'online': true,
  'meta': {
    'capabilities': ['move', 'mode', 'action', 'telemetry'],
    'skills': <Object>[],
  },
};

const _map = {
  'id': 'hall',
  'name': '一层大厅',
  'width_m': 40,
  'height_m': 20,
  'origin': [-10, -5],
};

/// 刚部署、还没有任何数据的服务器。
Map<String, Object?> _empty() => {
  '/auth/me': _member,
  '/members': [_member],
  '/me/preferences': <String, Object?>{},
  '/safety': {'global_estop': false, 'active_zones': 0, 'policies': {}},
  '/firmware/release': {
    'latest': <String, Object?>{},
    'agent_version': null,
    'notes': <String>[],
  },
  '/maintenance-window': {'start_min': 45, 'end_min': 100},
  '/recordings/storage': {
    'used_bytes': 0,
    'total_bytes': null,
    'retention_days': 30,
    'auto_rules': <String>[],
  },
  '/on-call': {
    'weeks': <String>[],
    'escalate_after_secs': 600,
    'escalate_to_id': null,
  },
};

/// 字段尽量缺省的一套数据：没有执行设备的任务、没有负责人的告警、没有编排的会话。
Map<String, Object?> _sparse() => {
  ..._empty(),
  '/devices': [_device],
  '/devices/dog-1': _device,
  '/maps': [_map],
  '/missions': [
    {
      'id': 'ms-1',
      'name': '巡检',
      'map_id': 'hall',
      'assignee': <String, Object?>{},
      'state': 'paused',
      'completed': 0,
      'schedule': '',
      'waypoints': [
        {'name': '门口', 'x': 1, 'y': 2, 'yaw': 0, 'stay_secs': 0},
      ],
    },
  ],
  '/alerts': [
    {
      'id': 'a-1',
      'severity': 'critical',
      'state': 'open',
      'title': '电机过热',
      'device_id': 'dog-1',
      'created_at': '2026-12-22T00:00:00Z',
    },
  ],
  '/alerts/a-1': {'id': 'a-1', 'events': <Object>[]},
  '/alerts/a-1/history': {'values': <Object>[], 'threshold': 60},
  '/fleet-sessions': [
    {
      'id': 's-1',
      'number': 1,
      'title': '联调',
      'initiator_id': 'm-1',
      'created_at': '2026-12-22T00:00:00Z',
      'device_ids': ['dog-1'],
      'timeline': <Object>[],
      'timeline_length_ms': 0,
      'paused': true,
    },
  ],
  '/recordings': [
    {
      'id': 'r-1',
      'name': '手动录制',
      'device_ids': ['dog-1'],
      'start': '2026-12-22T00:00:00Z',
      'end': '2026-12-22T00:01:00Z',
      'size_bytes': 1200,
      'tags': <String>[],
    },
  ],
  '/recordings/r-1': {'id': 'r-1', 'map_id': null},
  '/recordings/r-1/samples': {
    'temperature': <Object>[],
    'velocity': [null, 0.2],
    'trajectory': [
      null,
      [1, 2],
    ],
  },
  '/firmware': [
    {'device_id': 'dog-1', 'current': null, 'target': null, 'state': 'latest'},
  ],
  '/battery-health': [
    {'device_id': 'dog-1', 'cycles': 12, 'monthly': <Object>[]},
  ],
  '/intercom/targets': [
    {
      'id': 'all',
      'label': '全部在线',
      'device_ids': ['dog-1'],
    },
  ],
};

/// 实时连接始终连不上：页面只靠 REST 也要能显示。
class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

class _OfflineClient implements HttpClient {
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      Future.error(const SocketException('offline'));

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}

Future<ProviderContainer> openLive(
  WidgetTester tester,
  String location, {
  required Map<String, Object?>? data,
  double width = 1440,
  String? writeError,
  List<(String, Object?)>? writes,
}) async {
  tester.view.physicalSize = Size(width, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final client = MockClient((r) async {
    final path = r.url.path.replaceFirst('/api/v1', '');
    if (r.method != 'GET') {
      writes?.add((
        '${r.method} $path',
        r.body.isEmpty ? null : jsonDecode(r.body),
      ));
    }
    if (r.method != 'GET' && writeError != null) {
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'error': {'code': 'conflict', 'message': writeError},
          }),
        ),
        409,
      );
    }
    final body = data == null
        ? {
            'error': {'code': 'internal', 'message': '服务器出错'},
          }
        : data[path] ?? (r.method == 'GET' ? <Object>[] : <String, Object?>{});
    return http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      data == null ? 500 : 200,
    );
  });
  final store = MemoryTokenStore()
    ..server = '127.0.0.1:1'
    ..session = {
      'server': '127.0.0.1:1',
      'token': 't',
      'session_id': 's',
      'expires_at': DateTime.now()
          .add(const Duration(hours: 1))
          .toIso8601String(),
      'member': _member,
    };
  final auth = await LiveAuthRepository.restore(store, client: client);
  expect(auth.session, isNotNull);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [authRepositoryProvider.overrideWithValue(auth)],
      child: UniConsoleApp(initialLocation: location),
    ),
  );
  final container = ProviderScope.containerOf(
    tester.element(find.byType(UniConsoleApp)),
  );
  await settle(tester);
  return container;
}

void main() {
  setUp(() => HttpOverrides.global = _Offline());

  const pages = [
    Routes.devices,
    Routes.fleetHome,
    Routes.missions,
    Routes.alerts,
    Routes.recordings,
    Routes.maintenance,
    Routes.safety,
    Routes.leases,
    Routes.members,
    Routes.agent,
    Routes.settings,
    Routes.me,
  ];

  /// 演示数据里的人名、设备名不能出现在真实会话里。
  void noDemoData() {
    for (final name in ['Alpha', 'Bravo', 'Charlie', '林悦', 'Kanade']) {
      expect(find.textContaining(name), findsNothing, reason: '混进了演示数据 $name');
    }
  }

  for (final (label, data, extra) in [
    ('空服务器', _empty(), const <String>[]),
    (
      '字段缺省',
      _sparse(),
      const [
        '/devices/dog-1',
        '/devices/dog-1/sensors',
        '/fleet/s-1',
        '/alerts/a-1',
        '/recordings/r-1',
      ],
    ),
    ('服务器出错', null, const <String>[]),
  ]) {
    for (final width in [1440.0, 390.0]) {
      for (final page in [...pages, ...extra]) {
        testWidgets('$label · ${width.toInt()} 宽 · $page', (tester) async {
          await openLive(tester, page, data: data, width: width);
          expect(tester.takeException(), isNull);
          noDemoData();
          await close(tester);
        });
      }
    }
  }

  testWidgets('页面显示的是服务器返回的数据', (tester) async {
    for (final (page, text) in [
      (Routes.devices, '一号机'),
      (Routes.missions, '巡检'),
      (Routes.alerts, '电机过热'),
      (Routes.recordings, '手动录制'),
      (Routes.maintenance, '12 次循环'),
      (Routes.members, '测试员'),
      (Routes.fleetHome, '选择设备发起'),
    ]) {
      await openLive(tester, page, data: _sparse());
      expect(find.textContaining(text), findsWidgets, reason: page);
      await close(tester);
    }
  });

  testWidgets('没接入的能力不给可点的假按钮', (tester) async {
    await openLive(tester, Routes.maintenance, data: _sparse());
    expect(find.text('重启'), findsNothing);
    expect(find.textContaining('尚未接入'), findsWidgets);
    await close(tester);
    await openLive(tester, Routes.agent, data: _sparse());
    expect(find.textContaining('智能体服务尚未接入'), findsOneWidget);
    await close(tester);
  });

  testWidgets('保存失败时弹出服务器给的原因', (tester) async {
    final data = _sparse();
    await openLive(tester, '/fleet/s-1', data: data, writeError: '急停还没有解除');
    await tapText(tester, '恢复会话');
    expect(find.textContaining('急停还没有解除'), findsOneWidget);
    await close(tester);
    await openLive(tester, Routes.missions, data: data, writeError: '一号机被别人占用');
    await tapText(tester, '立即执行');
    expect(find.textContaining('一号机被别人占用'), findsOneWidget);
    await close(tester);
  });

  testWidgets('回放深链打开对应录制和时间点', (tester) async {
    final c = await openLive(
      tester,
      'uniconsole://replay/r-1?t=20',
      data: _sparse(),
    );
    expect(tester.takeException(), isNull);
    expect(find.textContaining('手动录制'), findsWidgets);
    expect(c.read(demoProvider), isFalse);
    await close(tester);
  });

  /// 没有暂停的会话，设备上报了技能。
  Map<String, Object?> running({String? playing}) {
    final data = _sparse();
    final session = {
      ...(data['/fleet-sessions'] as List).single as Map<String, Object?>,
      'paused': false,
      'timeline': [
        {
          'device_id': 'dog-1',
          'start_ms': 0,
          'end_ms': 2000,
          'action': 'hello',
          'kind': 'act',
        },
      ],
      'timeline_length_ms': 2000,
      'playback_started_at': playing,
    };
    final device = {
      ..._device,
      'meta': {
        'skills': [
          {'name': 'hello', 'description': '打招呼'},
          {'name': 'say', 'description': '播报'},
        ],
      },
    };
    return {
      ...data,
      '/devices': [device],
      '/devices/dog-1': device,
      '/fleet-sessions': [session],
    };
  }

  for (final width in [1440.0, 390.0]) {
    testWidgets('编排：接在后面加动作并保存 · ${width.toInt()} 宽', (tester) async {
      final writes = <(String, Object?)>[];
      await openLive(
        tester,
        '/fleet/s-1',
        data: running(),
        width: width,
        writes: writes,
      );
      await tapText(tester, '编辑编排');
      expect(tester.takeException(), isNull);
      expect(find.textContaining('打招呼'), findsWidgets);
      await tapText(tester, '移动');
      await tapText(tester, '添加动作');
      await tapText(tester, '保存');
      final (path, body) = writes.single;
      expect(path, 'PATCH /fleet-sessions/s-1');
      expect((body! as Map)['timeline'], [
        {
          'device_id': 'dog-1',
          'start_ms': 0,
          'end_ms': 2000,
          'action': 'hello',
          'kind': 'act',
        },
        {
          'device_id': 'dog-1',
          'start_ms': 2000,
          'end_ms': 4000,
          'action': '前进 1 m',
          'kind': 'move',
        },
      ]);
      await close(tester);
    });
  }

  testWidgets('编排：时间重叠时不能添加', (tester) async {
    await openLive(tester, '/fleet/s-1', data: running());
    await tapText(tester, '编辑编排');
    await tester.enterText(find.bySemanticsLabel('开始（秒）').last, '1');
    await tester.pump();
    expect(find.textContaining('时间重叠'), findsOneWidget);
    await close(tester);
  });

  testWidgets('编排：确认后才执行，执行中只能停止', (tester) async {
    final writes = <(String, Object?)>[];
    await openLive(tester, '/fleet/s-1', data: running(), writes: writes);
    await tapText(tester, '执行编排');
    expect(writes, isEmpty);
    await tapText(tester, '开始执行');
    expect(writes.single.$1, 'POST /fleet-sessions/s-1/play');
    await close(tester);

    writes.clear();
    final now = DateTime.now().toUtc().toIso8601String();
    await openLive(
      tester,
      '/fleet/s-1',
      data: running(playing: now),
      writes: writes,
    );
    expect(find.text('编辑编排'), findsNothing);
    await tapText(tester, '停止执行');
    expect(writes.single.$1, 'POST /fleet-sessions/s-1/play/stop');
    await close(tester);
  });

  testWidgets('没有地图时可以直接登记', (tester) async {
    final writes = <(String, Object?)>[];
    await openLive(tester, Routes.missions, data: _empty(), writes: writes);
    await tapText(tester, '登记地图');
    Future<void> fill(String label, String text) =>
        tester.enterText(find.bySemanticsLabel(label).last, text);
    await fill('名称', '大厅');
    await fill('地图 ID', 'hall');
    await fill('宽（米）', '40');
    await fill('高（米）', '20');
    await fill('左下角 x（米）', '-10');
    await tester.pump();
    await tapText(tester, '登记');
    expect(writes.single.$1, 'POST /maps');
    expect(writes.single.$2, {
      'id': 'hall',
      'name': '大厅',
      'width_m': 40.0,
      'height_m': 20.0,
      'origin': [-10.0, 0.0],
    });
    await close(tester);
  });

  testWidgets('添加邮件渠道时保留已有渠道', (tester) async {
    final writes = <(String, Object?)>[];
    const old = {
      'name': '值班群',
      'min_severity': 'info',
      'kind': 'webhook',
      'url': 'https://example.com/hook',
      'format': 'wecom',
    };
    await openLive(
      tester,
      Routes.alerts,
      data: {
        ..._sparse(),
        '/alert-channels': [old],
      },
      writes: writes,
    );
    await tester.ensureVisible(find.bySemanticsLabel('添加通知渠道'));
    await tester.tap(find.bySemanticsLabel('添加通知渠道'));
    await tester.pumpAndSettle(const Duration(milliseconds: 50));
    await tapText(tester, '邮件');
    await tester.enterText(find.bySemanticsLabel('名称，如 值班群').last, '值班邮箱');
    await tester.enterText(
      find.bySemanticsLabel('收件人邮箱，多个用逗号分开').last,
      'a@example.com，b@example.com',
    );
    await tester.pump();
    await tapText(tester, '添加');
    expect(writes.single.$1, 'PUT /alert-channels');
    expect(writes.single.$2, [
      old,
      {
        'name': '值班邮箱',
        'min_severity': 'warning',
        'kind': 'email',
        'to': ['a@example.com', 'b@example.com'],
      },
    ]);
    await close(tester);
  });
}
