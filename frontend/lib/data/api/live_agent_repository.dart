import 'dart:async';

import '../models/models.dart';
import '../repositories/repositories.dart';
import 'live_robot_repository.dart';

/// 智能体服务还不存在（服务端没有配置 `AGENT_URL` 时返回 501）。
/// 真实登录时不能拿演示对话顶替：界面看到 [unavailable] 后只显示说明。
class UnavailableAgentRepository implements AgentRepository {
  const UnavailableAgentRepository();

  @override
  String get unavailable => '智能体服务尚未接入。文字播报可以正常使用。';

  Never _fail() => throw StateError(unavailable);

  @override
  Stream<Conversation> watchConversation() => const Stream.empty();
  @override
  Stream<List<Conversation>> watchHistory() => Stream.value(const []);
  @override
  Stream<List<AgentSkill>> watchSkills() => Stream.value(const []);
  @override
  Future<void> openConversation(String id) async => _fail();
  @override
  Future<void> newConversation() async => _fail();
  @override
  Future<void> send(String text) async => _fail();
  @override
  Future<void> setContext({List<String>? deviceIds, String? mapId}) async =>
      _fail();
  @override
  Future<void> runPlan(String planId) async => _fail();
  @override
  Future<void> abortPlan(String planId) async => _fail();
  @override
  Future<void> cancelPlan(String planId) async => _fail();
  @override
  Future<void> setSkillMode(String name, SkillMode mode) async => _fail();
}

/// 文字播报走真实接口；按住说话和监听需要机器人端音频轨，尚未接入。
class LiveIntercomRepository implements IntercomRepository {
  LiveIntercomRepository(this.robot);
  final LiveRobotRepository robot;

  final _changes = StreamController<void>.broadcast();
  String _targetId = 'all';

  void dispose() => unawaited(_changes.close());

  @override
  Stream<List<IntercomTarget>> watchTargets() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/intercom/targets')))
        IntercomTarget(
          id: j['id'],
          label: j['label'],
          deviceIds: (j['device_ids'] as List).cast<String>(),
        ),
    ],
    events: {'device_status'},
    resources: {'devices', 'device_groups'},
    every: const Duration(seconds: 15),
  );

  @override
  Stream<IntercomState> watchState() async* {
    List<String> presets;
    try {
      presets = (await robot.api.get('/intercom/presets') as List)
          .cast<String>();
    } on Object {
      presets = const []; // 预设只是快捷输入，读不到也能播报
    }
    IntercomState now() => IntercomState(
      targetId: _targetId,
      listening: false,
      audioSupported: false,
      presets: presets,
    );
    yield now();
    yield* _changes.stream.map((_) => now());
  }

  @override
  Future<void> setTarget(String targetId) async {
    _targetId = targetId;
    if (!_changes.isClosed) _changes.add(null);
  }

  Never _noAudio() => throw StateError('实时对讲需要机器人端音频，尚未接入');

  @override
  Future<void> startTalking() async => _noAudio();
  @override
  Future<void> stopTalking() async {}
  @override
  Future<void> setListening(bool listening) async => _noAudio();

  @override
  Future<BroadcastResult> broadcast(String text) async {
    final j = jsonMap(
      await robot.api.post('/intercom/broadcast', {
        'target_id': _targetId,
        'text': text.trim(),
      }),
    );
    return BroadcastResult(
      played: number(j['played']).round(),
      total: number(j['total']).round(),
      reasons: {
        for (final f in jsonRows(j['failed'] ?? const [])) '${f['message']}',
      }.toList(),
    );
  }
}
