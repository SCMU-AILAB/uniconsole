import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/platform/window_chrome.dart';
import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import '../../data/models/models.dart';
import '../../data/providers.dart';

/// 全局提示条：操作失败、急停没有得到确认、控制权被收回等，在任何页面都要看得到。
@immutable
class AppNotice {
  const AppNotice(this.id, this.kind, this.text);

  final int id;
  final BannerKind kind;
  final String text;

  /// 涉及安全的提示不自动消失，必须手动关闭。
  bool get sticky => kind == BannerKind.emergency;
}

class AppNotices extends Notifier<List<AppNotice>> {
  static const showFor = Duration(seconds: 6);
  static const _max = 3;

  final _timers = <int, Timer>{};
  int _seq = 0;

  @override
  List<AppNotice> build() {
    ref.onDispose(() {
      for (final t in _timers.values) {
        t.cancel();
      }
    });
    return const [];
  }

  void show(BannerKind kind, String text) {
    final kept = [
      for (final n in state)
        if (n.text != text) n,
    ];
    final notice = AppNotice(++_seq, kind, text);
    // 放不下时先挤掉普通提示，安全提示留着。
    while (kept.length >= _max) {
      final i = kept.indexWhere((n) => !n.sticky);
      kept.removeAt(i < 0 ? 0 : i);
    }
    state = [...kept, notice];
    if (!notice.sticky) {
      _timers[notice.id] = Timer(showFor, () => dismiss(notice.id));
    }
  }

  void dismiss(int id) {
    _timers.remove(id)?.cancel();
    if (!ref.mounted) return;
    state = [
      for (final n in state)
        if (n.id != id) n,
    ];
  }
}

final appNoticesProvider = NotifierProvider<AppNotices, List<AppNotice>>(
  AppNotices.new,
);

/// 执行一个操作，失败时弹出提示。返回是否成功。
Future<bool> guardAction(Ref ref, Future<void> Function() action) async {
  final notices = ref.read(appNoticesProvider.notifier);
  try {
    await action();
    return true;
  } on Object catch (e) {
    notices.show(BannerKind.warning, errorText(e));
    return false;
  }
}

/// 异常 → 给人看的一句话。各仓库的异常 `toString()` 都是中文说明。
String errorText(Object e) => switch (e) {
  StateError(:final message) => message,
  _ => '$e'.replaceFirst('Exception: ', ''),
};

/// 供界面调用：`ref.read(actionRunnerProvider)(() => repo.xxx())`。
final actionRunnerProvider =
    Provider<Future<bool> Function(Future<void> Function())>(
      (ref) =>
          (action) => guardAction(ref, action),
    );

extension GuardedAction on WidgetRef {
  /// 执行操作；失败时弹出提示并返回 false。
  Future<bool> guard(Future<void> Function() action) =>
      read(actionRunnerProvider)(action);
}

/// 导出结果：桌面已保存到本机；手机把限时下载链接放进剪贴板。
Future<String> describeExport(ExportedFile f) async {
  if (f.path case final path?) return '已保存到 $path';
  if (f.link case final link?) {
    await Clipboard.setData(ClipboardData(text: '$link'));
    return '「${f.name}」的下载链接已复制，请在 15 分钟内用浏览器打开';
  }
  return '正在导出 ${f.name}，完成后在「下载」中查看';
}

class NoticeOverlay extends ConsumerWidget {
  const NoticeOverlay({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(serverNoticesProvider, (_, next) {
      if (next.value case final n?) {
        ref
            .read(appNoticesProvider.notifier)
            .show(n.warning ? BannerKind.warning : BannerKind.info, n.text);
      }
    });
    final notices = ref.watch(appNoticesProvider);
    final mobile = LayoutSize.ofContext(context).isMobile;
    final top =
        (mobile
            ? MediaQuery.paddingOf(context).top
            : WindowChrome.titlebarHeight) +
        AppSpacing.x2;
    return Stack(
      children: [
        child,
        Positioned(
          top: top,
          left: AppSpacing.x4,
          right: AppSpacing.x4,
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final n in notices)
                    Padding(
                      key: ValueKey(n.id),
                      padding: const EdgeInsets.only(bottom: AppSpacing.x2),
                      child: Material(
                        elevation: 4,
                        borderRadius: BorderRadius.circular(AppRadius.group),
                        child: AppBanner(
                          kind: n.kind,
                          message: n.text,
                          action: SecondaryButton(
                            label: '知道了',
                            onPressed: () => ref
                                .read(appNoticesProvider.notifier)
                                .dismiss(n.id),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}
