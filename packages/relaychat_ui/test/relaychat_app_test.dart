import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_ui/relaychat_app.dart';
import 'package:relaychat_ui/src/chats_view.dart';
import 'package:relaychat_ui/src/offline_gpx.dart';

void main() {
  test(
    'GPX import handles namespace, waypoint labels and invalid coordinates',
    () {
      final source = OfflineGpx.waypoint(
        const OfflineLocationCard(
          latitude: -1,
          longitude: 2,
          label: 'A & B <camp>',
        ),
      );
      expect(OfflineGpx.parse(source).single.label, 'A & B <camp>');
      final track = OfflineGpx.parse(
        '<gpx><trk><trkseg><trkpt lat="1" lon="2"/></trkseg></trk></gpx>',
      );
      expect(track.single.longitude, 2);
      expect(
        () => OfflineGpx.parse('<gpx><wpt lat="NaN" lon="0"/></gpx>'),
        throwsFormatException,
      );
      expect(
        () => OfflineGpx.parse('<!DOCTYPE gpx><gpx/>'),
        throwsFormatException,
      );
    },
  );
  testWidgets('Mesh PTT only sends during a press and always respects mute', (
    tester,
  ) async {
    final gw = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gw);
    final store = RelayChatStore(
      ctrl,
      mediaBridge: RelayChatMediaHostBridge(mobileHostOverride: true),
    );
    addTearDown(() async {
      store.dispose();
      await ctrl.dispose();
      await gw.close();
    });
    await ctrl.initialize();
    await ctrl.createNostrAccount(displayName: 'PTT');
    final chat = await ctrl.createConversation(
      plane: 'relaymesh',
      cryptoSuite: 'noise',
      kind: 'direct',
      invitees: ['f' * 64],
    );
    final call = await ctrl.startCall(
      conversationId: chat!.conversationId,
      video: false,
    );
    store.setWalkieTalkieEnabled(true);
    const channel = MethodChannel('io.relaychat.media/host');
    Future<void> frame() async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(
          MethodCall('callAudioCaptured', {
            'call_id': call!.callId,
            'frame_b64': 'AAAA',
          }),
        ),
        (_) {},
      );
      await tester.pump();
    }

    await frame();
    expect(store.callSframeTxCount, 0);
    store.holdMeshPtt(true);
    await frame();
    expect(store.callSframeTxCount, 1);
    store.holdMeshPtt(false);
    await frame();
    expect(store.callSframeTxCount, 1);
    await ctrl.setCallMuteExplicit(call!.callId, true);
    store.holdMeshPtt(true);
    await frame();
    expect(store.callSframeTxCount, 1);
  });

  testWidgets(
    'Full U01-U15 multi-plane user journey across Chats, Nearby Mesh, Contacts, and Settings',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      // 1. Onboarding (U01-U03): Create unified Nostr + RelayMesh account
      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Alice Sovereign',
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Alice Sovereign'), findsWidgets);

      // 2. Chats (U04-U09): Create group chat, send message, inspect group info, start/end call
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('发起群聊').last);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Core Protocol Group',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'b' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      expect(find.text('Core Protocol Group'), findsWidgets);

      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Hello from OpenMLS Epoch 0!',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();

      expect(find.text('Hello from OpenMLS Epoch 0!'), findsWidgets);

      // Open WeChat Group Info dialog
      await tester.tap(find.byKey(const Key('mls-inspector-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('群聊信息'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Start and hangup audio call
      await tester.tap(find.byKey(const Key('start-audio-call-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('通话进行中'), findsOneWidget);
      await tester.tap(find.text('挂断'));
      await tester.pumpAndSettle();

      // 3. Discover / Nearby (U10-U11): Enable nearby chat switch, generate QR card, expand advanced & open BitChat channel
      await tester.tap(find.text('发现'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('mesh-quick-toggle-switch')));
      await tester.pumpAndSettle();
      expect(find.textContaining('已开启'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.tap(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mesh-identity-qr-matrix')), findsOneWidget);

      final nearbyScrollable = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('discover-advanced-toggle')),
        200,
        scrollable: nearbyScrollable,
      );
      await tester.ensureVisible(
        find.byKey(const Key('discover-advanced-toggle')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('discover-advanced-toggle')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('open-bitchat-compat-channel')),
        200,
        scrollable: nearbyScrollable,
      );
      await tester.ensureVisible(
        find.byKey(const Key('open-bitchat-compat-channel')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-bitchat-compat-channel')));
      await tester.pumpAndSettle();
      expect(find.text('极简蓝牙广播'), findsWidgets);

      // 4. Contacts (U12): Add friend
      await tester.tap(find.text('通讯录'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-add-contact-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('contact-external-id')),
        'c' * 64,
      );
      await tester.enterText(
        find.byKey(const Key('contact-alias')),
        'Bob Peer',
      );
      await tester.tap(find.byKey(const Key('contact-save-btn')));
      await tester.pumpAndSettle();
      expect(find.text('Bob Peer'), findsOneWidget);

      // 5. Me / Settings (U13-U15): Generate backup & logout
      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('me-backup-cell')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('settings-backup-passphrase')),
        'correct-horse-battery-staple',
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-backup-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-export-backup-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('copy-backup-bundle-btn')), findsOneWidget);
      expect(find.byKey(const Key('copy-ncryptsec-btn')), findsOneWidget);

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-logout-btn')),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-logout-btn')));
      await tester.pumpAndSettle();

      expect(find.textContaining('欢迎使用微联'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v2 UI journey: Voice notes, BitChat UTF-8 byte guard & public consent, QR CustomPaint, quarantine resolution, incoming call banner, PIN lock screen, and MLS device pairing',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 960));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      // Create Nostr + Mesh account
      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Bob V2',
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 1. Create NIP-17 DM, record & send encrypted voice note, verify waveform & delete
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Encrypted Peer',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'a' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('record-voice-note-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('voice-waveform-att-vn-1')), findsOneWidget);

      await tester.tap(find.byKey(const Key('delete-attachment-att-vn-1')));
      await tester.pumpAndSettle();
      expect(find.textContaining('远端密文附件已销毁'), findsWidgets);

      // 2. Discover / Nearby: Courier switch, ISO 18004 QR matrix CustomPaint, and BitChat public consent + byte counter
      await tester.tap(find.text('发现'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(
        find.byKey(const Key('discover-advanced-toggle')),
      );
      await tester.tap(find.byKey(const Key('discover-advanced-toggle')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('mesh-courier-switch')));
      await tester.tap(find.byKey(const Key('mesh-courier-switch')));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.tap(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mesh-identity-qr-matrix')), findsOneWidget);
      expect(find.byKey(const Key('rendered-qr-custom-paint')), findsWidgets);

      final nearbyScrollable = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('open-bitchat-compat-channel')),
        200,
        scrollable: nearbyScrollable,
      );
      await tester.ensureVisible(
        find.byKey(const Key('open-bitchat-compat-channel')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-bitchat-compat-channel')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Hello BitChat binary!',
      );
      await tester.pump();
      expect(find.byKey(const Key('bitchat-byte-counter')), findsOneWidget);

      // First send in public broadcast channel triggers consent dialog
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('public-broadcast-consent-dialog')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('confirm-public-broadcast-btn')));
      await tester.pumpAndSettle();
      expect(find.text('Hello BitChat binary!'), findsWidgets);

      // 3. Contacts: Account verification & save
      await tester.tap(find.text('通讯录'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('toggle-account-lookup-cell')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('nip05-input')),
        'satoshi@relaychat.io',
      );
      await tester.tap(find.byKey(const Key('nip05-verify-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('nip05-add-verified-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('nip05-add-verified-btn')));
      await tester.pumpAndSettle();
      expect(find.text('satoshi@relaychat.io'), findsWidgets);

      // 4. Incoming Call Ringing Banner
      final acct = (await gateway.listAccounts()).first;
      gateway.emitTestEvent(
        BridgeEvent(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          sequence: 77,
          type: 'callInviteReceived',
          payload: {
            'call_id': 'call-ring-1',
            'conversation_id': 'conv-1',
            'sender_pubkey': 'b' * 64,
            'video': true,
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('incoming-call-banner')), findsOneWidget);
      await tester.tap(find.byKey(const Key('decline-incoming-call-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('incoming-call-banner')), findsNothing);

      // 5. Me / Settings: Device Pairing QR + PIN App Lock -> Unlock
      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('me-devices-cell')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('device-pairing-qr-matrix')), findsOneWidget);

      await tester.tap(find.byKey(const Key('me-security-cell')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('settings-pin-input')));
      await tester.enterText(
        find.byKey(const Key('settings-pin-input')),
        '2468',
      );
      await tester.ensureVisible(find.byKey(const Key('settings-set-pin-btn')));
      await tester.tap(find.byKey(const Key('settings-set-pin-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('appbar-lock-vault-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('请输入锁屏密码'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('pin-unlock-input')), '2468');
      await tester.tap(find.byKey(const Key('pin-unlock-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Bob V2'), findsWidgets);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Pass 9: 360x800 narrow mobile viewport renders zero overflow across all 4 tabs, search jump, archive/delete, MLS self_update/leave, blocked filter, and local device revoke',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      // Onboarding at 360x800
      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Mobile Sovereign',
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // Create group chat on 360x800 mobile screen
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('发起群聊').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Mobile MLS Squad',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'd' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      // Send text + voice note at 360x800 (WeChat mobile hides Send until text is entered)
      expect(find.byKey(const Key('toggle-plus-panel-btn')), findsOneWidget);
      expect(find.byKey(const Key('composer-send-btn')), findsNothing);
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Quantum needle in haystack',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('record-voice-note-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('voice-duration-att-vn-2')), findsOneWidget);
      expect(find.text('1.8s'), findsOneWidget);

      // Open Group Info -> expand security fold -> trigger self_update ratchet -> close
      await tester.tap(find.byKey(const Key('mls-inspector-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('group-advanced-security-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mls-self-update-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Epoch #2'), findsWidgets);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Navigate back to mobile inbox -> test global search -> jump back to conversation
      await tester.tap(find.byKey(const Key('conv-back-btn')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('global-message-search')),
        'Quantum needle',
      );
      await tester.pumpAndSettle();
      expect(find.text('Quantum needle in haystack'), findsOneWidget);
      await tester.tap(find.text('Quantum needle in haystack'));
      await tester.pumpAndSettle();

      // Fold/archive conversation from header menu -> show folded -> delete
      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-archive-item')));
      await tester.pumpAndSettle();

      expect(find.textContaining('Mobile MLS Squad'), findsNothing);

      await tester.ensureVisible(find.byKey(const Key('toggle-archived-chip')));
      await tester.tap(find.byKey(const Key('toggle-archived-chip')));
      await tester.pumpAndSettle();
      expect(find.text('[已折叠] Mobile MLS Squad'), findsOneWidget);

      await tester.tap(find.text('[已折叠] Mobile MLS Squad'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-delete-item')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Mobile MLS Squad'), findsNothing);

      // Discover tab at 360x800 (enable quick switch + generate QR)
      await tester.tap(find.text('发现'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mesh-quick-toggle-switch')));
      await tester.pumpAndSettle();
      final nearbyListScrollable = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('generate-mesh-qr-btn')),
        220,
        scrollable: nearbyListScrollable,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('mesh-identity-qr-matrix')),
        180,
        scrollable: nearbyListScrollable,
      );
      expect(find.byKey(const Key('mesh-identity-qr-matrix')), findsOneWidget);

      // Contacts tab at 360x800
      await tester.tap(find.text('通讯录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('黑名单'), findsOneWidget);

      // Me tab at 360x800: pair local device & sign it out cleanly
      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-devices-cell')));
      await tester.pumpAndSettle();
      final sync = find.byKey(const Key('personal-sync-toggle'));
      await tester.scrollUntilVisible(
        sync,
        160,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await Scrollable.ensureVisible(tester.element(sync), alignment: 0.25);
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-export-device-pair-btn')),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.tap(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-pair-token-input')),
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(
        find.byKey(const Key('settings-pair-token-input')),
        '{"schema":"relaychat.device.pair.v2"}',
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-accept-device-pair-btn')),
      );
      await tester.tap(
        find.byKey(const Key('settings-accept-device-pair-btn')),
      );
      await tester.pumpAndSettle();

      final revokeFinder = find.text('退出该设备');
      await tester.scrollUntilVisible(
        revokeFinder,
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(revokeFinder);
      await tester.tap(revokeFinder);
      await tester.pumpAndSettle();
      expect(find.text('已退出'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v4 UI: NIP-28 channel join, reply quote preview, and outbox retry + live read receipt',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Sovereign V4',
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 1. Join existing public channel by 64-hex channel ID via dialog
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('公共频道').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('new-conv-invitees')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Global Relay Room',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'e' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();
      expect(find.text('Global Relay Room'), findsWidgets);

      // 2. Create DM, queue offline message, flush via red ! retry icon, reply with quote, and verify live 已读
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Peer V4',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'f' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      final peerConv = (await gateway.listConversations(
        accountId: (await gateway.listAccounts()).first.accountId,
        sessionGeneration:
            (await gateway.listAccounts()).first.sessionGeneration,
      )).firstWhere((c) => c.title == 'Peer V4');

      gateway.simulateOfflineQueue = true;
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'First root message',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('inbox-flush-outbox-btn')), findsOneWidget);
      expect(find.byKey(const Key('retry-outbox-msg-1')), findsOneWidget);

      gateway.simulateOfflineQueue = false;
      await tester.tap(find.byKey(const Key('retry-outbox-msg-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('inbox-flush-outbox-btn')), findsNothing);
      expect(find.byKey(const Key('retry-outbox-msg-1')), findsNothing);

      // Reply to root message and verify WeChat quoted preview renders below bubble
      await tester.tap(find.byKey(const Key('msg-menu-msg-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('引用').last);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Threaded child reply',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('reply-quote-msg-2')), findsOneWidget);
      expect(find.textContaining('我：First root message'), findsOneWidget);

      // Live peer read receipt updates WeChat bubble caption to 已读
      final acct = (await gateway.listAccounts()).first;
      gateway.simulatePeerReadReceipt(
        accountId: acct.accountId,
        conversationId: peerConv.conversationId,
        messageId: 'msg-1',
      );
      await tester.pumpAndSettle();
      expect(find.text('已读'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  test('v4 Host Bridges: BLE RSSI + non-reentrant GATT pump, Biometric savePin, and CallKit answer/mute/end EventChannel', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final bleCalls = <MethodCall>[];
    final bioCalls = <MethodCall>[];
    final callkitCalls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    MockStreamHandlerEventSink? bleEventSink;
    MockStreamHandlerEventSink? callkitEventSink;

    messenger.setMockMethodCallHandler(
      const MethodChannel('io.relaychat.mesh/ble'),
      (call) async {
        bleCalls.add(call);
        if (call.method == 'getStatus') {
          return <String, dynamic>{'enabled': true, 'mode': 'foreground'};
        }
        return null;
      },
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('io.relaychat.security/biometrics'),
      (call) async {
        bioCalls.add(call);
        if (call.method == 'savePin') return true;
        if (call.method == 'unlockPin') return '1357';
        if (call.method == 'clearPin') return true;
        if (call.method == 'setScreenPrivacy') return true;
        return null;
      },
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('io.relaychat.rtc/callkit'),
      (call) async {
        callkitCalls.add(call);
        return null;
      },
    );
    messenger.setMockStreamHandler(
      const EventChannel('io.relaychat.mesh/ble_frames'),
      MockStreamHandler.inline(
        onListen: (args, events) {
          bleEventSink = events;
        },
      ),
    );
    messenger.setMockStreamHandler(
      const EventChannel('io.relaychat.rtc/callkit_events'),
      MockStreamHandler.inline(
        onListen: (args, events) {
          callkitEventSink = events;
        },
      ),
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.mesh/ble'),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.security/biometrics'),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.rtc/callkit'),
        null,
      );
      messenger.setMockStreamHandler(
        const EventChannel('io.relaychat.mesh/ble_frames'),
        null,
      );
      messenger.setMockStreamHandler(
        const EventChannel('io.relaychat.rtc/callkit_events'),
        null,
      );
    });

    final hostGw = InMemoryMultiPlaneGateway();
    final hostCtrl = RelayChatController(hostGw);
    await hostCtrl.initialize();
    await hostCtrl.createNostrAccount(displayName: 'HostBridgeUser');
    final hostConv = await hostCtrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Caller',
      invitees: ['9' * 64],
    );
    final hostStore = RelayChatStore(
      hostCtrl,
      bleBridge: RelayMeshBleHostBridge(hostCtrl, mobilePlatformOverride: true),
      mediaBridge: RelayChatMediaHostBridge(mobileHostOverride: true),
    );

    await hostStore.setMeshMode('foreground');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    bleEventSink?.success(<String, dynamic>{
      'source_tag': 'AA:BB:CC:DD:EE:FF',
      'frame_b64': 'UkNNMQ==',
      'rssi': -58,
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(bleCalls.any((c) => c.method == 'startMesh'), isTrue);
    expect(hostStore.bleBridge.peerRssi['AA:BB:CC:DD:EE:FF'], -58);
    final radioStatus = await hostStore.bleBridge.getBleRadioStatus();
    expect(radioStatus?['enabled'], isTrue);

    final savedBio = await hostStore.mediaBridge.saveBiometricPin(
      accountId: hostCtrl.activeAccount!.accountId,
      pin: '1357',
    );
    expect(savedBio, isTrue);
    expect(bioCalls.any((c) => c.method == 'savePin'), isTrue);

    final privacyOk = await hostStore.mediaBridge.setScreenPrivacy(
      enabled: true,
    );
    expect(privacyOk, isTrue);
    expect(bioCalls.any((c) => c.method == 'setScreenPrivacy'), isTrue);

    final clearedBio = await hostStore.mediaBridge.clearBiometricPin(
      accountId: hostCtrl.activeAccount!.accountId,
    );
    expect(clearedBio, isTrue);
    expect(bioCalls.any((c) => c.method == 'clearPin'), isTrue);

    // Emit incoming call -> verify CallKit reportIncomingCall -> emit OS CallKit 'answer', 'mute', 'end'
    hostGw.emitTestEvent(
      BridgeEvent(
        accountId: hostCtrl.activeAccount!.accountId,
        sessionGeneration: hostCtrl.activeAccount!.sessionGeneration,
        sequence: 120,
        type: 'callInviteReceived',
        payload: {
          'call_id': 'call-os-1',
          'conversation_id': hostConv!.conversationId,
          'sender_pubkey': '9' * 64,
          'video': false,
          'invitation_capability': 'cap-os-1',
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(callkitCalls.any((c) => c.method == 'reportIncomingCall'), isTrue);

    callkitEventSink?.success(<String, dynamic>{
      'action': 'answer',
      'call_id': 'call-os-1',
    });
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(hostCtrl.activeCall?.callId, 'call-os-1');
    expect(hostCtrl.incomingCall, isNull);

    callkitEventSink?.success(<String, dynamic>{
      'action': 'mute',
      'call_id': 'call-os-1',
      'muted': true,
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(hostCtrl.activeCall?.muted, isTrue);

    callkitEventSink?.success(<String, dynamic>{
      'action': 'end',
      'call_id': 'call-os-1',
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(hostCtrl.activeCall, isNull);

    await hostStore.bleBridge.stop();
    hostStore.dispose();
    await hostCtrl.dispose();
    await hostGw.close();
  });

  testWidgets(
    'v5 UI: pin/mute conversation badges, honest delivery status, controlled cross-plane share guard, call member rekey, identity binding revocation, and background PIN auto-lock',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Sovereign V5',
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 1. Create NIP-17 DM and RelayMesh DM
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Nostr Peer V5',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'a' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('附近面对面私聊').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Mesh Peer V5',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'b' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      // 2. Select Nostr Peer V5, pin & mute it via header menu, verify icons
      await tester.tap(find.text('Nostr Peer V5').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-pin-item')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-mute-item')));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.push_pin), findsOneWidget);
      expect(find.byIcon(Icons.notifications_off_outlined), findsWidgets);

      // 3. Send message -> verify clean WeChat delivery (no retry icon) -> controlled cross-plane forward
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Confidential cross-plane note',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('retry-outbox-msg-1')), findsNothing);

      await tester.tap(find.byKey(const Key('msg-menu-msg-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('msg-share-msg-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('cross-plane-share-dialog')), findsOneWidget);

      // Confirm button disabled until audience checkbox ticked
      final confirmBtnBefore = tester.widget<FilledButton>(
        find.byKey(const Key('confirm-cross-plane-share-btn')),
      );
      expect(confirmBtnBefore.onPressed, isNull);

      await tester.tap(
        find.byKey(const Key('share-audience-confirm-checkbox')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-cross-plane-share-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Mesh Peer V5').first);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Confidential cross-plane note'),
        findsWidgets,
      );

      // 4. Start encrypted audio call -> manage participants & rotate key epoch
      await tester.tap(find.byKey(const Key('start-audio-call-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('call-manage-members-chip')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('call-add-member-input')),
        'c' * 64,
      );
      await tester.tap(find.byKey(const Key('call-add-member-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('轮次 #2'), findsWidgets);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // 5. Discover tab: verify QR binding renders in verified friends list and can be revoked
      await tester.tap(find.text('发现'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.tap(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.pumpAndSettle();

      final acct = (await gateway.listAccounts()).first;
      final peerQr = await gateway.generateMeshQr(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        includeNostrBinding: true,
      );
      final nearbyScrollable = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('verify-mesh-qr-input')),
        180,
        scrollable: nearbyScrollable,
      );
      await tester.ensureVisible(find.byKey(const Key('verify-mesh-qr-input')));
      await tester.enterText(
        find.byKey(const Key('verify-mesh-qr-input')),
        peerQr,
      );
      await tester.tap(find.byKey(const Key('verify-mesh-qr-btn')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.textContaining('已当面互认的好友'),
        150,
        scrollable: nearbyScrollable,
      );
      expect(find.textContaining('已当面互认的好友'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('解除互认'),
        150,
        scrollable: nearbyScrollable,
      );
      await tester.ensureVisible(find.text('解除互认'));
      await tester.tap(find.text('解除互认'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已当面互认的好友'), findsNothing);

      // 6. Me / Settings: enable PIN -> simulate OS AppLifecycleState.paused -> verify automatic lock!
      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-security-cell')));
      await tester.pumpAndSettle();
      final settingsScrollable = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-pin-input')),
        180,
        scrollable: settingsScrollable,
      );
      await tester.ensureVisible(find.byKey(const Key('settings-pin-input')));
      await tester.enterText(
        find.byKey(const Key('settings-pin-input')),
        '9753',
      );
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-set-pin-btn')),
        120,
        scrollable: settingsScrollable,
      );
      await tester.ensureVisible(find.byKey(const Key('settings-set-pin-btn')));
      await tester.tap(find.byKey(const Key('settings-set-pin-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('appbar-lock-vault-btn')), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(find.textContaining('请输入锁屏密码'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v6 UI: active-call cross-conversation jump, failed-send draft retention, QR semantics, and destructive wipe confirmation guard',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Sovereign V6',
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 1. Create two conversations, start call in Conv 1, switch to Conv 2, jump back via active-call bar
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Call Room Alpha',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        '1' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('start-audio-call-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Other Chat Beta',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        '2' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('jump-to-active-call-conv-btn')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('jump-to-active-call-conv-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('jump-to-active-call-conv-btn')),
        findsNothing,
      );

      // 2. Block peer of Call Room Alpha and verify failed send preserves user's composer draft!
      final acct = (await gateway.listAccounts()).first;
      await gateway.upsertPeer(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        plane: 'nostr',
        externalId: '1' * 64,
        name: 'BlockedPeer',
      );
      final peers = await gateway.listPeers(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      final targetPeer = peers.firstWhere((p) => p.externalId == '1' * 64);
      await gateway.setPeerTrust(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        peerId: targetPeer.peerId,
        trust: 'blocked',
      );

      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Unsent precious draft',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      final composerField = tester.widget<TextField>(
        find.byKey(const Key('composer-input')),
      );
      expect(composerField.controller?.text, 'Unsent precious draft');

      // 3. Me / Settings: QR semantics + destructive wipe confirmation dialog (Cancel keeps account, Confirm wipes)
      if (find.text('知道了').evaluate().isNotEmpty) {
        await tester.tap(find.text('知道了'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-devices-cell')));
      await tester.pumpAndSettle();
      final settingsScrollable = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-export-device-pair-btn')),
        220,
        scrollable: settingsScrollable,
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel(RegExp(r'安全核验二维码')), findsOneWidget);

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-wipe-btn')),
        250,
        scrollable: settingsScrollable,
      );
      await tester.ensureVisible(find.byKey(const Key('settings-wipe-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-wipe-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('confirm-wipe-account-dialog')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('cancel-wipe-account-btn')));
      await tester.pumpAndSettle();
      expect(await gateway.listAccounts(), isNotEmpty);
      expect(find.byKey(const Key('settings-wipe-btn')), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('settings-wipe-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-wipe-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-wipe-account-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('欢迎使用微联'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  test('v7 Host Bridges: no-backup getVaultDir, sensitive clipboard auto-scrub, call_id-scoped CallKit dismiss, stale action guard, and lock stopAudio', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final mediaCalls = <MethodCall>[];
    final callkitCalls = <MethodCall>[];
    var mockClipboard = '';
    MockStreamHandlerEventSink? callkitEventSink;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    messenger.setMockMethodCallHandler(
      const MethodChannel('io.relaychat.media/host'),
      (call) async {
        mediaCalls.add(call);
        if (call.method == 'getVaultDir') {
          return '/data/user/0/io.relaychat.app/no_backup/relaychat';
        }
        return null;
      },
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('io.relaychat.rtc/callkit'),
      (call) async {
        callkitCalls.add(call);
        return null;
      },
    );
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<dynamic, dynamic>?;
        mockClipboard = (args?['text'] ?? '').toString();
        return null;
      }
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': mockClipboard};
      }
      return null;
    });
    messenger.setMockStreamHandler(
      const EventChannel('io.relaychat.rtc/callkit_events'),
      MockStreamHandler.inline(
        onListen: (args, events) {
          callkitEventSink = events;
        },
      ),
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.media/host'),
        null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.rtc/callkit'),
        null,
      );
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      messenger.setMockStreamHandler(
        const EventChannel('io.relaychat.rtc/callkit_events'),
        null,
      );
    });

    final hostGw = InMemoryMultiPlaneGateway();
    final hostCtrl = RelayChatController(hostGw);
    await hostCtrl.initialize();
    await hostCtrl.createNostrAccount(displayName: 'V7HostUser');
    final hostConv = await hostCtrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'CallerV7',
      invitees: ['7' * 64],
    );
    final mediaBridge = RelayChatMediaHostBridge(mobileHostOverride: true);
    expect(
      await mediaBridge.getVaultDirectory(),
      '/data/user/0/io.relaychat.app/no_backup/relaychat',
    );
    await mediaBridge.copySensitiveToClipboard(
      'RCHATBK1:top-secret-bundle',
      clearAfter: const Duration(milliseconds: 40),
    );
    expect(mockClipboard, 'RCHATBK1:top-secret-bundle');
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(mockClipboard, isEmpty);

    final hostStore = RelayChatStore(hostCtrl, mediaBridge: mediaBridge);
    hostGw.emitTestEvent(
      BridgeEvent(
        accountId: hostCtrl.activeAccount!.accountId,
        sessionGeneration: hostCtrl.activeAccount!.sessionGeneration,
        sequence: 701,
        type: 'callInviteReceived',
        payload: {
          'call_id': 'call-v7-live',
          'conversation_id': hostConv!.conversationId,
          'sender_pubkey': '7' * 64,
          'video': false,
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Stale CallKit 'reject' for an older call_id must NOT reject 'call-v7-live'
    callkitEventSink?.success(<String, dynamic>{
      'action': 'reject',
      'call_id': 'stale-old-call',
    });
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(hostCtrl.incomingCall?.callId, 'call-v7-live');

    // Multi-device callDismissed ('answered_elsewhere') triggers dismissIncomingCall with {'call_id': 'call-v7-live'}
    hostGw.emitTestEvent(
      BridgeEvent(
        accountId: hostCtrl.activeAccount!.accountId,
        sessionGeneration: hostCtrl.activeAccount!.sessionGeneration,
        sequence: 702,
        type: 'callDismissed',
        payload: const {
          'call_id': 'call-v7-live',
          'reason': 'answered_elsewhere',
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final dismissCall = callkitCalls.lastWhere(
      (c) => c.method == 'dismissIncomingCall',
    );
    expect(
      (dismissCall.arguments as Map<dynamic, dynamic>?)?['call_id'],
      'call-v7-live',
    );

    // Locking account automatically invokes stopAudio on host media plugin
    await hostCtrl.setPinCode('4321');
    mediaCalls.clear();
    await hostCtrl.lockCurrentAccount();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(mediaCalls.any((c) => c.method == 'stopAudio'), isTrue);

    hostStore.dispose();
    await hostCtrl.dispose();
    await hostGw.close();
  });

  testWidgets(
    'v7 UI: edit-draft isolation on conversation switch and backup passphrase field auto-clear',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final uiGw = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: uiGw));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Sovereign V7',
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('new-conv-title')), 'Room 1');
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        '1' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Original Room 1 text',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('new-conv-title')), 'Room 2');
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        '2' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      // Switch to Room 1, start editing message, then switch to Room 2 -> composer must clear Room 1's edit body!
      await tester.tap(find.text('Room 1').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('msg-menu-msg-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新编辑').last);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('composer-input')))
            .controller
            ?.text,
        'Original Room 1 text',
      );

      await tester.tap(find.text('Room 2').first);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const Key('composer-input')))
            .controller
            ?.text,
        isEmpty,
      );

      // Me / Settings: exporting backup clears passphrase TextEditingController immediately
      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-backup-cell')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-backup-passphrase')),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(
        find.byKey(const Key('settings-backup-passphrase')),
        'ultra-secret-passphrase',
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-backup-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-export-backup-btn')));
      await tester.pumpAndSettle();

      expect(
        tester
            .widget<TextField>(
              find.byKey(const Key('settings-backup-passphrase')),
            )
            .controller
            ?.text,
        isEmpty,
      );
      expect(find.byKey(const Key('copy-backup-bundle-btn')), findsOneWidget);
      expect(find.byKey(const Key('copy-ncryptsec-btn')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v8 Cohort 10: boot failure recovery, PIN lock progressive cooldown, zero-duration PCM safety, onboarding secret scrubbing, and tiny QR layout resilience',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // 1. Zero-duration captureVoiceNotePcm clamps cleanly without NaN.round() UnsupportedError
      final bridge = RelayChatMediaHostBridge(mobileHostOverride: false);
      final captured = await bridge.captureVoiceNotePcm(durationMs: 0);
      expect(captured.durationMs, 100);
      expect(captured.pcmBase64, isNotEmpty);

      // 2. Tiny QrCodeView constraint (size < 48, quietZoneModules: 0) renders safely without negative Size crash
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: QrCodeView(
                data: 'npub1v8tinyqrlayoutcheck',
                size: 20,
                quietZoneModules: 0,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('rendered-qr-custom-paint')), findsOneWidget);

      // 3. Boot failure disposes partial state cleanly and recovers when user taps boot-retry-btn
      final flakyGw = _FlakyFirstInitGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: flakyGw));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('boot-retry-btn')), findsOneWidget);

      await tester.tap(find.byKey(const Key('boot-retry-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('onboarding-submit-button')), findsOneWidget);

      // 4. Onboarding existing-account login clears sensitive secret input controller on mode switch / submit
      await tester.tap(
        find.byKey(const Key('onboarding-toggle-login-methods')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('已有账号登录'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('onboarding-secret-input')),
        '5' * 64,
      );
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();
      expect(find.text('消息'), findsOneWidget);

      // 5. PIN Lock Screen enforces progressive cooldown after 3 consecutive wrong PIN attempts
      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-security-cell')));
      await tester.pumpAndSettle();
      final settingsScroll = find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-pin-input')),
        180,
        scrollable: settingsScroll,
      );
      await tester.enterText(
        find.byKey(const Key('settings-pin-input')),
        '8642',
      );
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-set-pin-btn')),
        120,
        scrollable: settingsScroll,
      );
      await tester.tap(find.byKey(const Key('settings-set-pin-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('appbar-lock-vault-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('请输入锁屏密码'), findsOneWidget);

      for (var attempt = 1; attempt <= 3; attempt++) {
        await tester.enterText(
          find.byKey(const Key('pin-unlock-input')),
          '000$attempt',
        );
        await tester.tap(find.byKey(const Key('pin-unlock-btn')));
        await tester.pump();
      }
      expect(find.byKey(const Key('pin-cooldown-banner')), findsOneWidget);

      // Advance clock past 2s monotonic cooldown -> unlock succeeds with right PIN
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      await tester.enterText(find.byKey(const Key('pin-unlock-input')), '8642');
      await tester.tap(find.byKey(const Key('pin-unlock-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pin-unlock-input')), findsNothing);
      expect(find.text('我'), findsWidgets);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v9 Cohort 10: native CallKit/ConnectionService event["event"] key parity, PIN-locked CallKit answer guard, biometric failure cooldown + stale PIN purge, and oversized QrCodeView fallback',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      // 1. Oversized (>3500 chars) QrCodeView falls back cleanly without allocating massive RS blocks
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(child: QrCodeView(data: 'Q' * 4000, size: 180)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('载荷超过单张 QR 容量'), findsOneWidget);

      // 2. Native CallKit / Android Telecom emits {"event": "answer"|"end"} (not just "action")
      MockStreamHandlerEventSink? callkitSink;
      var clearedBioCount = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.media/host'),
        (call) async => null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.rtc/callkit'),
        (call) async => null,
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.security/biometrics'),
        (call) async {
          if (call.method == 'unlockPin') return 'wrong-stale-pin';
          if (call.method == 'clearPin') {
            clearedBioCount += 1;
            return true;
          }
          return true;
        },
      );
      messenger.setMockStreamHandler(
        const EventChannel('io.relaychat.rtc/callkit_events'),
        MockStreamHandler.inline(
          onListen: (args, events) {
            callkitSink = events;
          },
          onCancel: (args) {},
        ),
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(
          const MethodChannel('io.relaychat.media/host'),
          null,
        );
        messenger.setMockMethodCallHandler(
          const MethodChannel('io.relaychat.rtc/callkit'),
          null,
        );
        messenger.setMockMethodCallHandler(
          const MethodChannel('io.relaychat.security/biometrics'),
          null,
        );
        messenger.setMockStreamHandler(
          const EventChannel('io.relaychat.rtc/callkit_events'),
          null,
        );
      });

      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'V9User');
      final conv = await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'V9Caller',
        invitees: ['8' * 64],
      );
      final mediaBridge = RelayChatMediaHostBridge(mobileHostOverride: true);
      final store = RelayChatStore(ctrl, mediaBridge: mediaBridge);

      gw.emitTestEvent(
        BridgeEvent(
          accountId: ctrl.activeAccount!.accountId,
          sessionGeneration: ctrl.activeAccount!.sessionGeneration,
          sequence: 910,
          type: 'callInviteReceived',
          payload: {
            'call_id': 'call-v9-native-event',
            'conversation_id': conv!.conversationId,
            'sender_pubkey': '8' * 64,
            'video': false,
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 30));

      // Native Android ConnectionService & iOS CallKit emit key 'event': 'answer'
      callkitSink?.success(<String, dynamic>{
        'event': 'answer',
        'call_id': 'call-v9-native-event',
      });
      await tester.pump(const Duration(milliseconds: 40));
      expect(ctrl.activeCall?.callId, 'call-v9-native-event');

      callkitSink?.success(<String, dynamic>{
        'event': 'end',
        'call_id': 'call-v9-native-event',
      });
      await tester.pump(const Duration(milliseconds: 40));
      expect(ctrl.activeCall, isNull);

      // 3. Biometric stale PIN rejection purges Keychain/Keystore entry and triggers LockScreen cooldown after 3 failures
      await ctrl.setPinCode('9753');
      await ctrl.lockCurrentAccount();
      await tester.pumpWidget(
        MaterialApp(
          home: RelayChatLockScreen(store: store, onAddAnotherAccount: () {}),
        ),
      );
      await tester.pumpAndSettle();

      for (var i = 0; i < 3; i++) {
        await tester.tap(find.byIcon(Icons.fingerprint));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(clearedBioCount, 3);
      expect(find.byKey(const Key('pin-cooldown-banner')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      store.dispose();
      unawaited(ctrl.dispose());
      unawaited(gw.close());
      await tester.pump();
    },
  );

  testWidgets(
    'WeChat consumer UX: default screens hide protocol/cryptographic jargon across Onboarding, Chats, Contacts, Discover, and Me',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      const forbiddenJargon = <String>[
        'NIP-17',
        'NIP-28',
        'NIP-46',
        'NIP-65',
        'OpenMLS',
        'Argon2id',
        'AES-256-GCM',
        'Noise XX',
        'GATT MTU',
        'SQLite',
        'XChaCha20',
      ];
      void assertZeroJargon() {
        for (final term in forbiddenJargon) {
          expect(
            find.textContaining(term),
            findsNothing,
            reason:
                'Consumer screen must not expose raw technical term "$term"',
          );
        }
      }

      final gw = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gw));
      await tester.pumpAndSettle();

      // 1. Default Welcome screen: clean 1-step nickname entry, zero jargon, server inputs collapsed
      expect(find.text('欢迎使用微联'), findsOneWidget);
      expect(find.byKey(const Key('onboarding-relays')), findsNothing);
      assertZeroJargon();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        '林小薇',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 2. Mobile WeChat 4-tab bar: 消息 · 通讯录 · 发现 · 我
      expect(find.text('消息'), findsWidgets);
      expect(find.text('通讯录'), findsOneWidget);
      expect(find.text('发现'), findsOneWidget);
      expect(find.text('我'), findsOneWidget);
      assertZeroJargon();

      // 3. Create chat & send message -> full-screen immersive WeChat chat room (bottom bar hidden inside room)
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      assertZeroJargon();
      await tester.enterText(find.byKey(const Key('new-conv-title')), '张伟');
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        '9' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      // Inside active mobile conversation, outer bottom bar is hidden like real WeChat
      expect(find.byKey(const Key('nav-tab-1')), findsNothing);
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        '今晚一起吃饭吗？',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      assertZeroJargon();

      // Back to inbox -> bottom bar returns, last message preview visible
      await tester.tap(find.byKey(const Key('conv-back-btn')));
      await tester.pumpAndSettle();
      expect(find.text('今晚一起吃饭吗？'), findsOneWidget);
      assertZeroJargon();

      // 4. Contacts, Discover, and Me default views all expose zero protocol jargon
      await tester.tap(find.text('通讯录'));
      await tester.pumpAndSettle();
      assertZeroJargon();

      await tester.tap(find.text('发现'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mesh-udp-peers-input')), findsNothing);
      assertZeroJargon();

      await tester.tap(find.text('我'));
      await tester.pumpAndSettle();
      expect(find.text('林小薇'), findsOneWidget);
      expect(find.byKey(const Key('settings-relays')), findsNothing);
      assertZeroJargon();

      // Expanding advanced server settings still works cleanly for power users
      await tester.tap(find.byKey(const Key('me-advanced-network-cell')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('settings-relays')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'WeChat Phase 2 UI polish: Emoji picker, + media tray, group mosaic avatar, desktop 2-column Contacts business card + A-Z bar, and Me status pill',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final gw = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gw));
      await tester.pumpAndSettle();

      // 1. Register account with live avatar preview + borderless nickname row
      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        '陈明',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 2. Create a Marmot group with >= 2 members -> renders WeChatGroupMosaicAvatar
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('发起群聊（多人安全群）').last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('new-conv-title')), '周末徒步群');
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        '${'a' * 64},${'b' * 64}',
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      expect(find.byType(WeChatGroupMosaicAvatar), findsOneWidget);

      // Open 群聊信息 -> verify inline '+' invite grid tile is rendered
      await tester.tap(find.byKey(const Key('mls-inspector-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-grid-invite-tile')), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // 3. Composer Emoji panel & '+' Multimedia tray
      await tester.tap(find.byKey(const Key('toggle-emoji-panel-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer-emoji-panel')), findsOneWidget);
      await tester.tap(find.byKey(const Key('emoji-item-🎉')));
      await tester.pumpAndSettle();

      // Opening '+' tray automatically closes Emoji panel
      await tester.tap(find.byKey(const Key('toggle-plus-panel-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer-emoji-panel')), findsNothing);
      expect(find.byKey(const Key('composer-plus-panel')), findsOneWidget);
      await tester.tap(find.byKey(const Key('plus-action-ttl')));
      await tester.pumpAndSettle();

      // Send the inserted emoji message -> renders inside WeChatBubbleContainer
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      expect(find.byType(WeChatBubbleContainer), findsWidgets);

      // 4. Desktop 2-column Contacts split view + A-Z index bar + Personal Business Card
      await tester.tap(find.byKey(const Key('nav-tab-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-add-contact-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('contact-external-id')),
        'c' * 64,
      );
      await tester.enterText(find.byKey(const Key('contact-alias')), '张伟');
      await tester.tap(find.byKey(const Key('contact-save-btn')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('contacts-az-index-bar')), findsOneWidget);
      // Right detail pane starts as placeholder until contact row is clicked
      expect(find.text('选择左侧联系人查看名片'), findsOneWidget);
      await tester.tap(find.text('张伟'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('contact-card-send-msg-btn')),
        findsOneWidget,
      );

      // 5. Me tab: friendly wx_ ID (no raw npub1 prefix) + interactive '+ 状态' pill
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      expect(find.textContaining('npub1'), findsNothing);
      expect(find.textContaining('微联号：wx_'), findsOneWidget);
      expect(find.text('+ 状态'), findsOneWidget);
      await tester.tap(find.byKey(const Key('me-status-pill')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('💻 工作中').last);
      await tester.pumpAndSettle();
      expect(find.text('💻 工作中'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Custom Chinese typography & WeChatControls kit: CJK theme metrics, WeChatSelectField, WeChatSwitch, WeChatCheckbox, WeChatSegmentedControl, WeChatPopupMenu (including nullable values), WeChatChoicePill, and WeChatDialog',
    (tester) async {
      // 1. Lightweight Latin-first bundled Inter + native platform Chinese fallback + JetBrainsMono
      expect(
        WeChatTypography.primaryFontFamily(TargetPlatform.macOS),
        WeChatTypography.sansFamily,
      );
      expect(
        WeChatTypography.primaryFontFamily(TargetPlatform.windows),
        WeChatTypography.sansFamily,
      );
      expect(
        WeChatTypography.primaryFontFamily(TargetPlatform.linux),
        WeChatTypography.sansFamily,
      );
      expect(
        WeChatTypography.platformFontFallback(TargetPlatform.macOS).first,
        'PingFang SC',
      );
      expect(
        WeChatTypography.platformFontFallback(TargetPlatform.windows).first,
        'Microsoft YaHei UI',
      );
      expect(
        WeChatTypography.platformFontFallback(TargetPlatform.linux).first,
        'Noto Sans CJK SC',
      );
      expect(
        WeChatTypography.platformFontFallback(TargetPlatform.android).first,
        'HarmonyOS Sans SC',
      );
      expect(WeChatTypography.mono().fontFamily, WeChatTypography.monoFamily);
      expect(WeChatTypography.mono().fontFeatures, WeChatTypography.tabular);
      expect(WeChatColors.cardShadow, isEmpty);

      final macTheme = buildWeChatTheme(targetPlatform: TargetPlatform.macOS);
      expect(
        macTheme.textTheme.bodyMedium?.fontFamily,
        WeChatTypography.sansFamily,
      );
      expect(
        macTheme.textTheme.bodyMedium?.fontFamilyFallback?.first,
        'PingFang SC',
      );
      expect(macTheme.textTheme.bodyMedium?.locale, const Locale('zh', 'CN'));
      expect(
        macTheme.textTheme.bodyMedium?.leadingDistribution,
        TextLeadingDistribution.even,
      );

      // 2. Interactive custom widgets harness
      var selectedMode = 'a';
      var toggled = false;
      var checked = false;
      var segment = 'fast';
      var chosenPill = 'p1';
      int? selectedTtl = 60;
      var ttlCallbackFired = false;

      await tester.pumpWidget(
        MaterialApp(
          theme: buildWeChatTheme(targetPlatform: TargetPlatform.linux),
          home: StatefulBuilder(
            builder: (context, setState) => Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    WeChatSelectField<String>(
                      key: const Key('test-select'),
                      label: '连接模式',
                      value: selectedMode,
                      options: const [
                        WeChatSelectOption(
                          value: 'a',
                          label: '互联网加密',
                          subtitle: '端到端安全传输',
                          icon: Icons.public_rounded,
                        ),
                        WeChatSelectOption(
                          value: 'b',
                          label: '附近无网直连',
                          subtitle: '蓝牙与局域网互通',
                          icon: Icons.wifi_tethering_rounded,
                        ),
                      ],
                      onChanged: (v) => setState(() => selectedMode = v),
                    ),
                    const SizedBox(height: 12),
                    WeChatSwitchRow(
                      key: const Key('test-switch'),
                      title: '消息免打扰',
                      value: toggled,
                      onChanged: (v) => setState(() => toggled = v),
                    ),
                    WeChatCheckRow(
                      key: const Key('test-check'),
                      title: '同意公开频道规则',
                      value: checked,
                      highlightedCard: true,
                      onChanged: (v) => setState(() => checked = v),
                    ),
                    const SizedBox(height: 12),
                    WeChatSegmentedControl<String>(
                      key: const Key('test-segment'),
                      selected: segment,
                      options: const [
                        WeChatSegmentOption(value: 'fast', label: '极速'),
                        WeChatSegmentOption(value: 'eco', label: '省电'),
                      ],
                      onChanged: (v) => setState(() => segment = v),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      children: [
                        WeChatChoicePill(
                          key: const Key('test-pill-1'),
                          label: '账号一',
                          selected: chosenPill == 'p1',
                          onTap: () => setState(() => chosenPill = 'p1'),
                        ),
                        WeChatChoicePill(
                          key: const Key('test-pill-2'),
                          label: '账号二',
                          selected: chosenPill == 'p2',
                          onTap: () => setState(() => chosenPill = 'p2'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    WeChatPopupMenu<int?>(
                      key: const Key('test-nullable-menu'),
                      icon: const Icon(Icons.timer_outlined),
                      onSelected: (v) => setState(() {
                        ttlCallbackFired = true;
                        selectedTtl = v;
                      }),
                      itemsBuilder: (_) => const [
                        WeChatMenuAction<int?>(value: null, label: '关闭定时销毁'),
                        WeChatMenuAction<int?>(value: 60, label: '60 秒后销毁'),
                      ],
                    ),
                    TextButton(
                      key: const Key('open-test-dialog'),
                      onPressed: () => showDialog<void>(
                        context: context,
                        builder: (ctx) => WeChatDialog(
                          title: '自定义弹窗',
                          subtitle: '统一中文字体与圆角阴影',
                          icon: Icons.verified_rounded,
                          content: const Text('弹窗正文内容'),
                          actions: [
                            FilledButton(
                              key: const Key('close-test-dialog'),
                              onPressed: () => Navigator.pop(ctx),
                              child: const Text('知道了'),
                            ),
                          ],
                        ),
                      ),
                      child: const Text('打开弹窗'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Custom select dropdown opens popover and picks option 'b'
      await tester.tap(find.byKey(const Key('test-select')));
      await tester.pumpAndSettle();
      expect(find.text('蓝牙与局域网互通'), findsOneWidget);
      await tester.tap(find.text('附近无网直连').last);
      await tester.pumpAndSettle();
      expect(selectedMode, 'b');

      // Custom switch & checkbox
      await tester.tap(find.byKey(const Key('test-switch')));
      await tester.tap(find.byKey(const Key('test-check')));
      await tester.pumpAndSettle();
      expect(toggled, isTrue);
      expect(checked, isTrue);

      // Custom segmented control & choice pill
      await tester.tap(find.text('省电'));
      await tester.tap(find.byKey(const Key('test-pill-2')));
      await tester.pumpAndSettle();
      expect(segment, 'eco');
      expect(chosenPill, 'p2');

      // Custom popup menu handles nullable value selection (`null` != barrier dismiss)
      await tester.tap(find.byKey(const Key('test-nullable-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭定时销毁').last);
      await tester.pumpAndSettle();
      expect(ttlCallbackFired, isTrue);
      expect(selectedTtl, isNull);

      // Custom dialog
      await tester.tap(find.byKey(const Key('open-test-dialog')));
      await tester.pumpAndSettle();
      expect(find.text('自定义弹窗'), findsOneWidget);
      expect(find.text('弹窗正文内容'), findsOneWidget);
      await tester.tap(find.byKey(const Key('close-test-dialog')));
      await tester.pumpAndSettle();
      expect(find.text('自定义弹窗'), findsNothing);
    },
  );

  testWidgets(
    'WeChatControls edge cases: tiny viewport popover clamping, alignRight menu positioning, empty QR label, and concurrent BLE sync/stop safety',
    (tester) async {
      // 1. Ultra-narrow viewport (170x260) must never throw ArgumentError in popover clamping
      tester.view.physicalSize = const Size(170, 260);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var pickedMenu = '';
      await tester.pumpWidget(
        MaterialApp(
          theme: buildWeChatTheme(targetPlatform: TargetPlatform.linux),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topRight,
              child: WeChatPopupMenu<String>(
                key: const Key('tiny-right-menu'),
                icon: const Icon(Icons.more_horiz),
                alignRight: true,
                onSelected: (v) => pickedMenu = v,
                itemsBuilder: (_) => const [
                  WeChatMenuAction(value: 'opt1', label: '选项一'),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('tiny-right-menu')));
      await tester.pumpAndSettle();
      expect(find.text('选项一'), findsOneWidget);
      await tester.tap(find.text('选项一'));
      await tester.pumpAndSettle();
      expect(pickedMenu, 'opt1');

      // 2. Empty QrCodeView displays friendly empty label instead of capacity overflow
      await tester.pumpWidget(
        MaterialApp(
          theme: buildWeChatTheme(targetPlatform: TargetPlatform.linux),
          home: const Scaffold(body: QrCodeView(data: '')),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('暂无可生成的二维码数据'), findsOneWidget);
    },
  );

  test('RelayMeshBleHostBridge concurrent syncWithMode + stop() race never leaks timers', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    var startCalls = 0;
    var stopCalls = 0;
    final startGate = Completer<void>();
    const bleChannel = MethodChannel('io.relaychat.mesh/ble');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(bleChannel, (call) async {
          if (call.method == 'startMesh') {
            startCalls++;
            await startGate.future;
          } else if (call.method == 'stopMesh') {
            stopCalls++;
          }
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(bleChannel, null),
    );

    final gw = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gw);
    await ctrl.initialize();
    final bridge = RelayMeshBleHostBridge(ctrl, mobilePlatformOverride: true);
    final pendingStart = bridge.syncWithMode('foreground');
    await bridge.stop();
    startGate.complete();
    await pendingStart;
    expect(startCalls, 1);
    expect(stopCalls, 1);
    await ctrl.dispose();
  });

  testWidgets(
    'Native light/dark theme toggle, desktop Enter-to-send, and mobile back navigation + inline Settings accordion',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 860));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Theme Tester',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // Starts in light mode, toggles cleanly to dark mode via desktop rail button
      final activeAcct = tester
          .widget<RelayChatAdaptiveShell>(find.byType(RelayChatAdaptiveShell))
          .store
          .controller
          .activeAccount!;
      expect(activeAcct.ownsExternalId(activeAcct.meshFingerprint), isTrue);
      expect(activeAcct.ownsExternalId(activeAcct.primaryExternalId), isTrue);
      expect(activeAcct.ownsExternalId('unrelated-peer'), isFalse);
      expect(
        Theme.of(tester.element(find.byType(RelayChatAdaptiveShell)))
            .brightness,
        Brightness.light,
      );
      await tester.tap(find.byKey(const Key('desktop-theme-toggle-btn')));
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.byType(RelayChatAdaptiveShell)))
            .brightness,
        Brightness.dark,
      );

      // Switch back to light via Settings segmented control
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('me-theme-segmented')), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('me-theme-segmented')),
          matching: find.text('浅色'),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.byType(RelayChatAdaptiveShell)))
            .brightness,
        Brightness.light,
      );

      // Test live switching across all 3 signature visual styles (Pine Teal -> Cobalt -> Warm Paper -> Pine Teal)
      await tester.tap(find.text('钴蓝'));
      await tester.pumpAndSettle();
      expect(
        WeChatColors.of(tester.element(find.byType(RelayChatAdaptiveShell)))
            .style,
        RelayChatVisualStyle.signalCobalt,
      );
      await tester.tap(find.text('宣纸'));
      await tester.pumpAndSettle();
      expect(
        WeChatColors.of(tester.element(find.byType(RelayChatAdaptiveShell)))
            .style,
        RelayChatVisualStyle.warmPaper,
      );
      await tester.tap(find.text('松墨'));
      await tester.pumpAndSettle();

      // Resize to mobile portrait and verify inline Security panel renders above Devices cell
      await tester.binding.setSurfaceSize(const Size(412, 892));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('me-security-cell')));
      await tester.pumpAndSettle();
      final securityPanelY = tester
          .getTopLeft(find.byKey(const Key('settings-pin-input')))
          .dy;
      await tester.scrollUntilVisible(
        find.byKey(const Key('me-devices-cell')),
        120,
        scrollable: find.byType(Scrollable).first,
      );
      final devicesCellY = tester
          .getTopLeft(find.byKey(const Key('me-devices-cell')))
          .dy;
      expect(securityPanelY, lessThan(devicesCellY));

      // Verify Android back navigation from non-home tab returns to Chats tab
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('global-message-search')), findsOneWidget);

      // Open a conversation on mobile and verify back returns to inbox instead of exiting
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('new-conv-title')),
        'Mobile Back Test',
      );
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'd' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer-input')), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('global-message-search')), findsOneWidget);
      expect(find.byKey(const Key('composer-input')), findsNothing);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v0.3 roadmap UI: bilingual locale switch, group rename & announcement banner, @mention picker, multi-select toolbar, live E2EE call video stage, and provisioning QR export',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Alice v0.3',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 1. Relay health dot present on desktop sidebar
      expect(find.byKey(const Key('relay-health-dot')), findsOneWidget);

      // 2. Create OpenMLS group -> rename + set announcement + test @mention picker
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('发起群聊').last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('new-conv-title')), 'Alpha');
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('mls-inspector-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('group-rename-input')),
        'Omega Squad',
      );
      await tester.tap(find.byKey(const Key('group-rename-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Omega Squad'), findsWidgets);

      await tester.enterText(
        find.byKey(const Key('group-announcement-input')),
        'All hands at 15:00',
      );
      await tester.tap(find.byKey(const Key('group-announcement-save-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('group-announcement-banner')),
        findsOneWidget,
      );
      expect(find.text('群公告：All hands at 15:00'), findsOneWidget);

      // Typing '@' displays group mention picker
      await tester.enterText(find.byKey(const Key('composer-input')), 'Hi @');
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-mention-picker')), findsOneWidget);

      // Send a message, enter multi-select via popup menu, verify toolbar & exit
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Batch test message',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();

      final msgMenuFinder = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('msg-menu-'),
      );
      await tester.tap(msgMenuFinder.first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('多选'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('multi-select-toolbar')), findsOneWidget);
      await tester.tap(find.byKey(const Key('exit-multi-select-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('multi-select-toolbar')), findsNothing);

      // 3. Start call -> expand E2EE video stage + cycle audio output route -> hangup
      await tester.tap(find.byKey(const Key('start-audio-call-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('call-toggle-stage-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('call-video-stage')), findsOneWidget);
      expect(find.textContaining('AES-256-GCM SFrame'), findsOneWidget);
      await tester.tap(find.byKey(const Key('call-audio-route-btn')));
      await tester.pumpAndSettle();
      expect(find.text('听筒'), findsOneWidget);
      await tester.tap(find.text('挂断'));
      await tester.pumpAndSettle();

      // 4. Me -> Language switch ('English') updates nav tabs & Provisioning QR export works
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('me-locale-segmented')),
          matching: find.text('English'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Chats'), findsOneWidget);
      expect(find.text('Contacts'), findsOneWidget);
      expect(find.text('Discover'), findsOneWidget);

      await tester.tap(find.byKey(const Key('me-advanced-network-cell')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-provision-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-export-provision-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('provision-export-qr')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v0.4 production features: Saved Messages, Rich Markdown & safe link confirm, In-Chat Search, Pinned Message banner, Media Gallery, Voice 1x/1.5x/2x, Tor SOCKS5 proxy, and full English UI',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Alice Pro',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // Switch to English immediately and verify full English UI across tabs
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('me-locale-segmented')),
          matching: find.text('English'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Security & Vault Lock'), findsOneWidget);
      expect(find.text('Network & Relays'), findsWidgets);

      // Configure Tor SOCKS5 proxy via preset
      await tester.tap(find.byKey(const Key('me-advanced-network-cell')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('settings-proxy-tor-preset-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-proxy-tor-preset-btn')));
      await tester.tap(find.byKey(const Key('settings-save-proxy-btn')));
      await tester.pumpAndSettle();

      // Open Saved Messages from Contacts tab
      await tester.tap(find.byKey(const Key('nav-tab-1')));
      await tester.pumpAndSettle();
      expect(find.text('Saved Messages'), findsOneWidget);
      await tester.tap(find.byKey(const Key('open-saved-messages-cell')));
      await tester.pumpAndSettle();

      // Send rich markdown + HTTPS link message and test safe external link confirmation
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Check **docs** `v0.4` at https://relaychat.example',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('https://relaychat.example'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('external-link-dialog')), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      // Pin message and verify pinned banner + unpin
      final msgMenu = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('msg-menu-'),
      );
      await tester.tap(msgMenu.first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pin Message'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('pinned-message-banner')), findsOneWidget);

      // Record a voice note (materialize the mock cache path so playback runs) and verify speed pill cycles 1x -> 1.5x
      final mockWav = File('/tmp/voice_2.wav')..writeAsBytesSync([0, 0, 0, 0]);
      addTearDown(() {
        if (mockWav.existsSync()) mockWav.deleteSync();
      });
      await tester.tap(find.byKey(const Key('record-voice-note-btn')));
      await tester.pumpAndSettle();
      final playVoice = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('play-voice-'),
      );
      await tester.tap(playVoice.first);
      await tester.pump();
      final speedBtn = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('voice-speed-btn-'),
      );
      expect(speedBtn, findsOneWidget);
      await tester.tap(speedBtn.first);
      await tester.pump();
      expect(find.text('1.5x'), findsOneWidget);
      // Stop playback before pumpAndSettle so periodic timer ends cleanly
      final stopVoice = find.byWidgetPredicate(
        (w) =>
            w.key is ValueKey<String> &&
            (w.key! as ValueKey<String>).value.startsWith('stop-voice-'),
      );
      await tester.tap(stopVoice.first);
      await tester.pumpAndSettle();

      // Open Media & Files gallery via chat overflow menu
      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-media-gallery-item')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('chat-media-gallery-dialog')),
        findsOneWidget,
      );
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      // Open In-Chat Search via overflow menu and filter
      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-in-chat-search-item')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('in-chat-search-input')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('in-chat-search-input')),
        'relaychat.example',
      );
      await tester.pumpAndSettle();
      expect(find.text('1 match(es)'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'v0.4 review regressions: deep link queued during onboarding delivers after account creation, and denied mic permission blocks voice send',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var returnedInitial = false;
      messenger.setMockMethodCallHandler(
        const MethodChannel('io.relaychat.media/host'),
        (call) async {
          if (call.method == 'getInitialDeepLink' && !returnedInitial) {
            returnedInitial = true;
            return 'relaychat://add?plane=nostr&id=${'7' * 64}&name=QueuedLinkPeer';
          }
          if (call.method == 'requestPermissions') {
            return false;
          }
          return null;
        },
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(
          const MethodChannel('io.relaychat.media/host'),
          null,
        );
      });

      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      final store = RelayChatStore(
        ctrl,
        mediaBridge: RelayChatMediaHostBridge(mobileHostOverride: true),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildWeChatTheme(),
          home: RelayChatAdaptiveShell(store: store),
        ),
      );
      await tester.pumpAndSettle();

      // Deep link arrived before account creation — must NOT pop dialog over Onboarding
      expect(find.byKey(const Key('deeplink-confirm-dialog')), findsNothing);

      // Complete onboarding -> queued deep link must pop immediately!
      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'QueueTester',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('deeplink-confirm-dialog')), findsOneWidget);
      await tester.tap(find.byKey(const Key('deeplink-confirm-btn')));
      await tester.pumpAndSettle();
      expect(find.text('QueuedLinkPeer'), findsWidgets);

      // Open Saved Messages and verify denied microphone permission sends zero voice notes
      await tester.tap(find.byKey(const Key('nav-tab-0')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('inbox-saved-messages-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('record-voice-note-btn')));
      await tester.pumpAndSettle();
      // Zero messages sent when requestPermissions('microphone') returns false
      expect(find.byType(WeChatBubbleContainer), findsNothing);

      await tester.pumpWidget(const SizedBox());
      store.dispose();
      unawaited(ctrl.dispose());
      unawaited(gw.close());
      await tester.pump();
    },
  );

  testWidgets(
    'v0.5-v1.0 roadmap UI: Safety Number, Diagnostics, Proxy Test, Duress PIN, DM Policy, SOS Broadcast, Walkie-Talkie, Offline Location Card, and Trust-Gated Approval Action Card',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gw = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gw));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'OpsLead',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // 1. Contacts: add peer and verify 60-digit Safety Number card renders
      await tester.tap(find.byKey(const Key('nav-tab-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-add-contact-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('contact-external-id')),
        'e' * 64,
      );
      await tester.enterText(find.byKey(const Key('contact-alias')), 'OpsBot');
      await tester.tap(find.byKey(const Key('contact-save-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.text('OpsBot'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('contact-safety-number-card')),
        findsOneWidget,
      );

      // 2. Discover: toggle Walkie-Talkie and send signed SOS Emergency Broadcast
      await tester.tap(find.byKey(const Key('nav-tab-2')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('walkie-talkie-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('send-mesh-sos-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('sos-broadcast-dialog')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('sos-note-input')),
        'Trail blocked',
      );
      await tester.enterText(find.byKey(const Key('sos-lat-input')), '37.7749');
      await tester.enterText(
        find.byKey(const Key('sos-lon-input')),
        '-122.4194',
      );
      await tester.tap(find.byKey(const Key('sos-confirm-send-btn')));
      await tester.pumpAndSettle();

      // Jumped to Chats showing SOS Alert Card
      expect(find.textContaining('Trail blocked'), findsWidgets);

      // 3. Send Offline Location Card via '+' tray and send trusted Approval Action Card
      await tester.tap(find.byKey(const Key('toggle-plus-panel-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('plus-action-location')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('send-location-dialog')), findsNothing);
      await tester.tap(find.byKey(const Key('confirm-public-broadcast-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('send-location-dialog')), findsOneWidget);
      expect(find.byKey(const Key('location-gpx-import')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('location-lat-input')),
        '31.2304',
      );
      await tester.enterText(
        find.byKey(const Key('location-lon-input')),
        '121.4737',
      );
      await tester.enterText(
        find.byKey(const Key('location-label-input')),
        'Camp Alpha',
      );
      await tester.tap(find.byKey(const Key('location-confirm-send-btn')));
      await tester.pumpAndSettle();
      expect(find.text('Camp Alpha'), findsWidgets);

      // Start private DM with OpsBot via '+' dialog and test trusted Approval Action Card
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('new-conv-title')), 'OpsBot');
      await tester.enterText(
        find.byKey(const Key('new-conv-invitees')),
        'e' * 64,
      );
      await tester.tap(find.byKey(const Key('new-conv-confirm')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        '[RELAYCHAT_ACTION_CARD:{"request_id":"deploy-7","title":"Ship v0.5","summary":"Ready?","approve_label":"Ship","reject_label":"Hold"}]',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('action-card-approve-deploy-7')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('action-card-approve-deploy-7')));
      await tester.pumpAndSettle();
      // Round-3 #1: ApprovalActionCard requires an explicit confirmation dialog displaying exact command
      expect(
        find.byKey(const Key('action-card-confirm-dialog')),
        findsOneWidget,
      );
      expect(find.textContaining('APPROVE:deploy-7'), findsWidgets);
      await tester.tap(find.byKey(const Key('action-card-confirm-send-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('APPROVE:deploy-7'), findsWidgets);

      // 4. Settings: Security -> DM Policy & Duress PIN; Network -> Proxy Self-Test & Redacted Diagnostics
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-security-cell')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('settings-dm-policy-segmented')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('settings-nip13-pow-segmented')),
        findsOneWidget,
      );
      expect(
        RelayChatLiveKitBridge.isConnectableSfuUrl(
          'wss://sfu.relaychat.example',
        ),
        isFalse,
      );
      expect(
        RelayChatLiveKitBridge.isConnectableSfuUrl('wss://sfu.myteam.org'),
        isTrue,
      );
      final fakeCall = const CallSessionView(
        callId: 'c-1',
        conversationId: 'conv-1',
        state: 'active',
        mediaE2ee: true,
        muted: false,
        cameraEnabled: true,
        revision: 1,
        keyEpoch: 3,
        keyFingerprint: 'abcd1234',
        invitationCapability: 'cap-xyz',
      );
      expect(
        RelayChatLiveKitBridge.deriveEpochKeyMaterial(fakeCall),
        contains('relaychat-sframe-v1:c-1:3:abcd1234:cap-xyz'),
      );

      await tester.enterText(
        find.byKey(const Key('settings-pin-input')),
        '1357',
      );
      await tester.tap(find.byKey(const Key('settings-set-pin-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('settings-duress-pin-input')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('settings-pin-input')),
        '1357',
      );
      await tester.enterText(
        find.byKey(const Key('settings-duress-pin-input')),
        '2468',
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-set-duress-pin-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-set-duress-pin-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('me-advanced-network-cell')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('settings-proxy-tor-preset-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-proxy-tor-preset-btn')));
      await tester.tap(find.byKey(const Key('settings-test-proxy-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('SOCKS5'), findsWidgets);

      await tester.ensureVisible(
        find.byKey(const Key('settings-run-diagnostics-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-run-diagnostics-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('settings-diagnostics-card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('settings-copy-diagnostics-btn')),
        findsOneWidget,
      );

      await tester.pumpWidget(const SizedBox());
    },
  );

  test('RelayMeshBleHostBridge preserves iOS CBCentralManager initial unknown state and stops on poweredOff', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    var stopCalls = 0;
    var returnedState = 'unknown';
    const bleChannel = MethodChannel('io.relaychat.mesh/ble');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(bleChannel, (call) async {
          if (call.method == 'startMesh') {
            return returnedState;
          }
          if (call.method == 'stopMesh') {
            stopCalls++;
          }
          return null;
        });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(bleChannel, null);
    });

    final gw = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gw);
    final bridge = RelayMeshBleHostBridge(ctrl, mobilePlatformOverride: true);

    // Initial iOS CBCentralManager state ('unknown') must NOT trigger stopMesh.
    await bridge.syncWithMode('balanced');
    expect(stopCalls, 0);

    // Terminal failure state ('poweredOff') MUST stop BLE radio cleanly.
    returnedState = 'poweredOff';
    await bridge.syncWithMode('foreground');
    expect(stopCalls, 1);

    await bridge.stop();
    await ctrl.dispose();
    await gw.close();
  });

  testWidgets(
    'reactive UI refactor: fine-grained store slices isolate MaterialApp & shell rebuilds and UiAssetCache caches thumbnail decoding',
    (tester) async {
      // 1. UiAssetCache decodes identical base64 thumbnail only once (LRU hit).
      final cache = UiAssetCache(maxThumbnails: 4);
      const png1x1B64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
      final img1 = cache.thumbnailImage('att-1', png1x1B64);
      final img2 = cache.thumbnailImage('att-1', png1x1B64);
      expect(img1, isNotNull);
      expect(identical(img1, img2), isTrue);
      expect(cache.thumbnailDecodeCount, 1);

      // 2. Fine-grained slice isolation on RelayChatStore.
      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      final store = RelayChatStore(ctrl, assetCache: cache);
      addTearDown(() async {
        store.dispose();
        await ctrl.dispose();
        await gw.close();
      });

      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'Alice');
      final dm = await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Bob',
        invitees: ['b' * 64],
      );
      expect(dm, isNotNull);
      final acct = ctrl.activeAccount!;

      var themeTicks = 0;
      var shellTicks = 0;
      var convTicks = 0;
      var timelineTicks = 0;
      var callTicks = 0;
      var transferTicks = 0;

      store.themeModeListenable.addListener(() => themeTicks++);
      store.shellListenable.addListener(() => shellTicks++);
      store.conversationsListenable.addListener(() => convTicks++);
      store.timelineListenable.addListener(() => timelineTicks++);
      store.callsListenable.addListener(() => callTicks++);
      store.transfersListenable.addListener(() => transferTicks++);

      // High-frequency upload progress tick must fire ONLY transfersListenable!
      gw.emitTestEvent(
        BridgeEvent(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          sequence: 3001,
          type: 'attachmentProgress',
          payload: const {
            'direction': 'upload',
            'state': 'uploading',
            'percent': 60,
          },
        ),
      );
      await tester.pump();
      expect(transferTicks, 1);
      expect(themeTicks, 0);
      expect(shellTicks, 0);
      expect(convTicks, 0);
      expect(timelineTicks, 0);
      expect(callTicks, 0);

      // High-frequency SFrame audio frame must fire ONLY callsListenable!
      gw.emitTestEvent(
        BridgeEvent(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          sequence: 3002,
          type: 'callMediaFrame',
          payload: const {'call_id': 'c1', 'frame_b64': 'AAAA'},
        ),
      );
      await tester.pump();
      expect(callTicks, 1);
      expect(themeTicks, 0);
      expect(shellTicks, 0);
      expect(convTicks, 0);
      expect(timelineTicks, 0);
      expect(transferTicks, 1);

      // Sending a message inside the open conversation must NEVER rebuild
      // MaterialApp (themeModeListenable) or Shell chrome (shellListenable)!
      await ctrl.sendComposerText('Scoped slice message');
      await tester.pump();
      expect(timelineTicks, greaterThan(0));
      expect(themeTicks, 0);
      expect(shellTicks, 0);

      // Theme change fires ONLY themeModeListenable (not timeline/conv/call/transfer)!
      final beforeTimeline = timelineTicks;
      final beforeConv = convTicks;
      final beforeCall = callTicks;
      store.setThemeMode(ThemeMode.dark);
      await tester.pump();
      expect(themeTicks, 1);
      expect(timelineTicks, beforeTimeline);
      expect(convTicks, beforeConv);
      expect(callTicks, beforeCall);
    },
  );

  testWidgets(
    'Issues #12-#18 UI journey: unified dual-plane, star/export, invite link, alias/tags, polls/roles/QR, Coded PHY/Wi-Fi Direct/LoRa, and Cohere Nano voice-to-text',
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = Directory.systemTemp.createTempSync('rc_ui_v12_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final wavFile = File('${tempDir.path}/note.wav')
        ..writeAsBytesSync(Uint8List.fromList([82, 73, 70, 70, 0, 0, 0, 0]));

      final fakeNano = _FakeCohereTranscribeNanoService(
        transcript: '已到达山顶大本营，信号正常',
      );
      final gw = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(
        RelayChatRootApp(
          gatewayOverride: gw,
          cohereNanoServiceOverride: fakeNano,
        ),
      );
      await tester.pumpAndSettle();

      // Create account
      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'Alice',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      final chatsView = tester.widget<ChatsView>(find.byType(ChatsView));
      final store = chatsView.store;
      final ctrl = store.controller;
      final acct = ctrl.activeAccount!;

      // #12: Pair Nostr DM + RelayMesh DM for Bob and verify unified failover + Mesh badge
      final bobNostr = 'a' * 64;
      final bobMesh = 'b' * 64;
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: bobNostr,
        name: 'Bob',
      );
      await gw.verifyMeshQr(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        qrJson: jsonEncode({
          'peer_pubkey': bobMesh,
          'mesh_fingerprint': bobMesh,
          'nostr_pubkey': bobNostr,
          'name': 'Bob',
        }),
        consentNostrBinding: true,
      );
      await ctrl.configureMesh(mode: 'balanced');
      final nostrDm = await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Bob',
        invitees: [bobNostr],
      );
      await ctrl.selectConversation(nostrDm!.conversationId);
      await tester.pumpAndSettle();

      // Send online message, then flip offline and trigger auto-Mesh failover
      await ctrl.sendComposerText('Online check-in');
      gw.simulateOfflineQueue = true;
      await ctrl.refreshAll();
      await ctrl.sendComposerText('Offline trail update');
      gw.simulateOfflineQueue = false;
      await tester.pumpAndSettle();

      expect(find.textContaining('Offline trail update'), findsWidgets);
      expect(find.text('Mesh'), findsOneWidget);
      final badge = find.text('Mesh');
      final oldBadge = tester.widget(badge);
      await tester.enterText(find.byKey(const Key('composer-input')), 'typing');
      await tester.pump();
      expect(
        tester.widget(badge),
        same(oldBadge),
        reason: 'Typing must not rebuild timeline bubbles',
      );
      await tester.enterText(find.byKey(const Key('composer-input')), '');
      await tester.pump();

      // #13: Star a message, open Starred dialog, and open Markdown/JSON Export dialog
      final firstMsg = ctrl.effectiveTimelineFor(nostrDm.conversationId).first;
      await ctrl.toggleStarMessage(nostrDm.conversationId, firstMsg.messageId);
      await tester.pumpAndSettle();
      expect(
        find.byKey(Key('msg-starred-icon-${firstMsg.messageId}')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-starred-item')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('starred-messages-dialog')), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-export-item')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('export-history-dialog')), findsOneWidget);
      expect(find.textContaining('Online check-in'), findsWidgets);
      await tester.tap(find.byKey(const Key('export-history-save-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('export-history-saved-feedback')),
        findsOneWidget,
      );
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // #18: Send voice attachment and transcribe via local Cohere Transcribe 2.0 Nano (crispasr)
      await ctrl.sendEncryptedAttachment(
        filePath: wavFile.path,
        mimeType: 'audio/wav',
      );
      await tester.pumpAndSettle();
      final voiceAtt = ctrl
          .effectiveTimelineFor(nostrDm.conversationId)
          .expand((m) => m.attachments)
          .firstWhere((a) => a.isAudio);
      await tester.tap(
        find.byKey(Key('transcribe-voice-${voiceAtt.attachmentId}')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(Key('voice-transcript-${voiceAtt.attachmentId}')),
        findsOneWidget,
      );
      expect(find.text('已到达山顶大本营，信号正常'), findsOneWidget);
      expect(fakeNano.calls, 1);

      // #16: Create an Encrypted Poll via + tray and vote on option 0
      await tester.tap(find.byKey(const Key('toggle-plus-panel-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('plus-action-poll')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('poll-question-input')),
        '明早几点出发？',
      );
      await tester.enterText(
        find.byKey(const Key('poll-option-1-input')),
        '07:00',
      );
      await tester.enterText(
        find.byKey(const Key('poll-option-2-input')),
        '08:30',
      );
      await tester.tap(find.byKey(const Key('poll-confirm-send-btn')));
      await tester.pumpAndSettle();

      final pollMsg = ctrl
          .effectiveTimelineFor(nostrDm.conversationId)
          .firstWhere((m) => EncryptedPollCard.tryParse(m.displayText) != null);
      final pollCard = EncryptedPollCard.tryParse(pollMsg.displayText)!;
      expect(find.byKey(Key('poll-card-${pollCard.pollId}')), findsOneWidget);
      await tester.tap(find.byKey(Key('poll-opt-${pollCard.pollId}-0')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Text>(find.byKey(Key('poll-count-${pollCard.pollId}-0')))
            .data,
        '1',
      );

      // #16: Group role promote/demote + 24h timed group invite QR
      final groupConv = await ctrl.createConversation(
        plane: 'marmot',
        cryptoSuite: 'mls',
        kind: 'group',
        title: 'Trail Ops',
        invitees: [bobNostr],
      );
      await ctrl.selectConversation(groupConv!.conversationId);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mls-inspector-btn')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(Key('group-role-toggle-$bobNostr')),
      );
      await tester.tap(find.byKey(Key('group-role-toggle-$bobNostr')));
      await tester.pumpAndSettle();
      expect(find.text('管理员'), findsWidgets);

      await tester.ensureVisible(
        find.byKey(const Key('group-invite-token-btn')),
      );
      await tester.tap(find.byKey(const Key('group-invite-token-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-invite-qr-card')), findsOneWidget);
      final validTokenJson = (await ctrl.createGroupInviteToken(
        groupConv.conversationId,
      ))!.encode();
      final revokedToken = (await ctrl.createGroupInviteToken(
        groupConv.conversationId,
      ))!;
      await ctrl.revokeGroupInviteToken(revokedToken.nonce);
      await tester.tap(find.byKey(const Key('group-invite-revoke-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-invite-qr-card')), findsNothing);

      // #16: Verify Group Invite Redeem UI rejects revoked token and accepts valid token
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('join-group-invite-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('group-invite-token-input')),
        revokedToken.encode(),
      );
      await tester.tap(find.byKey(const Key('group-invite-join-confirm-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('group-invite-validation-error')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('group-invite-token-input')),
        validTokenJson,
      );
      await tester.tap(find.byKey(const Key('group-invite-join-confirm-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-invite-join-dialog')), findsNothing);

      // #15: Contacts private alias & tags + tag filter pill + global propagation to Contacts & Chats
      await tester.tap(find.byKey(const Key('nav-tab-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bob').first);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('contact-edit-alias-btn')),
      );
      await tester.tap(find.byKey(const Key('contact-edit-alias-btn')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('contact-alias-edit-input')),
        '老王队长',
      );
      await tester.enterText(
        find.byKey(const Key('contact-tags-edit-input')),
        '户外队, 核心',
      );
      await tester.tap(find.byKey(const Key('contact-alias-tags-save-btn')));
      await tester.pumpAndSettle();
      expect(find.text('老王队长'), findsWidgets);
      expect(find.text('备注：老王队长'), findsOneWidget);
      expect(find.byKey(const Key('contacts-tag-filter-户外队')), findsOneWidget);

      // Verify private alias also shows in Chats inbox row & conversation header!
      await tester.tap(find.byKey(const Key('nav-tab-0')));
      await tester.pumpAndSettle();
      expect(find.text('老王队长'), findsWidgets);

      // #15 & #17: Discover -> Nearby RSSI Radar, BLE 5.0 Coded PHY, Wi-Fi Direct, LoRa custom encode & ingest
      await tester.tap(find.byKey(const Key('nav-tab-2')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('nearby-rssi-radar-card')), findsOneWidget);
      await tester.tap(find.byKey(const Key('discover-advanced-toggle')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('mesh-wifi-direct-switch')),
      );
      expect(find.byKey(const Key('mesh-wifi-direct-switch')), findsOneWidget);
      expect(find.byKey(const Key('mesh-lora-bridge-panel')), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('lora-encode-input')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('lora-encode-input')),
        'Summit SOS OK',
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('lora-encode-sample-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('lora-encoded-preview')), findsOneWidget);
      final encodedLora = await ctrl.encodeLoraMessage('Inbound LoRa Ping');
      await tester.ensureVisible(find.byKey(const Key('lora-ingest-input')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('lora-ingest-input')),
        encodedLora!.frameBase64,
      );
      await tester.tap(find.byKey(const Key('lora-ingest-btn')));
      await tester.pumpAndSettle();

      // #12 & #14 & #15 & #18 & #39: Settings -> Copy Invite Link + General & Voice panel (jargon-free voice pack switcher + Dual-Plane + Tray switch)
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('me-copy-invite-link-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('me-general-voice-cell')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('settings-cohere-nano-card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('settings-cohere-nano-status-badge')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('settings-unified-dual-plane-switch')),
        findsOneWidget,
      );
      // #39: Raw filenames stay hidden by default until user expands Technical Details
      expect(
        find.textContaining('cohere-transcribe-2-nano-q5_k.gguf'),
        findsNothing,
      );
      await tester.tap(
        find.byKey(const Key('settings-asr-tech-details-toggle')),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('cohere-transcribe-2-nano-q5_k.gguf'),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('settings-asr-model-segmented')),
        findsOneWidget,
      );
      await tester.tap(find.text('轻量极速'));
      await tester.pumpAndSettle();
      expect(store.offlineAsrModel, SenseVoiceSmallSpec.modelId);
      expect(find.textContaining('sensevoice-small.int8.onnx'), findsOneWidget);
      expect(
        find.byKey(const Key('settings-sensevoice-download-btn')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('settings-tray-switch')), findsOneWidget);

      // #14: Deliver combined relaychat://invite deep link
      final carolPk = 'c' * 64;
      store.mediaBridge.emitDeepLink(
        'relaychat://invite?relays=wss://relaychat.genisisiq.com/relay&service=https://relaychat.genisisiq.com&peer=$carolPk&name=Carol',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('deeplink-confirm-dialog')), findsOneWidget);
      // Round-3 #3: invite deep link embedding server endpoints shows high-risk server overwrite warning
      expect(find.text('高风险：邀请链接包含服务器覆盖'), findsOneWidget);
      await tester.tap(find.byKey(const Key('deeplink-confirm-btn')));
      await tester.pumpAndSettle();
      expect(ctrl.peers.any((p) => p.externalId == carolPk), isTrue);
    },
  );

  test('CohereTranscribeNanoService (#18): loopback CrispASR multipart transcription, non-loopback rejection, and language normalization', () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final tempDir = await Directory.systemTemp.createTemp('rc_cohere_');
    addTearDown(() async {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });
    final wav = File('${tempDir.path}/sample.wav')
      ..writeAsBytesSync(Uint8List.fromList([82, 73, 70, 70, 1, 2, 3, 4]));

    // 1. Real loopback CrispASR HTTP server transcription
    final mockCrisp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mockCrisp.close(force: true));
    String? capturedMultipart;
    mockCrisp.listen((req) async {
      capturedMultipart = await utf8.decoder.bind(req).join();
      req.response.statusCode = 200;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'text': '已到达山顶大本营，信号正常'}));
      await req.response.close();
    });

    final localNano = CohereTranscribeNanoService(
      loopbackServerUrl: 'http://127.0.0.1:${mockCrisp.port}',
    );
    final okRes = await localNano.transcribeWavFile(wav.path, locale: 'zh-CN');
    expect(okRes.ok, isTrue);
    expect(okRes.text, '已到达山顶大本营，信号正常');
    expect(capturedMultipart, contains('cohere-transcribe-2.0-nano'));
    expect(capturedMultipart, contains('name="language"'));
    expect(capturedMultipart, contains('zh'));

    // 2. Security invariant: non-loopback URLs must be rejected (zero cloud upload).
    final evilService = CohereTranscribeNanoService(
      loopbackServerUrl: 'https://cloud.example.com',
      customModelPaths: ['${tempDir.path}/none.gguf'],
    );
    final rejected = await evilService.transcribeWavFile(wav.path);
    expect(rejected.ok, isFalse);
    expect(rejected.reason, 'non_loopback_server_rejected');

    expect(CohereTranscribeNanoService.normalizeLanguageCode('zh-CN'), 'zh');
    expect(CohereTranscribeNanoService.normalizeLanguageCode('en_US'), 'en');
    expect(CohereTranscribeNanoService.normalizeLanguageCode('system'), 'auto');
    expect(
      CohereTranscribeNanoSpec.fileName,
      'cohere-transcribe-2-nano-q5_k.gguf',
    );
    expect(CohereTranscribeNanoSpec.runtimeEngine, 'crispasr');

    // 3. Real SHA-256 verified model download + corrupted hash rejection + deleteInstalledModel
    final fakeModelBytes = Uint8List.fromList(
      utf8.encode('GGUF_FAKE_COHERE_TRANSCRIBE_2_NANO_PAYLOAD'),
    );
    final expectedSha = crypto.sha256.convert(fakeModelBytes).toString();
    final modelServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => modelServer.close(force: true));
    modelServer.listen((req) async {
      req.response.statusCode = 200;
      req.response.contentLength = fakeModelBytes.length;
      req.response.add(fakeModelBytes);
      await req.response.close();
    });

    final installPath = '${tempDir.path}/cohere-transcribe-2-nano-q5_k.gguf';
    final downloader = CohereTranscribeNanoService(
      customModelPaths: [installPath],
    );
    final badHashRes = await downloader.downloadModel(
      downloadUriOverride: Uri.parse(
        'http://127.0.0.1:${modelServer.port}/model.gguf',
      ),
      expectedSha256Override: '0' * 64,
      destinationPathOverride: installPath,
    );
    expect(badHashRes.ok, isFalse);
    expect(badHashRes.reason, 'sha256_mismatch');
    expect(File(installPath).existsSync(), isFalse);
    expect(File('$installPath.part').existsSync(), isFalse);

    var sawProgress = false;
    final goodRes = await downloader.downloadModel(
      downloadUriOverride: Uri.parse(
        'http://127.0.0.1:${modelServer.port}/model.gguf',
      ),
      expectedSha256Override: expectedSha,
      destinationPathOverride: installPath,
      onProgress: (p) {
        if (p > 0) sawProgress = true;
      },
    );
    expect(goodRes.ok, isTrue);
    expect(goodRes.sha256, expectedSha);
    expect(sawProgress, isTrue);
    expect(File(installPath).existsSync(), isTrue);
    expect(await downloader.resolveInstalledModelPath(), installPath);
    expect(await downloader.deleteInstalledModel(), isTrue);
    expect(File(installPath).existsSync(), isFalse);

    // 4. RIFF/WAVE PCM16 extractor handles intermediate LIST metadata chunks cleanly
    final wavBuilder = BytesBuilder();
    final pcmPayload = ByteData(4)
      ..setInt16(0, 1234, Endian.little)
      ..setInt16(2, -5678, Endian.little);
    final listChunk = Uint8List.fromList([
      76,
      73,
      83,
      84,
      4,
      0,
      0,
      0,
      1,
      2,
      3,
      4,
    ]);
    final fmtChunk = Uint8List.fromList([
      102,
      109,
      116,
      32,
      16,
      0,
      0,
      0,
      1,
      0,
      1,
      0,
      0x80,
      0x3E,
      0,
      0,
      0x00,
      0x7D,
      0,
      0,
      2,
      0,
      16,
      0,
    ]);
    final dataHeader = Uint8List.fromList([100, 97, 116, 97, 4, 0, 0, 0]);
    final totalPayload =
        4 + fmtChunk.length + listChunk.length + dataHeader.length + 4;
    final riffHeader = ByteData(12)
      ..setUint32(0, 0x52494646, Endian.big)
      ..setUint32(4, totalPayload, Endian.little)
      ..setUint32(8, 0x57415645, Endian.big);
    wavBuilder
      ..add(riffHeader.buffer.asUint8List())
      ..add(fmtChunk)
      ..add(listChunk)
      ..add(dataHeader)
      ..add(pcmPayload.buffer.asUint8List());
    final samples = CohereTranscribeNanoService.extractPcm16Samples(
      wavBuilder.toBytes(),
    );
    expect(samples, isNotNull);
    expect(samples, orderedEquals([1234, -5678]));
    expect(
      CohereTranscribeNanoService.describeFailureReason(
        'cohere_nano_model_missing',
        isEnglish: false,
      ),
      contains('339 MB'),
    );
  });

  testWidgets(
    'Issues #33-#35 UI: friendly errors, mobile long-press quick reactions & inbox menu, unread filter, Favorites/Reminders hub, and Storage manager',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // #33: Consumer-friendly error translation (never raw "Engine error:")
      final zh = RelayChatStrings.forPreference('zh');
      final en = RelayChatStrings.forPreference('en');
      expect(
        zh.friendlyError('Engine error: relay_rejected: offline'),
        isNot(contains('Engine error')),
      );
      expect(
        zh.friendlyError('Engine error: relay_rejected'),
        contains('已保存在本机队列'),
      );
      expect(
        en.friendlyError('Engine error: relay_rejected'),
        contains('saved locally'),
      );
      expect(
        en.friendlyError('Engine error: network_unavailable'),
        contains('retry automatically'),
      );

      final gw = InMemoryMultiPlaneGateway();
      addTearDown(gw.close);

      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gw));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        '林小薇',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      final chatsView = tester.widget<ChatsView>(find.byType(ChatsView));
      final ctrl = chatsView.store.controller;
      final bob = 'b' * 64;
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: bob,
        name: 'Bob',
      );
      final dm = (await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Bob',
        invitees: [bob],
      ))!;
      await ctrl.selectConversation(null);
      await gw.simulateIncomingMessage(
        accountId: ctrl.activeAccount!.accountId,
        conversationId: dm.conversationId,
        senderExternalId: bob,
        text: 'Hello from Ridge Camp',
      );
      await ctrl.refreshAll();
      await tester.pumpAndSettle();

      // #34: Unread inbox filter + long-press conversation context sheet + Mark All Read
      expect(find.byKey(const Key('filter-unread-chip')), findsOneWidget);
      await tester.tap(find.byKey(const Key('filter-unread-chip')));
      await tester.pumpAndSettle();
      expect(find.byKey(Key('conv-tile-${dm.conversationId}')), findsOneWidget);

      await tester.longPress(find.byKey(Key('conv-tile-${dm.conversationId}')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(Key('conv-action-sheet-${dm.conversationId}')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(Key('conv-ctx-pin-${dm.conversationId}')));
      await tester.pumpAndSettle();
      expect(
        ctrl.allConversations
            .firstWhere((c) => c.conversationId == dm.conversationId)
            .pinned,
        isTrue,
      );

      expect(find.byKey(const Key('inbox-mark-all-read-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('inbox-mark-all-read-btn')));
      await tester.pumpAndSettle();
      expect(ctrl.unreadConversationCount, 0);

      await tester.tap(find.text('全部'));
      await tester.pumpAndSettle();

      // #34: Open chat -> mobile long-press message opens action sheet with 6 quick reactions
      await tester.tap(find.byKey(Key('conv-tile-${dm.conversationId}')));
      await tester.pumpAndSettle();
      final targetMsg = ctrl
          .effectiveTimelineFor(dm.conversationId)
          .firstWhere((m) => m.displayText == 'Hello from Ridge Camp');
      final msgFinder = find.text('Hello from Ridge Camp').first;
      await tester.longPress(msgFinder);
      await tester.pumpAndSettle();
      expect(
        find.byKey(Key('msg-action-sheet-${targetMsg.messageId}')),
        findsOneWidget,
      );
      expect(
        find.byKey(Key('quick-react-${targetMsg.messageId}-❤️')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(Key('quick-react-${targetMsg.messageId}-❤️')),
      );
      await tester.pumpAndSettle();
      expect(find.text('❤️ 1'), findsOneWidget);

      // Long-press again to star the message for #35 Favorites hub
      await tester.longPress(msgFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.text('收藏'));
      await tester.pumpAndSettle();

      // Schedule a reminder and attach a cached image for #35 Storage manager
      await ctrl.setReminder(
        targetMsg,
        DateTime.now().add(const Duration(minutes: 30)),
      );
      final tempDir = Directory.systemTemp.createTempSync('rc_ui35_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final doc = File('${tempDir.path}/trail.pdf')
        ..writeAsBytesSync(Uint8List(4096));
      await ctrl.sendEncryptedAttachment(
        filePath: doc.path,
        mimeType: 'application/pdf',
      );
      await tester.pumpAndSettle();

      // Return to root shell and open Me -> Favorites & Reminders + Storage & Cache
      await tester.tap(find.byKey(const Key('conv-back-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('me-favorites-cell')),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const Key('me-favorites-cell')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('me-favorites-panel')), findsOneWidget);
      expect(
        find.byKey(Key('global-star-item-${targetMsg.messageId}')),
        findsOneWidget,
      );
      expect(
        find.byKey(Key('cancel-reminder-${targetMsg.messageId}')),
        findsOneWidget,
      );
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -220));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(Key('cancel-reminder-${targetMsg.messageId}')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.scheduledReminders, isEmpty);

      await tester.scrollUntilVisible(
        find.byKey(const Key('me-storage-cell')),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const Key('me-storage-cell')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('me-storage-panel')), findsOneWidget);
      await tester.scrollUntilVisible(
        find.byKey(const Key('storage-clean-all-btn')),
        180,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const Key('storage-clean-all-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('confirm-clear-cache-btn')), findsOneWidget);
      await tester.tap(find.byKey(const Key('confirm-clear-cache-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('storage-feedback-text')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'Issues #37-#39 UI: FIFO voice transcription queue, one-tap in-chat voice pack setup sheet, and compact mobile Appearance & General/Voice Me sections',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 1. FIFO queue in RelayChatStore drains multiple rapid voice transcriptions in order
      final queueGw = InMemoryMultiPlaneGateway();
      final gatedNano = _GatedAsrService();
      final queueStore = RelayChatStore(
        RelayChatController(queueGw),
        cohereNanoService: gatedNano,
      );
      addTearDown(() async {
        queueStore.dispose();
        await queueStore.controller.dispose();
        await queueGw.close();
      });
      await queueStore.controller.initialize();
      await queueStore.controller.createNostrAccount(displayName: 'QueueUser');
      await queueStore.controller.openSavedMessages();
      final dir = Directory.systemTemp.createTempSync('rc_q38_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final wav1 = File('${dir.path}/v1.wav')..writeAsBytesSync(Uint8List(64));
      final wav2 = File('${dir.path}/v2.wav')..writeAsBytesSync(Uint8List(64));
      final att1 = AttachmentSummary(
        attachmentId: 'att-q1',
        messageId: 'msg-q1',
        fileName: 'v1.wav',
        mimeType: 'audio/wav',
        bytes: 64,
        url: 'https://relaychat.example/v1.wav',
        ciphertextSha256: 'a' * 64,
        state: 'downloaded',
        localCachePath: wav1.path,
      );
      final att2 = AttachmentSummary(
        attachmentId: 'att-q2',
        messageId: 'msg-q2',
        fileName: 'v2.wav',
        mimeType: 'audio/wav',
        bytes: 64,
        url: 'https://relaychat.example/v2.wav',
        ciphertextSha256: 'b' * 64,
        state: 'downloaded',
        localCachePath: wav2.path,
      );
      final f1 = queueStore.transcribeVoiceAttachment(att1);
      final f2 = queueStore.transcribeVoiceAttachment(att2);
      await tester.pump();
      expect(
        queueStore.transcriptionStateFor('att-q1'),
        VoiceTranscriptionState.transcribing,
      );
      expect(
        queueStore.transcriptionStateFor('att-q2'),
        VoiceTranscriptionState.queued,
      );
      gatedNano.releaseNext('第一条语音');
      final r1 = await f1;
      expect(r1.ok, isTrue);
      expect(r1.text, '第一条语音');
      await tester.pump();
      gatedNano.releaseNext('第二条语音');
      final r2 = await f2;
      expect(r2.ok, isTrue);
      expect(r2.text, '第二条语音');
      expect(
        queueStore.transcriptionStateFor('att-q2'),
        VoiceTranscriptionState.idle,
      );

      // 2. UI: tapping Transcribe when model is missing opens one-tap Voice Pack Setup Sheet,
      // and mobile Me shows compact Appearance & General/Voice above the fold.
      final uiGw = InMemoryMultiPlaneGateway();
      addTearDown(uiGw.close);
      final missingAsr = _MissingModelAsrService();
      await tester.pumpWidget(
        RelayChatRootApp(
          gatewayOverride: uiGw,
          cohereNanoServiceOverride: missingAsr,
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        '林小薇',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      final chatsView = tester.widget<ChatsView>(find.byType(ChatsView));
      final ctrl = chatsView.store.controller;
      await ctrl.openSavedMessages();
      await ctrl.sendVoiceNoteMessage(pcmPath: wav1.path, durationMs: 2400);
      await tester.pumpAndSettle();

      final voiceMsg = ctrl
          .effectiveTimelineFor(ctrl.selectedConversationId!)
          .firstWhere((m) => m.attachments.isNotEmpty);
      final voiceAtt = voiceMsg.attachments.first;
      await tester.tap(
        find.byKey(Key('transcribe-voice-${voiceAtt.attachmentId}')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('voice-pack-setup-sheet')), findsOneWidget);
      expect(
        find.byKey(const Key('voice-pack-download-transcribe-btn')),
        findsOneWidget,
      );
      await tester.tap(find.text('稍后再说'));
      await tester.pumpAndSettle();

      // Mobile Me: compact Appearance & Language (collapsed) + top-level General & Voice
      await tester.tap(find.byKey(const Key('conv-back-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('me-general-voice-cell')), findsOneWidget);
      expect(find.byKey(const Key('me-appearance-cell')), findsOneWidget);
      expect(find.byKey(const Key('me-theme-segmented')), findsNothing);
      await tester.tap(find.byKey(const Key('me-appearance-cell')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('me-theme-segmented')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  test('Issue #42: RelayChatDiagnosticsLog sanitizes PII, persists crash markers, and posts opt-in self-hosted Sentry envelopes', () async {
    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = prevOverrides);

    final scrubbed = RelayChatDiagnosticsLog.sanitize(
      'Leak nsec1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqq '
      'Bearer secret_token_xyz_12345 '
      '${"a" * 64} alice@example.com /home/alice/vault.sqlite3',
    );
    expect(scrubbed, isNot(contains('nsec1')));
    expect(scrubbed, isNot(contains('secret_token_xyz_12345')));
    expect(scrubbed, isNot(contains('a' * 64)));
    expect(scrubbed, isNot(contains('alice@example.com')));
    expect(scrubbed, isNot(contains('/home/alice')));
    expect(scrubbed, contains('[REDACTED_NOSTR_KEY]'));
    expect(scrubbed, contains('Bearer [REDACTED]'));
    expect(scrubbed, contains('[REDACTED_HEX64]'));
    expect(scrubbed, contains('[REDACTED_EMAIL]'));
    expect(scrubbed, contains('/[REDACTED_HOME]'));

    final tmp = Directory.systemTemp.createTempSync('rc_diag42_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final log = RelayChatDiagnosticsLog();
    log.attachStorageDir(tmp.path);
    log.recordCrash('unit_test', StateError('boom alice@example.com'));
    final pending = await log.takePendingCrashReport();
    expect(pending, isNotNull);
    expect(pending!['source'], 'unit_test');
    expect(pending['error'], isNot(contains('alice@example.com')));
    // Consumed once
    expect(await log.takePendingCrashReport(), isNull);

    // DSN parsing: reject insecure non-loopback HTTP, accept HTTPS & loopback
    expect(
      RelayChatDiagnosticsLog.parseSelfHostedDsn(
        'http://key@evil.example.com/1',
      ),
      isNull,
    );
    expect(
      RelayChatDiagnosticsLog.parseSelfHostedDsn(
        'https://pub123@glitchtip.example.org/42',
      )?.endpoint.toString(),
      'https://glitchtip.example.org/api/42/store/',
    );

    // Loopback GlitchTip/Sentry envelope delivery
    String? authHeader;
    String? body;
    final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => srv.close(force: true));
    srv.listen((req) async {
      authHeader = req.headers.value('x-sentry-auth');
      body = await utf8.decoder.bind(req).join();
      req.response.statusCode = 200;
      await req.response.close();
    });
    final sent = await RelayChatDiagnosticsLog.sendSentryEvent(
      dsn: 'http://mykey@127.0.0.1:${srv.port}/7',
      summary: 'Crash for alice@example.com',
      entries: ['Bearer tok_secret_99999'],
    );
    expect(sent, isTrue);
    expect(authHeader, contains('sentry_key=mykey'));
    expect(body, isNot(contains('alice@example.com')));
    expect(body, isNot(contains('tok_secret_99999')));
  });

  testWidgets(
    'Issues #40 & #43-#44 UI: privacy curtain, font scaling, empty-state guide, swipe pin & archive-undo, and notification deep-routing',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final gw = InMemoryMultiPlaneGateway();
      addTearDown(gw.close);
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gw));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        '林小薇',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      // #44: Empty inbox displays quick-start guide with Copy Invite + Saved Messages
      expect(find.byKey(const Key('inbox-welcome-guide-card')), findsOneWidget);
      expect(find.byKey(const Key('inbox-copy-invite-btn')), findsOneWidget);

      final chatsView = tester.widget<ChatsView>(find.byType(ChatsView));
      final store = chatsView.store;
      final ctrl = store.controller;

      // #40: Background lifecycle activates Privacy Curtain overlay and resume clears it
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.byKey(const Key('app-privacy-curtain')), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.byKey(const Key('app-privacy-curtain')), findsNothing);

      // #43: Appearance -> Font Size (Large 1.15x) persists cleanly
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-appearance-cell')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('me-font-scale-segmented')), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byKey(const Key('me-font-scale-segmented')),
          matching: find.text('大号'),
        ),
      );
      await tester.pumpAndSettle();
      expect(store.fontScale, closeTo(1.15, 0.001));

      // Create a conversation, verify swipe-to-pin, swipe-to-archive + Undo, and notification deep-routing
      final bob = 'b' * 64;
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: bob,
        name: 'Bob',
      );
      final dm = (await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Bob',
        invitees: [bob],
      ))!;
      await ctrl.selectConversation(null);
      await tester.tap(find.byKey(const Key('nav-tab-0')));
      await tester.pumpAndSettle();

      // Swipe right -> Pin
      await tester.drag(
        find.byKey(Key('conv-swipe-${dm.conversationId}')),
        const Offset(320, 0),
      );
      await tester.pumpAndSettle();
      expect(
        ctrl.allConversations
            .firstWhere((c) => c.conversationId == dm.conversationId)
            .pinned,
        isTrue,
      );

      // Swipe left -> Archive + Undo restores it
      await tester.drag(
        find.byKey(Key('conv-swipe-${dm.conversationId}')),
        const Offset(-320, 0),
      );
      await tester.pumpAndSettle();
      expect(
        ctrl.allConversations
            .firstWhere((c) => c.conversationId == dm.conversationId)
            .archived,
        isTrue,
      );
      expect(find.byKey(const Key('toast-undo-action')), findsOneWidget);
      await tester.tap(find.byKey(const Key('toast-undo-action')));
      await tester.pumpAndSettle();
      expect(
        ctrl.allConversations
            .firstWhere((c) => c.conversationId == dm.conversationId)
            .archived,
        isFalse,
      );

      // #44: Notification tap deep-routing (`relaychat://open?conversation=...`)
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      store.mediaBridge.emitDeepLink(
        'relaychat://open?conversation=${dm.conversationId}',
      );
      await tester.pumpAndSettle();
      expect(ctrl.selectedConversationId, dm.conversationId);

      await tester.pumpWidget(const SizedBox());
    },
  );

  test('Issues #46-#48: diagnostics purgeAll & export, and zero hardcoded Chinese Text/tooltip/hintText/labelText in UI views', () async {
    // #46 & #47: purgeAll removes on-disk logs & crash marker; export writes scrubbed bundle
    final tmp = Directory.systemTemp.createTempSync('rc_v19_diag_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });
    final log = RelayChatDiagnosticsLog();
    log.attachStorageDir(tmp.path);
    log.record('INFO', 'net', 'Connected for alice@example.com');
    log.recordCrash('test', StateError('crash nsec1qqqqqqqqqqqqqqqqqqqqqqqqq'));
    final exported = await log.exportSanitizedBundle(
      summary: 'Export for bob@example.com',
    );
    expect(exported, isNotNull);
    final content = File(exported!).readAsStringSync();
    expect(content, isNot(contains('alice@example.com')));
    expect(content, isNot(contains('bob@example.com')));
    expect(content, isNot(contains('nsec1')));

    log.purgeAll();
    expect(log.entries, isEmpty);
    expect(File('${tmp.path}/diagnostics.log').existsSync(), isFalse);
    expect(File('${tmp.path}/last_crash.json').existsSync(), isFalse);

    // #48: Static bilingual guard across all view files in lib/src
    final srcDir = Directory('lib/src');
    final hardTextRe = RegExp(r"\bText\('[^']*[\u4e00-\u9fff]");
    final hardAttrRe = RegExp(
      r"\b(?:tooltip|hintText|labelText):\s*'[^']*[\u4e00-\u9fff]",
    );
    final offenders = <String>[];
    for (final ent in srcDir.listSync().whereType<File>()) {
      if (!ent.path.endsWith('.dart')) continue;
      final name = ent.path.split(Platform.pathSeparator).last;
      if (name == 'l10n.dart' || name == 'wechat_theme.dart') continue;
      final text = ent.readAsStringSync();
      if (hardTextRe.hasMatch(text) || hardAttrRe.hasMatch(text)) {
        offenders.add(name);
      }
    }
    expect(
      offenders,
      isEmpty,
      reason: 'Hardcoded CJK literals found in $offenders',
    );
  });

  testWidgets(
    'Issues #47 & #49 UI: Ctrl+K quick chat switcher, image drop preview dialog, and persistent GlitchTip DSN controls',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final gw = InMemoryMultiPlaneGateway();
      addTearDown(gw.close);
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gw));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('onboarding-display-name')),
        'DesktopAlice',
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      final chatsView = tester.widget<ChatsView>(find.byType(ChatsView));
      final store = chatsView.store;
      final ctrl = store.controller;
      final bob = 'b' * 64;
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: bob,
        name: 'SummitBob',
      );
      final dm = (await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'SummitBob',
        invitees: [bob],
      ))!;
      await ctrl.openSavedMessages();
      await tester.pumpAndSettle();

      // #49: Press Ctrl+K -> Quick Switcher opens -> filter & jump to SummitBob
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('quick-switcher-dialog')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('quick-switcher-input')),
        'Summit',
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(Key('quick-switch-item-${dm.conversationId}')),
      );
      await tester.pumpAndSettle();
      expect(ctrl.selectedConversationId, dm.conversationId);

      // #49: Drag-and-drop an image opens Image Send Preview dialog with caption
      final imgDir = Directory.systemTemp.createTempSync('rc_drop49_');
      addTearDown(() {
        if (imgDir.existsSync()) imgDir.deleteSync(recursive: true);
      });
      final imgFile = File('${imgDir.path}/ridge.jpg')
        ..writeAsBytesSync(Uint8List(32));
      store.mediaBridge.emitDroppedFile(imgFile.path);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('image-send-preview-dialog')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('image-preview-caption-input')),
        'Camp sunset',
      );
      await tester.tap(find.byKey(const Key('image-preview-send-btn')));
      await tester.pumpAndSettle();
      expect(
        ctrl
            .effectiveTimelineFor(dm.conversationId)
            .any((m) => m.displayText == 'Camp sunset'),
        isTrue,
      );

      // #47: Persistent GlitchTip DSN save + export button in Me -> Network & Relays
      await tester.tap(find.byKey(const Key('nav-tab-3')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('me-advanced-network-cell')));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-save-sentry-dsn-btn')),
        220,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.enterText(
        find.byKey(const Key('settings-sentry-dsn-input')),
        'https://abc123@glitchtip.example.org/9',
      );
      await tester.tap(find.byKey(const Key('settings-save-sentry-dsn-btn')));
      await tester.pumpAndSettle();
      expect(store.glitchtipDsn, 'https://abc123@glitchtip.example.org/9');
      expect(find.byKey(const Key('settings-export-diag-btn')), findsOneWidget);
      expect(find.byKey(const Key('settings-test-sentry-btn')), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );
}

class _GatedAsrService extends CohereTranscribeNanoService {
  final List<Completer<String>> _gates = <Completer<String>>[];

  void releaseNext(String text) {
    if (_gates.isNotEmpty) {
      _gates.removeAt(0).complete(text);
    }
  }

  @override
  Future<OfflineTranscriptResult> transcribeWavFile(
    String wavPath, {
    String? locale,
    String? modelId,
  }) async {
    final c = Completer<String>();
    _gates.add(c);
    final out = await c.future;
    return OfflineTranscriptResult(
      ok: true,
      text: out,
      backend: 'sherpa-onnx-ffi:sensevoice-small-int8',
    );
  }
}

class _MissingModelAsrService extends CohereTranscribeNanoService {
  @override
  Future<OfflineTranscriptResult> transcribeWavFile(
    String wavPath, {
    String? locale,
    String? modelId,
  }) async => const OfflineTranscriptResult(
    ok: false,
    reason: 'sensevoice_model_missing',
  );
}

class _FakeCohereTranscribeNanoService extends CohereTranscribeNanoService {
  _FakeCohereTranscribeNanoService({required this.transcript});

  final String transcript;
  int calls = 0;
  String? lastModelId;

  @override
  Future<OfflineTranscriptResult> transcribeWavFile(
    String wavPath, {
    String? locale,
    String? modelId,
  }) async {
    calls += 1;
    lastModelId = modelId ?? activeModelId;
    return OfflineTranscriptResult(
      ok: true,
      text: transcript,
      backend: lastModelId == SenseVoiceSmallSpec.modelId
          ? 'sherpa-onnx-ffi:sensevoice-small-int8'
          : 'cohere-transcribe-2.0-nano',
    );
  }
}

class _FlakyFirstInitGateway extends InMemoryMultiPlaneGateway {
  int _eventsSubCalls = 0;

  @override
  Stream<BridgeEvent> get events {
    _eventsSubCalls += 1;
    if (_eventsSubCalls == 1) {
      throw StateError('transient FFI channel failure');
    }
    return super.events;
  }
}
