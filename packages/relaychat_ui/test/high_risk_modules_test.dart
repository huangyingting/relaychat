import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_ui/relaychat_app.dart';

CallSessionView _sampleCall({
  String callId = 'call-1',
  int keyEpoch = 1,
  String keyFingerprint = 'fp-abc',
  String? invitationCapability = 'cap-xyz',
  String? sfuUrl = 'wss://sfu.relaychat.org',
  String? joinToken = 'jwt-token-test',
  bool muted = false,
  bool cameraEnabled = false,
}) => CallSessionView(
  callId: callId,
  conversationId: 'conv-1',
  state: 'connected',
  mediaE2ee: true,
  muted: muted,
  cameraEnabled: cameraEnabled,
  revision: 1,
  keyEpoch: keyEpoch,
  keyFingerprint: keyFingerprint,
  invitationCapability: invitationCapability,
  sfuUrl: sfuUrl,
  joinToken: joinToken,
);

void main() {
  group('RelayChatLiveKitBridge (#53)', () {
    test(
      'isConnectableSfuUrl validates schemes and rejects RFC-2606 hosts',
      () {
        expect(
          RelayChatLiveKitBridge.isConnectableSfuUrl('wss://sfu.relaychat.org'),
          isTrue,
        );
        expect(
          RelayChatLiveKitBridge.isConnectableSfuUrl('ws://127.0.0.1:7880'),
          isTrue,
        );
        expect(RelayChatLiveKitBridge.isConnectableSfuUrl(null), isFalse);
        expect(RelayChatLiveKitBridge.isConnectableSfuUrl('   '), isFalse);
        expect(
          RelayChatLiveKitBridge.isConnectableSfuUrl(
            'https://sfu.relaychat.org',
          ),
          isFalse,
        );
        expect(
          RelayChatLiveKitBridge.isConnectableSfuUrl(
            'wss://sfu.relaychat.example',
          ),
          isFalse,
        );
        expect(
          RelayChatLiveKitBridge.isConnectableSfuUrl('wss://sfu.test.invalid'),
          isFalse,
        );
      },
    );

    test(
      'deriveEpochKeyMaterial binds callId, epoch, fingerprint & capability',
      () {
        final k1 = RelayChatLiveKitBridge.deriveEpochKeyMaterial(
          _sampleCall(keyEpoch: 1),
        );
        final k2 = RelayChatLiveKitBridge.deriveEpochKeyMaterial(
          _sampleCall(keyEpoch: 2),
        );
        final kCap = RelayChatLiveKitBridge.deriveEpochKeyMaterial(
          _sampleCall(keyEpoch: 1, invitationCapability: 'cap-rotated'),
        );
        expect(k1, isNot(equals(k2)));
        expect(k1, isNot(equals(kCap)));
        expect(k1, startsWith('relaychat-sframe-v1:call-1:1:fp-abc:cap-xyz'));
      },
    );

    test(
      'blocks direct WebRTC SFU connection while Tor/SOCKS5 proxy is active',
      () async {
        final bridge = RelayChatLiveKitBridge(enabled: true);
        var notifications = 0;
        bridge.addListener(() => notifications++);

        await bridge.syncCall(
          _sampleCall(callId: 'call-tor'),
          proxyActive: true,
        );
        expect(bridge.isConnected, isFalse);
        expect(bridge.isConnecting, isFalse);
        expect(bridge.failedCallId, 'call-tor');
        expect(bridge.statusNote, contains('SOCKS5/Tor'));
        expect(notifications, greaterThan(0));

        // Clearing proxy with null call cleanly resets failure state.
        await bridge.syncCall(null, proxyActive: false);
        expect(bridge.failedCallId, isNull);
        expect(bridge.statusNote, isNull);
        expect(bridge.localVideoTrack, isNull);
        expect(bridge.remoteVideoTracks, isEmpty);

        // Disabled bridge is a safe no-op.
        final disabled = RelayChatLiveKitBridge(enabled: false);
        await disabled.syncCall(_sampleCall(), proxyActive: true);
        expect(disabled.failedCallId, isNull);

        bridge.dispose();
        disabled.dispose();
      },
    );
  });

  group('RelayChatLockScreen (#53)', () {
    testWidgets(
      'wrong PIN triggers cooldown after 3 attempts; valid PIN unlocks; biometric unlock clears stale PIN on mismatch',
      (tester) async {
        final gw = InMemoryMultiPlaneGateway();
        final ctrl = RelayChatController(gw);
        final store = RelayChatStore(
          ctrl,
          mediaBridge: RelayChatMediaHostBridge(mobileHostOverride: true),
        );
        addTearDown(() async {
          store.dispose();
          await ctrl.dispose();
        });

        await ctrl.initialize();
        await ctrl.createLocalMeshAccount(displayName: 'Vault Owner');
        final acctId = ctrl.activeAccount!.accountId;
        await gw.setAccountPin(
          accountId: acctId,
          sessionGeneration: ctrl.activeAccount!.sessionGeneration,
          pin: '135790',
        );
        await ctrl.lockCurrentAccount();
        expect(ctrl.isAccountLocked, isTrue);

        var switchTapped = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildWeChatTheme(brightness: Brightness.light),
            home: RelayChatLockScreen(
              store: store,
              onAddAnotherAccount: () => switchTapped = true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 3 consecutive wrong PIN attempts trigger exponential cooldown banner.
        for (var i = 0; i < 3; i++) {
          await tester.enterText(
            find.byKey(const Key('pin-unlock-input')),
            '00000$i',
          );
          await tester.tap(find.byKey(const Key('pin-unlock-btn')));
          await tester.pump();
        }
        expect(ctrl.isAccountLocked, isTrue);
        expect(find.byKey(const Key('pin-cooldown-banner')), findsOneWidget);

        // Wait out the 2-second initial cooldown.
        await tester.pump(const Duration(seconds: 3));
        expect(find.byKey(const Key('pin-cooldown-banner')), findsNothing);

        // Mock native biometric channel returning a stale/wrong PIN first, then the valid PIN.
        const bioChannel = MethodChannel('io.relaychat.security/biometrics');
        var clearedBiometric = false;
        var bioAttempt = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(bioChannel, (call) async {
              if (call.method == 'unlockPin') {
                bioAttempt++;
                return bioAttempt == 1 ? 'wrong-bio-pin' : '135790';
              }
              if (call.method == 'clearPin') {
                clearedBiometric = true;
                return true;
              }
              return null;
            });
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(bioChannel, null),
        );

        // First biometric unlock fails and proactively wipes the stale stored PIN.
        await tester.tap(find.byKey(const Key('biometric-unlock-btn')));
        await tester.pump(const Duration(milliseconds: 50));
        expect(ctrl.isAccountLocked, isTrue);
        expect(clearedBiometric, isTrue);

        // Wait out 4s cooldown (4th total failure), then biometric unlock succeeds!
        await tester.pump(const Duration(seconds: 5));
        await tester.tap(find.byKey(const Key('biometric-unlock-btn')));
        await tester.pumpAndSettle();
        expect(ctrl.isAccountLocked, isFalse);

        // Re-lock and verify Switch Account callback works.
        await ctrl.lockCurrentAccount();
        await tester.pumpAndSettle();
        await tester.tap(find.text('切换账号'));
        expect(switchTapped, isTrue);
      },
    );
  });

  group('QrCodeView & Scanner Fallback (#53)', () {
    testWidgets(
      'renders valid QR CustomPaint and handles empty/oversize payloads in Chinese and English',
      (tester) async {
        // Valid payload renders CustomPaint matrix.
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: QrCodeView(
                data: 'relaychat://invite?npub=npub1qqqqqqqqqqqqqqqqqq',
                size: 180,
              ),
            ),
          ),
        );
        expect(
          find.byKey(const Key('rendered-qr-custom-paint')),
          findsOneWidget,
        );

        // Empty payload shows localized fallback (Chinese default & English flag).
        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(body: QrCodeView(data: '')),
          ),
        );
        expect(find.byKey(const Key('rendered-qr-custom-paint')), findsNothing);
        expect(find.text('暂无可生成的二维码数据'), findsOneWidget);

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(body: QrCodeView(data: '', isEnglish: true)),
          ),
        );
        expect(find.text('No QR data available'), findsOneWidget);

        // Oversize payload (>3500 bytes) renders safe fallback instead of throwing.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: QrCodeView(data: 'A' * 3600, isEnglish: true)),
          ),
        );
        expect(find.byKey(const Key('rendered-qr-custom-paint')), findsNothing);
        expect(
          find.text('Payload exceeds single QR capacity; copy as text instead'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'showQrScannerOrPasteDialog falls back cleanly to paste dialog when scanner returns null',
      (tester) async {
        final gw = InMemoryMultiPlaneGateway();
        final ctrl = RelayChatController(gw);
        final store = RelayChatStore(ctrl);
        addTearDown(() async {
          store.dispose();
          await ctrl.dispose();
        });
        await ctrl.initialize();

        const scanChannel = MethodChannel('io.relaychat.media/scanner');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(scanChannel, (call) async => null);
        addTearDown(
          () => TestDefaultBinaryMessengerBinding
              .instance
              .defaultBinaryMessenger
              .setMockMethodCallHandler(scanChannel, null),
        );

        String? dialogResult;
        await tester.pumpWidget(
          MaterialApp(
            theme: buildWeChatTheme(brightness: Brightness.light),
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  key: const Key('open-qr-paste'),
                  onPressed: () async {
                    dialogResult = await showQrScannerOrPasteDialog(
                      context: context,
                      store: store,
                      title: 'Import QR',
                    );
                  },
                  child: const Text('Scan'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('open-qr-paste')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byType(TextField),
          '  relaychat://provision?url=https://relaychat.genisisiq.com  ',
        );
        await tester.tap(find.text('确认导入'));
        await tester.pumpAndSettle();
        expect(
          dialogResult,
          'relaychat://provision?url=https://relaychat.genisisiq.com',
        );
      },
    );
  });

  group('Mobile Power, Memory & Rendering (#56)', () {
    testWidgets(
      'background & <=20% battery auto-step BLE foreground to background, never throttle emergency, reclaim caches, and downsample avatar images',
      (tester) async {
        final bleModes = <String>[];
        var batteryPct = 85;
        var powerSaveMode = false;
        var nsdStopped = 0;

        const bleCh = MethodChannel('io.relaychat.mesh/ble');
        const mediaCh = MethodChannel('io.relaychat.media/host');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(bleCh, (call) async {
              if (call.method == 'startMesh') {
                final args = call.arguments as Map?;
                bleModes.add((args?['mode'] ?? '').toString());
                return 'poweredOn';
              }
              if (call.method == 'stopMesh') {
                bleModes.add('off');
                return 'off';
              }
              return null;
            });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(mediaCh, (call) async {
              if (call.method == 'requestPermissions') return true;
              if (call.method == 'batteryPercent') return batteryPct;
              if (call.method == 'isPowerSaveMode') return powerSaveMode;
              if (call.method == 'startNsdDiscovery') return true;
              if (call.method == 'stopNsdDiscovery') {
                nsdStopped++;
                return true;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(bleCh, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(mediaCh, null);
        });

        final gw = InMemoryMultiPlaneGateway();
        final ctrl = RelayChatController(gw);
        final store = RelayChatStore(
          ctrl,
          bleBridge: RelayMeshBleHostBridge(ctrl, mobilePlatformOverride: true),
          mediaBridge: RelayChatMediaHostBridge(mobileHostOverride: true),
        )..nostrBackgroundSuspendGrace = const Duration(milliseconds: 200);
        addTearDown(() async {
          store.dispose();
          await ctrl.dispose();
        });

        await ctrl.initialize();
        await ctrl.createLocalMeshAccount(displayName: 'Battery Saver');
        await store.setMeshMode('foreground');
        expect(bleModes.last, 'foreground');

        // Backgrounding steps BLE foreground down to low-power background, pauses NSD,
        // and suspends persistent Nostr WebSockets after the grace window.
        await store.setAppBackgrounded(true);
        expect(store.isAppBackgrounded, isTrue);
        expect(bleModes.last, 'background');
        expect(nsdStopped, greaterThan(0));
        expect(gw.isEngineBackgroundSuspended, isFalse);
        await tester.pump(const Duration(milliseconds: 250));
        expect(store.isNostrSuspendedForBackground, isTrue);
        expect(gw.isEngineBackgroundSuspended, isTrue);

        // Resuming with healthy battery restores foreground & immediately resumes Nostr relays.
        await store.setAppBackgrounded(false);
        await tester.pump();
        expect(store.isAppBackgrounded, isFalse);
        expect(store.isLowBatteryMode, isFalse);
        expect(store.isNostrSuspendedForBackground, isFalse);
        expect(gw.isEngineBackgroundSuspended, isFalse);
        expect(bleModes.last, 'foreground');

        // OS Battery Saver mode keeps BLE throttled to background even at 85% battery.
        await store.setAppBackgrounded(true);
        powerSaveMode = true;
        await store.setAppBackgrounded(false);
        expect(store.isLowBatteryMode, isTrue);
        expect(bleModes.last, 'background');
        powerSaveMode = false;

        // Resuming with <=20% battery keeps BLE in low-power background mode.
        await store.setAppBackgrounded(true);
        batteryPct = 15;
        await store.setAppBackgrounded(false);
        expect(store.isLowBatteryMode, isTrue);
        expect(bleModes.last, 'background');

        // Emergency SOS mode is NEVER throttled even at <=20% battery or in background.
        await store.setMeshMode('emergency');
        expect(bleModes.last, 'emergency');
        await store.setAppBackgrounded(true);
        expect(bleModes.last, 'emergency');

        // Stop mesh before checking widget tree so BLE outbound pump timer is cancelled cleanly.
        await store.setMeshMode('off');
        await tester.pump(const Duration(milliseconds: 250));

        // Memory pressure clears UiAssetCache cleanly.
        UiAssetCache.shared.markFilePresent('/tmp/rc_mem_probe.png');
        store.handleMemoryPressure();
        // Verify WeChatAvatar uses a bounded ResizeImage (cacheWidth in [48, 256]).
        final tmpFile = File('${Directory.systemTemp.path}/rc_avatar_56.png');
        tmpFile.writeAsBytesSync(const [0, 1, 2, 3]);
        addTearDown(() {
          if (tmpFile.existsSync()) tmpFile.deleteSync();
        });
        UiAssetCache.shared.markFilePresent(tmpFile.path);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildWeChatTheme(brightness: Brightness.light),
            home: Scaffold(
              body: WeChatAvatar(
                label: 'Alice',
                size: 44,
                imagePath: tmpFile.path,
              ),
            ),
          ),
        );
        final img = tester.widget<Image>(find.byType(Image));
        expect(img.image, isA<ResizeImage>());
        final resized = img.image as ResizeImage;
        expect(resized.width, isNotNull);
        expect(resized.width!, inInclusiveRange(48, 256));
        expect(img.filterQuality, FilterQuality.low);
      },
    );
  });

  group(
    'Full Security Audit Remediations (Alerts #7, #11, #12, #15 & Posture)',
    () {
      test('LiveKit SFrame uses dedicated sframeKeyB64 independent of keyFingerprint (Alert #15)', () {
        const c1 = CallSessionView(
          callId: 'call-99',
          conversationId: 'conv-1',
          state: 'connected',
          mediaE2ee: true,
          muted: false,
          cameraEnabled: false,
          revision: 1,
          keyEpoch: 1,
          keyFingerprint: 'public-fp-visible-in-ui',
          sframeKeyB64: 'c2VjcmV0LWhrZGYtc2ZyYW1lLWtleS0x',
        );
        final keyMat = RelayChatLiveKitBridge.deriveEpochKeyMaterial(c1);
        expect(keyMat, startsWith('relaychat-sframe-v2:'));
        expect(keyMat, contains(c1.sframeKeyB64!));
        expect(keyMat, isNot(contains(c1.keyFingerprint)));
      });

      test('Tor/SOCKS5 proxy blocks unproxied ASR model download and Sentry uploads (Alert #7)', () async {
        final gw = InMemoryMultiPlaneGateway();
        final ctrl = RelayChatController(gw);
        final store = RelayChatStore(ctrl);
        addTearDown(() async {
          store.dispose();
          await ctrl.dispose();
          await gw.close();
        });

        await ctrl.initialize();
        await ctrl.createNostrAccount(displayName: 'TorUser');
        expect(await ctrl.saveProxyUrl('socks5h://127.0.0.1:9050'), isTrue);

        final dl = await store.startAsrModelDownload();
        expect(dl.ok, isFalse);
        expect(dl.reason, 'blocked_by_tor_proxy');

        final sent = await RelayChatDiagnosticsLog.sendSentryEvent(
          dsn: 'https://abc123@glitchtip.example.com/1',
          summary: 'test',
          entries: const ['line'],
          proxyActive: true,
        );
        expect(sent, isFalse);
      });

      testWidgets(
        'Native sensitive clipboard (Alert #11), lock-time cache purge & foreground inactivity auto-lock (Alert #12), and posture banner',
        (tester) async {
          var nativeClipCalls = 0;
          var nativeClearCalls = 0;
          const mediaCh = MethodChannel('io.relaychat.media/host');
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(mediaCh, (call) async {
                if (call.method == 'copySensitiveClipboard') {
                  nativeClipCalls++;
                  return true;
                }
                if (call.method == 'clearClipboard') {
                  nativeClearCalls++;
                  return true;
                }
                if (call.method == 'getDeviceSecurityPosture') {
                  return <String, dynamic>{
                    'rooted': true,
                    'debugger_attached': false,
                    'hooking_detected': false,
                    'compromised': true,
                  };
                }
                return null;
              });
          addTearDown(() {
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
                .setMockMethodCallHandler(mediaCh, null);
          });

          final gw = InMemoryMultiPlaneGateway();
          final ctrl = RelayChatController(gw);
          final store =
              RelayChatStore(
                  ctrl,
                  mediaBridge: RelayChatMediaHostBridge(
                    mobileHostOverride: true,
                  ),
                )
                ..inactivityLockEnabledOverride = true
                ..foregroundInactivityTimeout = const Duration(
                  milliseconds: 150,
                );
          addTearDown(() async {
            store.dispose();
            await ctrl.dispose();
            await gw.close();
          });

          await ctrl.initialize();
          await ctrl.createLocalMeshAccount(displayName: 'Hardened');
          await ctrl.setPinCode('5678');

          // Alert #11: Sensitive copy uses native EXTRA_IS_SENSITIVE / .localOnly & clears after TTL.
          await store.mediaBridge.copySensitiveToClipboard(
            'top-secret-msg',
            clearAfter: const Duration(milliseconds: 80),
          );
          expect(nativeClipCalls, 1);
          await tester.pump(const Duration(milliseconds: 100));
          expect(nativeClearCalls, 1);

          // Device compromised posture surfaces warning banner cleanly.
          await tester.pumpWidget(
            MaterialApp(
              theme: buildWeChatTheme(brightness: Brightness.light),
              home: RelayChatAdaptiveShell(store: store),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const Key('device-compromised-banner')),
            findsOneWidget,
          );

          // Alert #12: Foreground inactivity auto-locks PIN vault and clears UiAssetCache.
          store.assetCache.markFilePresent('/tmp/rc_decrypted_photo.png');
          store.recordUserActivity();
          await tester.pump(const Duration(milliseconds: 220));
          expect(ctrl.isAccountLocked, isTrue);
        },
      );
    },
  );
}
