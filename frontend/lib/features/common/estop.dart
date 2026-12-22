import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/widgets/widgets.dart';
import '../../data/providers.dart';
import 'notice.dart';

/// 急停的唯一入口（§8.1）。
///
/// - 触发：任何时候都可用，不看设备在线状态、不确认；重复触发无害。
/// - 解除：单独的动作，界面先确认。键盘不能解除。
/// - 没有得到机器人确认时，用不会自动消失的红条提示去现场处理。
class EstopActions {
  EstopActions(this._ref);

  final Ref _ref;

  AppNotices get _notices => _ref.read(appNoticesProvider.notifier);

  String _names(Iterable<String> ids) =>
      ids.map((id) => _ref.read(deviceProvider(id))?.name ?? id).join('、');

  static const _onSite = '请立即到现场确认，或使用机身急停 / 遥控器';

  Future<void> trigger(Iterable<String> deviceIds) async {
    final repo = _ref.read(controlRepositoryProvider);
    final failed = <String>[];
    final unconfirmed = <String>[];
    Object? error;
    await Future.wait([
      for (final id in deviceIds)
        repo
            .setEstop(id, active: true)
            .then<void>(
              (r) {
                if (!r.allConfirmed) unconfirmed.add(id);
              },
              onError: (Object e) {
                failed.add(id);
                error = e;
              },
            ),
    ]);
    if (failed.isNotEmpty) {
      _notices.show(
        BannerKind.emergency,
        '急停没有发出（${_names(failed)}）：${errorText(error!)}。$_onSite',
      );
    }
    if (unconfirmed.isNotEmpty) {
      _notices.show(
        BannerKind.emergency,
        '${_names(unconfirmed)} 没有确认急停，可能仍在运动。$_onSite',
      );
    }
  }

  Future<void> release(Iterable<String> deviceIds) async {
    final repo = _ref.read(controlRepositoryProvider);
    await Future.wait([
      for (final id in deviceIds)
        guardAction(_ref, () async {
          final r = await repo.setEstop(id, active: false);
          if (!r.allConfirmed) {
            throw StateError('${_names([id])} 还没有确认解除，恢复连接后会自动重试');
          }
        }),
    ]);
  }

  Future<void> triggerGlobal() async {
    try {
      final r = await _ref
          .read(safetyRepositoryProvider)
          .setGlobalEstop(active: true);
      if (!r.allConfirmed) {
        _notices.show(
          BannerKind.emergency,
          '全局急停已触发，但 ${_names(r.unconfirmed)} 没有确认，可能仍在运动。$_onSite',
        );
      }
    } on Object catch (e) {
      _notices.show(BannerKind.emergency, '全局急停没有发出：${errorText(e)}。$_onSite');
    }
  }

  Future<void> releaseGlobal() => guardAction(_ref, () async {
    final r = await _ref
        .read(safetyRepositoryProvider)
        .setGlobalEstop(active: false);
    if (r.stillStopped.isNotEmpty) {
      _notices.show(
        BannerKind.info,
        '${_names(r.stillStopped)} 仍处于单机急停，需要分别解除',
      );
    }
    if (!r.allConfirmed) {
      _notices.show(
        BannerKind.warning,
        '${_names(r.unconfirmed)} 还没有确认解除，恢复连接后会自动重试',
      );
    }
  });
}

final estopActionsProvider = Provider<EstopActions>(EstopActions.new);

/// 解除单机 / 联调设备的急停，先确认现场安全。
Future<void> confirmReleaseEstop(
  BuildContext context,
  WidgetRef ref,
  List<String> deviceIds,
) async {
  final actions = ref.read(estopActionsProvider);
  final ok = await confirmAction(
    context,
    title: deviceIds.length > 1 ? '解除 ${deviceIds.length} 台设备的急停？' : '解除急停？',
    message: '请先确认设备周围没有人和障碍物。解除后设备可以重新接受运动指令。',
    confirmLabel: '解除急停',
  );
  if (ok) await actions.release(deviceIds);
}

/// 空格触发急停：页面任何位置有焦点（包括没有焦点）都有效，
/// 只有正在输入文字、或弹窗打开时让给输入框和弹窗。
class SpaceEstop extends StatefulWidget {
  const SpaceEstop({super.key, required this.onTrigger, required this.child});

  final VoidCallback onTrigger;
  final Widget child;

  @override
  State<SpaceEstop> createState() => _SpaceEstopState();
}

class _SpaceEstopState extends State<SpaceEstop> {
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    super.dispose();
  }

  bool _onKey(KeyEvent e) {
    if (e is! KeyDownEvent || e.logicalKey != LogicalKeyboardKey.space) {
      return false;
    }
    final focused = FocusManager.instance.primaryFocus?.context;
    if (focused != null) {
      if (focused.widget is EditableText ||
          focused.findAncestorWidgetOfExactType<EditableText>() != null ||
          ModalRoute.of(focused) is PopupRoute) {
        return false;
      }
    }
    widget.onTrigger();
    return true;
  }

  /// 空格不再传给焦点所在的按钮，避免急停的同时又点了它。
  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, e) => e.logicalKey == LogicalKeyboardKey.space
        ? KeyEventResult.handled
        : KeyEventResult.ignored,
    child: widget.child,
  );
}
