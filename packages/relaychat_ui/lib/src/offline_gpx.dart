import 'dart:io';
import 'dart:isolate';

import 'package:relaychat_core/relaychat_core.dart';
import 'package:xml/xml.dart';

/// Only coordinates and labels are imported. Never resolve external resources.
class OfflineGpx {
  static Future<List<OfflineLocationCard>> read(String path) =>
      Isolate.run(() async {
        final file = File(path);
        if (await file.length() > 4 * 1024 * 1024) {
          throw const FormatException('GPX exceeds 4 MiB');
        }
        return parse(await file.readAsString());
      });

  static List<OfflineLocationCard> parse(String source) {
    if (source.contains('<!DOCTYPE')) {
      throw const FormatException('Unexpected DTD');
    }
    final root = XmlDocument.parse(source).rootElement;
    if (root.name.local != 'gpx') throw const FormatException('Expected GPX');
    final points = <OfflineLocationCard>[];
    for (final node in root.descendants.whereType<XmlElement>()) {
      if (!const {'wpt', 'trkpt', 'rtept'}.contains(node.name.local)) continue;
      final lat = double.tryParse(node.getAttribute('lat') ?? '');
      final lon = double.tryParse(node.getAttribute('lon') ?? '');
      if (lat == null ||
          !lat.isFinite ||
          lat.abs() > 90 ||
          lon == null ||
          !lon.isFinite ||
          lon.abs() > 180 ||
          points.length >= 20000) {
        throw const FormatException('Invalid coordinates or too many points');
      }
      final name =
          node.childElements
              .where((e) => e.name.local == 'name')
              .firstOrNull
              ?.innerText ??
          '';
      points.add(
        OfflineLocationCard(
          latitude: lat,
          longitude: lon,
          label: String.fromCharCodes(name.runes.take(100)),
        ),
      );
    }
    if (points.isEmpty) throw const FormatException('No points');
    return points;
  }

  static String waypoint(OfflineLocationCard point) {
    final xml = XmlBuilder();
    xml.element(
      'gpx',
      attributes: {
        'version': '1.1',
        'creator': 'RelayChat',
        'xmlns': 'http://www.topografix.com/GPX/1/1',
      },
      nest: () {
        xml.element(
          'wpt',
          attributes: {'lat': '${point.latitude}', 'lon': '${point.longitude}'},
          nest: () {
            if (point.altitudeM != null) {
              xml.element('ele', nest: '${point.altitudeM}');
            }
            xml.element('name', nest: point.label);
          },
        );
      },
    );
    return xml.buildDocument().toXmlString();
  }
}
