import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'offline_geojson.dart';
import 'offline_gpx.dart';
import 'store.dart';

/// Local only. Returning a waypoint does not send or persist it.
Future<OfflineLocationCard?> showOfflineMap(
  BuildContext context,
  RelayChatStore store, {
  OfflineLocationCard? initial,
}) => showDialog<OfflineLocationCard>(
  context: context,
  builder: (_) => _OfflineMap(store, initial),
);

class _OfflineMap extends StatefulWidget {
  const _OfflineMap(this.store, this.initial);

  final RelayChatStore store;
  final OfflineLocationCard? initial;

  @override
  State<_OfflineMap> createState() => _OfflineMapState();
}

class _OfflineMapState extends State<_OfflineMap> {
  OfflineGeoJson? _map;
  OfflineGpx? _track;
  OfflineLocationCard? _gps;
  String? _fixInfo;
  late OfflineLocationCard? _target = widget.initial;
  bool _busy = false;
  String? _error;
  double _zoom = 1;
  Offset _pan = Offset.zero;
  late Offset _anchor;
  late double _startZoom;
  late _Projection _projection = _fit();
  final Map<String, TextPainter> _labelCache = <String, TextPainter>{};

  @override
  void dispose() {
    for (final tp in _labelCache.values) {
      tp.dispose();
    }
    _labelCache.clear();
    super.dispose();
  }

  _Projection _fit() =>
      _Projection([...?_map?.vertices, ...?_track?.points, ?_gps, ?_target]);

  void _reset() {
    _zoom = 1;
    _pan = Offset.zero;
    _projection = _fit();
  }

  Future<void> _load(String kind) async {
    final t = widget.store.strings.t;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bridge = widget.store.mediaBridge;
      if (kind == 'GPS') {
        final fix = await bridge.getOfflineLocation();
        if (fix == null) throw const FormatException();
        if (!mounted || widget.store.controller.isAccountLocked) return;
        _gps = OfflineLocationCard(
          latitude: fix.lat,
          longitude: fix.lon,
          label: 'GPS',
        );
        final accuracy = fix.accuracyM?.toStringAsFixed(0);
        final age = fix.ageSeconds;
        final time = age == null
            ? t('定位时间未知', 'fix time unknown')
            : DateTime.now()
                  .subtract(Duration(seconds: age))
                  .toString()
                  .split('.')
                  .first;
        _fixInfo =
            'GPS ${_gps!.formattedCoords} · $time${accuracy == null ? "" : " ±$accuracy m"}';
      } else {
        final path = await bridge.pickAttachmentFile();
        if (path == null) return;
        try {
          if (!mounted || widget.store.controller.isAccountLocked) {
            return;
          }
          if (kind == 'GPX') {
            final track = await OfflineGpx.readTrack(path);
            if (!mounted || widget.store.controller.isAccountLocked) return;
            _track = track;
          } else {
            final map = await OfflineGeoJson.read(path);
            if (!mounted || widget.store.controller.isAccountLocked) return;
            _map = map;
          }
        } finally {
          if (path.contains('relaychat_pick_')) {
            unawaited(bridge.scrubTempFile(path));
          }
        }
      }
      _reset();
    } catch (_) {
      _error = switch (kind) {
        'GPS' => t('请检查权限和 GPS', 'Check location permission and GPS'),
        'GPX' => t(
          '无效 GPX（最大 4 MiB，2 万点）',
          'Invalid GPX (max 4 MiB, 20,000 points)',
        ),
        _ => t(
          '无效 GeoJSON（最大 8 MiB，10 万点）',
          'Invalid GeoJSON (max 8 MiB, 100,000 vertices)',
        ),
      };
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _select(Offset tap, _Viewport view) {
    var closest = 18.0;
    OfflineLocationCard? point;
    for (final p in [...?_map?.markers, ...?_track?.points, ?_gps]) {
      final distance = (view.screen(p) - tap).distance;
      if (distance <= closest) {
        closest = distance;
        point = p;
      }
    }
    final selected = point ?? view.coordinate(tap);
    if (selected != null) setState(() => _target = selected);
  }

  Widget _canvas(BuildContext context, BoxConstraints constraints) {
    final size = constraints.biggest;
    final center = size.center(Offset.zero);
    final view = _Viewport(_projection, size, _zoom, _pan);
    void zoom(double next, Offset anchor, Offset focal) {
      setState(() {
        _zoom = next.clamp(0.5, 512);
        _pan = focal - center - anchor * _zoom;
      });
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        GestureDetector(
          key: const Key('offline-map-canvas'),
          onTapUp: (d) => _select(d.localPosition, view),
          onScaleStart: (d) {
            _startZoom = _zoom;
            _anchor = (d.localFocalPoint - center - _pan) / _zoom;
          },
          onScaleUpdate: (d) =>
              zoom(_startZoom * d.scale, _anchor, d.localFocalPoint),
          child: RepaintBoundary(
            child: ClipRect(
              child: CustomPaint(
                painter: _MapPainter(
                  view,
                  _map,
                  _track,
                  _gps,
                  _target,
                  _labelCache,
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 4,
          right: 4,
          child: Material(
            borderRadius: BorderRadius.circular(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final factor in [2.0, 0.5])
                  IconButton(
                    tooltip: factor == 2 ? '+' : '−',
                    onPressed: () =>
                        zoom(_zoom * factor, -_pan / _zoom, center),
                    icon: Icon(factor == 2 ? Icons.add : Icons.remove),
                  ),
                IconButton(
                  tooltip: widget.store.strings.t('显示全部', 'Fit all'),
                  onPressed: () => setState(_reset),
                  icon: const Icon(Icons.fit_screen),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.store.strings.t;
    final target = _target;
    final gps = _gps;
    final vector = gps == null
        ? null
        : target?.from(gps.latitude, gps.longitude);
    final bearing = vector?.bearing?.round();
    return Dialog.fullscreen(
      child: Scaffold(
        appBar: AppBar(
          title: Text(t('离线地图', 'Offline map')),
          leading: const CloseButton(),
          actions: [
            TextButton(
              onPressed: target == null || _busy
                  ? null
                  : () {
                      if (!widget.store.controller.isAccountLocked) {
                        Navigator.pop(context, target);
                      }
                    },
              child: Text(t('选择此点', 'Use point')),
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              Expanded(
                flex: 3,
                child: _projection.empty
                    ? Center(
                        child: Text(
                          t(
                            '打开本地地图、GPX 或获取 GPS 定位',
                            'Open a local map, GPX or get a GPS fix',
                          ),
                        ),
                      )
                    : LayoutBuilder(builder: _canvas),
              ),
              if (_busy) const LinearProgressIndicator(),
              Flexible(
                flex: 2,
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(8),
                  child: Column(
                    children: [
                      Wrap(
                        children: [
                          for (final kind in ['GeoJSON', 'GPX', 'GPS'])
                            TextButton.icon(
                              onPressed: _busy ? null : () async => _load(kind),
                              icon: Icon(switch (kind) {
                                'GPS' => Icons.my_location,
                                'GPX' => Icons.route,
                                _ => Icons.map_outlined,
                              }),
                              label: Text(kind),
                            ),
                        ],
                      ),
                      if (_error != null)
                        Text(
                          _error!,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      if (_map != null)
                        Text('${_map!.attribution} · ${_map!.license}'),
                      if (_fixInfo != null) Text(_fixInfo!),
                      if (target != null)
                        Text('⚑ ${target.label} ${target.formattedCoords}'),
                      if (vector != null)
                        Text(
                          '${t("直线距离", "Straight line")} ${vector.meters.round()} m${bearing == null ? "" : " · ${bearing % 360}° ${t("真北", "true")}"}',
                        ),
                      if (!_projection.empty)
                        Text(
                          t(
                            '上北 · 点击选点，不会分享',
                            'North up · Tap to select, not shared',
                          ),
                        ),
                      if (_map == null)
                        Text(
                          t(
                            '仅导入有授权的本地 GeoJSON FeatureCollection，顶层须含 license 和 attribution 文本。',
                            'Use licensed local GeoJSON FeatureCollection files with top-level license and attribution text.',
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// Local equirectangular projection, unwrapped around the first longitude
// so nearby points across the date line stay together.
class _Projection {
  _Projection(List<OfflineLocationCard> points) : empty = points.isEmpty {
    if (empty) return;
    origin = points.first.longitude;
    var bounds = Rect.fromPoints(raw(points.first), raw(points.first));
    for (final p in points.skip(1)) {
      final v = raw(p);
      bounds = bounds.expandToInclude(Rect.fromPoints(v, v));
    }
    center = bounds.center;
    aspect = math.max(0.001, math.cos(center.dy * math.pi / 180));
    extent = Size(bounds.width * aspect, bounds.height);
  }

  final bool empty;
  late final double origin;
  late final Offset center;
  late final double aspect;
  late final Size extent;

  Offset raw(OfflineLocationCard p) =>
      Offset((p.longitude - origin + 180) % 360 - 180, -p.latitude);
}

class _Viewport {
  _Viewport(this.projection, Size size, double zoom, Offset pan)
    : center = size.center(Offset.zero) + pan,
      scale =
          zoom *
          0.8 *
          math.min(
            size.width / math.max(0.005, projection.extent.width),
            size.height / math.max(0.005, projection.extent.height),
          );
  final _Projection projection;
  final Offset center;
  final double scale;

  Offset screen(OfflineLocationCard p) {
    final delta = projection.raw(p) - projection.center;
    return center + Offset(delta.dx * projection.aspect, delta.dy) * scale;
  }

  OfflineLocationCard? coordinate(Offset tap) {
    final delta = (tap - center) / scale;
    final lat = -projection.center.dy - delta.dy;
    final lon =
        projection.origin + projection.center.dx + delta.dx / projection.aspect;
    if (!lat.isFinite || lat.abs() > 90 || !lon.isFinite) return null;
    return OfflineLocationCard(
      latitude: lat,
      longitude: (lon + 180) % 360 - 180,
    );
  }
}

class _MapPainter extends CustomPainter {
  _MapPainter(
    this.view,
    this.map,
    this.track,
    this.gps,
    this.target,
    this.labelCache,
  );
  final _Viewport view;
  final OfflineGeoJson? map;
  final OfflineGpx? track;
  final OfflineLocationCard? gps;
  final OfflineLocationCard? target;
  final Map<String, TextPainter> labelCache;

  static final Paint _polyFill = Paint()..color = const Color(0xffc2dabe);
  static final Paint _mapStroke = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.5
    ..color = const Color(0xff627468);
  static final Paint _trackStroke = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 3
    ..color = Colors.deepOrange;
  static final Paint _markerHalo = Paint()..color = Colors.white;
  static final Paint _markerFill = Paint();
  static const TextStyle _labelStyle = TextStyle(
    color: Colors.black,
    backgroundColor: Colors.white70,
    fontSize: 12,
  );

  bool _intersectsViewport(List<Offset> pts, Rect bounds) {
    if (pts.isEmpty) return false;
    var minX = pts.first.dx;
    var maxX = minX;
    var minY = pts.first.dy;
    var maxY = minY;
    for (var i = 1; i < pts.length; i++) {
      final p = pts[i];
      if (p.dx < minX) minX = p.dx;
      if (p.dx > maxX) maxX = p.dx;
      if (p.dy < minY) minY = p.dy;
      if (p.dy > maxY) maxY = p.dy;
    }
    return !(maxX < bounds.left ||
        minX > bounds.right ||
        maxY < bounds.top ||
        minY > bounds.bottom);
  }

  TextPainter _cachedLabel(String label) {
    final cached = labelCache[label];
    if (cached != null) return cached;
    if (labelCache.length >= 128) {
      final firstKey = labelCache.keys.first;
      labelCache.remove(firstKey)?.dispose();
    }
    final tp = TextPainter(
      text: TextSpan(text: label, style: _labelStyle),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout(maxWidth: 150);
    labelCache[label] = tp;
    return tp;
  }

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawColor(const Color(0xfff3f1e8), BlendMode.src);
    final viewportBounds = (Offset.zero & size).inflate(16);
    for (final polygon in map?.polygons ?? const <List<MapLine>>[]) {
      final path = Path()..fillType = PathFillType.evenOdd;
      var visible = false;
      for (final ring in polygon) {
        final pts = [for (final p in ring) view.screen(p)];
        if (_intersectsViewport(pts, viewportBounds)) {
          visible = true;
          path.addPolygon(pts, true);
        }
      }
      if (visible) {
        canvas.drawPath(path, _polyFill);
        canvas.drawPath(path, _mapStroke);
      }
    }
    for (final line in map?.lines ?? const <MapLine>[]) {
      final pts = [for (final p in line) view.screen(p)];
      if (_intersectsViewport(pts, viewportBounds)) {
        canvas.drawPath(Path()..addPolygon(pts, false), _mapStroke);
      }
    }
    for (final segment in track?.segments ?? const <MapLine>[]) {
      final pts = [for (final p in segment) view.screen(p)];
      if (_intersectsViewport(pts, viewportBounds)) {
        canvas.drawPath(Path()..addPolygon(pts, false), _trackStroke);
        canvas.drawCircle(pts.first, 2, _trackStroke);
      }
    }
    var labels = 0;
    void marker(OfflineLocationCard point, Color color, double radius) {
      final position = view.screen(point);
      if (!(Offset.zero & size).inflate(radius).contains(position)) return;
      canvas.drawCircle(position, radius + 1, _markerHalo);
      canvas.drawCircle(position, radius, _markerFill..color = color);
      if (point.label.isNotEmpty && labels++ < 60) {
        _cachedLabel(point.label)
            .paint(canvas, position + Offset(radius + 2, -8));
      }
    }

    for (final p in map?.markers ?? const <OfflineLocationCard>[]) {
      marker(p, Colors.blueGrey, 3);
    }
    for (final p in track?.waypoints ?? const <OfflineLocationCard>[]) {
      marker(p, Colors.deepOrange, 5);
    }
    if (gps != null) marker(gps!, Colors.blue, 7);
    if (target != null) marker(target!, Colors.red, 6);
  }

  @override
  bool shouldRepaint(_MapPainter oldDelegate) =>
      oldDelegate.view.center != view.center ||
      oldDelegate.view.scale != view.scale ||
      !identical(oldDelegate.map, map) ||
      !identical(oldDelegate.track, track) ||
      oldDelegate.gps != gps ||
      oldDelegate.target != target;
}
