import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import '../../data/models/models.dart';
import '../../data/providers.dart';
import '../common/notice.dart';

/// 注册设备（`POST /devices`，仅平台管理员），成功后显示一次接入令牌。
Future<void> showAddDevice(BuildContext context, WidgetRef ref) async {
  final draft = await showAppDialog<DeviceDraft?>(
    context: context,
    builder: (context) => const _AddDeviceDialog(),
  );
  if (draft == null) return;
  String? token;
  final ok = await ref.guard(
    () async =>
        token = await ref.read(deviceRepositoryProvider).addDevice(draft),
  );
  if (!ok || !context.mounted) return;
  await showSecret(
    context,
    title: '「${draft.name}」已添加',
    message: '把下面两行写进机器人代理的 .env，然后启动代理。令牌只显示这一次，关闭后只能重新生成。',
    secret: 'DEVICE_ID=${draft.id}\nDEVICE_TOKEN=$token',
  );
}

/// 只显示一次的密钥：可选中，可复制。
Future<void> showSecret(
  BuildContext context, {
  required String title,
  required String message,
  required String secret,
}) => showAppDialog<void>(
  context: context,
  builder: (context) => AppAlert<void>(
    title: title,
    message: message,
    maxWidth: 420,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SelectableText(
          secret,
          style: context.type.mono.copyWith(color: context.colors.label),
        ),
        const SizedBox(height: AppSpacing.x3),
        SecondaryButton(
          label: '复制',
          onPressed: () => Clipboard.setData(ClipboardData(text: secret)),
        ),
      ],
    ),
    actions: const [AlertAction<void>(label: '完成', value: null)],
  ),
);

class _AddDeviceDialog extends StatefulWidget {
  const _AddDeviceDialog();

  @override
  State<_AddDeviceDialog> createState() => _AddDeviceDialogState();
}

class _AddDeviceDialogState extends State<_AddDeviceDialog> {
  final _id = TextEditingController();
  final _name = TextEditingController();
  final _model = TextEditingController();
  var _kind = DeviceKind.dog;

  @override
  void dispose() {
    _id.dispose();
    _name.dispose();
    _model.dispose();
    super.dispose();
  }

  bool get _valid =>
      RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$').hasMatch(_id.text.trim()) &&
      _name.text.trim().isNotEmpty &&
      _model.text.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final mobile = LayoutSize.ofContext(context).isMobile;
    Widget field(
      String label,
      String hint,
      TextEditingController controller, {
      bool autofocus = false,
    }) => Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.x3),
      child: AppTextField(
        hint: '$label，$hint',
        semanticLabel: label,
        controller: controller,
        autofocus: autofocus,
        mobile: mobile,
        onChanged: (_) => setState(() {}),
      ),
    );
    return AppAlert<DeviceDraft?>(
      title: '添加设备',
      message: '设备 ID 注册后不能修改，只能用字母、数字、「-」和「_」。',
      primaryEnabled: _valid,
      maxWidth: 420,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          field('设备 ID', '如 go2-02', _id, autofocus: true),
          field('名称', '如 Bravo', _name),
          field('型号', '如 Unitree Go2', _model),
          SegmentedControl<DeviceKind>(
            semanticLabel: '类型',
            expand: true,
            options: [
              for (final k in DeviceKind.values) SegmentOption(k, k.label),
            ],
            value: _kind,
            onChanged: (v) => setState(() => _kind = v),
          ),
        ],
      ),
      actions: [
        const AlertAction<DeviceDraft?>(
          label: '取消',
          value: null,
          kind: AlertActionKind.cancel,
        ),
        AlertAction<DeviceDraft?>(
          label: '添加',
          value: DeviceDraft(
            id: _id.text.trim(),
            name: _name.text.trim(),
            model: _model.text.trim(),
            kind: _kind,
          ),
        ),
      ],
    );
  }
}
