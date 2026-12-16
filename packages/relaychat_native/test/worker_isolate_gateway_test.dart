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
    // Round-3 #1/#2: Bob's unsolicited DM starts as a Message Request; accepting Alice
    // allows Alice's subsequent OpenMLS group Welcome to join automatically.
    expect(ctrlBob.isConversationMessageRequest(bobDm), isTrue);
    await ctrlBob.acceptMessageRequest(bobDm);
    expect(ctrlBob.isConversationMessageRequest(bobDm), isFalse);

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
    await c1.createNostrAccount(
        displayName: 'PrimaryDev', endpoints: endpoints);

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
    final fetched =
        await c1.fetchPeerProfile(c1.activeAccount!.nostrPublicKey!);
    expect(fetched?.displayName, 'Primary Verified');

    await c1.publishNip65RelayPolicy([
      RelayPolicyEntry(url: relay.url, read: true, write: true),
    ]);
    final pol =
        await c1.fetchNip65RelayPolicy(c1.activeAccount!.nostrPublicKey!);
    expect(pol.any((r) => r.url == relay.url), isTrue);

    // 3. MLS multi-device pairing across two separate encrypted vaults
    // Exporting keys when PIN is configured must require currentPin (Alert #8).
    await c1.exportMlsDevicePairing(includeAccountKeys: true);
    expect(c1.errorMessage, isNotNull);
    final pairToken = await c1.exportMlsDevicePairing(
      includeAccountKeys: true,
      currentPin: '9182',
    );
    expect(pairToken, isNotNull);
    expect(pairToken!.startsWith('relaychat-pair-v2:'), isTrue);
    final pairCode = c1.lastDevicePairingCode;
    expect(pairCode, isNotNull);
    expect(pairToken.contains(pairCode!), isFalse);
    await c2.acceptMlsDevicePairing(pairToken, passphrase: pairCode);
    expect(c2.activeAccount?.nostrPublicKey, c1.activeAccount?.nostrPublicKey);

    // 4. Courier opt-in toggle on real Rust engine
    await c1.setMeshCourierOptIn(true);
    expect(c1.mesh.courierEnabled, isTrue);

    // 5. Pass 8: >64 KiB PCM voice note over WorkerIsolate (4 MiB cap), WAV 32-bar waveform,
    //    archive/delete conversation, local device revoke, OpenMLS self_update, and maintenanceSweep
    final meshDm = await c1.createConversation(
      plane: 'relaymesh',
      cryptoSuite: 'noise',
      kind: 'direct',
      title: 'Offline Voice Peer',
      invitees: ['d' * 64],
    );
    // 49,050 bytes of raw 16-bit PCM -> 65,400 chars Base64 (~65.6 KiB JSON > old 64 KiB Dart FFI cap)
    // while WAV size is 49,094 bytes (<= 49,152-byte offline BLE GATT inline attachment cap).
    final pcmSamples = List<int>.generate(
      49050,
      (i) => ((i * 37) & 0xff),
    );
    final encodedLargePcm =
        UriData.fromBytes(pcmSamples).uri.toString().split(',').last;
    expect(encodedLargePcm.length, greaterThan(65350));

    c1.setDisappearingTtlMs(1000);
    await c1.sendVoiceNoteMessage(
      pcmBase64: encodedLargePcm,
      sampleRateHz: 16000,
      durationMs: 1532,
    );
    expect(c1.errorMessage, isNull);
    final vnItem = c1.timelineFor(meshDm!.conversationId).single;
    expect(vnItem.attachments.single.waveform.length, 32);
    expect(vnItem.attachments.single.durationMs, greaterThan(1500));
    expect(vnItem.expiresAtMs, isNotNull);

    await Future<void>.delayed(const Duration(milliseconds: 1100));
    // Either the engine's 5s background sweeper_task already purged the expired
    // voice note during the sleep, or this explicit sweep purges it now.
    final purged = await c1.sweepExpiredMessages();
    expect(purged, greaterThanOrEqualTo(0));
    expect(c1.timelineFor(meshDm.conversationId), isEmpty);
    c1.setDisappearingTtlMs(null);

    await c1.archiveConversation(meshDm.conversationId, archived: true);
    expect(
      c1.filteredConversations
          .any((c) => c.conversationId == meshDm.conversationId),
      isFalse,
    );
    await c1.setShowArchived(true);
    expect(
      c1.filteredConversations
          .any((c) => c.conversationId == meshDm.conversationId && c.archived),
      isTrue,
    );
    await c1.deleteConversation(meshDm.conversationId);
    expect(
      c1.allConversations.any((c) => c.conversationId == meshDm.conversationId),
      isFalse,
    );

    await c1.refreshPairedDevices();
    final nonCurrent = c1.localDevices.where((d) => !d.current).firstOrNull;
    if (nonCurrent != null) {
      await c1.revokeLocalPairedDevice(nonCurrent.deviceId);
      expect(
        c1.localDevices
            .firstWhere((d) => d.deviceId == nonCurrent.deviceId)
            .revoked,
        isTrue,
      );
    }

    // 6. v4 FFI: NIP-28 public channel (kind 40/42) live sync, outbox_flush, and idempotency_conflict
    final ch1 = await c1.createConversation(
      plane: 'nostr',
      cryptoSuite: 'public',
      kind: 'channel',
      title: 'Sovereign Dev Room',
    );
    expect(ch1, isNotNull);
    expect(ch1!.externalId.length, 64);

    final ch2 = await c2.createConversation(
      plane: 'nostr',
      cryptoSuite: 'public',
      kind: 'channel',
      invitees: [ch1.externalId],
    );
    expect(ch2, isNotNull);
    expect(ch2!.externalId, ch1.externalId);

    c1.acceptPublicBroadcastConsent();
    await c1.selectConversation(ch1.conversationId);
    await c1.sendComposerText('Hello NIP-28 kind 42 over WorkerIsolate!');

    await Future<void>(() async {
      while (true) {
        await c2.selectConversation(ch2.conversationId);
        if (c2.timelineFor(ch2.conversationId).any((m) =>
            m.decryptedBody == 'Hello NIP-28 kind 42 over WorkerIsolate!')) {
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }).timeout(const Duration(seconds: 6));

    final acct1 = c1.activeAccount!;
    await gw1.sendTextMessage(
      accountId: acct1.accountId,
      sessionGeneration: acct1.sessionGeneration,
      conversationId: ch1.conversationId,
      clientId: 'cid-ffi-v4-idem',
      text: 'Idempotent FFI check',
    );
    await expectLater(
      gw1.sendTextMessage(
        accountId: acct1.accountId,
        sessionGeneration: acct1.sessionGeneration,
        conversationId: ch1.conversationId,
        clientId: 'cid-ffi-v4-idem',
        text: 'Different FFI text!',
      ),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'failure',
          MessagingFailure.idempotencyConflict,
        ),
      ),
    );

    final flushRes = await c1.flushPendingOutbox();
    expect(flushRes, isNotNull);
    expect(flushRes!.remaining, 0);

    // 7. v5 FFI: conversations_pin / conversations_mute, mesh_list_bindings / mesh_revoke_binding,
    //    and messages_share_cross_plane (permission_required guard + confirmed share)
    await c1.pinConversation(ch1.conversationId, pinned: true);
    await c1.muteConversation(ch1.conversationId, muted: true);
    final pinnedConv = c1.allConversations
        .firstWhere((c) => c.conversationId == ch1.conversationId);
    expect(pinnedConv.pinned, isTrue);
    expect(pinnedConv.muted, isTrue);

    final c2Qr = await gw2.generateMeshQr(
      accountId: c2.activeAccount!.accountId,
      sessionGeneration: c2.activeAccount!.sessionGeneration,
      includeNostrBinding: true,
    );
    await gw1.verifyMeshQr(
      accountId: c1.activeAccount!.accountId,
      sessionGeneration: c1.activeAccount!.sessionGeneration,
      qrJson: c2Qr,
      consentNostrBinding: true,
    );
    await c1.refreshIdentityBindings();
    expect(c1.identityBindings, isNotEmpty);
    final bId = c1.identityBindings.first.bindingId;
    await c1.revokeIdentityBinding(bId);
    expect(c1.identityBindings.any((b) => b.bindingId == bId), isFalse);

    final relayMeshTarget = await c1.createConversation(
      plane: 'relaymesh',
      cryptoSuite: 'noise',
      kind: 'direct',
      title: 'Mesh Share Target',
      invitees: [c2.activeAccount!.meshFingerprint],
    );
    final srcMessage = c1.timelineFor(ch1.conversationId).first;
    await expectLater(
      gw1.shareMessageCrossPlane(
        accountId: c1.activeAccount!.accountId,
        sessionGeneration: c1.activeAccount!.sessionGeneration,
        sourceMessageId: srcMessage.messageId,
        targetConversationId: relayMeshTarget!.conversationId,
        clientId: 'cid-v5-share-denied',
        audienceConfirmed: false,
      ),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'failure',
          MessagingFailure.permissionRequired,
        ),
      ),
    );
    await c1.shareMessageCrossPlane(
      sourceMessageId: srcMessage.messageId,
      targetConversationId: relayMeshTarget.conversationId,
      audienceConfirmed: true,
    );
    expect(c1.errorMessage, isNull);
    expect(c1.timelineFor(relayMeshTarget.conversationId), isNotEmpty);

    // 8. v7+ FFI: 4-lane concurrent execution (Media + Sync + Command + Realtime)
    //    without head-of-line blocking + PIN re-auth on backup export + brute-force cooldown
    await expectLater(
      gw1.exportBackup(
        accountId: c1.activeAccount!.accountId,
        sessionGeneration: c1.activeAccount!.sessionGeneration,
        passphrase: 'v7-heavy-argon2id-passphrase',
      ),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'failure',
          MessagingFailure.accountLocked,
        ),
      ),
    );
    final concurrentFutures = await Future.wait<Object?>([
      gw1.exportBackup(
        accountId: c1.activeAccount!.accountId,
        sessionGeneration: c1.activeAccount!.sessionGeneration,
        passphrase: 'v7-heavy-argon2id-passphrase',
        currentPin: '9182',
      ),
      gw1.runDiagnostics(
        accountId: c1.activeAccount!.accountId,
        sessionGeneration: c1.activeAccount!.sessionGeneration,
      ),
      gw1.sendTextMessage(
        accountId: c1.activeAccount!.accountId,
        sessionGeneration: c1.activeAccount!.sessionGeneration,
        conversationId: relayMeshTarget.conversationId,
        clientId: 'cid-4lane-concurrent-cmd',
        text: 'Concurrent command lane message',
      ),
      gw1.loadSnapshot(
        accountId: c1.activeAccount!.accountId,
        sessionGeneration: c1.activeAccount!.sessionGeneration,
      ),
      gw1.loadTimeline(
        accountId: c1.activeAccount!.accountId,
        sessionGeneration: c1.activeAccount!.sessionGeneration,
        conversationId: relayMeshTarget.conversationId,
        limit: 500, // clamped to 200 inside Rust FFI
      ),
    ]);
    expect(concurrentFutures[0], isA<BackupExportBundle>());
    expect(concurrentFutures[1], isA<DiagnosticsReport>());
    expect(concurrentFutures[2], isA<OperationReceipt>());
    expect(concurrentFutures[3], isA<EngineStateSnapshot>());
    expect(concurrentFutures[4], isA<TimelinePage>());

    // Lock c1 and trigger 5 wrong PIN attempts -> 6th attempt immediately hits exponential cooldown
    await c1.lockCurrentAccount();
    expect(c1.isAccountLocked, isTrue);
    for (var i = 0; i < 5; i++) {
      await expectLater(
        gw1.unlockAccount(accountId: acct1.accountId, pin: '000$i'),
        throwsA(isA<MessagingException>()),
      );
    }
    await expectLater(
      gw1.unlockAccount(accountId: acct1.accountId, pin: '9182'),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'cooldown failure',
          MessagingFailure.resourceLimit,
        ),
      ),
    );

    // 9. v8 Cohort 09 FFI: control-char libraryPath rejection + oversized accountId invalidArgument mapping
    expect(
      () => resolveNativeLibraryPath(overridePath: '/tmp/bad\u0000lib.so'),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'nul path failure',
          MessagingFailure.nativeUnavailable,
        ),
      ),
    );
    await expectLater(
      gw1.lockAccount('z' * 129),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'oversized account_id failure',
          MessagingFailure.invalidRequest,
        ),
      ),
    );

    // 10. v9 Cohort 09 FFI: verify literal '%' search on unlocked gw2 does not wildcard-dump timeline,
    //     and non-existent account maps to MessagingFailure.notFound cleanly
    final pctHits = await gw2.searchMessages(
      accountId: c2.activeAccount!.accountId,
      sessionGeneration: c2.activeAccount!.sessionGeneration,
      query: '%',
    );
    expect(pctHits, isEmpty);
    await expectLater(
      gw2.lockAccount('missing-v9-account-id'),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'missing account maps to sessionChanged',
          MessagingFailure.sessionChanged,
        ),
      ),
    );
  });

  test(
      'Real Rust FFI (#16 & #17): OpenMLS owner/moderator role checks and <=220B LoRa bridge round-trip',
      () async {
    final dirOwner = await Directory.systemTemp.createTemp('rc_v12_owner_');
    final dirMember = await Directory.systemTemp.createTemp('rc_v12_member_');
    addTearDown(() async {
      await dirOwner.delete(recursive: true).catchError((Object _) => dirOwner);
      await dirMember
          .delete(recursive: true)
          .catchError((Object _) => dirMember);
    });

    final gwOwner = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dirOwner.path,
    );
    final gwMember = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dirMember.path,
    );
    addTearDown(() async {
      await gwOwner.close();
      await gwMember.close();
    });

    final cOwner = RelayChatController(gwOwner);
    final cMember = RelayChatController(gwMember);
    addTearDown(() async {
      await cOwner.dispose();
      await cMember.dispose();
    });

    final endpoints = EndpointConfig(
      relays: [relay.url],
      dmRelays: [relay.url],
    );
    await cOwner.createNostrAccount(displayName: 'Owner', endpoints: endpoints);
    await cMember.createNostrAccount(
      displayName: 'Member',
      endpoints: endpoints,
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));

    // #16: Real Rust OpenMLS promote / demote + non-admin permission denial
    final memberPk = cMember.activeAccount!.nostrPublicKey!;
    final group = await cOwner.createConversation(
      plane: 'marmot',
      cryptoSuite: 'marmot',
      kind: 'group',
      title: 'Admin Role Squad',
    );
    expect(group, isNotNull);
    final ticket =
        await cOwner.createGroupInviteToken(group!.conversationId, maxUses: 1);
    expect(ticket, isNotNull, reason: cOwner.errorMessage);
    expect(await cMember.acceptGroupInviteToken(ticket!.encode()), isTrue,
        reason: cMember.errorMessage);
    MessageItem? request;
    for (var i = 0; i < 60 && request == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final dm = cOwner.allConversations
          .where((c) => c.kind == 'direct' && c.plane == 'nostr')
          .firstOrNull;
      if (dm == null) continue;
      await cOwner.selectConversation(dm.conversationId);
      request = cOwner
          .timelineFor(dm.conversationId)
          .where((m) => RelayChatController.joinNonce(m) == ticket.nonce)
          .firstOrNull;
    }
    expect(request, isNotNull);
    expect(await cOwner.approveGroupRequest(request!), isTrue,
        reason: cOwner.errorMessage);
    expect(await cOwner.approveGroupRequest(request), isFalse);
    await cOwner.selectConversation(group.conversationId);

    await cOwner.modifyGroupMembership(
      conversationId: group.conversationId,
      action: 'promote',
      peer: memberPk,
    );
    expect(cOwner.errorMessage, isNull);
    expect(
      cOwner
          .membersFor(group.conversationId)
          .firstWhere((m) => m.externalId == memberPk)
          .role,
      'moderator',
    );

    await cOwner.modifyGroupMembership(
      conversationId: group.conversationId,
      action: 'demote',
      peer: memberPk,
    );
    expect(
      cOwner
          .membersFor(group.conversationId)
          .firstWhere((m) => m.externalId == memberPk)
          .role,
      'member',
    );

    // Wait for member to sync the group via Welcome, then verify non-admin remove fails with PermissionRequired
    ConversationSummary? memberGroup;
    await Future<void>(() async {
      while (memberGroup == null) {
        memberGroup = cMember.allConversations
            .where((c) => c.plane == 'marmot')
            .firstOrNull;
        if (memberGroup == null) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    }).timeout(const Duration(seconds: 6));

    await expectLater(
      gwMember.modifyMembership(
        accountId: cMember.activeAccount!.accountId,
        sessionGeneration: cMember.activeAccount!.sessionGeneration,
        conversationId: memberGroup!.conversationId,
        action: 'remove',
        peer: cOwner.activeAccount!.nostrPublicKey!,
      ),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'non-admin permissionRequired',
          MessagingFailure.permissionRequired,
        ),
      ),
    );

    // #17: Real Rust <=220B LoRa frame encode -> ingest round-trip + >220B rejection
    final encoded = await cOwner.encodeLoraMessage(
      'Camp2 37.77,-122.41 OK',
      hopTtl: 4,
    );
    expect(encoded, isNotNull);
    expect(encoded!.bytes, lessThanOrEqualTo(220));
    expect(encoded.frameBase64, isNotEmpty);

    final ingested = await cMember.ingestLoraFrame(encoded.frameBase64);
    expect(ingested, isNotNull);
    expect(ingested!.displayText, contains('Camp2 37.77,-122.41 OK'));
    await cMember.selectConversation(ingested.conversationId);
    expect(
      cMember
          .timelineFor(ingested.conversationId)
          .any((m) => m.displayText.contains('Camp2 37.77,-122.41 OK')),
      isTrue,
    );

    // Oversized text (>220B MTU) must be rejected cleanly by real Rust
    await expectLater(
      gwOwner.encodeLoraFrame(
        accountId: cOwner.activeAccount!.accountId,
        sessionGeneration: cOwner.activeAccount!.sessionGeneration,
        text: 'A' * 250,
        hopTtl: 4,
      ),
      throwsA(isA<MessagingException>()),
    );
  });

  test('WorkerIsolateEngineGateway routes commands across 4 non-blocking lanes',
      () {
    expect(
      WorkerIsolateEngineGateway.laneForCommand('attachments_send'),
      'media',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('accounts_backup'),
      'media',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('outbox_flush'),
      'sync',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('accounts_connect_nip46'),
      'sync',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('diagnostics_run'),
      'sync',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('state_snapshot'),
      'realtime',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('calls_encrypt_frame'),
      'realtime',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('settings_get'),
      'realtime',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('mesh_encode_lora_frame'),
      'realtime',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('mesh_ingest_lora_frame'),
      'realtime',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('messages_send_text'),
      'command',
    );
    expect(
      WorkerIsolateEngineGateway.laneForCommand('calls_start'),
      'command',
    );
  });

  test(
      'WorkerIsolateEngineGateway (#56) toggles 25s background sleep mode and closes instantaneously',
      () async {
    final dir = await Directory.systemTemp.createTemp('rc_worker_power_');
    addTearDown(() async {
      await dir.delete(recursive: true).catchError((Object _) => dir);
    });
    final gw = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dir.path,
    );
    expect(gw.isAppBackgrounded, isFalse);
    gw.setAppBackgrounded(true);
    expect(gw.isAppBackgrounded, isTrue);

    final sw = Stopwatch()..start();
    await gw.close();
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(1500));
  });

  test(
      'WorkerIsolateEngineGateway lazily spawns media lane on mobile and reclaims it on background',
      () async {
    final dir = await Directory.systemTemp.createTemp('rc_worker_lazy_');
    addTearDown(() async {
      await dir.delete(recursive: true).catchError((Object _) => dir);
    });
    final gw = await WorkerIsolateEngineGateway.open(
      libraryPath: nativeTestLibrary,
      dataDir: dir.path,
      lazyMediaLane: true,
    );
    addTearDown(gw.close);

    // Starts with 4 isolates (command + sync + realtime + event-pump); media lane deferred.
    expect(gw.activeIsolateCount, 4);

    // Invoking a media-lane command spawns the 5th isolate cleanly.
    final acct = await gw.createLocalMeshAccount(displayName: 'LazyMedia');
    final backup = await gw.exportBackup(
      accountId: acct.accountId,
      sessionGeneration: acct.sessionGeneration,
      passphrase: 'strong-passphrase-123',
    );
    expect(backup.encryptedBundle, isNotEmpty);
    expect(gw.activeIsolateCount, 5);

    // Backgrounding when idle reclaims the media isolate back to 4 isolates.
    gw.setAppBackgrounded(true);
    expect(gw.activeIsolateCount, 4);
  });
}
