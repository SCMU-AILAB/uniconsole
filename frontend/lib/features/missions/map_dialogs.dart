import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import '../../data/models/models.dart';
import '../../data/providers.dart';
import '../common/notice.dart';
import 'mission_state.dart';

/// 登记地图（`POST /maps`，管理员与设备管理者）。
Future<void> showAddMap(BuildContext context, WidgetRef ref) async {
  // 默认填上在线设备正在上报、还没登记的地图 ID，省得去机器人上查。
  final known = {
    for (final m in ref.read(mapsProvider).value ?? const <SiteMap>[]) m.id,
  };
  final seen = {
    for (final d in ref.read(devicesProvider).value ?? const <Device>[])
      if (d.status.isOnline) ref.read(telemetryProvider(d.id)).value?.mapId,
  }.whereType<String>().where((id) => id.isNotEmpty && !known.contains(id));
  final draft = await showAppDialog<MapDraft?>(
    context: context,
    builder: (context) => _AddMapDialog(suggestedId: seen.firstOrNull ?? ''),
  );
  if (draft == null) return;
  final ui = ref.read(missionsUiProvider.notifier);
  final ok = await ref.guard(
    () => ref.read(missionRepositoryProvider).addMap(draft),
  );
  if (!ok) return;
  ui
    ..map(draft.id)
    ..notify(BannerKind.success, '已登记地图「${draft.name}」');
}

Future<void> confirmDeleteMap(
  BuildContext context,
  WidgetRef ref,
  SiteMap map,
) async {
  final ok = await confirmAction(
    context,
    title: '删除地图「${map.name}」？',
    message: '充电桩标注会一起删除。上面还有任务或围栏时不能删除。',
    confirmLabel: '删除',
    destructive: true,
  );
  if (!ok) return;
  await ref.guard(() => ref.read(missionRepositoryProvider).deleteMap(map.id));
}

class _AddMapDialog extends StatefulWidget {
  const _AddMapDialog({required this.suggestedId});

  final String suggestedId;

  @override
  State<_AddMapDialog> createState() => _AddMapDialogState();
}

class _AddMapDialogState extends State<_AddMapDialog> {
  late final _id = TextEditingController(text: widget.suggestedId);
  final _name = TextEditingController();
  final _width = TextEditingController();
  final _height = TextEditingController();
  final _x = TextEditingController(text: '0');
  final _y = TextEditingController(text: '0');

  @override
  void dispose() {
    for (final c in [_id, _name, _width, _height, _x, _y]) {
      c.dispose();
    }
    super.dispose();
  }

  static double? _number(TextEditingController c) {
    final v = double.tryParse(c.text.trim());
    return v == null || !v.isFinite ? null : v;
  }

  MapDraft? get _draft {
    final id = _id.text.trim(), name = _name.text.trim();
    final w = _number(_width), h = _number(_height);
    final x = _number(_x), y = _number(_y);
    if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(id) || name.isEmpty) return null;
    if (w == null || h == null || x == null || y == null) return null;
    if (w <= 0 || h <= 0 || w >= 10000 || h >= 10000) return null;
    return MapDraft(
      id: id,
      name: name,
      width: w,
      height: h,
      origin: Offset(x, y),
    );
  }

  @override
  Widget build(BuildContext context) {
    final mobile = LayoutSize.ofContext(context).isMobile;
    Widget field(
      String label,
      TextEditingController controller, {
      String hint = '',
      bool numeric = false,
      bool autofocus = false,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.x3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            label,
            style: context.type.subheadStrong.copyWith(
              color: context.colors.secondaryLabel,
            ),
          ),
          const SizedBox(height: AppSpacing.x1),
          AppTextField(
            hint: hint,
            semanticLabel: label,
            controller: controller,
            autofocus: autofocus,
            mobile: mobile,
            keyboardType: numeric
                ? const TextInputType.numberWithOptions(
                    decimal: true,
                    signed: true,
                  )
                : null,
            onChanged: (_) => setState(() {}),
          ),
        ],
      ),
    );
    Widget pair(Widget a, Widget b) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: a),
        const SizedBox(width: AppSpacing.x3),
        Expanded(child: b),
      ],
    );
    final draft = _draft;
    return AppAlert<MapDraft?>(
      title: '登记地图',
      message: '登记的是场地范围，墙体不会自动画出。地图 ID 必须与机器人上报的一致，否则看不到它的位置。',
      primaryEnabled: draft != null,
      maxWidth: 420,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          field('名称', _name, hint: '如 一层大厅', autofocus: true),
          field('地图 ID', _id, hint: '如 hall-1f'),
          pair(
            field('宽（米）', _width, hint: '如 40', numeric: true),
            field('高（米）', _height, hint: '如 20', numeric: true),
          ),
          pair(
            field('左下角 x（米）', _x, hint: '0', numeric: true),
            field('左下角 y（米）', _y, hint: '0', numeric: true),
          ),
        ],
      ),
      actions: [
        const AlertAction<MapDraft?>(
          label: '取消',
          value: null,
          kind: AlertActionKind.cancel,
        ),
        AlertAction<MapDraft?>(label: '登记', value: draft),
      ],
    );
  }
}
