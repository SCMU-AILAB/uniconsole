import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import '../../data/models/models.dart';
import '../../data/providers.dart';

/// 平移与转向，文字与服务端 `fleet_timeline::movement` 的识别规则一致。
enum MoveKind {
  forward('前进', 'm'),
  back('后退', 'm'),
  left('左移', 'm'),
  right('右移', 'm'),
  turnLeft('左转', '°'),
  turnRight('右转', '°');

  const MoveKind(this.label, this.unit);

  final String label;
  final String unit;

  bool get turns => this == turnLeft || this == turnRight;

  /// 「前进 3 m」「左转 90°」。
  String action(double amount) =>
      turns ? '$label ${_num(amount)}°' : '$label ${_num(amount)} m';
}

String _num(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : '$v';

/// 秒，最多一位小数。
String _secs(Duration d) => _num((d.inMilliseconds / 100).round() / 10);

/// 编辑动作编排；取消时返回 null。
Future<List<TrackAction>?> showChoreographyEditor(
  BuildContext context,
  FleetSession session,
) => showAppDialog<List<TrackAction>?>(
  context: context,
  barrierDismissible: false,
  builder: (context) => _ChoreographyEditor(session: session),
);

class _ChoreographyEditor extends ConsumerStatefulWidget {
  const _ChoreographyEditor({required this.session});

  final FleetSession session;

  @override
  ConsumerState<_ChoreographyEditor> createState() =>
      _ChoreographyEditorState();
}

class _ChoreographyEditorState extends ConsumerState<_ChoreographyEditor> {
  /// 已退出会话的设备不会执行，不带进编辑器。
  late final _items = [
    for (final a in widget.session.timeline)
      if (widget.session.deviceIds.contains(a.deviceId)) a,
  ];

  /// 为空 = 全部设备。
  String? _device;
  var _kind = TrackActionKind.pose;
  var _mode = MotionMode.stand;
  var _move = MoveKind.forward;
  String? _skill;
  final _amount = TextEditingController(text: '1');
  final _start = TextEditingController(text: '0');
  final _length = TextEditingController(text: '2');

  @override
  void initState() {
    super.initState();
    _suggestStart();
  }

  @override
  void dispose() {
    _amount.dispose();
    _start.dispose();
    _length.dispose();
    super.dispose();
  }

  List<String> get _targets =>
      _device == null ? widget.session.deviceIds : [_device!];

  /// 默认接在所选设备最后一个动作后面。
  void _suggestStart() {
    final last = _items
        .where((a) => _targets.contains(a.deviceId))
        .fold(Duration.zero, (m, a) => a.end > m ? a.end : m);
    _start.text = _secs(last);
  }

  Duration? _time(TextEditingController c) {
    final v = double.tryParse(c.text.trim());
    return v == null || !v.isFinite || v < 0 || v > 600
        ? null
        : Duration(milliseconds: (v * 1000).round());
  }

  /// 所选设备共有的技能。
  List<DeviceSkill> _skills(Map<String, Device> devices) {
    List<DeviceSkill> of(String id) => [
      for (final s in devices[id]?.skills ?? const <DeviceSkill>[])
        if (!s.needsParams) s,
    ];
    final targets = _targets;
    if (targets.isEmpty) return const [];
    return [
      for (final s in of(targets.first))
        if (targets.every((id) => of(id).any((x) => x.name == s.name))) s,
    ];
  }

  /// 不能添加的原因；可以添加时为 null。
  String? _problem(List<DeviceSkill> skills) {
    final start = _time(_start), length = _time(_length);
    if (start == null || length == null || length == Duration.zero) {
      return '开始和时长要填秒数，时长大于 0';
    }
    if (start + length > const Duration(minutes: 10)) return '编排最长 10 分钟';
    if (_kind == TrackActionKind.move) {
      final v = double.tryParse(_amount.text.trim());
      if (v == null || !v.isFinite || v <= 0) return '请填写移动的距离或角度';
    }
    if (_kind == TrackActionKind.act && skills.isEmpty) {
      return '所选设备没有共同的技能';
    }
    for (final id in _targets) {
      for (final a in _items) {
        if (a.deviceId == id && start < a.end && a.start < start + length) {
          return '与已有的「${a.action}」时间重叠';
        }
      }
    }
    return null;
  }

  void _add(List<DeviceSkill> skills) {
    final start = _time(_start)!, end = start + _time(_length)!;
    final action = switch (_kind) {
      TrackActionKind.pose => _mode.label,
      TrackActionKind.move => _move.action(double.parse(_amount.text.trim())),
      TrackActionKind.act => _picked(skills)!.name,
    };
    setState(() {
      _items.addAll([
        for (final id in _targets)
          TrackAction(
            deviceId: id,
            start: start,
            end: end,
            action: action,
            kind: _kind,
          ),
      ]);
      _items.sort((a, b) => a.start.compareTo(b.start));
      _suggestStart();
    });
  }

  DeviceSkill? _picked(List<DeviceSkill> skills) =>
      skills.where((s) => s.name == _skill).firstOrNull ?? skills.firstOrNull;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final t = context.type;
    final mobile = LayoutSize.ofContext(context).isMobile;
    final devices = {
      for (final d in ref.watch(devicesProvider).value ?? const <Device>[])
        d.id: d,
    };
    String name(String id) => devices[id]?.name ?? id;
    final skills = _skills(devices);
    final problem = _problem(skills);

    Widget menu<T>(
      String label,
      T value,
      List<MenuOption<T>> options,
      ValueChanged<T> onSelected,
    ) => AppMenu<T>(
      options: options,
      selected: value,
      onSelected: (v) => setState(() => onSelected(v)),
      anchor: (context, toggle) => Semantics(
        label: label,
        child: SecondaryButton(
          label: options.firstWhere((o) => o.value == value).label,
          trailingIcon: AppIcons.chevronDown,
          onPressed: toggle,
        ),
      ),
    );
    Widget input(String label, String unit, TextEditingController controller) =>
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(label, style: t.body.copyWith(color: c.secondaryLabel)),
            const SizedBox(width: AppSpacing.x1),
            SizedBox(
              width: 64,
              child: AppTextField(
                hint: '0',
                semanticLabel: '$label（$unit）',
                controller: controller,
                mobile: mobile,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
            const SizedBox(width: AppSpacing.x1),
            Text(unit, style: t.body.copyWith(color: c.secondaryLabel)),
          ],
        );
    Widget wrap(List<Widget> children) => Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.x3),
      child: Wrap(
        spacing: AppSpacing.x2,
        runSpacing: AppSpacing.x2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: children,
      ),
    );

    return AppAlert<List<TrackAction>?>(
      title: '编辑动作编排',
      message: '移动的速度 = 距离 ÷ 时长，超过安全策略的限速时走不满距离。',
      maxWidth: 520,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_items.isEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.x3),
              child: Text(
                '还没有动作',
                style: t.body.copyWith(color: c.secondaryLabel),
              ),
            ),
          for (final a in _items)
            Container(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.x1),
              decoration: BoxDecoration(
                border: Border(bottom: BorderSide(color: c.separatorSubtle)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${name(a.deviceId)} · ${skillLabel(devices[a.deviceId], a)}',
                      style: t.body.copyWith(color: c.label),
                    ),
                  ),
                  Text(
                    '${_secs(a.start)}–${_secs(a.end)} 秒',
                    style: t.subhead.copyWith(
                      color: c.secondaryLabel,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  AppIconButton(
                    icon: AppIcons.close,
                    label: '删除${name(a.deviceId)}的${a.action}',
                    onPressed: () => setState(() => _items.remove(a)),
                  ),
                ],
              ),
            ),
          const SizedBox(height: AppSpacing.x4),
          wrap([
            menu<String?>(
              '设备',
              _device,
              [
                const MenuOption(null, '全部设备'),
                for (final id in widget.session.deviceIds)
                  MenuOption(id, name(id)),
              ],
              (v) {
                _device = v;
                _suggestStart();
              },
            ),
            SegmentedControl<TrackActionKind>(
              semanticLabel: '动作类型',
              options: const [
                SegmentOption(TrackActionKind.pose, '姿态'),
                SegmentOption(TrackActionKind.move, '移动'),
                SegmentOption(TrackActionKind.act, '技能'),
              ],
              value: _kind,
              onChanged: (v) => setState(() => _kind = v),
            ),
          ]),
          wrap([
            ...switch (_kind) {
              TrackActionKind.pose => [
                menu('姿态', _mode, [
                  for (final m in MotionMode.values) MenuOption(m, m.label),
                ], (v) => _mode = v),
              ],
              TrackActionKind.move => [
                menu(
                  '方向',
                  _move,
                  [for (final m in MoveKind.values) MenuOption(m, m.label)],
                  (v) {
                    if (v.turns != _move.turns) {
                      _amount.text = v.turns ? '90' : '1';
                    }
                    _move = v;
                  },
                ),
                input(_move.turns ? '角度' : '距离', _move.unit, _amount),
              ],
              TrackActionKind.act => [
                if (_picked(skills) case final picked?)
                  menu('技能', picked.name, [
                    for (final s in skills) MenuOption(s.name, s.label),
                  ], (v) => _skill = v),
              ],
            },
            input('开始', '秒', _start),
            input('时长', '秒', _length),
          ]),
          if (problem != null)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.x2),
              child: Text(
                problem,
                style: t.subhead.copyWith(color: c.secondaryLabel),
              ),
            ),
          SecondaryButton(
            label: '添加动作',
            onPressed: problem == null ? () => _add(skills) : null,
          ),
        ],
      ),
      actions: [
        const AlertAction<List<TrackAction>?>(
          label: '取消',
          value: null,
          kind: AlertActionKind.cancel,
        ),
        AlertAction<List<TrackAction>?>(label: '保存', value: _items),
      ],
    );
  }
}

/// 技能按设备上报的说明显示（`hello` → 打招呼），其余原样。
String skillLabel(Device? device, TrackAction a) =>
    a.kind != TrackActionKind.act
    ? a.action
    : device?.skills.where((s) => s.name == a.action).firstOrNull?.label ??
          a.action;
