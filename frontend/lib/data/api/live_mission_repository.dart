import 'dart:math' as math;
import 'dart:ui' show Offset;

import '../models/models.dart';
import '../repositories/repositories.dart';
import 'live_robot_repository.dart';
import 'map_geometry.dart';

const _every = Duration(seconds: 15);

class LiveMissionRepository implements MissionRepository {
  LiveMissionRepository(this.robot);
  final LiveRobotRepository robot;

  @override
  bool get canRemap => false;

  @override
  bool get executesOnlySkills => true;

  String _path(String id) => '/missions/${Uri.encodeComponent(id)}';

  Future<List<Map<String, dynamic>>> _maps() async =>
      jsonRows(await robot.api.get('/maps'));

  @override
  Stream<List<SiteMap>> watchMaps() => robot.poll(
    () async => (await _maps()).map(siteMapFromJson).toList(),
    resources: {'maps'},
    every: _every,
  );

  @override
  Stream<List<Mission>> watchMissions() => robot.poll(
    () async {
      final maps = {for (final m in await _maps()) m['id']: MapGeometry(m)};
      return [
        for (final j in jsonRows(await robot.api.get('/missions')))
          // 地图已被删除的任务无法在图上显示。
          if (maps[j['map_id']] case final g?) _mission(j, g),
      ];
    },
    resources: {'missions', 'maps'},
    every: _every,
  );

  Mission _mission(Map<String, dynamic> j, MapGeometry g) {
    final a = (j['assignee'] as Map?) ?? const {};
    return Mission(
      id: j['id'],
      name: j['name'],
      mapId: j['map_id'],
      assignee: MissionAssignee(
        deviceId: a['device_id'],
        backupDeviceId: a['backup_device_id'],
        presetId: a['preset_id'],
      ),
      schedule: j['schedule'] ?? '',
      state: enumOr(MissionState.values, j['state'], MissionState.paused),
      completed: number(j['completed']).round(),
      loop: j['loop'] == true,
      waypoints: [
        for (final w in jsonRows(j['waypoints'] ?? const []))
          Waypoint(
            name: w['name'] ?? '',
            position: g.percent(number(w['x']), number(w['y'])),
            yaw: (number(w['yaw']) * 180 / math.pi).round() % 360,
            stay: Duration(seconds: number(w['stay_secs']).round()),
            retries: number(w['retries'], 2).round(),
            actions: [
              for (final x in jsonRows(w['actions'] ?? const []))
                WaypointAction(
                  x['name'] ?? '',
                  x['detail'] ?? '',
                  skill: x['skill'],
                  params: x['params'] is Map ? jsonMap(x['params']) : const {},
                ),
            ],
          ),
      ],
    );
  }

  @override
  Stream<List<ScheduleBlock>> watchSchedule() => robot.poll(
    () async => [
      for (final j in jsonRows(await robot.api.get('/schedule')))
        ScheduleBlock(
          deviceId: j['device_id'],
          start: DateTime.parse(j['start']).toLocal(),
          end: DateTime.parse(j['end']).toLocal(),
          label: j['label'] ?? '',
          kind: enumOr(ScheduleKind.values, j['kind'], ScheduleKind.other),
          missionId: j['mission_id'],
        ),
    ],
    resources: {'schedule', 'missions'},
    every: _every,
  );

  @override
  Future<String> addMission(String name, String mapId) async {
    final j = jsonMap(
      await robot.api.post('/missions', {'name': name, 'map_id': mapId}),
    );
    _changed();
    return j['id'];
  }

  @override
  Future<void> addMap(MapDraft draft) async {
    await robot.api.post('/maps', {
      'id': draft.id,
      'name': draft.name,
      'width_m': draft.width,
      'height_m': draft.height,
      'origin': [draft.origin.dx, draft.origin.dy],
    });
    robot.notifyLocal('changed', 'maps');
  }

  @override
  Future<void> deleteMap(String mapId) async {
    await robot.api.delete('/maps/${Uri.encodeComponent(mapId)}');
    robot.notifyLocal('changed', 'maps');
  }

  @override
  Future<void> deleteMission(String missionId) async {
    await robot.api.delete(_path(missionId));
    _changed();
  }

  void _changed() => robot.notifyLocal('changed', 'missions');

  Future<void> _patch(String id, Map<String, Object?> body) async {
    await robot.api.patch(_path(id), body);
    _changed();
  }

  @override
  Future<void> setState(String missionId, MissionState state) =>
      _patch(missionId, {'state': state.name});

  @override
  Future<void> configure(
    String missionId, {
    MissionAssignee? assignee,
    String? schedule,
  }) => _patch(missionId, {
    if (assignee != null)
      'assignee': {
        'device_id': ?assignee.deviceId,
        'backup_device_id': ?assignee.backupDeviceId,
        'preset_id': ?assignee.presetId,
      },
    'schedule': ?schedule,
  });

  @override
  Future<void> setWaypoints(String missionId, List<Waypoint> waypoints) async {
    final mission = jsonMap(await robot.api.get(_path(missionId)));
    final g = MapGeometry(
      jsonMap(
        await robot.api.get('/maps/${Uri.encodeComponent(mission['map_id'])}'),
      ),
    );
    await _patch(missionId, {
      'waypoints': [
        for (final w in waypoints)
          if (g.meters(w.position) case (final x, final y))
            {
              'name': w.name,
              'x': x,
              'y': y,
              'yaw': w.yaw * math.pi / 180,
              'stay_secs': w.stay.inSeconds,
              'retries': w.retries,
              'actions': [
                for (final a in w.actions)
                  {
                    'name': a.name,
                    'detail': a.detail,
                    if (a.skill != null) ...{
                      'skill': a.skill,
                      'params': a.params,
                    },
                  },
              ],
            },
      ],
    });
  }

  @override
  Future<void> addCharger(String mapId, Offset position) async {
    final path = '/maps/${Uri.encodeComponent(mapId)}';
    final (x, y) = MapGeometry(jsonMap(await robot.api.get(path)))
        .meters(position);
    await robot.api.post('$path/chargers', {'x': x, 'y': y});
    robot.notifyLocal('changed', 'maps');
  }

  @override
  Future<void> remap(String mapId) async =>
      robot.api.post('/maps/${Uri.encodeComponent(mapId)}/remap');
}
