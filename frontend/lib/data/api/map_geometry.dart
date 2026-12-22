import 'dart:math' as math;
import 'dart:ui';

import '../models/models.dart';
import 'live_robot_repository.dart';

/// 服务端用米（REP-103，原点在左下、y 向上），界面用地图百分比（左上原点、y 向下）。
class MapGeometry {
  MapGeometry(Map<String, dynamic> map)
    : _x0 = number((map['origin'] as List? ?? const [0, 0])[0]),
      _y0 = number((map['origin'] as List? ?? const [0, 0])[1]),
      _w = number(map['width_m'], 1),
      _h = number(map['height_m'], 1);

  final double _x0, _y0, _w, _h;

  Offset percent(num x, num y) =>
      Offset((x - _x0) / _w * 100, 100 - (y - _y0) / _h * 100);

  Offset percentOf(List p) => percent(number(p[0]), number(p[1]));

  (double, double) meters(Offset p) =>
      (_x0 + p.dx / 100 * _w, _y0 + (1 - p.dy / 100) * _h);

  Rect bounds(List polygon) {
    final pts = [for (final p in polygon) percentOf(p as List)];
    return Rect.fromLTRB(
      pts.map((p) => p.dx).reduce(math.min),
      pts.map((p) => p.dy).reduce(math.min),
      pts.map((p) => p.dx).reduce(math.max),
      pts.map((p) => p.dy).reduce(math.max),
    );
  }

  List<List<double>> polygon(Rect r) => [
    for (final p in [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft])
      if (meters(p) case (final x, final y)) [x, y],
  ];
}

SiteMap siteMapFromJson(Map<String, dynamic> m) {
  final g = MapGeometry(m);
  return SiteMap(
    id: m['id'],
    name: m['name'],
    shortName: m['short_name'] ?? m['name'],
    widthMeters: number(m['width_m']),
    heightMeters: number(m['height_m']),
    resolutionCm: number(m['resolution_cm']).round(),
    updatedAt: jsonTime(m['updated_at']),
    origin: Offset(g._x0, g._y0),
    areas: [
      for (final a in jsonRows(m['areas'] ?? const []))
        if ((a['polygon'] as List? ?? const []).isNotEmpty)
          MapArea(
            g.bounds(a['polygon']),
            label: a['label'],
            outline: a['outline'] == true,
          ),
    ],
    chargers: [
      for (final p in m['chargers'] as List? ?? const [])
        g.percentOf(p as List),
    ],
  );
}
