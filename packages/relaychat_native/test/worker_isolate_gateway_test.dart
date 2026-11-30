import 'dart:async';
import 'dart:io';

import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_native/relaychat_native.dart';
import 'package:test/test.dart';

import 'support/relay.dart';

void main() {
  late LocalRelay relay;

  setUpAll(() async => relay = await LocalRelay.start());
  tearDownAll(() => relay.close());

  test(
      'persistent WorkerIsolateEngineGateway pushes reactive NIP-17, OpenMLS, and RelayMesh events without polling',
      () async {
    final dirAlice = await Directory.systemTemp.createTemp('rc_worker_alice_');
    final dirBob = await Directory.systemTemp.createTemp('rc_worker_bob_');
    addTearDown(() async {
      await dirAlice.delete(recursive: true).catchError((Object _) => dirAlice);
      await dirBob.delete(recursive: true).catchError((Object _) => dirBob);
    });

    final gwAlice = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dirAlice.path,
    );
    final gwBob = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dirBob.path,
    );
    addTearDown(() async {
      await gwAlice.close();
      await gwBob.close();
    });

    final ctrlAlice = RelayChatController(gwAlice);
    final ctrlBob = RelayChatController(gwBob);
    addTearDown(() async {
      await ctrlAlice.dispose();
      await ctrlBob.dispose();
    });

    final endpoints = EndpointConfig(
      relays: [relay.url],
      dmRelays: [relay.url],
    );
    await ctrlAlice.createNostrAccount(
      displayName: 'AliceWorker',
      endpoints: endpoints,
    );
    await ctrlBob.createNostrAccount(
      displayName: 'BobWorker',
      endpoints: endpoints,
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final bobPubkey = ctrlBob.activeAccount!.nostrPublicKey!;

    // 1. Alice creates NIP-17 DM to Bob and sends a message; Bob's reactive Event-Pump Isolate
    // updates Bob's controller state WITHOUT polling!
    final bobReceived = Completer<void>();
    ctrlBob.addListener(() {
      for (final c in ctrlBob.allConversations) {
        if (c.plane == 'nostr' &&
            c.kind == 'direct' &&
            !bobReceived.isCompleted) {
          bobReceived.complete();
        }
      }
    });

    await ctrlAlice.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Bob',
      invitees: [bobPubkey],
    );
    await ctrlAlice
        .sendComposerText('Reactive push from Persistent Worker Isolate!');

    await bobReceived.future.timeout(const Duration(seconds: 6));
    final bobDm = ctrlBob.allConversations
        .firstWhere((c) => c.plane == 'nostr' && c.kind == 'direct');
    await ctrlBob.selectConversation(bobDm.conversationId);
    expect(
      ctrlBob.timelineFor(bobDm.conversationId).single.decryptedBody,
      'Reactive push from Persistent Worker Isolate!',
    );

    // 2. Marmot OpenMLS encrypted group: Bob publishes KeyPackage (kind 443), Alice creates MLS group
    final kpRef = await ctrlBob.publishMlsKeyPackage();
    expect(kpRef, isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 150));

    final mlsGroup = await ctrlAlice.createConversation(
      plane: 'marmot',
      cryptoSuite: 'marmot',
      kind: 'group',
      title: 'Rust+Dart MLS Squad',
      invitees: [bobPubkey],
    );
    expect(mlsGroup, isNotNull);
    await ctrlAlice.sendComposerText('Hello inside OpenMLS RFC 9420 group!');

    // Wait for Bob to receive Welcome + group message reactively
    await Future<void>(() async {
      while (true) {
        final mls = ctrlBob.allConversations
            .where((c) => c.plane == 'marmot')
            .firstOrNull;
        if (mls != null) {
          await ctrlBob.selectConversation(mls.conversationId);
          if (ctrlBob.timelineFor(mls.conversationId).any((m) =>
              m.decryptedBody == 'Hello inside OpenMLS RFC 9420 group!')) {
            return;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }).timeout(const Duration(seconds: 6));

    // 3. Out-of-band Mesh QR proof generation & verification
    final bobQr = await ctrlBob.generateMeshIdentityQr();
    expect(bobQr, isNotNull);
    final verifiedPeer = await ctrlAlice.verifyPeerMeshQr(bobQr!);
    expect(verifiedPeer, isNotNull);
    expect(verifiedPeer!.trust, 'verified');

    // 4. Portable Argon2id Vault Backup export & restore round-trip
    final aliceNpub = ctrlAlice.activeAccount!.npub!;
    final backup = await ctrlAlice.exportBackup('worker-isolate-passphrase');
    expect(backup, isNotNull);
    expect(backup!.encryptedBundle.length, greaterThan(200));
    expect(backup.ncryptsec, startsWith('ncryptsec1'));

    await ctrlBob.restoreBackup(
      passphrase: 'worker-isolate-passphrase',
      encryptedBundle: backup.encryptedBundle,
    );
    expect(ctrlBob.activeAccount!.npub, aliceNpub);
  });
}
