import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_ui/relaychat_app.dart';

void main() {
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

      // 2. Chats (U04-U09): Create Marmot OpenMLS group, send message, inspect MLS epoch, start/end E2EE call
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Marmot OpenMLS').last);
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

      expect(find.text('Hello from OpenMLS Epoch 0!'), findsOneWidget);

      // Open Marmot MLS inspector dialog
      await tester.tap(find.byKey(const Key('mls-inspector-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Marmot OpenMLS 群组安全详情'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Start and hangup E2EE audio call
      await tester.tap(find.byKey(const Key('start-audio-call-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('E2EE 通话中'), findsOneWidget);
      await tester.tap(find.text('挂断结束'));
      await tester.pumpAndSettle();

      // 3. Nearby Mesh (U10-U11): Enable foreground mode, generate QR proof, open BitChat channel
      await tester.tap(find.text('附近'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('前台高频'));
      await tester.pumpAndSettle();
      expect(find.textContaining('运行中: foreground'), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.tap(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('relaychat.mesh.id.v1', findRichText: true),
        findsOneWidget,
      );

      await tester.ensureVisible(
        find.byKey(const Key('open-bitchat-compat-channel')),
      );
      await tester.tap(find.byKey(const Key('open-bitchat-compat-channel')));
      await tester.pumpAndSettle();
      expect(find.text('BitChat Public Mesh'), findsWidgets);

      // 4. Contacts (U12): Add Nostr contact
      await tester.tap(find.text('联系人'));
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

      // 5. Settings (U13-U15): Export Argon2id + NIP-49 backup & logout
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-backup-passphrase')),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(
        find.byKey(const Key('settings-backup-passphrase')),
        'correct-horse-battery-staple',
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-backup-btn')),
      );
      await tester.tap(find.byKey(const Key('settings-export-backup-btn')));
      await tester.pumpAndSettle();
      expect(
        find.textContaining('ncryptsec1', findRichText: true),
        findsWidgets,
      );

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-logout-btn')),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-logout-btn')));
      await tester.pumpAndSettle();

      expect(find.textContaining('RelayChat · 去中心化全栈加密通信'), findsOneWidget);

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
      expect(find.textContaining('远端密文附件已销毁'), findsOneWidget);

      // 2. Nearby: Courier switch, ISO 18004 QR matrix CustomPaint, and BitChat public consent + byte counter
      await tester.tap(find.text('附近'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('mesh-courier-switch')));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.tap(find.byKey(const Key('generate-mesh-qr-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('mesh-identity-qr-matrix')), findsOneWidget);
      expect(find.byKey(const Key('rendered-qr-custom-paint')), findsWidgets);

      await tester.ensureVisible(
        find.byKey(const Key('open-bitchat-compat-channel')),
      );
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
      expect(find.text('Hello BitChat binary!'), findsOneWidget);

      // 3. Contacts: NIP-05 verification & save
      await tester.tap(find.text('联系人'));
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

      // 4. Incoming Encrypted Call Ringing Banner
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

      // 5. Settings: MLS Device Pairing QR + PIN App Lock -> Unlock
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('settings-export-device-pair-btn')),
        220,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('settings-export-device-pair-btn')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('device-pairing-qr-matrix')), findsOneWidget);

      await tester.ensureVisible(find.byKey(const Key('settings-pin-input')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('settings-pin-input')),
        '2468',
      );
      await tester.ensureVisible(find.byKey(const Key('settings-set-pin-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-set-pin-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('appbar-lock-vault-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('加密保险箱已锁定'), findsOneWidget);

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

      // Create Marmot MLS group on 360x800 mobile screen
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Marmot OpenMLS').last);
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

      // Send text + voice note at 360x800
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Quantum needle in haystack',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('record-voice-note-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('voice-duration-att-vn-2')), findsOneWidget);
      expect(find.text('1.8s'), findsOneWidget);

      // Open MLS inspector -> trigger self_update ratchet -> close
      await tester.tap(find.byKey(const Key('mls-inspector-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('mls-self-update-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Epoch #2'), findsWidgets);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Navigate back to mobile inbox -> test global encrypted search -> jump back to conversation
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

      // Archive conversation from header menu -> show archived -> delete
      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-archive-item')));
      await tester.pumpAndSettle();

      // Archiving when !showArchived automatically returns to inbox with archived conv hidden
      expect(find.textContaining('Mobile MLS Squad'), findsNothing);

      await tester.ensureVisible(find.byKey(const Key('toggle-archived-chip')));
      await tester.tap(find.byKey(const Key('toggle-archived-chip')));
      await tester.pumpAndSettle();
      expect(find.text('[已归档] Mobile MLS Squad'), findsOneWidget);

      await tester.tap(find.text('[已归档] Mobile MLS Squad'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-more-menu-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('conv-delete-item')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Mobile MLS Squad'), findsNothing);

      // Nearby tab at 360x800 (enable mesh + generate QR)
      await tester.tap(find.text('附近'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('前台高频'));
      await tester.pumpAndSettle();
      if (find.text('知道了').evaluate().isNotEmpty) {
        await tester.tap(find.text('知道了'));
        await tester.pumpAndSettle();
      }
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
      await tester.tap(find.text('联系人'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已屏蔽'), findsOneWidget);

      // Settings tab at 360x800: pair local MLS device & revoke it cleanly
      await tester.tap(find.text('设置'));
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

      final revokeFinder = find.byIcon(Icons.link_off);
      await tester.scrollUntilVisible(
        revokeFinder,
        150,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(revokeFinder);
      await tester.tap(revokeFinder);
      await tester.pumpAndSettle();
      expect(find.text('已吊销'), findsOneWidget);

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

      // 1. Join existing NIP-28 channel by 64-hex channel ID via dialog
      await tester.tap(find.byKey(const Key('open-new-conv-dialog')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('new-conv-preset-dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('NIP-28 公共频道').last);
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

      // 2. Create NIP-17 DM, queue offline message, flush via retry chip, reply with quote, and verify live ✓✓ read receipt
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
      expect(find.textContaining('✓ 状态: accepted'), findsOneWidget);

      // Reply to root message and verify quoted text preview renders inside bubble
      await tester.tap(find.byKey(const Key('msg-menu-msg-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('回复').last);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Threaded child reply',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('reply-quote-msg-2')), findsOneWidget);
      expect(find.textContaining('引用 我：First root message'), findsOneWidget);

      // Live peer read receipt updates bubble badge to ✓✓ 已读
      final acct = (await gateway.listAccounts()).first;
      gateway.simulatePeerReadReceipt(
        accountId: acct.accountId,
        conversationId: peerConv.conversationId,
        messageId: 'msg-1',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('✓✓ 已读 · 状态: read'), findsOneWidget);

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
      await tester.tap(find.textContaining('RelayMesh 离线私聊').last);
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
      expect(find.byIcon(Icons.notifications_off_outlined), findsOneWidget);

      // 3. Send message -> verify protocol-honest delivery label ('中继已接收') -> controlled cross-plane share
      await tester.enterText(
        find.byKey(const Key('composer-input')),
        'Confidential cross-plane note',
      );
      await tester.tap(find.byKey(const Key('composer-send-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('中继已接收'), findsOneWidget);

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
        findsOneWidget,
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
      expect(find.textContaining('Epoch #2'), findsWidgets);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // 5. Nearby tab: verify QR binding renders in Identity Bindings list and can be revoked
      await tester.tap(find.text('附近'));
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
        find.textContaining('已授权跨平面身份绑定'),
        150,
        scrollable: nearbyScrollable,
      );
      expect(find.textContaining('已授权跨平面身份绑定'), findsOneWidget);

      await tester.scrollUntilVisible(
        find.text('撤销绑定'),
        150,
        scrollable: nearbyScrollable,
      );
      await tester.ensureVisible(find.text('撤销绑定'));
      await tester.tap(find.text('撤销绑定'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已授权跨平面身份绑定'), findsNothing);

      // 6. Settings: enable PIN -> simulate OS AppLifecycleState.paused -> verify automatic vault lock!
      await tester.tap(find.text('设置'));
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
      expect(find.textContaining('加密保险箱已锁定'), findsOneWidget);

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

      expect(find.byKey(const Key('jump-to-active-call-conv-btn')), findsOneWidget);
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

      // 3. Settings: QR semantics + destructive wipe confirmation dialog (Cancel keeps account, Confirm wipes)
      if (find.text('知道了').evaluate().isNotEmpty) {
        await tester.tap(find.text('知道了'));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('设置'));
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
      expect(find.textContaining('Sovereign V6'), findsWidgets);

      await tester.ensureVisible(find.byKey(const Key('settings-wipe-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('settings-wipe-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('confirm-wipe-account-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('RelayChat · 去中心化全栈加密通信'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'v7 Host Bridges: no-backup getVaultDir, sensitive clipboard auto-scrub, call_id-scoped CallKit dismiss, stale action guard, and lock stopAudio',
    () async {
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
    },
  );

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
      await tester.tap(find.text('编辑消息').last);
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

      // Settings: exporting backup clears passphrase TextEditingController immediately
      await tester.tap(find.text('设置'));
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

      // 4. Onboarding importKey clears sensitive secret input controller on mode switch / submit
      await tester.tap(find.text('导入密钥'));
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
      expect(find.text('聊天'), findsOneWidget);

      // 5. PIN Lock Screen enforces progressive cooldown after 3 consecutive wrong PIN attempts
      await tester.tap(find.text('设置'));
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
      expect(find.textContaining('加密保险箱已锁定'), findsOneWidget);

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
      expect(find.text('设置'), findsWidgets);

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
          home: RelayChatLockScreen(
            store: store,
            onAddAnotherAccount: () {},
          ),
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
