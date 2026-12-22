import 'package:flutter/foundation.dart';

enum DeviceKind {
  dog('四足'),
  humanoid('人形'),
  wheeled('轮式'),
  other('其他');

  const DeviceKind(this.label);

  final String label;
}

/// A skill advertised for an auxiliary control on the teleoperation page.
@immutable
class DeviceSkillControl {
  const DeviceSkillControl(this.name, this.role, this.interaction);

  final String name;
  final String role;
  final String interaction;
}

/// 设备上报的技能（`meta.skills`）。
@immutable
class DeviceSkill {
  const DeviceSkill(this.name, this.label);

  final String name;

  /// 给人看的说明，如「打招呼」。
  final String label;

  /// 必须带参数才能执行，不能直接放进动作编排。
  bool get needsParams => const {'navigate_to', 'say'}.contains(name);
}

enum DeviceStatus {
  online('在线'),
  busy('任务中'),
  alert('告警'),
  charging('充电中'),
  offline('离线');

  const DeviceStatus(this.label);

  final String label;

  bool get isOnline => this != offline;
}

/// 设备分组（侧边栏「设备分组」）。[tone] 是 StatusTone 的名字，由界面层映射成颜色。
@immutable
class DeviceGroup {
  const DeviceGroup({required this.id, required this.name, required this.tone});

  final String id;
  final String name;
  final String tone;
}

/// HANDOFF.md §6 Device。
@immutable
class Device {
  const Device({
    required this.id,
    required this.name,
    required this.code,
    required this.model,
    required this.kind,
    required this.status,
    required this.battery,
    required this.latencyMs,
    required this.location,
    required this.currentTask,
    required this.groupId,
    required this.ownerId,
    this.userId,
    required this.sn,
    required this.firmware,
    required this.ip,
    this.maxMotorTemp,
    this.uptime,
    this.capabilities,
    this.skillControls = const [],
    this.skills = const [],
  });

  final String id;
  final String name;
  final String code;
  final String model;
  final DeviceKind kind;
  final DeviceStatus status;

  /// Null when the backend has no capability metadata for this device.
  final Set<String>? capabilities;
  final List<DeviceSkillControl> skillControls;
  final List<DeviceSkill> skills;

  bool get supportsMove => capabilities?.contains('move') ?? true;

  bool get supportsPostureModes =>
      (kind == DeviceKind.dog || kind == DeviceKind.humanoid) &&
      (capabilities?.contains('mode') ?? true);

  /// 0–100；离线时为最后一次上报值，未接入电池遥测时为 null。
  final int? battery;

  /// 离线时为 null。
  final int? latencyMs;
  final String location;
  final String currentTask;
  final String groupId;
  final String ownerId;

  /// 当前使用者（持有控制权的人），空闲时为 null。
  final String? userId;
  final String sn;
  final String firmware;
  final String ip;

  /// °C；离线时为 null。
  final int? maxMotorTemp;
  final Duration? uptime;

  Device copyWith({
    String? firmware,
    Duration? uptime,
    DeviceStatus? status,
    String? location,
    String? currentTask,
  }) => Device(
    id: id,
    name: name,
    code: code,
    model: model,
    kind: kind,
    status: status ?? this.status,
    battery: battery,
    latencyMs: latencyMs,
    location: location ?? this.location,
    currentTask: currentTask ?? this.currentTask,
    groupId: groupId,
    ownerId: ownerId,
    userId: userId,
    sn: sn,
    firmware: firmware ?? this.firmware,
    ip: ip,
    maxMotorTemp: maxMotorTemp,
    uptime: uptime ?? this.uptime,
    capabilities: capabilities,
    skillControls: skillControls,
    skills: skills,
  );
}

/// 注册设备所需的信息（`POST /devices`）。
@immutable
class DeviceDraft {
  const DeviceDraft({
    required this.id,
    required this.name,
    required this.model,
    required this.kind,
  });

  final String id;
  final String name;
  final String model;
  final DeviceKind kind;
}
