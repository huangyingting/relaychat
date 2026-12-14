import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_ui/src/l10n.dart';
import 'package:relaychat_ui/src/offline_geojson.dart';
import 'package:relaychat_ui/src/offline_gpx.dart';
import 'package:relaychat_ui/src/offline_map.dart';
import 'package:relaychat_ui/src/store.dart';

const _path = 'test/fixtures/local_map.geojson';

class _Bridge extends RelayChatMediaHostBridge {
  int fixes = 0;

  @override
  Future<String?> pickAttachmentFile() async => _path;

  @override
  Future<({double lat, double lon, double? accuracyM, int? ageSeconds})?>
  getOfflineLocation() async {
    fixes++;
    return (lat: 1.0, lon: 2.0, accuracyM: 5.0, ageSeconds: 15);
  }
}

class _Controller extends Fake implements RelayChatController {
  @override
  bool get isAccountLocked => false;
}

class _Store extends Fake implements RelayChatStore {
  @override
  final _Bridge mediaBridge = _Bridge();
  @override
  final controller = _Controller();
  @override
  final strings = RelayChatStrings.forPreference('en');
}

void main() {
  test('rejects missing credits, invalid coordinates and open rings', () {
    final source = File(_path).readAsStringSync();
    for (final invalid in [
      source.replaceFirst('CC0', ' '),
      source.replaceFirst('attribution', 'other'),
      source.replaceFirst('[2,2]', '[2,91]'),
      source.replaceFirst('[1,1]', '[1,2]'),
    ]) {
      expect(() => OfflineGeoJson.parse(invalid), throwsFormatException);
    }
  });

  test('GPX overlay keeps waypoints, routes and track segments separate', () {
    final track = OfflineGpx.parseTrack('''
      <gpx><wpt lat="3" lon="5"/><trk>
        <trkseg><trkpt lat="1" lon="2"/><trkpt lat="2" lon="3"/></trkseg>
        <trkseg><trkpt lat="3" lon="4"/></trkseg>
      </trk><rte><rtept lat="8" lon="5"/></rte></gpx>''');
    expect(track.points, hasLength(5));
    expect(track.waypoints.single.latitude, 3);
    expect(track.segments.map((line) => line.length), [2, 1, 1]);
  });

  testWidgets(
    'local map draws vectors, snaps to a waypoint and requests GPS only on tap',
    (tester) async {
      final store = _Store();
      OfflineLocationCard? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              return TextButton(
                onPressed: () async =>
                    result = await showOfflineMap(context, store),
                child: const Text('Open'),
              );
            },
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final load = tester
          .widget<TextButton>(find.widgetWithText(TextButton, 'GeoJSON'))
          .onPressed!;
      await tester.runAsync(load as Future<void> Function());
      await tester.pumpAndSettle();
      expect(find.text('Synthetic test data · CC0'), findsOneWidget);
      final canvas = find.byKey(const Key('offline-map-canvas'));
      expect(
        find.descendant(of: canvas, matching: find.byType(CustomPaint)),
        paints
          ..path()
          ..path()
          ..path()
          ..circle(),
      );
      await tester.tap(canvas);
      await tester.pumpAndSettle();
      expect(find.textContaining('Camp'), findsOneWidget);
      expect(store.mediaBridge.fixes, 0);
      await tester.tap(find.text('GPS'));
      await tester.pumpAndSettle();
      expect(store.mediaBridge.fixes, 1);
      expect(find.textContaining('111195 m · 0° true'), findsOneWidget);
      await tester.tap(find.text('Use point'));
      await tester.pumpAndSettle();
      expect(result?.label, 'Camp');
    },
  );
}
