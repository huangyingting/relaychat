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
}
