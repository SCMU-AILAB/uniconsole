import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import '../../data/models/models.dart';
import '../../data/providers.dart';
import '../common/notice.dart';

/// 新增通知渠道（仅平台管理员）。
Future<void> showAddChannel(BuildContext context, WidgetRef ref) async {
  final draft = await showAppDialog<NotifyChannelDraft?>(
    context: context,
    builder: (context) => const _AddChannelDialog(),
  );
  if (draft == null) return;
  final notices = ref.read(appNoticesProvider.notifier);
  final ok = await ref.guard(
    () => ref.read(alertRepositoryProvider).addChannel(draft),
  );
  if (ok) {
    notices.show(BannerKind.success, '已添加「${draft.name}」，可以发送一条测试消息');
  }
}

enum _ChannelAction { test, remove }

/// 渠道右侧的菜单：发送测试、删除。
class ChannelMenu extends ConsumerWidget {
  const ChannelMenu({super.key, required this.channel});

  final NotifyChannel channel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final name = channel.name;
    return AppMenu<_ChannelAction>(
      options: [
        if (channel.kind != NotifyChannelKind.inApp)
          const MenuOption(_ChannelAction.test, '发送测试'),
        const MenuOption(_ChannelAction.remove, '删除'),
      ],
      onSelected: (a) async {
        final repo = ref.read(alertRepositoryProvider);
        final notices = ref.read(appNoticesProvider.notifier);
        switch (a) {
          case _ChannelAction.test:
            if (await ref.guard(() => repo.testChannel(name))) {
              notices.show(BannerKind.success, '测试消息已发往「$name」，请确认收到');
            }
          case _ChannelAction.remove:
            final ok = await confirmAction(
              context,
              title: '删除「$name」？',
              message: '之后的告警不再通过它通知。',
              confirmLabel: '删除',
              destructive: true,
            );
            if (ok) await ref.guard(() => repo.removeChannel(name));
        }
      },
      anchor: (context, toggle) => AppIconButton(
        icon: AppIcons.chevronDown,
        label: '「$name」的操作',
        onPressed: toggle,
      ),
    );
  }
}

class _AddChannelDialog extends StatefulWidget {
  const _AddChannelDialog();

  @override
  State<_AddChannelDialog> createState() => _AddChannelDialogState();
}

class _AddChannelDialogState extends State<_AddChannelDialog> {
  final _name = TextEditingController();
  final _url = TextEditingController();
  final _to = TextEditingController();
  var _kind = NotifyChannelKind.webhook;
  var _format = WebhookFormat.feishu;
  var _severity = AlertSeverity.warning;

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _to.dispose();
    super.dispose();
  }

  List<String> get _recipients => [
    for (final a in _to.text.split(RegExp(r'[\s,，;；、]+')))
      if (a.isNotEmpty) a,
  ];

  bool get _valid =>
      _name.text.trim().isNotEmpty &&
      switch (_kind) {
        NotifyChannelKind.webhook => RegExp(
          r'^https?://\S+$',
        ).hasMatch(_url.text.trim()),
        _ =>
          _recipients.isNotEmpty &&
              _recipients.every((a) => RegExp(r'^[^@]+@[^@]+$').hasMatch(a)),
      };

  @override
  Widget build(BuildContext context) {
    final mobile = LayoutSize.ofContext(context).isMobile;
    Widget gap(Widget child) => Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.x3),
      child: child,
    );
    Widget field(
      String hint,
      TextEditingController controller, {
      bool autofocus = false,
      TextInputType? keyboard,
    }) => gap(
      AppTextField(
        hint: hint,
        semanticLabel: hint,
        controller: controller,
        autofocus: autofocus,
        mobile: mobile,
        keyboardType: keyboard,
        onChanged: (_) => setState(() {}),
      ),
    );
    return AppAlert<NotifyChannelDraft?>(
      title: '添加通知渠道',
      message: _kind == NotifyChannelKind.email
          ? '每个收件人单独收到一封。需要服务器配置好发信（SMTP_URL）。'
          : '地址在群设置的机器人里生成。它相当于密钥，不要发给别人。',
      primaryEnabled: _valid,
      maxWidth: 420,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          gap(
            SegmentedControl<NotifyChannelKind>(
              semanticLabel: '类型',
              expand: true,
              options: [
                for (final k in [
                  NotifyChannelKind.webhook,
                  NotifyChannelKind.email,
                ])
                  SegmentOption(k, k.label),
              ],
              value: _kind,
              onChanged: (v) => setState(() => _kind = v),
            ),
          ),
          field('名称，如 值班群', _name, autofocus: true),
          if (_kind == NotifyChannelKind.webhook) ...[
            gap(
              AppMenu<WebhookFormat>(
                options: [
                  for (final f in WebhookFormat.values) MenuOption(f, f.label),
                ],
                selected: _format,
                onSelected: (v) => setState(() => _format = v),
                anchor: (context, toggle) => SecondaryButton(
                  label: _format.label,
                  trailingIcon: AppIcons.chevronDown,
                  onPressed: toggle,
                ),
              ),
            ),
            field('机器人地址，https://…', _url, keyboard: TextInputType.url),
          ] else
            field('收件人邮箱，多个用逗号分开', _to, keyboard: TextInputType.emailAddress),
          SegmentedControl<AlertSeverity>(
            semanticLabel: '通知哪些级别',
            expand: true,
            options: const [
              SegmentOption(AlertSeverity.critical, '仅严重'),
              SegmentOption(AlertSeverity.warning, '警告及以上'),
              SegmentOption(AlertSeverity.info, '全部'),
            ],
            value: _severity,
            onChanged: (v) => setState(() => _severity = v),
          ),
        ],
      ),
      actions: [
        const AlertAction<NotifyChannelDraft?>(
          label: '取消',
          value: null,
          kind: AlertActionKind.cancel,
        ),
        AlertAction<NotifyChannelDraft?>(
          label: '添加',
          value: NotifyChannelDraft(
            name: _name.text.trim(),
            minSeverity: _severity,
            kind: _kind,
            url: _url.text.trim(),
            format: _format,
            to: _recipients,
          ),
        ),
      ],
    );
  }
}
