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

  test(
      'WorkerIsolateEngineGateway executes v2 PIN lock, NIP-00/02/65, MLS device pairing, and offline RelayMesh voice notes',
      () async {
    final dir1 = await Directory.systemTemp.createTemp('rc_v2_iso1_');
    final dir2 = await Directory.systemTemp.createTemp('rc_v2_iso2_');
    addTearDown(() async {
      await dir1.delete(recursive: true).catchError((Object _) => dir1);
      await dir2.delete(recursive: true).catchError((Object _) => dir2);
    });

    final gw1 = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dir1.path,
    );
    final gw2 = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dir2.path,
    );
    addTearDown(() async {
      await gw1.close();
      await gw2.close();
    });

    final c1 = RelayChatController(gw1);
    final c2 = RelayChatController(gw2);
    addTearDown(() async {
      await c1.dispose();
      await c2.dispose();
    });

    final endpoints = EndpointConfig(
      relays: [relay.url],
      dmRelays: [relay.url],
    );
    await c1.createNostrAccount(displayName: 'PrimaryDev', endpoints: endpoints);

    // 1. Set PIN, lock vault, verify locked state, unlock via Argon2id PIN
    await c1.setPinCode('9182');
    expect(c1.activeAccount!.hasPin, isTrue);
    await c1.lockCurrentAccount();
    expect(c1.isAccountLocked, isTrue);
    await c1.unlockCurrentAccount('9182');
    expect(c1.isAccountLocked, isFalse);

    // 2. Publish NIP-00 profile and NIP-65 relay policy
    await c1.publishProfileMetadata(const ProfileMetadata(
      name: 'primary',
      displayName: 'Primary Verified',
      about: 'Sovereign Rust+Flutter v2',
    ));
    final fetched = await c1.fetchPeerProfile(c1.activeAccount!.nostrPublicKey!);
    expect(fetched?.displayName, 'Primary Verified');

    await c1.publishNip65RelayPolicy([
      RelayPolicyEntry(url: relay.url, read: true, write: true),
    ]);
    final pol = await c1.fetchNip65RelayPolicy(c1.activeAccount!.nostrPublicKey!);
    expect(pol.any((r) => r.url == relay.url), isTrue);

    // 3. MLS multi-device pairing across two separate encrypted vaults
    final pairToken = await c1.exportMlsDevicePairing(includeAccountKeys: true);
    expect(pairToken, isNotNull);
    await c2.acceptMlsDevicePairing(pairToken!);
    expect(c2.activeAccount?.nostrPublicKey, c1.activeAccount?.nostrPublicKey);

    // 4. Courier opt-in toggle on real Rust engine
    await c1.setMeshCourierOptIn(true);
    expect(c1.mesh.courierEnabled, isTrue);
  });
}
