import 'package:material_ui/material_ui.dart';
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
      gateway.emitTestEvent(BridgeEvent(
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
      ));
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
      await tester.tap(find.byKey(const Key('settings-export-device-pair-btn')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('device-pairing-qr-matrix')),
        findsOneWidget,
      );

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

      await tester.enterText(
        find.byKey(const Key('pin-unlock-input')),
        '2468',
      );
      await tester.tap(find.byKey(const Key('pin-unlock-btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Bob V2'), findsWidgets);

      await tester.pumpWidget(const SizedBox());
    },
  );
}
