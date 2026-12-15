import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_native/relaychat_native.dart';
import 'package:relaychat_ui/relaychat_app.dart';

Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 12),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
    if (predicate()) return;
  }
  fail('Timed out after $timeout waiting for real-engine UI condition');
}

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Real-engine Flutter UI E2E: RelayChatRootApp + live librelaychat_nostr.so full lifecycle (create, chat, PIN lock/unlock, privacy curtain, restart recovery)',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tempDir = await Directory.systemTemp.createTemp('rc_ui_e2e_');
      addTearDown(() async {
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      final kekB64 = base64Encode(
        Uint8List.fromList(List<int>.generate(32, (i) => 100 + i)),
      );

      // --- Session 1: Cold boot into onboarding, create real offline vault account, send message, set PIN, lock ---
      late WorkerIsolateEngineGateway gw1;
      await tester.runAsync(() async {
        gw1 = await WorkerIsolateEngineGateway.open(
          dataDir: tempDir.path,
          vaultKekBase64: kekB64,
        );
      });

      await tester.pumpWidget(
        RelayChatRootApp(gatewayOverride: gw1, dataDir: tempDir.path),
      );
      await _pumpUntil(
        tester,
        () => find
            .byKey(const Key('onboarding-submit-button'))
            .evaluate()
            .isNotEmpty,
      );

      // Expand login modes & select Offline Mesh mode so CI tests never contact public Nostr relays.
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-toggle-login-methods')),
      );
      await tester.tap(
        find.byKey(const Key('onboarding-toggle-login-methods')),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.ensureVisible(find.text('无网离线使用'));
      await tester.tap(find.text('无网离线使用'));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await _pumpUntil(
        tester,
        () =>
            find.text('消息').evaluate().isNotEmpty &&
            find.text('我').evaluate().isNotEmpty,
      );

      // Verify privacy curtain activates on background lifecycle transitions and clears on resume.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('app-privacy-curtain')), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byKey(const Key('app-privacy-curtain')), findsNothing);

      // Drive real Rust vault operations through the live gateway: create channel, send message, set PIN & lock.
      await tester.runAsync(() async {
        final accts = await gw1.listAccounts();
        expect(accts, hasLength(1));
        final acct = accts.single;
        final conv = await gw1.createConversation(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          plane: 'relaymesh',
          cryptoSuite: 'public',
          kind: 'channel',
          title: 'e2e-real-room',
        );
        await gw1.sendTextMessage(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: conv.conversationId,
          clientId: 'e2e-ui-msg-1',
          text: 'Real FFI UI persistence payload',
        );
        await gw1.setAccountPin(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          pin: '246810',
        );
        await gw1.lockAccount(acct.accountId);
      });

      // Unmount Session 1 & close gateway cleanly.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(() => gw1.close());

      // --- Session 2: Cold restart against the SAME dataDir + KEK recovers locked vault ---
      late WorkerIsolateEngineGateway gw2;
      await tester.runAsync(() async {
        gw2 = await WorkerIsolateEngineGateway.open(
          dataDir: tempDir.path,
          vaultKekBase64: kekB64,
        );
      });

      await tester.pumpWidget(
        RelayChatRootApp(gatewayOverride: gw2, dataDir: tempDir.path),
      );
      await _pumpUntil(
        tester,
        () => find.byKey(const Key('pin-unlock-input')).evaluate().isNotEmpty,
      );

      // Unlock the real encrypted SQLite vault via RelayChatLockScreen UI.
      await tester.enterText(
        find.byKey(const Key('pin-unlock-input')),
        '246810',
      );
      await tester.tap(find.byKey(const Key('pin-unlock-btn')));
      await _pumpUntil(
        tester,
        () =>
            find.byKey(const Key('pin-unlock-input')).evaluate().isEmpty &&
            find.textContaining('e2e-real-room').evaluate().isNotEmpty,
      );

      // Tear down Session 2 cleanly.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(() => gw2.close());
    },
  );
}
