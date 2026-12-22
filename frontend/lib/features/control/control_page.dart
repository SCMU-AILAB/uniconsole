import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/destinations.dart';
import '../../core/layout/app_page.dart';
import '../../core/theme/theme.dart';
import '../../core/widgets/widgets.dart';
import '../../data/models/models.dart';
import '../../data/providers.dart';
import '../../data/repositories/repositories.dart';
import '../common/estop.dart';
import '../common/notice.dart';
import '../devices/device_widgets.dart';
import 'control_input.dart';
import 'camera_player.dart';
import 'mobile_control_page.dart';

/// 摄像头（Control.dc.html CAMS）。
enum Camera {
  front('前置 RGB', '前置'),
  wide('广角', '广角'),
  depth('深度', '深度'),
  overlay('雷达叠加', '雷达');

  const Camera(this.label, this.short);

  final String label;
  final String short;
}

/// 操控页上的 6 个姿态动作（Control.dc.html MODES）。
const controlModes = [
  MotionMode.stand,
  MotionMode.down,
  MotionMode.balance,
  MotionMode.walk,
  MotionMode.stairs,
  MotionMode.damp,
];

enum AssistRole {
  avoid('obstacle_avoidance', '避障', '切换避障', 'set_obstacle_avoidance'),
  light('light', '灯光', '灯光', 'set_lights'),
  voice('voice', '语音', '语音', 'set_voice');

  const AssistRole(this.role, this.label, this.buttonLabel, this.demoSkill);

  final String role;
  final String label;
  final String buttonLabel;
  final String demoSkill;

  DeviceSkillControl? controlFor(Device device, {required bool demo}) {
    if (demo) return DeviceSkillControl(demoSkill, role, 'toggle');
    if (device.capabilities?.contains('action') == false) return null;
    return device.skillControls
        .where(
          (c) =>
              c.role == role &&
              (c.interaction == 'button' || c.interaction == 'toggle'),
        )
        .firstOrNull;
  }
}

/// 页面级 UI 状态（摄像头、辅助开关、录制）。
class ControlUiState {
  const ControlUiState({
    this.camera = Camera.front,
    this.streamId,
    this.assistValues = const {},
    this.pendingAssist = const {},
    this.recordingSince,
  });

  final Camera camera;
  final String? streamId;
  final Map<AssistRole, bool> assistValues;

  /// 开始录制的时间；停止时把这段时间存成一条录制。
  final DateTime? recordingSince;
  bool get recording => recordingSince != null;
  final Set<AssistRole> pendingAssist;

  String? selectedStream(Map<String, String> streams) =>
      streams.containsKey(streamId) ? streamId : streams.keys.firstOrNull;

  ControlUiState copyWith({
    Camera? camera,
    String? streamId,
    Map<AssistRole, bool>? assistValues,
    DateTime? recordingSince,
    bool stopRecording = false,
    Set<AssistRole>? pendingAssist,
  }) => ControlUiState(
    camera: camera ?? this.camera,
    streamId: streamId ?? this.streamId,
    assistValues: assistValues ?? this.assistValues,
    recordingSince: stopRecording
        ? null
        : recordingSince ?? this.recordingSince,
    pendingAssist: pendingAssist ?? this.pendingAssist,
  );
}

class ControlUi extends Notifier<ControlUiState> {
  ControlUi(this.deviceId);

  final String deviceId;

  @override
  ControlUiState build() => const ControlUiState();

  void update(ControlUiState Function(ControlUiState) f) => state = f(state);

  Future<void> setAssist(AssistRole role, String skill, bool value) async {
    if (state.pendingAssist.contains(role)) return;
    state = state.copyWith(pendingAssist: {...state.pendingAssist, role});
    try {
      final result = await ref
          .read(controlRepositoryProvider)
          .send(deviceId, ActionCommand(skill, {'on': value}));
      if (ref.mounted && result.ok) {
        state = state.copyWith(
          assistValues: {...state.assistValues, role: value},
        );
      }
    } finally {
      if (ref.mounted) {
        state = state.copyWith(
          pendingAssist: {...state.pendingAssist}..remove(role),
        );
      }
    }
  }

  void nextCamera() {
    if (ref.read(liveRobotProvider) == null) {
      state = state.copyWith(
        camera: Camera.values[(state.camera.index + 1) % Camera.values.length],
      );
      return;
    }
    final streams = ref
        .read(sensorStatusProvider(deviceId))
        .value
        ?.cameraStreams;
    if (streams == null || streams.length < 2) return;
    final ids = streams.keys.toList();
    final index = ids.indexOf(state.selectedStream(streams)!);
    state = state.copyWith(streamId: ids[(index + 1) % ids.length]);
  }
}

final controlUiProvider = NotifierProvider.autoDispose
    .family<ControlUi, ControlUiState, String>(ControlUi.new);

class LiveCameraPicker extends ConsumerWidget {
  const LiveCameraPicker({
    super.key,
    required this.deviceId,
    required this.streams,
    required this.streamId,
  });

  final String deviceId;
  final Map<String, String> streams;
  final String? streamId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final label = streams[streamId];
    if (label == null) return const SizedBox.shrink();
    final style = context.type.subhead.copyWith(color: context.colors.hudText);
    final name = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 120),
      child: Text(
        label,
        style: style,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
    if (streams.length == 1) return HudPanel(child: name);
    return AppMenu<String>(
      options: [for (final e in streams.entries) MenuOption(e.key, e.value)],
      selected: streamId,
      onSelected: (id) => ref
          .read(controlUiProvider(deviceId).notifier)
          .update((s) => s.copyWith(streamId: id)),
      anchor: (context, toggle) => Pressable(
        semanticLabel: '切换相机，当前 $label',
        onTap: toggle,
        builder: (context, _) => HudPanel(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              name,
              const SizedBox(width: AppSpacing.x1),
              AppIcon(AppIcons.chevronDown, size: 12, color: style.color),
            ],
          ),
        ),
      ),
    );
  }
}

/// 操控页共享的派生状态与动作，桌面与移动布局共用。
class ControlActions {
  ControlActions(this.ref, this.deviceId);

  final WidgetRef ref;
  final String deviceId;

  ControlRepository get _repo => ref.read(controlRepositoryProvider);

  /// 触发急停：先清空本地输入，再下发。只触发、不解除，可以重复按。
  Future<void> triggerEstop() {
    ref.read(controlInputProvider(deviceId).notifier).halt();
    return ref.read(estopActionsProvider).trigger([deviceId]);
  }

  /// 急停按钮：已急停时变成「解除」，需要确认。
  Future<void> pressEstop(BuildContext context) =>
      ref.read(estopProvider(deviceId)).value == true
      ? confirmReleaseEstop(context, ref, [deviceId])
      : triggerEstop();

  /// 普通指令：失败时弹出原因，不能悄悄没反应。
  Future<CommandResult> _send(DeviceCommand command) async {
    final notices = ref.read(appNoticesProvider.notifier);
    final r = await _repo.send(deviceId, command);
    if (!r.ok) notices.show(BannerKind.warning, r.error!.message);
    return r;
  }

  Future<CommandResult> setMode(MotionMode mode) => _send(SetModeCommand(mode));

  /// 录制 = 标记一段时间的遥测与指令，停止时保存到「录制回放」。
  Future<void> toggleRecording(Device device) async {
    final ui = ref.read(controlUiProvider(deviceId).notifier);
    final since = ref.read(controlUiProvider(deviceId)).recordingSince;
    if (since == null) {
      ui.update((s) => s.copyWith(recordingSince: DateTime.now()));
      return;
    }
    ui.update((s) => s.copyWith(stopRecording: true));
    final repo = ref.read(recordingRepositoryProvider);
    final notices = ref.read(appNoticesProvider.notifier);
    final ok = await ref.read(actionRunnerProvider)(
      () => repo.create(
        name: '${device.name} 手动录制',
        deviceIds: [deviceId],
        start: since,
        end: DateTime.now(),
      ),
    );
    if (ok) notices.show(BannerKind.success, '已保存到「录制回放」（遥测与指令，不含视频）');
  }

  Future<void> setSpeed(SpeedLevel level) async {
    ref.read(controlInputProvider(deviceId).notifier).setSpeed(level);
    await _send(SetSpeedCommand(level));
  }

  Future<CommandResult> runSkill(String name) => _send(ActionCommand(name));

  Future<void> requestLease() => ref.read(actionRunnerProvider)(
    () => ref.read(leaseRepositoryProvider).acquire(deviceId),
  );

  Future<void> releaseLease() async {
    ref.read(controlInputProvider(deviceId).notifier).halt();
    await ref.read(actionRunnerProvider)(
      () => ref.read(leaseRepositoryProvider).release(deviceId),
    );
  }

  /// 键盘：W A S D / Q E 移动转向，1–6 姿态，C 切换摄像头。空格急停见 [SpaceEstop]。
  /// 按住 Ctrl / ⌘ / Alt 时是全局快捷键（如 ⌘⇧E 全局急停），不当作移动键。
  KeyEventResult onKey(
    KeyEvent e, {
    required ControlGate gate,
    required Device device,
  }) {
    final keyboard = HardwareKeyboard.instance;
    if (e is! KeyUpEvent &&
        (keyboard.isControlPressed ||
            keyboard.isMetaPressed ||
            keyboard.isAltPressed)) {
      return KeyEventResult.ignored;
    }
    if (ControlInputState.movementKeys.contains(e.logicalKey)) {
      if (gate.canMove || e is KeyUpEvent) {
        ref.read(controlInputProvider(deviceId).notifier).key(e);
      }
      return KeyEventResult.handled;
    }
    if (e is! KeyDownEvent) return KeyEventResult.ignored;
    if (e.logicalKey == LogicalKeyboardKey.keyC) {
      ref.read(controlUiProvider(deviceId).notifier).nextCamera();
      return KeyEventResult.handled;
    }
    const digits = [
      LogicalKeyboardKey.digit1,
      LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.digit4,
      LogicalKeyboardKey.digit5,
      LogicalKeyboardKey.digit6,
    ];
    final i = digits.indexOf(e.logicalKey);
    if (i >= 0 && gate.canAct && device.supportsPostureModes) {
      setMode(controlModes[i]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }
}

/// 设备能否接受运动操作：在线、持有控制权、未急停（§8.1 / §8.2）。
class ControlGate {
  const ControlGate({
    required this.online,
    required this.holds,
    required this.estop,
    required this.supportsMove,
    this.connected = true,
    this.stale = false,
  });

  /// 与服务器的实时连接正常。
  final bool connected;

  /// 设备在线但遥测已经中断，画面上的数据是旧的。
  final bool stale;

  /// 设备在线且本机连接正常。
  final bool online;
  final bool holds;
  final bool estop;
  final bool supportsMove;

  bool get canAct => online && holds && !estop;
  bool get canMove => canAct && supportsMove;
}

ControlGate watchGate(WidgetRef ref, Device d) => ControlGate(
  online:
      d.status.isOnline &&
      (ref.watch(controlConnectionProvider).value ?? false),
  holds: ref.watch(holdsLeaseProvider(d.id)),
  estop: ref.watch(estopProvider(d.id)).value ?? false,
  supportsMove: d.supportsMove,
  // 首次加载时还不知道状态，不闪一下「已断开」；能否操控仍以 online 为准。
  connected: ref.watch(controlConnectionProvider).value ?? true,
  stale:
      d.status.isOnline &&
      (ref.watch(telemetryStaleProvider(d.id)).value ?? false),
);

String signed(double v, [int digits = 2]) {
  final s = (v.abs() < 0.5 / _pow10(digits) ? 0.0 : v).toStringAsFixed(digits);
  return s.replaceFirst('-', '−');
}

double _pow10(int d) => [1.0, 10.0, 100.0, 1000.0][d];

/// 单机操控（Control.dc.html；移动端为 MobileControl.dc.html 横屏布局）。
class ControlPage extends ConsumerStatefulWidget {
  const ControlPage({super.key, required this.deviceId});

  final String deviceId;

  @override
  ConsumerState<ControlPage> createState() => _ControlPageState();
}

class _ControlPageState extends ConsumerState<ControlPage> {
  final _focus = FocusNode(debugLabel: 'control');

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final d = ref.watch(deviceProvider(widget.deviceId));
    if (d == null) {
      final devices = ref.watch(devicesProvider);
      return AppPage(
        title: '单机操控',
        children: [
          EmptyState(
            title: devices.isLoading
                ? '正在加载设备…'
                : devices.hasError
                ? '设备数据暂时不可用'
                : '找不到该设备',
            message: devices.hasError ? '${devices.error}' : null,
          ),
        ],
      );
    }
    ref.watch(leaseAutoRenewProvider(d.id));
    final gate = watchGate(ref, d);
    // 失去控制权或急停时立刻停止发送。
    ref.listen(holdsLeaseProvider(d.id), (prev, holds) {
      if (prev == true && !holds) {
        ref.read(controlInputProvider(d.id).notifier).halt();
      }
    });
    final actions = ControlActions(ref, d.id);
    // 手机按短边判断，横屏时仍走移动端横屏布局（LayoutSize.ofContext）。
    final mobile = LayoutSize.ofContext(context).isMobile;

    return SpaceEstop(
      onTrigger: actions.triggerEstop,
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        onFocusChange: (focused) {
          if (!focused) {
            ref.read(controlInputProvider(d.id).notifier).releaseKeys();
          }
        },
        onKeyEvent: (_, e) => actions.onKey(e, gate: gate, device: d),
        child: mobile
            ? MobileControlView(device: d, gate: gate, actions: actions)
            : _DesktopControl(device: d, gate: gate, actions: actions),
      ),
    );
  }
}

class _DesktopControl extends ConsumerWidget {
  const _DesktopControl({
    required this.device,
    required this.gate,
    required this.actions,
  });

  final Device device;
  final ControlGate gate;
  final ControlActions actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final d = device;
    final ui = ref.watch(controlUiProvider(d.id));
    final lease = ref.watch(leaseProvider(d.id));
    final me = ref.watch(currentUserProvider).value;
    final queued = lease?.queue.any((r) => r.userId == me?.id) ?? false;

    final left = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Presence(
          child: !gate.online
              ? Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.x4),
                  child: AppBanner(
                    kind: BannerKind.warning,
                    message: gate.connected
                        ? '设备离线 · 无法操控，恢复连接后自动刷新'
                        : '与服务器的连接已断开，正在重连 · 设备会自动停下',
                  ),
                )
              : gate.stale
              ? const Padding(
                  padding: EdgeInsets.only(bottom: AppSpacing.x4),
                  child: AppBanner(
                    kind: BannerKind.warning,
                    message: '超过 2 秒没有收到遥测 · 页面上的速度、姿态和电量不是最新的',
                  ),
                )
              : !gate.holds
              ? Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.x4),
                  child: AppBanner(
                    kind: BannerKind.info,
                    message: queued
                        ? '已申请控制权，等待持有者处理 · 当前为只读观看'
                        : '你没有控制权 · 当前为只读观看',
                    action: queued
                        ? null
                        : PrimaryButton(
                            label: '申请控制权',
                            onPressed: actions.requestLease,
                          ),
                  ),
                )
              : null,
        ),
        _Video(device: d, gate: gate),
        const SizedBox(height: AppSpacing.x4),
        _ControlPad(device: d, gate: gate, actions: actions),
        const SizedBox(height: AppSpacing.x2),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.x1),
          child: Text(
            '支持键盘与触控 · 空格键 = 急停（只触发，解除需点按钮确认） · 松开所有输入即停止',
            style: context.type.footnote.copyWith(color: c.secondaryLabel),
          ),
        ),
      ],
    );
    final right = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PowerCard(device: d),
        const SizedBox(height: AppSpacing.x3),
        _ImuCard(device: d),
        const SizedBox(height: AppSpacing.x3),
        JointTempsCard(device: d),
        const SizedBox(height: AppSpacing.x3),
        _LogCard(deviceId: d.id),
      ],
    );

    return AppPage(
      title: '单机操控 · ${d.name}',
      toolbarTitle: _DeviceSwitcher(device: d),
      actions: [
        _LeasePill(device: d, gate: gate, queued: queued),
        SecondaryButton(
          label: ui.recording ? '停止录制' : '录制',
          icon: ui.recording ? AppIcons.stop : null,
          onPressed: gate.online ? () => actions.toggleRecording(d) : null,
        ),
        if (gate.holds)
          SecondaryButton(label: '释放控制权', onPressed: actions.releaseLease)
        else
          PrimaryButton(
            label: queued ? '已申请' : '申请控制权',
            onPressed: gate.online && !queued ? actions.requestLease : null,
          ),
        EmergencyStopButton(
          engaged: gate.estop,
          onPressed: () => actions.pressEstop(context),
        ),
      ],
      gap: AppSpacing.x4,
      children: [
        LayoutBuilder(
          builder: (context, box) {
            // 设计稿：左 flex 999 1 560、右 flex 1 0 300；放不下时右栏换到下方。
            if (box.maxWidth >= 560 + AppSpacing.x4 + 300) {
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: left),
                  const SizedBox(width: AppSpacing.x4),
                  SizedBox(width: 300, child: right),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                left,
                const SizedBox(height: AppSpacing.x4),
                right,
              ],
            );
          },
        ),
      ],
    );
  }
}

/// 工具栏左侧的设备切换按钮。
class _DeviceSwitcher extends ConsumerWidget {
  const _DeviceSwitcher({required this.device});

  final Device device;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final t = context.type;
    final d = device;
    final latency = d.status.isOnline
        ? (ref.watch(telemetryProvider(d.id)).value?.latencyMs ?? d.latencyMs)
        : null;
    final devices = ref.watch(devicesProvider).value ?? const <Device>[];
    return AppMenu<String>(
      options: [
        for (final o in devices)
          if (o.status.isOnline) MenuOption(o.id, '${o.name} · ${o.code}'),
      ],
      selected: d.id,
      onSelected: (id) => context.go(Routes.control(id)),
      anchor: (context, toggle) => Pressable(
        onTap: toggle,
        semanticLabel: '切换设备，当前 ${d.name}',
        focusRadius: AppRadius.md,
        builder: (context, st) => AnimatedContainer(
          duration: AppMotion.fade(pressed: st.pressed),
          height: 36,
          padding: const EdgeInsets.only(
            left: AppSpacing.x1,
            right: AppSpacing.x2,
          ),
          decoration: BoxDecoration(
            color: st.pressed || st.hovered
                ? c.fillSecondary
                : c.fillSecondary.withValues(alpha: 0),
            borderRadius: BorderRadius.circular(AppRadius.md),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 30,
                height: 30,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: c.fillSecondary,
                  borderRadius: BorderRadius.circular(AppRadius.md),
                ),
                child: DeviceKindIcon(d.kind, size: 18),
              ),
              const SizedBox(width: AppSpacing.x3),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      d.name,
                      style: t.toolbarTitle.copyWith(color: c.label),
                    ),
                    Text(
                      '${d.code} · ${d.model} · ${latency == null ? '离线' : '延迟 $latency ms'}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: t.caption.copyWith(color: c.secondaryLabel),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.x2),
              AppIcon(AppIcons.chevronDown, size: 12, strokeWidth: 2.4),
            ],
          ),
        ),
      ),
    );
  }
}

/// 控制权状态胶囊，持有时显示租约倒计时（§8.2）。
class _LeasePill extends ConsumerStatefulWidget {
  const _LeasePill({
    required this.device,
    required this.gate,
    required this.queued,
  });

  final Device device;
  final ControlGate gate;
  final bool queued;

  @override
  ConsumerState<_LeasePill> createState() => _LeasePillState();
}

class _LeasePillState extends ConsumerState<_LeasePill> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.device;
    final lease = ref.watch(leaseProvider(d.id));
    final holder = lease == null
        ? null
        : lease.holderKind == LeaseHolderKind.user
        ? ref.watch(memberNameProvider(lease.holderId))
        : lease.source;
    if (!widget.gate.online) {
      return const StatusPill(
        tone: StatusTone.offline,
        label: '设备离线',
        large: true,
      );
    }
    if (widget.gate.holds) {
      final left = lease?.expiresAt?.difference(DateTime.now());
      return StatusPill(
        tone: StatusTone.busy,
        label: left == null
            ? '你持有控制权'
            : '你持有控制权 · 租约 ${formatCountdown(left)} 后自动续期',
        large: true,
      );
    }
    if (widget.queued) {
      return StatusPill(
        tone: StatusTone.busy,
        label: '已申请 · ${holder ?? ''} 持有控制权',
        large: true,
      );
    }
    return StatusPill(
      tone: holder == null ? StatusTone.offline : StatusTone.warning,
      label: holder == null ? '只读 · 无人控制' : '只读 · $holder 持有控制权',
      large: true,
    );
  }
}

class _Video extends ConsumerWidget {
  const _Video({required this.device, required this.gate});

  final Device device;
  final ControlGate gate;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final d = device;
    final ui = ref.watch(controlUiProvider(d.id));
    final tm = gate.online ? ref.watch(telemetryProvider(d.id)).value : null;
    final cloud = gate.online
        ? ref.watch(pointCloudProvider(d.id)).value
        : null;
    final mode = MotionMode.values.asNameMap()[tm?.mode];

    final live = ref.watch(liveRobotProvider) != null;
    final streams = live
        ? ref.watch(sensorStatusProvider(d.id)).value?.cameraStreams ??
              const <String, String>{}
        : const <String, String>{};
    final streamId = ui.selectedStream(streams);
    return VideoPanel(
      video: live
          ? CameraFeed(deviceId: d.id, online: gate.online, streamId: streamId)
          : null,
      showCrosshair: !live,
      placeholder: !gate.online
          ? '[设备离线]'
          : live
          ? ''
          : '[${ui.camera.label}视频流 · WebRTC]',
      topLeft: live
          ? LiveCameraPicker(
              deviceId: d.id,
              streams: streams,
              streamId: streamId,
            )
          : HudSegmented<Camera>(
              semanticLabel: '摄像头',
              options: [for (final cam in Camera.values) (cam, cam.label)],
              value: ui.camera,
              onChanged: (cam) => ref
                  .read(controlUiProvider(d.id).notifier)
                  .update((s) => s.copyWith(camera: cam)),
            ),
      topRight: gate.online && !live
          ? LiveIndicator(
              detail:
                  '1280×720 · 30 fps · 端到端 ${(tm?.latencyMs ?? d.latencyMs ?? 0) + 30} ms',
            )
          : null,
      bottomLeft: HudMetrics(
        metrics: [
          HudMetric('前进 vx', tm == null ? '—' : '${signed(tm.vx)} m/s'),
          HudMetric('横移 vy', tm == null ? '—' : '${signed(tm.vy)} m/s'),
          HudMetric(
            '转向 ωz',
            tm == null || tm.unavailable.contains('wz')
                ? '—'
                : '${signed(tm.wz)} rad/s',
          ),
          HudMetric('步态', mode?.label ?? '—'),
        ],
      ),
      bottomRight: cloud == null
          ? null
          : SizedBox(
              width: 150,
              height: 96,
              child: PointCloudView(
                points: cloud.points,
                rangeMeters: 4,
                label: cloud.available ? '雷达俯视' : '等待雷达数据',
                semanticLabel: '雷达俯视小窗',
              ),
            ),
      overlay: gate.estop
          ? Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.x4,
                vertical: AppSpacing.x3,
              ),
              decoration: BoxDecoration(
                color: c.emergency,
                borderRadius: BorderRadius.circular(AppRadius.group),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AppIcon(
                    AppIcons.stopAlert,
                    size: 17,
                    color: c.onAccent,
                    strokeWidth: 2,
                  ),
                  const SizedBox(width: AppSpacing.x2),
                  Flexible(
                    child: Text(
                      '已触发急停 · 所有运动指令被拒绝',
                      style: context.type.body.copyWith(
                        color: c.onAccent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            )
          : null,
    );
  }
}

/// 摇杆 + 姿态动作 + 速度档位 + 辅助（Control.dc.html 操控卡）。
class _ControlPad extends ConsumerWidget {
  const _ControlPad({
    required this.device,
    required this.gate,
    required this.actions,
  });

  final Device device;
  final ControlGate gate;
  final ControlActions actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final t = context.type;
    final d = device;
    final input = ref.watch(controlInputProvider(d.id));
    final ui = ref.watch(controlUiProvider(d.id));
    final tm = gate.online ? ref.watch(telemetryProvider(d.id)).value : null;
    final mode = MotionMode.values.asNameMap()[tm?.mode];
    final notifier = ref.read(controlInputProvider(d.id).notifier);
    final demo = ref.watch(liveRobotProvider) == null;
    final controls = [
      for (final role in AssistRole.values)
        if (role.controlFor(d, demo: demo)
            case final DeviceSkillControl control)
          (role, control),
    ];
    Widget assistControl(AssistRole role, DeviceSkillControl control) {
      if (control.interaction == 'button') {
        return SecondaryButton(
          label: role.buttonLabel,
          onPressed: gate.canAct ? () => actions.runSkill(control.name) : null,
        );
      }
      final selected =
          ui.assistValues[role] ??
          (demo && role == AssistRole.avoid ? true : null);
      return AppChip(
        label: role == AssistRole.avoid && selected != null
            ? '避障 ${selected ? '开' : '关'}'
            : role.label,
        selected: selected ?? false,
        onChanged: !gate.canAct || ui.pendingAssist.contains(role)
            ? null
            : (value) => ref
                  .read(controlUiProvider(d.id).notifier)
                  .setAssist(role, control.name, value),
      );
    }

    // 与服务器一致：急停时只允许阻尼等停止类指令。
    bool modeEnabled(MotionMode m) =>
        gate.online && gate.holds && (!gate.estop || m == MotionMode.damp);

    Widget label(String s) => Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.x2),
      child: Text(s, style: t.subheadStrong.copyWith(color: c.secondaryLabel)),
    );

    final middle = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (d.supportsPostureModes) ...[
          label('姿态与动作'),
          LayoutBuilder(
            builder: (context, box) {
              const gap = AppSpacing.x2;
              final w = (box.maxWidth - gap * 2) / 3;
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final m in controlModes)
                    SizedBox(
                      width: w,
                      child: _ModeButton(
                        label: m.label,
                        selected: m == mode,
                        onPressed: modeEnabled(m)
                            ? () => actions.setMode(m)
                            : null,
                      ),
                    ),
                ],
              );
            },
          ),
          const SizedBox(height: AppSpacing.x4),
        ],
        Wrap(
          spacing: AppSpacing.x4,
          runSpacing: AppSpacing.x3,
          crossAxisAlignment: WrapCrossAlignment.end,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 200, maxWidth: 320),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  label('速度档位'),
                  IgnorePointer(
                    ignoring: !gate.canMove,
                    child: Opacity(
                      opacity: gate.canMove ? 1 : 0.45,
                      child: SegmentedControl<SpeedLevel>(
                        semanticLabel: '速度档位',
                        size: SegmentedSize.regular,
                        expand: true,
                        value: input.speed,
                        onChanged: actions.setSpeed,
                        options: [
                          for (final s in SpeedLevel.values)
                            SegmentOption(s, '${s.label} ${s.mps} m/s'),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (controls.isNotEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  label('辅助'),
                  Wrap(
                    spacing: AppSpacing.x2,
                    children: [
                      for (final (role, control) in controls)
                        assistControl(role, control),
                    ],
                  ),
                ],
              ),
          ],
        ),
      ],
    );

    final moveStick = Joystick(
      semanticLabel: '移动摇杆',
      caption: '移动 · W A S D',
      value: input.move,
      onChanged: gate.canMove ? notifier.setStick : null,
    );
    final turnStick = Joystick(
      semanticLabel: '转向摇杆',
      caption: '转向 · Q E',
      axis: JoystickAxis.horizontal,
      value: Offset(input.yaw, 0),
      onChanged: gate.canMove ? (v) => notifier.setTurn(v.dx) : null,
    );

    return AppCard(
      padding: const EdgeInsets.all(AppSpacing.x5),
      child: LayoutBuilder(
        builder: (context, box) {
          if (box.maxWidth >= 132 * 2 + 320 + AppSpacing.x6 * 2) {
            return Row(
              children: [
                moveStick,
                const SizedBox(width: AppSpacing.x6),
                Expanded(child: middle),
                const SizedBox(width: AppSpacing.x6),
                turnStick,
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [moveStick, turnStick],
              ),
              const SizedBox(height: AppSpacing.x5),
              middle,
            ],
          );
        },
      ),
    );
  }
}

/// 姿态按钮：40 高、圆角 9；选中为强调色底白字，其余描边（Control.dc.html modes）。
class _ModeButton extends StatelessWidget {
  const _ModeButton({
    required this.label,
    required this.selected,
    required this.onPressed,
  });

  final String label;
  final bool selected;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => selected
      ? PrimaryButton(
          label: label,
          size: ButtonSize.large,
          expand: true,
          onPressed: onPressed,
        )
      : SecondaryButton(
          label: label,
          size: ButtonSize.large,
          expand: true,
          onPressed: onPressed,
        );
}

class _PowerCard extends ConsumerWidget {
  const _PowerCard({required this.device});

  final Device device;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final t = context.type;
    final online = device.status.isOnline;
    final tm = online ? ref.watch(telemetryProvider(device.id)).value : null;
    final battery = tm?.battery ?? (online ? device.battery?.toDouble() : null);
    // 剩余时间没有真实来源，只在演示数据里估算。
    final demo = ref.watch(liveRobotProvider) == null;
    final minutes = battery == null || !demo ? null : (battery * 1.3).round();

    Widget metric(String k, String v) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(k, style: t.caption.copyWith(color: c.secondaryLabel)),
        const SizedBox(height: AppSpacing.half),
        Text(v, style: t.bodyMedium.copyWith(color: c.label)),
      ],
    );

    return AppCard(
      title: '电源',
      gap: AppSpacing.x3,
      trailing: Text(
        minutes == null
            ? (!online
                  ? '离线'
                  : battery == null
                  ? '暂无电量数据'
                  : '')
            : minutes >= 60
            ? '预计剩余 ${minutes ~/ 60} 小时 ${minutes % 60} 分'
            : '预计剩余 $minutes 分',
        style: t.subhead.copyWith(color: c.secondaryLabel),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Text(
                battery == null ? '—' : '${battery.round()}',
                style: t.statLarge.copyWith(color: c.label),
              ),
              const SizedBox(width: AppSpacing.x1),
              Text(
                '%',
                style: t.metric.copyWith(
                  color: c.secondaryLabel,
                  fontWeight: FontWeight.w400,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.x3),
          ProgressBar(
            value: (battery ?? 0) / 100,
            height: 6,
            semanticLabel: '电量',
          ),
          const SizedBox(height: AppSpacing.x3),
          Row(
            children: [
              Expanded(
                child: metric(
                  '电压',
                  tm?.voltage == null
                      ? '—'
                      : '${tm!.voltage!.toStringAsFixed(1)} V',
                ),
              ),
              Expanded(
                child: metric(
                  '电流',
                  tm?.current == null
                      ? '—'
                      : '${tm!.current!.toStringAsFixed(1)} A',
                ),
              ),
              Expanded(
                child: metric(
                  '电池温度',
                  tm?.batteryTemp == null
                      ? '—'
                      : '${tm!.batteryTemp!.round()} °C',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ImuCard extends ConsumerWidget {
  const _ImuCard({required this.device});

  final Device device;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tm = device.status.isOnline
        ? ref.watch(telemetryProvider(device.id)).value
        : null;
    String deg(double? v) => v == null ? '—' : '${signed(v, 1)}°';
    return AppCard(
      title: '机身姿态 IMU',
      child: Row(
        children: [
          Expanded(
            child: MetricCell(label: '横滚 Roll', value: deg(tm?.roll)),
          ),
          const SizedBox(width: AppSpacing.x2),
          Expanded(
            child: MetricCell(label: '俯仰 Pitch', value: deg(tm?.pitch)),
          ),
          const SizedBox(width: AppSpacing.x2),
          Expanded(
            child: MetricCell(label: '航向 Yaw', value: deg(tm?.yaw)),
          ),
        ],
      ),
    );
  }
}

/// 关节电机温度：4 条腿 × 3 个关节，≥ 60 严重、≥ 50 警告（Control.dc.html temp()）。
class JointTempsCard extends ConsumerWidget {
  const JointTempsCard({super.key, required this.device});

  final Device device;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final t = context.type;
    final s = context.status;
    final tm = device.status.isOnline
        ? ref.watch(telemetryProvider(device.id)).value
        : null;
    if (device.kind != DeviceKind.dog) {
      final maxTemp = tm?.maxJointTemp?.round() ?? device.maxMotorTemp;
      return AppCard(
        title: '电机温度',
        child: MetricCell(
          label: '最高温度',
          value: maxTemp == null ? '—' : '$maxTemp °C',
        ),
      );
    }
    const legs = ['FL', 'FR', 'RL', 'RR'];
    const joints = ['髋 Hip', '大腿 Thigh', '小腿 Calf'];

    Widget cell(double? v) {
      final sw = v == null
          ? s.offline
          : v >= 60
          ? s.critical
          : v >= 50
          ? s.warning
          : s.online;
      return Container(
        height: 28,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: sw.bg,
          borderRadius: BorderRadius.circular(AppRadius.sm),
        ),
        child: Text(
          v == null ? '—' : '${v.round()}',
          style: t.subhead.copyWith(color: sw.fg),
        ),
      );
    }

    return AppCard(
      title: '关节电机温度',
      trailing: Text('°C', style: t.subhead.copyWith(color: c.secondaryLabel)),
      child: Column(
        children: [
          Row(
            children: [
              const SizedBox(width: 36),
              for (final j in joints)
                Expanded(
                  child: Text(
                    j,
                    textAlign: TextAlign.center,
                    style: t.caption.copyWith(color: c.secondaryLabel),
                  ),
                ),
            ],
          ),
          for (var leg = 0; leg < 4; leg++) ...[
            const SizedBox(height: AppSpacing.x2),
            Row(
              children: [
                SizedBox(
                  width: 36,
                  child: Text(
                    legs[leg],
                    style: t.footnote.copyWith(
                      color: c.tertiaryLabel,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                for (var j = 0; j < 3; j++) ...[
                  if (j > 0) const SizedBox(width: AppSpacing.x2),
                  Expanded(child: cell(tm?.jointTemp(leg, j))),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _LogCard extends ConsumerWidget {
  const _LogCard({required this.deviceId});

  final String deviceId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final c = context.colors;
    final log = ref.watch(commandLogProvider(deviceId)).value ?? const [];
    String hms(DateTime t) =>
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:${t.second.toString().padLeft(2, '0')}';
    return AppCard(
      title: '指令日志',
      gap: AppSpacing.x2,
      child: log.isEmpty
          ? Text(
              '暂无指令',
              style: context.type.footnote.copyWith(color: c.secondaryLabel),
            )
          : LogConsole(
              semanticLabel: '指令日志',
              lines: [
                for (final e in log.take(6))
                  LogLine(
                    e.ok ? e.text : '${e.text} · ${e.error}',
                    time: hms(e.at),
                    level: e.ok ? LogLevel.normal : LogLevel.error,
                  ),
              ],
            ),
    );
  }
}
