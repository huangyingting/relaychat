import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:relaychat_core/relaychat_core.dart';

typedef MapLine = List<OfflineLocationCard>;

/// Local WGS84 GeoJSON. License and attribution are displayed as plain text;
/// no links, styles or external resources in the document are resolved.
class OfflineGeoJson {
  OfflineGeoJson._(this.license, this.attribution);

  final String license;
  final String attribution;
  final MapLine markers = [];
  final List<MapLine> lines = [];
  final List<List<MapLine>> polygons = [];

  Iterable<OfflineLocationCard> get vertices sync* {
    yield* markers;
    for (final line in lines) {
      yield* line;
    }
    for (final polygon in polygons) {
      for (final ring in polygon) {
        yield* ring;
      }
    }
  }

  static Future<OfflineGeoJson> read(String path) => Isolate.run(() async {
    final file = File(path);
    if (await file.length() > 8 * 1024 * 1024) {
      throw const FormatException('Map exceeds 8 MiB');
    }
    return parse(await file.readAsString());
  });

  static OfflineGeoJson parse(String source) {
    const invalid = FormatException('Invalid or unsupported GeoJSON');
    final root = jsonDecode(source);
    if (root is! Map ||
        root['type'] != 'FeatureCollection' ||
        root.containsKey('crs')) {
      throw invalid;
    }
    String credit(String key) {
      final value = root[key];
      if (value is! String || value.trim().isEmpty || value.length > 512) {
        throw invalid;
      }
      return value.trim();
    }

    final map = OfflineGeoJson._(credit('license'), credit('attribution'));
    var count = 0;
    List array(Object? value, [int min = 1]) {
      if (value is! List || value.length < min) throw invalid;
      return value;
    }

    OfflineLocationCard point(Object? value, [String name = '']) {
      final coords = array(value, 2);
      final lon = coords[0];
      final lat = coords[1];
      if (lon is! num ||
          !lon.isFinite ||
          lon.abs() > 180 ||
          lat is! num ||
          !lat.isFinite ||
          lat.abs() > 90 ||
          ++count > 100000) {
        throw invalid;
      }
      return OfflineLocationCard(
        longitude: lon.toDouble(),
        latitude: lat.toDouble(),
        label: name,
      );
    }

    MapLine line(Object? value) => array(value, 2).map(point).toList();
    List<MapLine> polygon(Object? value) => array(value).map((ring) {
      final path = line(ring);
      if (path.length < 4 ||
          path.first.latitude != path.last.latitude ||
          path.first.longitude != path.last.longitude) {
        throw invalid;
      }
      return path;
    }).toList();

    for (final feature in array(root['features'])) {
      if (feature is! Map || feature['type'] != 'Feature') throw invalid;
      final geometry = feature['geometry'];
      if (geometry is! Map) throw invalid;
      final properties = feature['properties'];
      final name = properties is Map ? properties['name'] : null;
      final label = name is String
          ? String.fromCharCodes(name.runes.take(100))
          : '';
      final coords = geometry['coordinates'];
      switch (geometry['type']) {
        case 'Point':
          map.markers.add(point(coords, label));
        case 'MultiPoint':
          map.markers.addAll(array(coords).map((v) => point(v, label)));
        case 'LineString':
          map.lines.add(line(coords));
        case 'MultiLineString':
          map.lines.addAll(array(coords).map(line));
        case 'Polygon':
          map.polygons.add(polygon(coords));
        case 'MultiPolygon':
          map.polygons.addAll(array(coords).map(polygon));
        default:
          throw invalid;
      }
    }
    return map;
  }
}
