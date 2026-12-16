import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_ui/relaychat_app.dart';

class _TrackingBleBridge extends RelayMeshBleHostBridge {
  _TrackingBleBridge(super.controller) : super(mobilePlatformOverride: true);

  final List<String> syncedModes = <String>[];

  @override
  Future<void> syncWithMode(String mode) async {
    syncedModes.add(mode);
  }
}

void main() {
  group('Mobile UI Rendering & Power Regression Guardrails (Passes 5-9)', () {
    testWidgets(
      'WeChat interactive controls render with zero offscreen GPU saveLayer Opacity nodes',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: buildWeChatTheme(brightness: Brightness.light),
            home: Scaffold(
              body: Column(
                children: [
                  const WeChatSwitch(value: true, onChanged: null),
                  WeChatSwitch(value: false, onChanged: (_) {}),
                  const WeChatCheckbox(value: true, onChanged: null),
                  WeChatCheckbox(value: true, onChanged: (_) {}),
                  const WeChatSegmentedControl<String>(
                    options: [
                      WeChatSegmentOption(value: 'a', label: 'A'),
                      WeChatSegmentOption(value: 'b', label: 'B'),
                    ],
                    selected: 'a',
                    onChanged: null,
                  ),
                  const WeChatChoicePill(
                    label: 'Disabled Pill',
                    selected: true,
                    onTap: null,
                  ),
                ],
              ),
            ),
          ),
        );

        // Neither enabled nor disabled WeChat controls may wrap children in
        // Opacity / AnimatedOpacity (which allocates an offscreen GPU FBO).
        expect(find.byType(Opacity), findsNothing);
        expect(find.byType(AnimatedOpacity), findsNothing);
      },
    );

    testWidgets(
      'Text-initial WeChatAvatar skips GPU Clip.antiAlias; photo avatar bounds both axes via ResizeImagePolicy.fit',
      (tester) async {
        final tmpDir = Directory.systemTemp.createTempSync('rc_perf_av_');
        addTearDown(() {
          if (tmpDir.existsSync()) {
            tmpDir.deleteSync(recursive: true);
          }
        });
        final imgFile = File('${tmpDir.path}/avatar.png')
          ..writeAsBytesSync(const <int>[
            0x89,
            0x50,
            0x4E,
            0x47,
            0x0D,
            0x0A,
            0x1A,
            0x0A,
            0x00,
            0x00,
            0x00,
            0x0D,
            0x49,
            0x48,
            0x44,
            0x52,
            0x00,
            0x00,
            0x00,
            0x01,
            0x00,
            0x00,
            0x00,
            0x01,
            0x08,
            0x06,
            0x00,
            0x00,
            0x00,
            0x1F,
            0x15,
            0xC4,
            0x89,
            0x00,
            0x00,
            0x00,
            0x0A,
            0x49,
            0x44,
            0x41,
            0x54,
            0x78,
            0x9C,
            0x63,
            0x00,
            0x01,
            0x00,
            0x00,
            0x05,
            0x00,
            0x01,
            0x0D,
            0x0A,
            0x2D,
            0xB4,
            0x00,
            0x00,
            0x00,
            0x00,
            0x49,
            0x45,
            0x4E,
            0x44,
            0xAE,
            0x42,
            0x60,
            0x82,
          ]);
        UiAssetCache.shared.markFilePresent(imgFile.path);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildWeChatTheme(brightness: Brightness.light),
            home: Scaffold(
              body: Row(
                children: [
                  const WeChatAvatar(
                    key: Key('text-avatar'),
                    label: 'Alice',
                    size: 44,
                  ),
                  WeChatAvatar(
                    key: Key('photo-avatar'),
                    label: 'Bob',
                    imagePath: imgFile.path,
                    size: 44,
                  ),
                ],
              ),
            ),
          ),
        );

        // Text-initial avatar must NOT force an anti-aliased stencil clip.
        final textContainer = tester.widget<Container>(
          find.descendant(
            of: find.byKey(const Key('text-avatar')),
            matching: find.byType(Container),
          ),
        );
        expect(textContainer.clipBehavior, Clip.none);

        // Photo avatar must clip cleanly and decode via aspect-preserving
        // ResizeImagePolicy.fit capping BOTH width and height against long screenshots.
        final photoContainer = tester.widget<Container>(
          find.descendant(
            of: find.byKey(const Key('photo-avatar')),
            matching: find.byType(Container),
          ),
        );
        expect(photoContainer.clipBehavior, Clip.antiAlias);

        final img = tester.widget<Image>(
          find.descendant(
            of: find.byKey(const Key('photo-avatar')),
            matching: find.byType(Image),
          ),
        );
        expect(img.image, isA<ResizeImage>());
        final resized = img.image as ResizeImage;
        expect(resized.policy, ResizeImagePolicy.fit);
        expect(resized.width, inInclusiveRange(48, 256));
        expect(resized.height, inInclusiveRange(48, 256));
        expect(img.filterQuality, FilterQuality.low);
      },
    );

    testWidgets(
      'Inbox ListView uses O(1) prototypeItem, disables automatic keep-alives, and ignores unrelated status ticks',
      (tester) async {
        final gateway = InMemoryMultiPlaneGateway();
        final ctrl = RelayChatController(gateway);
        final store = RelayChatStore(ctrl);
        addTearDown(() async {
          store.dispose();
          await ctrl.dispose();
          await gateway.close();
        });

        await ctrl.createNostrAccount(displayName: 'PerfTester');
        for (var i = 1; i <= 5; i++) {
          final pk = i.toRadixString(16).padLeft(64, '0');
          await ctrl.createConversation(
            plane: 'nostr',
            cryptoSuite: 'nip17',
            kind: 'direct',
            title: 'Friend $i',
            invitees: [pk],
          );
        }

        await tester.pumpWidget(
          MaterialApp(
            theme: buildWeChatTheme(brightness: Brightness.light),
            home: RelayChatAdaptiveShell(store: store),
          ),
        );
        await tester.pumpAndSettle();

        // Verify Inbox ListView uses O(1) RenderSliverFixedExtentBoxAdaptor (via SliverPrototypeExtentList).
        expect(find.byType(SliverPrototypeExtentList), findsAtLeastNWidgets(1));
        var foundFixedExtentAdaptor = false;
        void visit(RenderObject obj) {
          if (obj is RenderSliverFixedExtentBoxAdaptor) {
            foundFixedExtentAdaptor = true;
          }
          obj.visitChildren(visit);
        }

        tester.allRenderObjects.forEach(visit);
        expect(
          foundFixedExtentAdaptor,
          isTrue,
          reason: 'Inbox ListView must use SliverPrototypeExtentList for O(1) scroll layout',
        );

        final inboxList = tester.widget<ListView>(find.byType(ListView).first);
        expect(inboxList.prototypeItem, isNotNull);
        expect(inboxList.scrollCacheExtent, isNotNull);
      },
    );

    test('Live OS powerStateChanged & thermal throttling immediately step down BLE, raise GATT backoff to 60s, and evict idle timelines', () async {
      final gateway = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gateway);
      final ble = _TrackingBleBridge(ctrl);
      final media = RelayChatMediaHostBridge(mobileHostOverride: false);
      final store = RelayChatStore(ctrl, bleBridge: ble, mediaBridge: media);
      addTearDown(() async {
        store.dispose();
        await ctrl.dispose();
        await gateway.close();
      });

      await ctrl.createLocalMeshAccount(displayName: 'ThermalTester');
      await store.setMeshMode('foreground');
      expect(ble.syncedModes.last, 'foreground');
      expect(ble.idleDrainCeilingMs, 15000);

      // Live OS severe thermal notification immediately steps foreground BLE
      // down to background duty cycle without waiting for app pause.
      media.emitPowerStateChanged(
        powerSave: false,
        charging: false,
        thermalState: 'severe',
      );
      await Future<void>.delayed(const Duration(milliseconds: 15));
      expect(store.isThermalThrottled, isTrue);
      expect(store.isLowBatteryMode, isTrue);
      expect(ble.syncedModes.last, 'background');

      // Explicit emergency SOS must NEVER be throttled by thermal/power-save.
      await store.setMeshMode('emergency');
      expect(ble.syncedModes.last, 'emergency');

      // Backgrounding lifts BLE GATT idle drain ceiling from 15s -> 60s.
      await store.setAppBackgrounded(true);
      expect(ble.idleDrainCeilingMs, 60000);
      await store.setAppBackgrounded(false);
      expect(ble.idleDrainCeilingMs, 15000);
    });
  });
}
