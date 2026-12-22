import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uniconsole/app/destinations.dart';
import 'package:uniconsole/core/widgets/widgets.dart';
import 'package:uniconsole/data/mock/mock_repositories.dart';
import 'package:uniconsole/data/models/models.dart';
import 'package:uniconsole/data/providers.dart';
import 'package:uniconsole/data/repositories/repositories.dart';
import 'package:uniconsole/features/common/estop.dart';
import 'package:uniconsole/features/common/notice.dart';
import 'package:uniconsole/features/control/control_input.dart';

import 'helpers.dart' hide open;
import 'helpers.dart' as app;

/// 急停结果可控的假仓库，记录收到的移动与停止。
class _Control implements ControlRepository {
  Object? error;
  bool confirmed = true;
  final estops = <(String, bool)>[];
  final sent = <String>[];
  final rejected = StreamController<String>.broadcast();

  @override
  Future<EstopResult> setEstop(String id, {required bool active}) async {
    estops.add((id, active));
    if (error != null) throw error!;
    return confirmed
        ? EstopResult(confirmed: [id])
        : EstopResult(unconfirmed: [id]);
  }

  @override
  Stream<String> watchMoveRejected() => rejected.stream;
  @override
  void move(String id, double vx, double vy, double wz) =>
      sent.add('move $vx $vy $wz');
  @override
  void stop(String id) => sent.add('stop');
  @override
  Stream<bool> watchEstop(String id) => Stream.value(false);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

void main() {
  group('急停结果', () {
    late _Control repo;
    late ProviderContainer c;
    setUp(() {
      repo = _Control();
      c = ProviderContainer(
        overrides: [controlRepositoryProvider.overrideWithValue(repo)],
      );
      addTearDown(c.dispose);
    });

    test('已确认时不打扰', () async {
      await c.read(estopActionsProvider).trigger(['robot-01']);
      expect(c.read(appNoticesProvider), isEmpty);
    });

    test('机器人没有确认：红条提示去现场，不自动消失', () async {
      repo.confirmed = false;
      await c.read(estopActionsProvider).trigger(['robot-01']);
      final n = c.read(appNoticesProvider).single;
      expect(n.kind, BannerKind.emergency);
      expect(n.sticky, isTrue);
      expect(n.text, contains('没有确认急停'));
    });

    test('一台发送失败不影响其他设备，并说明没有发出', () async {
      repo.error = StateError('网络不通');
      await c.read(estopActionsProvider).trigger(['a', 'b']);
      expect(repo.estops, [('a', true), ('b', true)]);
      expect(c.read(appNoticesProvider).single.text, contains('急停没有发出'));
    });
  });

  group('操控输入', () {
    late _Control repo;
    late ProviderContainer c;
    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      repo = _Control();
      c = ProviderContainer(
        overrides: [controlRepositoryProvider.overrideWithValue(repo)],
      );
    });
    KeyEvent down(LogicalKeyboardKey k) => KeyDownEvent(
      logicalKey: k,
      physicalKey: PhysicalKeyboardKey.keyW,
      timeStamp: Duration.zero,
    );

    test('松开立即发零速度；离开页面时停车且不抛异常', () {
      final sub = c.listen(controlInputProvider('d'), (_, _) {});
      final input = c.read(controlInputProvider('d').notifier);
      input.key(down(LogicalKeyboardKey.keyW));
      expect(repo.sent.last, 'move 0.8 -0.0 -0.0');
      input.releaseKeys();
      expect(repo.sent.last, startsWith('move 0.0'));
      input.key(down(LogicalKeyboardKey.keyW));
      sub.close();
      c.dispose();
      expect(repo.sent.last, 'stop');
    });

    test('急停后长按的重复事件不会让设备重新移动', () {
      c.listen(controlInputProvider('d'), (_, _) {});
      final input = c.read(controlInputProvider('d').notifier);
      input.key(down(LogicalKeyboardKey.keyW));
      input.halt();
      final n = repo.sent.length;
      input.key(
        const KeyRepeatEvent(
          logicalKey: LogicalKeyboardKey.keyW,
          physicalKey: PhysicalKeyboardKey.keyW,
          timeStamp: Duration.zero,
        ),
      );
      expect(repo.sent.length, n);
      expect(c.read(controlInputProvider('d')).active, isFalse);
      c.dispose();
    });

    test('服务端拒绝移动后清空输入', () async {
      c.listen(controlInputProvider('d'), (_, _) {});
      final input = c.read(controlInputProvider('d').notifier);
      input.key(down(LogicalKeyboardKey.keyW));
      repo.rejected.add('d');
      await Future<void>.delayed(Duration.zero);
      expect(c.read(controlInputProvider('d')).active, isFalse);
      c.dispose();
    });
  });

  testWidgets('设备离线时急停按钮仍可用，并提示没有得到确认', (tester) async {
    final container = await app.open(
      tester,
      location: Routes.control('robot-05'),
    );
    expect(
      container.read(deviceProvider('robot-05'))!.status.isOnline,
      isFalse,
    );
    final stop = find.widgetWithText(EmergencyStopButton, '急停');
    expect(tester.widget<EmergencyStopButton>(stop).onPressed, isNotNull);
    await tester.tap(stop);
    await settle(tester);
    expect(find.textContaining('没有确认急停'), findsOneWidget);
    await tester.tap(find.text('知道了'));
    await settle(tester);
    expect(find.textContaining('没有确认急停'), findsNothing);
    await close(tester);
  });

  testWidgets('焦点在别的按钮上时空格仍是急停；Ctrl+Shift+E 不会被当成转向', (tester) async {
    final container = await app.open(
      tester,
      location: Routes.control('robot-01'),
    );
    MockWorld world() => container.read(mockWorldProvider);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle(tester);
    expect(container.read(controlInputProvider('robot-01')).active, isFalse);
    expect(world().safety.state.globalEstop, isTrue);
    await world().safety.setGlobalEstop(active: false);
    await settle(tester);

    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await settle(tester);
    expect(container.read(estopProvider('robot-01')).value, isTrue);
    await close(tester);
  });
}
