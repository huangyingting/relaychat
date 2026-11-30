// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart' as legacy_material;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_native/relaychat_native.dart';
import 'package:relaychat_ui/native_demo.dart';
import 'package:relaychat_ui/relaychat_app.dart';

void main() {
  testWidgets(
    'RelayChatRootApp boots into U01-U03 Onboarding and transitions to 4-tab shell on account creation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final gateway = InMemoryMultiPlaneGateway();
      await tester.pumpWidget(RelayChatRootApp(gatewayOverride: gateway));
      await tester.pumpAndSettle();

      expect(find.textContaining('RelayChat · 去中心化全栈加密通信'), findsOneWidget);
      expect(find.byKey(const Key('onboarding-submit-button')), findsOneWidget);

      await tester.ensureVisible(
        find.byKey(const Key('onboarding-submit-button')),
      );
      await tester.tap(find.byKey(const Key('onboarding-submit-button')));
      await tester.pumpAndSettle();

      expect(find.text('聊天'), findsOneWidget);
      expect(find.text('附近'), findsOneWidget);
      expect(find.text('联系人'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  test('RelayChatStore runs end-to-end against real Rust librelaychat_nostr.so via WorkerIsolateEngineGateway', () async {
    final tempDir = await Directory.systemTemp.createTemp(
      'relaychat_store_ffi_',
    );
    final gw = await WorkerIsolateEngineGateway.open(dataDir: tempDir.path);
    final ctrl = RelayChatController(gw);
    final store = RelayChatStore(ctrl);
    try {
      await ctrl.initialize();
      expect(
        File('${tempDir.path}/relaychat_client.sqlite3').existsSync(),
        isTrue,
      );
      expect(File('${tempDir.path}/vault.key').existsSync(), isTrue);
      expect(ctrl.activeAccount, isNull);

      await ctrl.createLocalMeshAccount(displayName: 'Native Vault Node');
      expect(ctrl.activeAccount?.displayName, 'Native Vault Node');
      expect(ctrl.activeAccount?.meshFingerprint.length, 64);

      final conv = await ctrl.createConversation(
        plane: 'relaymesh',
        cryptoSuite: 'public',
        kind: 'channel',
        title: 'nearby-general',
      );
      expect(conv?.title, '#nearby-general');
    } finally {
      store.dispose();
      await ctrl.dispose();
      await gw.close();
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    }
  });

  testWidgets(
    'legacy NativeRelayChat remains functional for P0 compatibility',
    (tester) async {
      await tester.pumpWidget(
        const legacy_material.MaterialApp(home: NativeRelayChat()),
      );
      await tester.pump();
      expect(
        find.textContaining('identity and history are memory-only'),
        findsOneWidget,
      );
      expect(find.text('Create ephemeral identity'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
