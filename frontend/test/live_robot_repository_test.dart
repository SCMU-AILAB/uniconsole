import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:uniconsole/data/api/api_client.dart';
import 'package:uniconsole/data/api/live_robot_repository.dart';
import 'package:uniconsole/data/api/live_safety_repository.dart';
import 'package:uniconsole/data/models/models.dart';
import 'package:uniconsole/data/repositories/repositories.dart';
import 'package:uniconsole/features/control/control_page.dart';

void main() {
  test('device kind and auxiliary controls use advertised metadata', () {
    final device = {
      'id': 'loader-12',
      'name': 'Loader',
      'code': 'WAREHOUSE-12',
      'model': 'Warehouse Rover A',
      'status': 'online',
      'meta': {
        'capabilities': ['mode', 'action'],
        'skills': [
          {
            'name': 'custom_avoid_cycle',
            'control': {'role': 'obstacle_avoidance', 'interaction': 'button'},
          },
          {'name': 'set_light'},
        ],
      },
    };
    final wheeled = deviceFromJson({...device, 'kind': 'wheeled'});
    expect(wheeled.id, 'loader-12');
    expect(wheeled.model, 'Warehouse Rover A');
    expect(wheeled.kind, DeviceKind.wheeled);
    expect(wheeled.supportsMove, isFalse);
    expect(wheeled.supportsPostureModes, isFalse);
    final avoid = AssistRole.avoid.controlFor(wheeled, demo: false);
    expect(avoid?.name, 'custom_avoid_cycle');
    expect(avoid?.interaction, 'button');
    expect(AssistRole.light.controlFor(wheeled, demo: false), isNull);
    expect(deviceFromJson({...device, 'kind': 'other'}).kind, DeviceKind.other);
    expect(
      deviceFromJson({...device, 'kind': 'dog'}).supportsPostureModes,
      isTrue,
    );
  });

  test('real telemetry converts angles and preserves unavailable sensors', () {
    final tm = telemetryFromJson({
      'device_id': 'dog',
      'ts': '2026-11-13T00:00:00Z',
      'roll': pi / 2,
      'pitch': -pi / 4,
      'yaw': pi,
      'pose': {'x': 1, 'y': 2, 'yaw': pi},
      'joint_temps': [],
      'foot_forces': [],
      'battery': null,
    });
    expect(tm.roll, closeTo(90, 0.001));
    expect(tm.pitch, closeTo(-45, 0.001));
    expect(tm.pose.yaw, pi);
    expect(tm.battery, isNull);
    expect(tm.maxJointTemp, isNull);
    expect(tm.jointTemp(3, 2), isNull);
    expect(tm.footForce(3), isNull);
    expect(tm.accel, isEmpty);
  });

  test(
    'authenticated websocket subscribes, streams telemetry and sends frames',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final accepted = Completer<WebSocket>();
      final messages = <Map<String, dynamic>>[];
      server.listen((req) async {
        expect(req.uri.path, '/api/v1/ws');
        expect(req.headers.value('authorization'), 'Bearer test-token');
        final ws = await WebSocketTransformer.upgrade(req);
        ws.listen((raw) {
          final j = jsonDecode(raw as String) as Map<String, dynamic>;
          messages.add(j);
          if (j['type'] == 'subscribe') {
            ws.add(
              jsonEncode({
                'type': 'telemetry',
                'device_id': 'dog',
                'ts': '2026-11-13T00:00:00Z',
                'vx': 0.12,
              }),
            );
          }
        });
        accepted.complete(ws);
      });
      final api = ApiClient(
        base: Uri.parse('http://127.0.0.1:${server.port}/api/v1'),
        token: 'test-token',
      );
      final repo = LiveRobotRepository(api);
      final states = <bool>[];
      final sub = repo.watchConnection().listen(states.add);
      try {
        final tm = await repo
            .watch('dog')
            .first
            .timeout(const Duration(seconds: 3));
        expect(tm.vx, 0.12);
        repo.move('dog', 0.1, 0, 0);
        repo.stop('dog');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(messages.map((j) => j['type']), ['subscribe', 'move', 'stop']);
        final ws = await accepted.future;
        await ws.close();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(states.last, false);
        repo.move('dog', 0.3, 0, 0);
        expect(messages.length, 3); // 断线后的移动不得排队。
      } finally {
        repo.dispose();
        await sub.cancel();
        api.close();
        await server.close(force: true);
      }
    },
  );

  test(
    'REST command failures and lease outcomes use server responses',
    () async {
      final client = MockClient((r) async {
        if (r.url.path.endsWith('/commands')) {
          expect(jsonDecode(r.body)['command'], {'kind': 'stop'});
          return http.Response(
            jsonEncode({
              'ok': false,
              'error': 'robot_error',
              'message': 'SDK rejected',
            }),
            200,
          );
        }
        if (r.url.path.endsWith('/transfer')) {
          expect(jsonDecode(r.body), {
            'kind': 'user',
            'id': 'member',
            'note': 'test',
          });
          return http.Response('{}', 200);
        }
        return http.Response('{"result":"granted","lease":{}}', 200);
      });
      final api = ApiClient(
        base: Uri.parse('http://127.0.0.1:1/api/v1'),
        token: 't',
        client: client,
      );
      final repo = LiveRobotRepository(api);
      try {
        expect(
          (await repo.send('dog', const StopCommand())).error,
          CommandError.rejected,
        );
        expect(await repo.acquire('dog'), LeaseRequestResult.granted);
        await repo.transfer(
          'dog',
          const LeaseTarget.user('member'),
          note: 'test',
        );
      } finally {
        repo.dispose();
        client.close();
      }
    },
  );

  /// 起一个可编程的假服务端；[onMessage] 返回要回给客户端的消息。
  Future<(LiveRobotRepository, List<String>, Future<void> Function())> connect({
    required List<Object> Function(Map<String, dynamic> msg) onMessage,
    Map<String, Object?> Function(HttpRequest req)? rest,
    Future<void> Function()? onAccessChanged,
    int? closeCode,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final requests = <String>[];
    server.listen((req) async {
      if (!req.uri.path.endsWith('/ws')) {
        requests.add('${req.method} ${req.uri.path}');
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode(rest?.call(req) ?? {}));
        await req.response.close();
        return;
      }
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((raw) {
        for (final m in onMessage(jsonDecode(raw as String))) {
          ws.add(jsonEncode(m));
        }
      });
      if (closeCode != null) await ws.close(closeCode);
    });
    final api = ApiClient(
      base: Uri.parse('http://127.0.0.1:${server.port}/api/v1'),
      token: 't',
    );
    final repo = LiveRobotRepository(api, onAccessChanged: onAccessChanged);
    if (closeCode == null) {
      await repo.watchConnection().firstWhere((c) => c);
    }
    return (
      repo,
      requests,
      () async {
        repo.dispose();
        api.close();
        await server.close(force: true);
      },
    );
  }

  test('急停优先走实时连接，返回哪些设备没有确认', () async {
    final (repo, requests, done) = await connect(
      onMessage: (m) => m['type'] == 'estop'
          ? [
              {
                'type': 'estop_result',
                'device_id': null,
                'confirmed': ['a'],
                'unconfirmed': ['b'],
              },
            ]
          : [],
    );
    final r = await LiveSafetyRepository(repo).setGlobalEstop(active: true);
    expect(r.confirmed, ['a']);
    expect(r.unconfirmed, ['b']);
    expect(requests, isEmpty);
    await done();
  });

  test('实时连接没有回应时，半秒后改走 REST', () async {
    final (repo, requests, done) = await connect(
      onMessage: (_) => [],
      rest: (_) => {'estop': true, 'delivered': true, 'confirmed': true},
    );
    final r = await repo.setEstop('a', active: true);
    expect(r.confirmed, ['a']);
    expect(requests, contains('POST /api/v1/devices/a/estop'));
    await done();
  });

  test('移动被拒绝只清空该设备的输入，不断开连接', () async {
    final (repo, _, done) = await connect(
      onMessage: (m) => m['type'] == 'move'
          ? [
              {
                'type': 'error',
                'code': 'forbidden',
                'message': '没有控制权',
                'request': 'move',
                'device_id': 'a',
              },
            ]
          : [],
    );
    final rejected = repo.watchMoveRejected().first;
    repo.move('a', 0.1, 0, 0);
    expect(await rejected.timeout(const Duration(seconds: 2)), 'a');
    expect(repo.connected, isTrue);
    await done();
  });

  test('关闭码 4001 触发重新校验账号', () async {
    final checked = Completer<void>();
    final (_, _, done) = await connect(
      onMessage: (_) => [],
      closeCode: 4001,
      onAccessChanged: () async {
        if (!checked.isCompleted) checked.complete();
      },
    );
    await checked.future.timeout(const Duration(seconds: 3));
    await done();
  });

  test('服务端出现新的枚举值时不报错', () {
    final d = deviceFromJson({
      'id': 'x',
      'name': 'X',
      'code': 'X',
      'model': 'M',
      'kind': 'drone',
      'status': 'sleeping',
    });
    expect((d.kind, d.status), (DeviceKind.other, DeviceStatus.online));
  });
}
