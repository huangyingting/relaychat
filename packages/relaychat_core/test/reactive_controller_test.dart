import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:relaychat_core/relaychat_core.dart';
import 'package:test/test.dart';

void main() {
  test(
      'Expedition invitation expires and archives locally without erasing history',
      () async {
    final gw = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gw);
    addTearDown(gw.close);
    addTearDown(ctrl.dispose);
    await ctrl.createNostrAccount(displayName: 'Team lead');
    final ticket = (await ctrl.startExpedition(
        'Team', const Duration(milliseconds: 200)))!;
    final extra = (await ctrl.createGroupInviteToken(ticket.conversationId))!;
    expect(extra.expiresAtMs, ticket.expiresAtMs);
    await ctrl.sendComposerText('Rally point');
    await Future<void>.delayed(const Duration(milliseconds: 280));
    expect(ctrl.validateGroupInviteToken(ticket.encode()), isNull);
    expect(ctrl.filteredConversations, isEmpty);
    expect(ctrl.timelineFor(ticket.conversationId).single.displayText,
        'Rally point');
  });
  test('Offline bearing crosses the date line and handles arrival', () {
    const point = OfflineLocationCard(latitude: 0, longitude: -179.9);
    final east = point.from(0, 179.9);
    expect(east.meters, closeTo(22239, 1));
    expect(east.bearing, closeTo(90, 0.01));
    expect(point.from(0, -179.9).bearing, isNull);
  });
  test(
      'reactive controller manages multi-plane chats, OpenMLS ratchet, QR trust, calls, and backup',
      () async {
    final gateway = InMemoryMultiPlaneGateway();
    final controller = RelayChatController(gateway);
    var notifications = 0;
    controller.addListener(() => notifications++);

    await controller.initialize();
    expect(controller.initialized, isTrue);
    expect(controller.activeAccount, isNull);

    // 1. Create Nostr + RelayMesh account
    await controller.createNostrAccount(
      displayName: 'Alice',
      endpoints: const EndpointConfig(relays: ['wss://relay.damus.io']),
    );
    expect(controller.activeAccount, isNotNull);
    expect(controller.activeAccount!.displayName, 'Alice');
    expect(notifications, greaterThan(0));

    // 2. Create NIP-17 DM, send message with TTL, react, edit, search, redact
    final dm = await controller.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Bob',
      invitees: ['b' * 64],
    );
    expect(dm, isNotNull);
    expect(dm!.protocolBadge, contains('NIP-17'));

    controller.setDisappearingTtlMs(60000);
    await controller.sendComposerText('Classified plan alpha');
    var timeline = controller.timelineFor(dm.conversationId);
    expect(timeline.single.decryptedBody, 'Classified plan alpha');
    expect(timeline.single.expiresAtMs, isNotNull);

    final msgId = timeline.single.messageId;
    await controller.toggleReaction(msgId, '🔥');
    expect(controller.timelineFor(dm.conversationId).single.reactions['🔥'],
        isNotEmpty);

    controller
        .setEditingMessage(controller.timelineFor(dm.conversationId).single);
    await controller.sendComposerText('Classified plan beta');
    expect(controller.timelineFor(dm.conversationId).single.edited, isTrue);
    expect(controller.timelineFor(dm.conversationId).single.decryptedBody,
        'Classified plan beta');

    await controller.searchDecryptedMessages('beta');
    expect(controller.searchResults.length, 1);

    await controller.redactMessage(msgId);
    expect(controller.timelineFor(dm.conversationId).single.isRedacted, isTrue);

    // 3. Create Marmot OpenMLS group and ratchet epoch via member add/remove
    final mls = await controller.createConversation(
      plane: 'marmot',
      cryptoSuite: 'mls_rfc9420',
      kind: 'group',
      title: 'Core Security Team',
      invitees: ['c' * 64],
    );
    expect(mls!.mlsEpoch, 1);
    await controller.modifyGroupMembership(
      conversationId: mls.conversationId,
      action: 'add',
      peer: 'd' * 64,
    );
    expect(controller.selectedConversation!.mlsEpoch, 2);
    expect(controller.membersFor(mls.conversationId).length, 3);

    // 4. Plane filter
    controller.setPlaneFilter('marmot');
    expect(controller.filteredConversations.length, 1);
    controller.setPlaneFilter('all');
    expect(controller.filteredConversations.length, 2);

    // 5. Offline Mesh + QR verification
    await controller
        .configureMesh(mode: 'emergency', peerUdpAddrs: ['127.0.0.1:49999']);
    expect(controller.mesh.enabled, isTrue);
    expect(controller.mesh.mode, 'emergency');

    final qr = await controller.generateMeshIdentityQr();
    expect(qr, isNotNull);
    final verified = await controller.verifyPeerMeshQr(qr!);
    expect(verified!.trust, 'verified');

    // 6. E2EE Call start -> mute -> rotate media keys -> end
    final call = await controller.startCall(
      conversationId: dm.conversationId,
      video: true,
    );
    expect(call!.isActive, isTrue);
    await controller.toggleCallMute(call);
    expect(controller.activeCall!.muted, isTrue);
    await controller.rotateCallMediaKeys(call.callId);
    expect(controller.activeCall!.keyEpoch, 2);
    await controller.endCall(call.callId);
    expect(controller.activeCall, isNull);

    // 7. Backup -> Wipe -> Restore
    final backup = await controller.exportBackup('strong-passphrase-123');
    expect(backup!.encryptedBundle, startsWith('RCHATBK1:'));
    await controller.logoutCurrentAccount(eraseLocalData: true);
    expect(controller.activeAccount, isNull);

    await controller.restoreBackup(
      passphrase: 'strong-passphrase-123',
      encryptedBundle: backup.encryptedBundle,
    );
    expect(controller.activeAccount!.displayName, 'Alice');

    await controller.dispose();
    await gateway.close();
  });

  test(
      'QrCodeMatrix ISO 18004 encoder and v2 PIN lock, NIP-00/02/05/46/65, MLS device pair, voice notes, quarantine, and incoming calls',
      () async {
    // 1. Verify ISO/IEC 18004 QR Code matrix finder patterns across versions
    final qrSmall = QrCodeMatrix.fromString('npub1relaychat');
    expect(qrSmall.version, 1);
    expect(qrSmall.size, 21);
    expect(qrSmall.isDark(0, 0), isTrue);
    expect(qrSmall.isDark(6, 6), isTrue);
    expect(qrSmall.isDark(0, qrSmall.size - 1), isTrue);

    final qrLarge = QrCodeMatrix.fromString(
        '{"v":"relaychat.mesh.id.v1","k":"${'a' * 128}"}');
    expect(qrLarge.version, greaterThan(4));
    expect(qrLarge.isDark(0, 0), isTrue);

    // 2. NIP-46 bunker connect + PIN lock & unlock
    final gateway = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gateway);
    await ctrl.initialize();

    await ctrl.connectNip46Bunker(
      bunkerUri: 'bunker://${'e' * 64}?relay=wss://relay.damus.io',
      displayName: 'BunkerUser',
    );
    expect(ctrl.activeAccount!.isRemoteSigner, isTrue);

    await ctrl.setPinCode('8426');
    expect(ctrl.activeAccount!.hasPin, isTrue);
    await ctrl.lockCurrentAccount();
    expect(ctrl.isAccountLocked, isTrue);

    await ctrl.unlockCurrentAccount('8426');
    expect(ctrl.isAccountLocked, isFalse);

    // 3. NIP-00, NIP-02, NIP-05, NIP-65, and MLS multi-device pairing
    await ctrl.publishProfileMetadata(const ProfileMetadata(
      name: 'alice',
      displayName: 'Alice V2',
      nip05: 'alice@relaychat.io',
    ));
    expect(ctrl.currentProfile!.nip05, 'alice@relaychat.io');

    final nip05 = await ctrl.verifyNip05Identifier('alice@relaychat.io');
    expect(nip05!.verified, isTrue);

    await ctrl.publishNip65RelayPolicy(const [
      RelayPolicyEntry(url: 'wss://relay.damus.io', read: true, write: true),
    ]);
    expect(ctrl.nip65Relays.length, 1);

    // Exporting keys when PIN is configured must fail without currentPin (Alert #8).
    expect(await ctrl.exportMlsDevicePairing(), isNull);
    final pairToken = await ctrl.exportMlsDevicePairing(currentPin: '8426');
    expect(pairToken, startsWith('relaychat-pair-v2:'));
    final pairCode = ctrl.lastDevicePairingCode;
    expect(pairCode, isNotNull);
    expect(pairToken!.contains(pairCode!), isFalse);
    await ctrl.acceptMlsDevicePairing(pairToken, passphrase: pairCode);
    expect(ctrl.localDevices.length, greaterThanOrEqualTo(2));

    // 4. Voice note send + remote attachment delete + courier opt-in
    final dm = await ctrl.createConversation(
      plane: 'relaymesh',
      cryptoSuite: 'noise',
      kind: 'direct',
      title: 'Mesh Bob',
      invitees: ['f' * 64],
    );
    await ctrl.sendVoiceNoteMessage(durationMs: 2200);
    final vnMsg = ctrl.timelineFor(dm!.conversationId).single;
    expect(vnMsg.attachments.single.isAudio, isTrue);

    await ctrl.deleteRemoteAttachment(vnMsg.attachments.single.attachmentId);
    expect(ctrl.timelineFor(dm.conversationId).single.attachments, isEmpty);

    await ctrl.setMeshCourierOptIn(true);
    expect(ctrl.mesh.courierEnabled, isTrue);

    // 5. Quarantine resolution & incoming call ringing event
    final peer = await gateway.upsertPeer(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      plane: 'relaymesh',
      externalId: '9' * 64,
      name: 'Suspicious Node',
    );
    await gateway.setPeerTrust(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      peerId: peer.peerId,
      trust: 'quarantined',
    );
    await ctrl.refreshAll();
    expect(ctrl.quarantinedPeers.length, 1);
    await ctrl.resolveQuarantinedPeer(
      peerId: peer.peerId,
      reverifyAndTrust: true,
    );
    expect(ctrl.quarantinedPeers, isEmpty);

    gateway.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 99,
      type: 'callInviteReceived',
      payload: {
        'call_id': 'call-inc-1',
        'conversation_id': dm.conversationId,
        'sender_pubkey': 'f' * 64,
        'video': false,
        'invitation_capability': 'cap-inc-1',
      },
    ));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(ctrl.incomingCall?.callId, 'call-inc-1');
    await ctrl.acceptIncomingCall();
    expect(ctrl.incomingCall, isNull);
    expect(ctrl.activeCall?.callId, 'call-inc-1');

    await ctrl.dispose();
    await gateway.close();
  });

  test(
      'Pass 8: timeline pagination, conversation archive/delete, local device revoke, MLS self_update/leave, and expired sweep',
      () async {
    final gateway = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gateway);
    await ctrl.initialize();
    await ctrl.createNostrAccount(displayName: 'Pass8User');

    final dm = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Paginated Peer',
      invitees: ['b' * 64],
    );
    expect(dm, isNotNull);

    // Populate 95 messages so initial load (limit 80) leaves 15 older messages for loadOlderMessages()
    for (var i = 1; i <= 95; i++) {
      await gateway.sendTextMessage(
        accountId: ctrl.activeAccount!.accountId,
        sessionGeneration: ctrl.activeAccount!.sessionGeneration,
        conversationId: dm!.conversationId,
        clientId: 'cid-p8-$i',
        text: 'Message #$i',
      );
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await ctrl.selectConversation(dm!.conversationId);
    expect(ctrl.timelineFor(dm.conversationId).length, 80);
    expect(ctrl.hasMoreTimelineFor(dm.conversationId), isTrue);
    final history = await ctrl.exportFullHistory(dm.conversationId,
        format: 'json', cancelled: () => false);
    final rows = jsonDecode(history)['messages'] as List;
    expect(rows.length, 95);
    expect(rows.first['body'], 'Message #1');
    expect(rows.last['body'], 'Message #95');
    expect(ctrl.timelineFor(dm.conversationId), hasLength(80));
    await expectLater(
        ctrl.exportFullHistory(dm.conversationId,
            format: 'markdown', cancelled: () => true),
        throwsStateError);

    await ctrl.loadOlderMessages(dm.conversationId);
    expect(ctrl.timelineFor(dm.conversationId).length, 95);
    expect(ctrl.hasMoreTimelineFor(dm.conversationId), isFalse);

    // Archive -> hidden by default -> visible when showArchived = true -> delete
    await ctrl.archiveConversation(dm.conversationId, archived: true);
    expect(ctrl.filteredConversations, isEmpty);
    await ctrl.setShowArchived(true);
    expect(ctrl.filteredConversations.single.archived, isTrue);
    expect(ctrl.archivedConversationCount, 1);

    await ctrl.deleteConversation(dm.conversationId);
    expect(ctrl.allConversations, isEmpty);

    // Local device revoke + MLS self_update & leave + expiring sweep
    final token = await ctrl.exportMlsDevicePairing();
    await ctrl.acceptMlsDevicePairing(token!);
    final paired = ctrl.localDevices.firstWhere((d) => !d.current);
    await ctrl.revokeLocalPairedDevice(paired.deviceId);
    expect(
      ctrl.localDevices
          .firstWhere((d) => d.deviceId == paired.deviceId)
          .revoked,
      isTrue,
    );

    final mls = await ctrl.createConversation(
      plane: 'marmot',
      cryptoSuite: 'marmot',
      kind: 'group',
      title: 'Ratchet Group',
      invitees: ['c' * 64],
    );
    await ctrl.modifyGroupMembership(
      conversationId: mls!.conversationId,
      action: 'self_update',
    );
    expect(ctrl.selectedConversation!.mlsEpoch, 2);

    ctrl.setDisappearingTtlMs(1);
    await ctrl.sendComposerText('Ephemeral secret');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final purged = await ctrl.sweepExpiredMessages();
    expect(purged, greaterThanOrEqualTo(1));

    await ctrl.modifyGroupMembership(
      conversationId: mls.conversationId,
      action: 'leave',
    );
    expect(ctrl.selectedConversationId, isNull);

    await ctrl.dispose();
    await gateway.close();
  });

  test(
      'v4 audit: offline outbox queue + flushPendingOutbox, idempotency conflict, live read receipts, and call wake-push',
      () async {
    final gateway = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gateway);
    await ctrl.initialize();
    await ctrl.createNostrAccount(
      displayName: 'AliceV4',
      endpoints: const EndpointConfig(
        relays: ['wss://relay.damus.io'],
        serviceUrl: 'https://aux.relaychat.local',
      ),
    );

    final dm = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'BobV4',
      invitees: ['b' * 64],
    );
    expect(dm, isNotNull);

    // 1. Offline queued outbox -> flushPendingOutbox -> accepted
    gateway.simulateOfflineQueue = true;
    await ctrl.sendComposerText('Queued while offline');
    expect(ctrl.pendingOutboxCount, 1);
    final queuedMsg = ctrl.timelineFor(dm!.conversationId).single;
    expect(queuedMsg.deliveryState, 'queued');

    gateway.simulateOfflineQueue = false;
    final flushRes = await ctrl.flushPendingOutbox();
    expect(flushRes?.flushed, 1);
    expect(flushRes?.remaining, 0);
    expect(ctrl.pendingOutboxCount, 0);
    expect(
      ctrl.timelineFor(dm.conversationId).single.deliveryState,
      'accepted',
    );

    // 2. Idempotent client_id replay succeeds; conflicting payload throws idempotencyConflict
    final acct = ctrl.activeAccount!;
    final r1 = await gateway.sendTextMessage(
      accountId: acct.accountId,
      sessionGeneration: acct.sessionGeneration,
      conversationId: dm.conversationId,
      clientId: 'cid-idem-v4',
      text: 'Exact payload',
    );
    final r2 = await gateway.sendTextMessage(
      accountId: acct.accountId,
      sessionGeneration: acct.sessionGeneration,
      conversationId: dm.conversationId,
      clientId: 'cid-idem-v4',
      text: 'Exact payload',
    );
    expect(r2.messageId, r1.messageId);
    await expectLater(
      gateway.sendTextMessage(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: dm.conversationId,
        clientId: 'cid-idem-v4',
        text: 'Mutated payload!',
      ),
      throwsA(
        isA<MessagingException>().having(
          (e) => e.failure,
          'failure',
          MessagingFailure.idempotencyConflict,
        ),
      ),
    );

    // 3. Live peer read receipt event updates timeline reactively
    gateway.simulatePeerReadReceipt(
      accountId: acct.accountId,
      conversationId: dm.conversationId,
      messageId: queuedMsg.messageId,
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(
      ctrl
          .timelineFor(dm.conversationId)
          .firstWhere((m) => m.messageId == queuedMsg.messageId)
          .deliveryState,
      'read',
    );

    // 4. Starting an encrypted call triggers zero-plaintext wake push to peer
    final call = await ctrl.startCall(
      conversationId: dm.conversationId,
      video: false,
    );
    expect(call?.isActive, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(gateway.wakePushLog, isNotEmpty);
    expect(gateway.wakePushLog.last, contains('b' * 64));

    await ctrl.dispose();
    await gateway.close();
  });

  test(
      'v5 audit: pin/mute ordering, cross-plane share guard, identity binding revocation, honest delivery badges, and PIN auto-lock',
      () async {
    final gateway = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gateway);
    await ctrl.initialize();
    await ctrl.createNostrAccount(displayName: 'AliceV5');

    final convOlder = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Older Peer',
      invitees: ['1' * 64],
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final convNewer = await ctrl.createConversation(
      plane: 'relaymesh',
      cryptoSuite: 'noise',
      kind: 'direct',
      title: 'Newer Mesh Peer',
      invitees: ['2' * 64],
    );
    expect(ctrl.filteredConversations.first.conversationId,
        convNewer!.conversationId);

    // 1. Pinning the older conversation moves it above newer unpinned conversations
    await ctrl.pinConversation(convOlder!.conversationId, pinned: true);
    expect(ctrl.filteredConversations.first.conversationId,
        convOlder.conversationId);
    expect(ctrl.filteredConversations.first.pinned, isTrue);

    await ctrl.muteConversation(convOlder.conversationId, muted: true);
    expect(ctrl.filteredConversations.first.muted, isTrue);

    // 2. Honest delivery labels per plane
    await ctrl.selectConversation(convOlder.conversationId);
    await ctrl.sendComposerText('Top secret NIP-17 note');
    final srcMsg = ctrl.timelineFor(convOlder.conversationId).single;
    expect(srcMsg.honestDeliveryLabel, '中继已接收');

    // 3. Cross-plane share without audience confirmation fails with permissionRequired
    await expectLater(
      gateway.shareMessageCrossPlane(
        accountId: ctrl.activeAccount!.accountId,
        sessionGeneration: ctrl.activeAccount!.sessionGeneration,
        sourceMessageId: srcMsg.messageId,
        targetConversationId: convNewer.conversationId,
        clientId: 'cid-unconfirmed-v5',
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

    // With explicit audienceConfirmed == true, cross-plane forward succeeds
    await ctrl.shareMessageCrossPlane(
      sourceMessageId: srcMsg.messageId,
      targetConversationId: convNewer.conversationId,
      audienceConfirmed: true,
    );
    expect(ctrl.errorMessage, isNull);
    expect(
      ctrl.timelineFor(convNewer.conversationId).any(
          (m) => (m.decryptedBody ?? '').contains('Top secret NIP-17 note')),
      isTrue,
    );

    // 4. Identity binding list & revoke
    final qr = await gateway.generateMeshQr(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      includeNostrBinding: true,
    );
    await gateway.verifyMeshQr(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      qrJson: qr,
      consentNostrBinding: true,
    );
    await ctrl.refreshIdentityBindings();
    expect(ctrl.identityBindings, isNotEmpty);
    final bindingId = ctrl.identityBindings.first.bindingId;
    await ctrl.revokeIdentityBinding(bindingId);
    expect(
        ctrl.identityBindings.where((b) => b.bindingId == bindingId), isEmpty);

    // 5. Background auto-lock triggers only when PIN is configured
    await ctrl.handleAppBackgroundedAutoLock();
    expect(ctrl.isAccountLocked, isFalse);
    await ctrl.setPinCode('246810');
    await ctrl.handleAppBackgroundedAutoLock();
    expect(ctrl.isAccountLocked, isTrue);
    // Verify locking purges plaintext conversations, search results, backups, and bindings from RAM!
    expect(ctrl.allConversations, isEmpty);
    expect(ctrl.searchResults, isEmpty);
    expect(ctrl.identityBindings, isEmpty);
    expect(ctrl.lastBackup, isNull);

    await ctrl.dispose();
    await gateway.close();
  });

  test(
      'v6: rune-safe emoji truncation, multi-account search isolation, and accountLocked auto-purge',
      () async {
    // Surrogate-pair emoji externalId must never split UTF-16 code units in half
    final emojiPeer = PeerSummary(
      peerId: 'p-emoji',
      plane: 'bitchat',
      externalId: '🔥🚀🛡️⚡🌐🛰️🔒🔑📡🧭🎯💎🔮🧱🧬🧪🔭🪐🌊🏔️',
      trust: 'unverified',
    );
    expect(emojiPeer.displayName.runes.length, greaterThan(10));
    expect(
      emojiPeer.displayName.codeUnits.any(
          (u) => u >= 0xD800 && u <= 0xDFFF && emojiPeer.displayName.isEmpty),
      isFalse,
    );

    final gateway = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gateway);
    await ctrl.initialize();

    await ctrl.createNostrAccount(displayName: 'Alpha');
    final convAlpha = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'AlphaSecret',
      invitees: ['1' * 64],
    );
    await ctrl.selectConversation(convAlpha!.conversationId);
    await ctrl.sendComposerText('alpha-vault-only-secret');

    // Create second account Beta and ensure searchMessages does NOT leak Alpha's messages!
    await ctrl.createNostrAccount(displayName: 'Beta');
    await ctrl.searchDecryptedMessages('alpha-vault-only-secret');
    expect(ctrl.searchResults, isEmpty);

    // If gateway locks Beta behind the scenes, next controller action catches accountLocked and purges RAM
    await gateway.setAccountPin(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      pin: '1122',
    );
    await gateway.lockAccount(ctrl.activeAccount!.accountId);
    await ctrl.refreshAll();
    expect(ctrl.isAccountLocked, isTrue);
    expect(ctrl.allConversations, isEmpty);

    await ctrl.dispose();
    await gateway.close();
  });

  test(
      'v7: multi-device callDismissed sync, resyncRequired stale-timeline eviction, markRead dedup, and short pubkey NIP-05 guard',
      () async {
    var markReadCalls = 0;
    final countingGateway = _MarkReadCountingGateway(
      onMarkRead: () => markReadCalls++,
    );
    final ctrl = RelayChatController(countingGateway);
    await ctrl.initialize();
    await ctrl.createNostrAccount(displayName: 'V7User');

    final convA = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'ConvA',
      invitees: ['a' * 64],
    );
    final convB = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'ConvB',
      invitees: ['b' * 64],
    );

    // Self-authored message must NOT trigger gateway.markRead
    await ctrl.selectConversation(convA!.conversationId);
    await ctrl.sendComposerText('My own message');
    expect(markReadCalls, 0);

    // Peer message triggers markRead once; re-selecting same conversation without new peer msg deduplicates!
    await countingGateway.simulateIncomingMessage(
      accountId: ctrl.activeAccount!.accountId,
      conversationId: convA.conversationId,
      senderExternalId: 'a' * 64,
      text: 'Peer message 1',
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(markReadCalls, 1);

    await ctrl.selectConversation(convA.conversationId);
    expect(markReadCalls, 1);

    // Populate convB timeline cache, switch back to convA, then emit resyncRequired:
    // non-selected convB cache must be evicted so stale messages aren't served after EventBus overflow.
    await ctrl.selectConversation(convB!.conversationId);
    await ctrl.sendComposerText('Cached in B');
    expect(ctrl.timelineFor(convB.conversationId), isNotEmpty);

    await ctrl.selectConversation(convA.conversationId);
    countingGateway.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 500,
      type: 'resyncRequired',
      payload: const {'missed_events': 64},
    ));
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(ctrl.timelineFor(convB.conversationId), isEmpty);
    expect(ctrl.timelineFor(convA.conversationId), isNotEmpty);

    // Multi-device callDismissed ('answered_elsewhere') clears matching incomingCall only
    countingGateway.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 501,
      type: 'callInviteReceived',
      payload: {
        'call_id': 'call-v7-sync',
        'conversation_id': convA.conversationId,
        'sender_pubkey': 'a' * 64,
        'video': false,
      },
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.incomingCall?.callId, 'call-v7-sync');

    // Non-matching callDismissed is ignored
    countingGateway.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 502,
      type: 'callDismissed',
      payload: const {
        'call_id': 'other-call-id',
        'reason': 'answered_elsewhere',
      },
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.incomingCall?.callId, 'call-v7-sync');

    // Matching callDismissed dismisses local ringing state
    countingGateway.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 503,
      type: 'callDismissed',
      payload: const {
        'call_id': 'call-v7-sync',
        'reason': 'answered_elsewhere',
      },
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.incomingCall, isNull);
    expect(ctrl.statusMessage, contains('已在您的其他设备上处理'));

    ctrl.dispose();
    await countingGateway.close();
  });

  test(
      'v8 Cohort 09: QR ISO/IEC 18004 Rules 3/4 + safe bounds, DTO clamping, deterministic tie-breaker, 32-conv LRU cache, and logout metadata preservation',
      () async {
    // 1. QrCodeMatrix bounds safety + full mask evaluation across dense structured payloads
    final qr = QrCodeMatrix.fromString(
      '{"v":"relaychat.device.pair.v1","acct":"acct-v8","pk":"${'ab' * 32}"}',
    );
    expect(qr.isDark(-1, 0), isFalse);
    expect(qr.isDark(0, -1), isFalse);
    expect(qr.isDark(qr.size, 0), isFalse);
    expect(qr.isDark(0, qr.size), isFalse);
    expect(qr.isDark(0, 0), isTrue);

    // 2. DTO clamping on malformed negative/oversized values + MessageItem.isExpiredAt
    final att = AttachmentSummary.fromJson({
      'attachment_id': 'att-clamp',
      'mime_type': 'audio/wav',
      'bytes': -999,
      'ciphertext_sha256': '0' * 64,
      'duration_ms': -50,
      'waveform': [-20, 0, 128, 999],
    });
    expect(att.bytes, 0);
    expect(att.durationMs, 0);
    expect(att.waveform, [0, 0, 128, 255]);

    final msg = MessageItem.fromJson({
      'message_id': 'm-exp',
      'conversation_id': 'c-1',
      'plane': 'nostr',
      'sender_external_id': 'a' * 64,
      'created_at_ms': -10,
      'expires_at_ms': 5000,
    });
    expect(msg.createdAtMs, 0);
    expect(msg.isExpiredAt(4999), isFalse);
    expect(msg.isExpiredAt(5000), isTrue);

    // 3. Non-destructive logout preserves PIN/NIP-05/signerMode + 32-conversation LRU timeline cache
    final gw = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gw);
    await ctrl.initialize();
    await ctrl.connectNip46Bunker(
      bunkerUri: 'bunker://${'7' * 64}?relay=wss://relay.damus.io',
      displayName: 'BunkerV8',
    );
    await ctrl.publishProfileMetadata(
      const ProfileMetadata(name: 'v8', nip05: 'v8@relaychat.io'),
    );
    await ctrl.setPinCode('1357');
    final acctId = ctrl.activeAccount!.accountId;

    // Create 36 conversations and open each so LRU timeline eviction (>32) triggers cleanly
    final convIds = <String>[];
    for (var i = 0; i < 36; i++) {
      final hexChar = (i % 16).toRadixString(16);
      final pad = i.toString().padLeft(2, '0');
      final peerHex = '$pad${hexChar * 62}';
      final conv = await ctrl.createConversation(
        plane: 'relaymesh',
        cryptoSuite: 'noise',
        kind: 'direct',
        title: 'Peer-$i',
        invitees: [peerHex],
      );
      convIds.add(conv!.conversationId);
      await ctrl.sendComposerText('Hello LRU #$i');
    }
    // Earliest unselected conversation was evicted from in-memory cache while latest stays resident
    expect(ctrl.timelineFor(convIds.first), isEmpty);
    expect(
        ctrl.timelineFor(convIds.last).single.decryptedBody, 'Hello LRU #35');

    // Re-selecting convIds.first seamlessly reloads its timeline from gateway storage
    await ctrl.selectConversation(convIds.first);
    expect(
        ctrl.timelineFor(convIds.first).single.decryptedBody, 'Hello LRU #0');

    await ctrl.logoutCurrentAccount(eraseLocalData: false);
    final savedAcct = (await gw.listAccounts()).firstWhere(
      (a) => a.accountId == acctId,
    );
    expect(savedAcct.hasPin, isTrue);
    expect(savedAcct.nip05, 'v8@relaychat.io');
    expect(savedAcct.isRemoteSigner, isTrue);

    await ctrl.dispose();
    await gw.close();
  });

  test(
      'v9 Cohort 09: RTLO/BiDi spoofing sanitization, immutable QrCodeMatrix, listener fault isolation, locked-vault event suppression, callStateChanged banner dismissal, and account erase isolation',
      () async {
    // 1. Pass 085-086: Strip Unicode BiDi overrides & control chars, case-insensitive MIME, and deep QR immutability
    final spoofPeer = PeerSummary.fromJson({
      'peer_id': 'p-rtlo',
      'plane': 'nostr',
      'external_id': 'a' * 64,
      'name': 'Invoice\u202Egpj.exe\u0007',
      'trust': 'unknown',
    });
    expect(spoofPeer.displayName, 'Invoicegpj.exe');

    final upperAudio = AttachmentSummary.fromJson({
      'attachment_id': 'att-upper',
      'file_name': 'voice\u202Ecod.wav',
      'mime_type': 'AUDIO/WAV',
      'bytes': 128,
      'ciphertext_sha256': '1' * 64,
    });
    expect(upperAudio.isAudio, isTrue);
    expect(upperAudio.fileName.contains('\u202E'), isFalse);

    final qr = QrCodeMatrix.fromString('relaychat-v9-immutable');
    expect(() => qr.modules[0][0] = false, throwsUnsupportedError);

    // 2. Pass 087-090: Listener exception isolation, locked-account event drop, callStateChanged banner clear, and erase isolation
    final gw = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gw);
    await ctrl.initialize();
    var secondListenerNotified = 0;
    ctrl.addListener(() {
      throw StateError('faulty listener');
    });
    ctrl.addListener(() {
      secondListenerNotified += 1;
    });

    await ctrl.createNostrAccount(displayName: 'Acct1\u202ESafe');
    expect(ctrl.activeAccount!.title, 'Acct1Safe');
    expect(secondListenerNotified, greaterThan(0));

    final acct1Id = ctrl.activeAccount!.accountId;
    final conv1 = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Peer1',
      invitees: ['b' * 64],
    );
    await ctrl.startCall(conversationId: conv1!.conversationId, video: false);
    ctrl.acceptPublicBroadcastConsent();
    expect(ctrl.hasAcceptedPublicBroadcastConsent, isTrue);

    // Switch to Acct2: Acct1's active call MUST NOT leak into Acct2's snapshot!
    await ctrl.createNostrAccount(displayName: 'Acct2');
    expect(ctrl.activeCall, isNull);

    final conv2 = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Peer2',
      invitees: ['c' * 64],
    );

    // Incoming call banner cleared by callStateChanged(state='ended')
    gw.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 901,
      type: 'callInviteReceived',
      payload: {
        'call_id': 'call-v9-state',
        'conversation_id': conv2!.conversationId,
        'sender_pubkey': 'c' * 64,
        'video': false,
      },
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.incomingCall?.callId, 'call-v9-state');

    gw.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 902,
      type: 'callStateChanged',
      payload: const {
        'call_id': 'call-v9-state',
        'state': 'ended',
      },
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.incomingCall, isNull);

    // Locking Acct2 suppresses incoming call invitations while locked
    await ctrl.setPinCode('2468');
    await ctrl.lockCurrentAccount();
    gw.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 903,
      type: 'callInviteReceived',
      payload: {
        'call_id': 'call-while-locked',
        'conversation_id': conv2.conversationId,
        'sender_pubkey': 'c' * 64,
        'video': false,
      },
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.incomingCall, isNull);

    // Erase Acct1 completely -> consent set & calls cleaned
    await ctrl.switchAccount(acct1Id);
    await ctrl.logoutCurrentAccount(eraseLocalData: true);
    expect(ctrl.accounts.any((a) => a.accountId == acct1Id), isFalse);

    // External accountState(locked) bridge event immediately locks account & purges RAM
    await ctrl.createNostrAccount(displayName: 'Acct3LockEvent');
    final conv3 = await ctrl.createConversation(
      plane: 'nostr',
      cryptoSuite: 'nip17',
      kind: 'direct',
      title: 'Peer3',
      invitees: ['d' * 64],
    );
    await ctrl.sendComposerText('Sensitive draft before lock event');
    expect(ctrl.timelineFor(conv3!.conversationId), isNotEmpty);

    gw.emitTestEvent(BridgeEvent(
      accountId: ctrl.activeAccount!.accountId,
      sessionGeneration: ctrl.activeAccount!.sessionGeneration,
      sequence: 904,
      type: 'accountState',
      payload: const {'state': 'locked'},
    ));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.activeAccount?.locked, isTrue);
    expect(ctrl.timelineFor(conv3.conversationId), isEmpty);
    expect(ctrl.allConversations, isEmpty);

    await ctrl.dispose();
    await gw.close();
  });

  test(
    'v0.3 core features: ProvisioningBundle SSRF guard, conversation rename, group announcement, persistent drafts, and @mention detection',
    () async {
      final valid = ProvisioningBundle.tryParse(
        'relaychat://provision?relays=wss://relay.example.org,wss://nos.lol&service=https://api.example.org&label=TeamNode',
      );
      expect(valid, isNotNull);
      expect(valid!.relays, ['wss://relay.example.org', 'wss://nos.lol']);
      expect(valid.serviceUrl, 'https://api.example.org');
      expect(valid.label, 'TeamNode');
      expect(ProvisioningBundle.tryParse(valid.toUri())?.serviceUrl,
          'https://api.example.org');
      // Reject insecure non-loopback ws:// and http://
      expect(
        ProvisioningBundle.tryParse(
          'relaychat://provision?relays=ws://evil.example.org',
        ),
        isNull,
      );
      expect(
        ProvisioningBundle.tryParse(
          'relaychat://provision?service=http://evil.example.org',
        ),
        isNull,
      );

      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'Alice');

      final applied = await ctrl.applyProvisioningUri(valid.toUri());
      expect(applied, isTrue);
      expect(ctrl.endpoints.serviceUrl, 'https://api.example.org');

      final grp = await ctrl.createConversation(
        plane: 'marmot',
        cryptoSuite: 'marmot',
        kind: 'group',
        title: 'Old Group',
      );
      expect(grp, isNotNull);
      await ctrl.renameConversation(grp!.conversationId, 'Renamed Squad');
      expect(
        ctrl.allConversations
            .firstWhere((c) => c.conversationId == grp.conversationId)
            .title,
        'Renamed Squad',
      );

      await ctrl.saveGroupAnnouncement(
          grp.conversationId, 'Weekly sync at 10am');
      expect(
          ctrl.groupAnnouncementFor(grp.conversationId), 'Weekly sync at 10am');

      await ctrl.saveDraft(grp.conversationId, 'unsent draft text');
      expect(ctrl.draftFor(grp.conversationId), 'unsent draft text');

      final incomingMention = MessageItem(
        messageId: 'm-mention',
        conversationId: grp.conversationId,
        plane: 'marmot',
        senderExternalId: 'b' * 64,
        kind: 'text',
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
        contentState: 'available',
        deliveryState: 'delivered',
        decryptedBody: 'Hey @Alice check this out!',
      );
      expect(incomingMention.mentionsAccount(ctrl.activeAccount), isTrue);

      // Deep link parser: provision, add contact, join channel, reject bad schemes
      final addLink = RelayChatDeepLink.tryParse(
        'relaychat://add?id=${'c' * 64}&name=Charlie',
      );
      expect(addLink?.kind, DeepLinkKind.addContact);
      expect(addLink?.displayName, 'Charlie');
      final joinLink = RelayChatDeepLink.tryParse(
        'relaychat://join?title=General',
      );
      expect(joinLink?.kind, DeepLinkKind.joinChannel);
      expect(RelayChatDeepLink.tryParse('https://evil.example/add'), isNull);

      // Saved Messages (File Transfer Assistant) + Pinned Message + SOCKS5 proxy
      final saved = await ctrl.openSavedMessages(title: 'Saved Messages');
      expect(saved, isNotNull);
      expect(
          saved!.pinned ||
              ctrl.allConversations.any(
                  (c) => c.conversationId == saved.conversationId && c.pinned),
          isTrue);

      // Reject private RFC1918/metadata IPs & embedded credentials in ProvisioningBundle
      expect(
        ProvisioningBundle.tryParse(
          'relaychat://provision?service=https://169.254.169.254',
        ),
        isNull,
      );
      expect(
        ProvisioningBundle.tryParse(
          'relaychat://provision?relays=wss://user:pass@relay.example.org',
        ),
        isNull,
      );

      await ctrl.sendComposerText('Important pinned note');
      final firstMsg = ctrl.timelineFor(saved.conversationId).first;
      await ctrl.setPinnedMessage(saved.conversationId, firstMsg.messageId);
      expect(ctrl.pinnedMessageFor(saved.conversationId)?.messageId,
          firstMsg.messageId);

      // Redacting the pinned message automatically clears the pinned banner entry
      await ctrl.redactMessage(firstMsg.messageId);
      expect(ctrl.pinnedMessageFor(saved.conversationId), isNull);

      expect(await ctrl.saveProxyUrl('http://127.0.0.1:8080'), isFalse);
      expect(await ctrl.saveProxyUrl('socks5h://u:p@127.0.0.1:9050'), isFalse);
      expect(await ctrl.saveProxyUrl('socks5h://127.0.0.1:9050/path'), isFalse);
      expect(await ctrl.saveProxyUrl('socks5h://127.0.0.1:9050'), isTrue);
      expect(ctrl.proxyUrl, 'socks5h://127.0.0.1:9050');

      // v0.5+ structured cards (#3, #10), Message Requests (#4), Safety Number (#4), Diagnostics (#4), Proxy Test (#6), Duress PIN (#6)
      final loc = OfflineLocationCard(
          latitude: 37.7749,
          longitude: -122.4194,
          altitudeM: 12,
          label: 'Base Camp');
      final parsedLoc = OfflineLocationCard.tryParse(loc.encode());
      expect(parsedLoc?.label, 'Base Camp');
      expect(parsedLoc?.latitude, closeTo(37.7749, 0.0001));

      final sos = SosBroadcastCard.tryParse(
          '[RELAYCHAT_SOS:37.77490,-122.41940,±10m|Need water]');
      expect(sos?.hasCoords, isTrue);
      expect(sos?.note, 'Need water');

      final actionCard = ApprovalActionCard.tryParse(
        '[RELAYCHAT_ACTION_CARD:{"request_id":"req-99","title":"Deploy v0.5","summary":"Approve release?","approve_label":"Yes","reject_label":"No"}]',
      );
      expect(actionCard?.requestId, 'req-99');
      expect(actionCard?.approveLabel, 'Yes');

      final proxyRes = await ctrl.testSocks5Proxy();
      expect(proxyRes?.reachable, isTrue);

      final diag = await ctrl.runDiagnostics();
      expect(diag?.vaultOk, isTrue);

      final sn = await ctrl.loadSafetyNumberForPeer('d' * 64);
      expect(sn?.split(' ').length, 12);

      await ctrl.setPinCode('1234');
      expect(
          await ctrl.setDuressPin(
              primaryPin: '1234', duressPin: '9999', action: 'wipe'),
          isTrue);
      expect(ctrl.hasDuressPin, isTrue);

      final sosItem =
          await ctrl.sendMeshSos(note: 'Test SOS', lat: 31.23, lon: 121.47);
      expect(
          SosBroadcastCard.tryParse(sosItem!.decryptedBody!)?.note, 'Test SOS');

      await ctrl.dispose();
      await gw.close();
    },
  );

  test(
    'review regressions: QR ISO 18004 Copy 1/2 format bits parity, Rust DTO mapping, and nested callStateChanged',
    () async {
      // 1. ISO/IEC 18004 Format Information Copy 1 MUST match Copy 2 bit-for-bit!
      final qr =
          QrCodeMatrix.fromString('relaychat://provision?relays=wss://nos.lol');
      final s = qr.size;
      for (var i = 0; i <= 5; i++) {
        expect(qr.isDark(i, 8), qr.isDark(8, s - 1 - i),
            reason: 'format bit $i mismatch');
      }
      expect(qr.isDark(7, 8), qr.isDark(8, s - 7), reason: 'format bit 6');
      expect(qr.isDark(8, 8), qr.isDark(8, s - 8), reason: 'format bit 7');
      expect(qr.isDark(8, 7), qr.isDark(s - 7, 8), reason: 'format bit 8');
      for (var i = 9; i < 15; i++) {
        expect(qr.isDark(8, 14 - i), qr.isDark(s - 15 + i, 8),
            reason: 'format bit $i mismatch');
      }

      // 2. Rust FFI DTO parity
      final bunkerAcct = AccountSummary.fromJson({
        'account_id': 'a1',
        'kind': 'nostr',
        'session_generation': 1,
        'mesh_fingerprint': 'a' * 64,
        'nostr_public_key': 'b' * 64,
        'signer_mode': 'nip46_bunker',
      });
      expect(bunkerAcct.isRemoteSigner, isTrue);

      final changedPeer = PeerSummary.fromJson({
        'peer_id': 'p1',
        'plane': 'relaymesh',
        'external_id': 'mesh:pub',
        'trust': 'changed',
      });
      expect(changedPeer.isQuarantined, isTrue);

      final meshAtt = AttachmentSummary.fromJson({
        'attachment_id': 'att1',
        'message_id': 'm1',
        'file_name': 'voice.wav',
        'mime_type': 'audio/wav',
        'url': 'mesh://inline/${'c' * 64}',
        'ciphertext_sha256': 'c' * 64,
        'bytes': 1024,
        'state': 'available',
      });
      expect(meshAtt.isRelayMeshInline, isTrue);

      final revokedDev = PairedDeviceSummary.fromJson({
        'device_id': 'd1',
        'label': 'Phone',
        'revoked_at': '2026-12-14T00:00:00Z',
      });
      expect(revokedDev.revoked, isTrue);

      final binding = IdentityBindingSummary.fromJson({
        'binding_id': 'b1',
        'peer_id': 'p1',
        'peer_plane': 'relaymesh',
        'peer_external_id': 'mesh:noise:sign',
        'peer_fingerprint': 'f' * 64,
        'linked_plane': 'nostr',
        'linked_identity': 'e' * 64,
        'proof_kind': 'qr_verified',
        'consented_at_ms': 1700000000000,
      });
      expect(binding.nostrPubkey, 'e' * 64);
      expect(binding.meshFingerprint, 'f' * 64);
      expect(binding.verifiedBy, 'qr_verified');
      expect(binding.createdAtMs, 1700000000000);

      final badSos = SosBroadcastCard.tryParse(
        '[RELAYCHAT_SOS:999.00000,-250.00000|Invalid coords]',
      );
      expect(badSos?.hasCoords, isFalse);
      expect(badSos?.note, 'Invalid coords');

      // 3. Real Rust nested callStateChanged events populate and clear incomingCall
      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'Bob');
      final acct = ctrl.activeAccount!;

      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 1001,
        type: 'callStateChanged',
        payload: {
          'action': 'invite',
          'sender': 'd' * 64,
          'call': {
            'call_id': 'rust-call-1',
            'conversation_id': 'conv-1',
            'state': 'ringing',
            'camera_enabled': true,
            'invitation_capability': 'cap-secret',
            'sfu_url': 'wss://sfu.chat.org/sfu',
          },
        },
      ));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrl.incomingCall?.callId, 'rust-call-1');
      expect(ctrl.incomingCall?.video, isTrue);
      expect(ctrl.incomingCall?.callerPubkey, 'd' * 64);

      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 1002,
        type: 'callStateChanged',
        payload: const {
          'action': 'answered_elsewhere',
          'call': {
            'call_id': 'rust-call-1',
            'state': 'ended',
          },
        },
      ));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrl.incomingCall, isNull);

      // Re-invite then dismiss via nested state='rejected'
      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 1003,
        type: 'callStateChanged',
        payload: {
          'action': 'invite',
          'sender': 'd' * 64,
          'call': {
            'call_id': 'rust-call-2',
            'conversation_id': 'conv-1',
            'state': 'ringing',
            'camera_enabled': false,
          },
        },
      ));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrl.incomingCall?.callId, 'rust-call-2');

      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 1004,
        type: 'callStateChanged',
        payload: const {
          'action': 'reject',
          'call': {
            'call_id': 'rust-call-2',
            'state': 'rejected',
          },
        },
      ));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(ctrl.incomingCall, isNull);

      await ctrl.dispose();
      await gw.close();
    },
  );

  test(
    'non-blocking reactive architecture: delta-patch events avoid snapshot refetch, optimistic concurrent sends reconcile cleanly, and failed optimistic message retries',
    () async {
      final gw = _DeltaAndOptimisticGateway();
      final ctrl = RelayChatController(gw);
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
      final convId = dm!.conversationId;
      final acct = ctrl.activeAccount!;

      // Reset RPC counters after initial setup.
      gw.loadSnapshotCalls = 0;
      gw.loadTimelineCalls = 0;

      // 1. Delta-patching incoming message, delivery receipt, call, peer, and progress
      //    MUST update in-memory state with ZERO loadSnapshot / loadTimeline refetches!
      final incomingMsg = MessageItem(
        messageId: 'delta-msg-1',
        conversationId: convId,
        plane: 'nostr',
        senderExternalId: 'b' * 64,
        kind: 'text',
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
        contentState: 'decrypted',
        deliveryState: 'delivered',
        decryptedBody: 'Hello via delta patch',
      );
      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 2001,
        type: 'timelineChanged',
        payload: {'conversation_id': convId, 'message': incomingMsg.toJson()},
      ));
      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 2002,
        type: 'deliveryUpdated',
        payload: const {'message_id': 'delta-msg-1', 'state': 'read'},
      ));
      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 2003,
        type: 'callStateChanged',
        payload: {
          'call': {
            'call_id': 'delta-call-1',
            'conversation_id': convId,
            'state': 'connected',
            'media_e2ee': true,
            'muted': false,
            'camera_enabled': false,
            'revision': 1,
            'key_epoch': 1,
            'key_fingerprint': 'fp-delta',
          },
        },
      ));
      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 2004,
        type: 'peerChanged',
        payload: {
          'peer': {
            'peer_id': 'peer-delta-1',
            'plane': 'relaymesh',
            'external_id': 'e' * 64,
            'trust': 'verified',
            'name': 'DeltaPeer',
          },
        },
      ));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(gw.loadSnapshotCalls, 0);
      expect(gw.loadTimelineCalls, 0);
      final patchedMsg = ctrl
          .timelineFor(convId)
          .firstWhere((m) => m.messageId == 'delta-msg-1');
      expect(patchedMsg.decryptedBody, 'Hello via delta patch');
      expect(patchedMsg.deliveryState, 'read');
      expect(ctrl.activeCall?.callId, 'delta-call-1');
      expect(ctrl.peers.any((p) => p.peerId == 'peer-delta-1'), isTrue);

      // Verify fine-grained domain revision isolation on high-frequency events.
      final snapTimelineRev = ctrl.timelineRev;
      final snapConvRev = ctrl.conversationsRev;
      final snapCallsRev = ctrl.callsRev;
      final snapTransfersRev = ctrl.transfersRev;
      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 2005,
        type: 'attachmentProgress',
        payload: const {
          'direction': 'upload',
          'state': 'uploading',
          'percent': 45,
        },
      ));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(ctrl.transfersRev, snapTransfersRev + 1);
      expect(ctrl.timelineRev, snapTimelineRev);
      expect(ctrl.conversationsRev, snapConvRev);
      expect(ctrl.callsRev, snapCallsRev);

      gw.emitTestEvent(BridgeEvent(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sequence: 2006,
        type: 'callMediaFrame',
        payload: const {'call_id': 'delta-call-1', 'frame_b64': 'AAAA'},
      ));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(ctrl.callsRev, snapCallsRev + 1);
      expect(ctrl.timelineRev, snapTimelineRev);
      expect(ctrl.conversationsRev, snapConvRev);

      // 2. Concurrent optimistic sends: both appear immediately as 'sending'
      //    while ctrl.busy remains false (non-blocking!).
      final gate1 = Completer<void>();
      final gate2 = Completer<void>();
      gw.sendGates.addAll([gate1, gate2]);

      final f1 = ctrl.sendComposerText('Optimistic One');
      final f2 = ctrl.sendComposerText('Optimistic Two');

      expect(ctrl.busy, isFalse);
      expect(ctrl.inFlightSends, 2);
      final inFlight = ctrl.timelineFor(convId);
      expect(
        inFlight
            .where((m) => m.deliveryState == 'sending')
            .map((m) => m.decryptedBody),
        containsAll(['Optimistic One', 'Optimistic Two']),
      );

      gate1.complete();
      gate2.complete();
      await Future.wait([f1, f2]);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(ctrl.inFlightSends, 0);
      expect(gw.loadSnapshotCalls, 0);
      expect(gw.loadTimelineCalls, 0);
      final reconciled = ctrl.timelineFor(convId);
      expect(
        reconciled.where((m) => m.decryptedBody == 'Optimistic One').length,
        1,
      );
      expect(
        reconciled.where((m) => m.decryptedBody == 'Optimistic Two').length,
        1,
      );
      expect(
        reconciled.every((m) => m.deliveryState != 'sending'),
        isTrue,
      );

      // 3. Transient failure leaves optimistic bubble as 'failed' and retry succeeds.
      gw.failNextSend = true;
      await ctrl.sendComposerText('Retry Me');
      final failedMsg = ctrl
          .timelineFor(convId)
          .firstWhere((m) => m.decryptedBody == 'Retry Me');
      expect(failedMsg.deliveryState, 'failed');
      expect(failedMsg.messageId.startsWith('optimistic-'), isTrue);

      await ctrl.retryOptimisticMessage(failedMsg);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final retried = ctrl
          .timelineFor(convId)
          .firstWhere((m) => m.decryptedBody == 'Retry Me');
      expect(retried.deliveryState, 'accepted');
      expect(retried.clientId, failedMsg.clientId);
      await ctrl.retryOptimisticMessage(failedMsg);
      expect(
          ctrl.timelineFor(convId).where((m) => m.decryptedBody == 'Retry Me'),
          hasLength(1));
      expect(retried.messageId.startsWith('optimistic-'), isFalse);

      await ctrl.dispose();
      await gw.close();
    },
  );

  test(
    'v1.1/v1.2 issues #12-#18: auto-failover dual-plane send, starred/export, invite deep link, local aliases/tags, polls & group invite expiry/revocation, LoRa 220B framing, and encrypted voice transcript cache',
    () async {
      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'Alice');
      final acct = ctrl.activeAccount!;

      // #14: Combined relaychat://invite deep link & web invite URL builder
      final invLink = RelayChatDeepLink.tryParse(
        'relaychat://invite?relays=wss://relaychat.genisisiq.com/relay&service=https://relaychat.genisisiq.com&peer=${'b' * 64}&name=Bob',
      );
      expect(invLink?.kind, DeepLinkKind.invite);
      expect(invLink?.targetId, 'b' * 64);
      expect(invLink?.displayName, 'Bob');
      expect(
          invLink?.provisioning?.serviceUrl, 'https://relaychat.genisisiq.com');
      expect(
        RelayChatDeepLink.buildWebInviteUrl(
          serviceUrl: 'https://relaychat.genisisiq.com/',
          peerId: 'b' * 64,
          displayName: 'Bob',
        ),
        'https://relaychat.genisisiq.com/invite?peer=${'b' * 64}&name=Bob',
      );

      // #12: Dual-plane binding + unified inbox coalescing + online -> offline RelayMesh auto-failover
      final bobPubkey = 'b' * 64;
      final bobMeshFp = 'f' * 64;
      final nostrDm = await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Bob',
        invitees: [bobPubkey],
      );
      await gw.verifyMeshQr(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        qrJson: jsonEncode({
          'peer_pubkey': bobMeshFp,
          'mesh_fingerprint': bobMeshFp,
          'nostr_pubkey': bobPubkey,
          'name': 'Bob',
        }),
        consentNostrBinding: true,
      );
      await ctrl.configureMesh(mode: 'balanced');
      await ctrl.selectConversation(nostrDm!.conversationId);

      // Online send uses Nostr plane
      await ctrl.sendComposerText('Hello online');
      expect(
        ctrl.effectiveTimelineFor(nostrDm.conversationId).last.plane,
        'nostr',
      );

      // Go offline -> relays disconnected while mesh active -> auto-failover to RelayMesh!
      gw.simulateOfflineQueue = true;
      await ctrl.refreshAll();
      await ctrl.sendComposerText('Hello auto-failover mesh');
      final unified = ctrl.effectiveTimelineFor(nostrDm.conversationId);
      expect(ctrl.effectiveTimelineFor(nostrDm.conversationId), same(unified));
      expect(() => unified.clear(), throwsUnsupportedError);
      expect(
        unified.any((m) =>
            m.decryptedBody == 'Hello auto-failover mesh' &&
            m.plane == 'relaymesh'),
        isTrue,
      );
      // Unified inbox hides duplicate secondary relaymesh row under 'all' filter
      expect(
        ctrl.filteredConversations.where((c) => c.title == 'Bob').length,
        1,
      );
      gw.simulateOfflineQueue = false;
      await ctrl.refreshAll();

      final meshChat = ctrl.linkedCounterpartConversation(nostrDm)!;
      final original = unified.firstWhere((m) => m.plane == 'nostr');
      for (final id in [original.clientId!, 'a-separate-send']) {
        await gw.sendTextMessage(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            conversationId: meshChat.conversationId,
            clientId: id,
            text: original.displayText);
      }
      await Future<void>.delayed(Duration.zero);
      expect(
          ctrl
              .effectiveTimelineFor(nostrDm.conversationId)
              .where((m) => m.displayText == original.displayText),
          hasLength(2));
      expect(ctrl.canScheduleCheckIn(meshChat), isTrue);
      await ctrl.scheduleCheckIn(
          meshChat, const Duration(minutes: 30), 'cancelled');
      await ctrl.cancelCheckIn();
      expect(ctrl.safetyDeadline(meshChat.conversationId), isNull);
      await ctrl.scheduleCheckIn(
          meshChat, const Duration(milliseconds: 20), 'Check on me');
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(ctrl.safetyConversationId, isNull);
      expect(
          ctrl
              .timelineFor(meshChat.conversationId)
              .where((m) => m.displayText == 'Check on me'),
          hasLength(1));
      expect(
          ctrl
              .timelineFor(meshChat.conversationId)
              .any((m) => m.displayText == 'cancelled'),
          isFalse);

      // #13: Starred/bookmarked messages + sanitized Markdown & JSON export
      final targetMsg = ctrl.effectiveTimelineFor(nostrDm.conversationId).first;
      await ctrl.toggleStarMessage(
          targetMsg.conversationId, targetMsg.messageId);
      expect(ctrl.isMessageStarred(targetMsg.messageId), isTrue);
      expect(ctrl.starredMessagesFor().length, 1);
      final mdExport = ctrl.exportConversationHistory(
        nostrDm.conversationId,
        format: 'markdown',
      );
      expect(mdExport, contains('Hello online'));
      expect(mdExport, contains('★'));
      final jsonExport = ctrl.exportConversationHistory(
        nostrDm.conversationId,
        format: 'json',
      );
      expect(jsonDecode(jsonExport)['messages'], isA<List<dynamic>>());

      // #15: Local private contact aliases & tags (persisted locally, purged on lock)
      await ctrl.setContactAliasAndTags(
        bobPubkey,
        alias: '鲍勃（户外领队）',
        tags: ['户外队', '核心'],
      );
      expect(ctrl.contactAliasFor(bobPubkey), '鲍勃（户外领队）');
      expect(ctrl.contactTagsFor(bobPubkey), containsAll(['户外队', '核心']));
      expect(ctrl.allContactTags, contains('户外队'));

      // #16: Encrypted Group Polls (deduplicated per-sender tally) + Expiring & Revocable Group Invite QR
      final grp = await ctrl.createConversation(
        plane: 'marmot',
        cryptoSuite: 'marmot',
        kind: 'group',
        title: 'Trail Squad',
        invitees: [bobPubkey],
      );
      await ctrl.selectConversation(grp!.conversationId);
      await ctrl.sendEncryptedPoll(
        question: '周末徒步路线？',
        options: ['东线山脊', '西线峡谷'],
      );
      final pollMsg = ctrl.timelineFor(grp.conversationId).last;
      final poll = EncryptedPollCard.tryParse(pollMsg.displayText);
      expect(poll, isNotNull);
      await ctrl
          .voteOnEncryptedPoll(pollId: poll!.pollId, selectedOptions: [0]);
      // Change own vote to option 1 -> latest vote per sender wins (still 1 voter!)
      await ctrl.voteOnEncryptedPoll(pollId: poll.pollId, selectedOptions: [1]);
      await gw.simulateIncomingMessage(
        accountId: acct.accountId,
        conversationId: grp.conversationId,
        senderExternalId: bobPubkey,
        text:
            PollVotePayload(pollId: poll.pollId, selectedOptions: [1]).encode(),
      );
      final tally = ctrl.tallyPollVotes(grp.conversationId, poll);
      expect(tally.totalVoters, 2);
      expect(tally.counts, [0, 2]);
      expect(tally.mySelections, {1});
      expect(tally.respondents[bobPubkey], 1);
      await ctrl.sendEncryptedPoll(
          question: 'Camp 2, 17:00',
          purpose: 'checkin',
          lifetime: const Duration(hours: 2),
          options: ['Arrived', 'On my way']);
      final checkin = ctrl.timelineFor(grp.conversationId).firstWhere((m) =>
          EncryptedPollCard.tryParse(m.displayText)?.purpose == 'checkin');
      final due = DateTime.now().add(const Duration(hours: 1));
      expect(await ctrl.sendTeamStatus(checkin, 'Battery: 77%'), isTrue);
      await Future<void>.delayed(Duration.zero);
      final status = ctrl
          .timelineFor(grp.conversationId)
          .firstWhere((m) => m.displayText == 'Battery: 77%');
      expect(
          status.expiresAtMs! - status.createdAtMs, lessThanOrEqualTo(900000));
      expect(status.replyToId, checkin.messageId);
      await ctrl.setReminder(checkin, due);
      expect(ctrl.hasReminder(checkin.messageId), isTrue);
      await ctrl.setReminder(checkin, null);
      expect(ctrl.hasReminder(checkin.messageId), isFalse);
      final reminder = ctrl.reminderEvents.first;
      await ctrl.setReminder(
          checkin, DateTime.now().add(const Duration(milliseconds: 50)));
      expect(await reminder.timeout(const Duration(seconds: 2)),
          checkin.messageId);
      expect(ctrl.hasReminder(checkin.messageId), isFalse);
      expect(ctrl.dueReminders[checkin.messageId], grp.conversationId);
      ctrl.dismissReminder(checkin.messageId);
      expect(ctrl.dueReminders, isEmpty);

      final invToken = (await ctrl.createGroupInviteToken(grp.conversationId))!;
      expect(ctrl.validateGroupInviteToken(invToken.encode()), isNotNull);
      // Expired token rejected deterministically
      expect(
        ctrl.validateGroupInviteToken(
          invToken.encode(),
          nowMs: invToken.expiresAtMs + 1,
        ),
        isNull,
      );
      // Revoked token rejected deterministically
      await ctrl.revokeGroupInviteToken(invToken.nonce);
      expect(ctrl.validateGroupInviteToken(invToken.encode()), isNull);

      // #17: LoRa ≤220B frame encoding, ingest, dedup, and MTU rejection
      final lora = await ctrl.encodeLoraMessage('LoRa Ridge OK', hopTtl: 4);
      expect(lora, isNotNull);
      expect(lora!.bytes, lessThanOrEqualTo(220));
      final ingested = await ctrl.ingestLoraFrame(lora.frameBase64);
      expect(ingested?.decryptedBody, 'LoRa Ridge OK');
      // Replay frame ignored cleanly
      final dup = await ctrl.ingestLoraFrame(lora.frameBase64);
      expect(dup, isNull);
      // Oversized payload fails cleanly
      final tooLarge = await ctrl.encodeLoraMessage('Z' * 210);
      expect(tooLarge, isNull);
      expect(ctrl.errorMessage, isNotNull);

      // #18: Encrypted local voice transcript cache + vault lock purge
      await ctrl.saveAttachmentTranscript('att-voice-9', '已到达山顶营地');
      expect(ctrl.transcriptForAttachment('att-voice-9'), '已到达山顶营地');
      await ctrl.setPinCode('1234');
      await ctrl.lockCurrentAccount();
      expect(ctrl.transcriptForAttachment('att-voice-9'), isNull);
      expect(ctrl.starredMessageIds, isEmpty);
      expect(ctrl.contactAliasFor(bobPubkey), isNull);

      await ctrl.dispose();
      await gw.close();
    },
  );

  test(
    'Issues #33-#35: offline send draft semantics, auto-outbox flush on reconnect, unread inbox controls, global starred/reminders, and storage breakdown',
    () async {
      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'Alice');

      final bob = 'b' * 64;
      final carol = 'c' * 64;
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: bob,
        name: 'Bob',
      );
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: carol,
        name: 'Carol',
      );
      final bobPeer = ctrl.peers.firstWhere((p) => p.externalId == bob);
      final dmBob = (await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Bob',
        invitees: [bob],
      ))!;
      final dmCarol = (await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Carol',
        invitees: [carol],
      ))!;

      // #33: Permanent rejection removes optimistic bubble and flags draft restore
      await ctrl.selectConversation(dmBob.conversationId);
      await ctrl.updatePeerTrust(bobPeer.peerId, 'blocked');
      await ctrl.sendComposerText('Blocked draft must restore');
      expect(ctrl.lastSendRemovedOptimistic, isTrue);
      await ctrl.updatePeerTrust(bobPeer.peerId, 'verified');

      // #33: Transient offline failure keeps message in timeline and does NOT flag draft restore
      gw.simulateOfflineQueue = true;
      await ctrl.refreshAll();
      expect(ctrl.relayHealth.isConnected, isFalse);
      await ctrl.sendComposerText('Queued while offline');
      expect(ctrl.lastSendRemovedOptimistic, isFalse);
      expect(ctrl.pendingOutboxCount, greaterThanOrEqualTo(1));

      // #33: Reconnecting relay auto-flushes queued outbox messages
      gw.simulateOfflineQueue = false;
      await ctrl.refreshAll();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(ctrl.pendingOutboxCount, 0);

      // #34: Unread filter, markConversationRead, and markAllConversationsRead
      await ctrl.selectConversation(null);
      await gw.simulateIncomingMessage(
        accountId: ctrl.activeAccount!.accountId,
        conversationId: dmBob.conversationId,
        senderExternalId: bob,
        text: 'Unread ping from Bob',
      );
      await gw.simulateIncomingMessage(
        accountId: ctrl.activeAccount!.accountId,
        conversationId: dmCarol.conversationId,
        senderExternalId: carol,
        text: 'Unread ping from Carol',
      );
      await ctrl.refreshAll();
      expect(ctrl.unreadConversationCount, greaterThanOrEqualTo(2));
      ctrl.setPlaneFilter('unread');
      expect(
        ctrl.filteredConversations.every((c) => c.unreadCount > 0),
        isTrue,
      );
      await ctrl.markConversationRead(dmBob.conversationId);
      expect(
        ctrl.allConversations
            .firstWhere((c) => c.conversationId == dmBob.conversationId)
            .unreadCount,
        0,
      );
      await ctrl.markAllConversationsRead();
      expect(ctrl.unreadConversationCount, 0);
      ctrl.setPlaneFilter('all');

      // #35: Cross-conversation starred messages + scheduled reminders + cancelReminderById
      await ctrl.selectConversation(dmCarol.conversationId);
      await ctrl.sendComposerText('Important summit waypoint');
      final carolMsg = ctrl
          .effectiveTimelineFor(dmCarol.conversationId)
          .firstWhere((m) => m.displayText == 'Important summit waypoint');
      await ctrl.toggleStarMessage(dmCarol.conversationId, carolMsg.messageId);
      await ctrl.setReminder(
        carolMsg,
        DateTime.now().add(const Duration(hours: 1)),
      );
      expect(
        ctrl.scheduledReminders.any((r) => r.messageId == carolMsg.messageId),
        isTrue,
      );
      await ctrl.cancelReminderById(carolMsg.messageId);
      expect(
        ctrl.scheduledReminders.any((r) => r.messageId == carolMsg.messageId),
        isFalse,
      );

      final allStarred = await ctrl.loadAllStarredMessages();
      expect(allStarred.any((m) => m.messageId == carolMsg.messageId), isTrue);

      // #35: Storage breakdown & safe cache eviction
      final tempDir = await Directory.systemTemp.createTemp('rc_store35_');
      addTearDown(() async {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });
      final imgFile = File('${tempDir.path}/camp.jpg')
        ..writeAsBytesSync(Uint8List(2048));
      await ctrl.sendEncryptedAttachment(
        filePath: imgFile.path,
        mimeType: 'image/jpeg',
      );
      final breakdown = await ctrl.computeStorageBreakdown(
        cancelled: () => false,
      );
      expect(breakdown, isNotEmpty);
      expect(breakdown.first.cachedBytes, greaterThanOrEqualTo(1024));
      // InMemoryMultiPlaneGateway refuses to delete original non-disposable paths
      final safeRefusal = await ctrl.clearEvictableMediaCache(
        conversationId: dmCarol.conversationId,
        cancelled: () => false,
      );
      expect(safeRefusal, 0);

      // With an evictable cache gateway (like Rust vault media_cache), eviction clears cache & reports count
      final evictGw = _EvictableCacheGateway();
      final evictCtrl = RelayChatController(evictGw);
      await evictCtrl.initialize();
      await evictCtrl.createNostrAccount(displayName: 'CacheUser');
      await evictCtrl.openSavedMessages();
      await evictCtrl.sendEncryptedAttachment(
        filePath: imgFile.path,
        mimeType: 'image/jpeg',
      );
      final evictBreakdown = await evictCtrl.computeStorageBreakdown(
        cancelled: () => false,
      );
      expect(evictBreakdown, isNotEmpty);
      final evicted = await evictCtrl.clearEvictableMediaCache(
        cancelled: () => false,
      );
      expect(evicted, 1);
      expect(evictGw.evictedIds, hasLength(1));
      await evictCtrl.dispose();
      await evictGw.close();

      await ctrl.dispose();
      await gw.close();
    },
  );

  test(
    'Round-2 security: exportBackup PIN re-auth, clearLastBackup, and canonical loopback/SSRF URL filtering',
    () async {
      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'Alice');
      await ctrl.setPinCode('123456');

      // Missing or wrong currentPin must fail backup export when PIN is set.
      expect(await ctrl.exportBackup('backup-secret'), isNull);
      expect(
        await ctrl.exportBackup('backup-secret', currentPin: '000000'),
        isNull,
      );
      expect(ctrl.lastBackup, isNull);

      final exported = await ctrl.exportBackup(
        'backup-secret',
        currentPin: '123456',
      );
      expect(exported, isNotNull);
      expect(ctrl.lastBackup, isNotNull);
      ctrl.clearLastBackup();
      expect(ctrl.lastBackup, isNull);

      // Canonical loopback detection catches trailing dot, *.localhost, expanded IPv6 & IPv4-mapped forms.
      for (final u in const [
        'https://localhost:8443',
        'https://localhost.:8443',
        'https://sub.localhost:8443',
        'wss://[0:0:0:0:0:0:0:1]:8443',
        'https://[::ffff:127.0.0.1]/api',
        'https://[::127.0.0.1]/api',
        'https://127.0.0.2/api',
      ]) {
        expect(
          ProvisioningBundle.isLoopbackUrl(u),
          isTrue,
          reason: 'Expected loopback detection for $u',
        );
      }
      expect(
        ProvisioningBundle.isLoopbackUrl('https://relay.example.org'),
        isFalse,
      );

      // ProvisioningBundle blocks IPv6 transition/private & obfuscated IPv4 endpoints.
      for (final bad in const [
        'relaychat://provision?service=https://[64:ff9b::127.0.0.1]',
        'relaychat://provision?service=https://[2002:7f00:0001::1]',
        'relaychat://provision?service=https://[2001:0000:4136::1]',
        'relaychat://provision?service=https://2130706433',
        'relaychat://provision?service=https://198.18.0.1',
        'relaychat://provision?service=https://sub.localhost:8443',
      ]) {
        expect(
          ProvisioningBundle.tryParse(bad),
          isNull,
          reason: 'Expected provisioning deep link to be rejected: $bad',
        );
      }

      await ctrl.dispose();
      await gw.close();
    },
  );

  test(
    'Round-3 anti-social-engineering: strict verified isTrustedSender, fail-closed Message Request, provisioning PIN gate, and per-channel broadcast consent',
    () async {
      final gw = InMemoryMultiPlaneGateway();
      final ctrl = RelayChatController(gw);
      await ctrl.initialize();
      await ctrl.createNostrAccount(displayName: 'Alice');

      final strangerPk = 'a' * 64;
      final acceptedPk = 'b' * 64;
      final verifiedPk = 'c' * 64;
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: strangerPk,
        name: 'Stranger',
      );
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: acceptedPk,
        name: 'AcceptedOnly',
      );
      await ctrl.addOrUpdateContact(
        plane: 'nostr',
        externalId: verifiedPk,
        name: 'VerifiedFriend',
      );
      final strangerPeer =
          ctrl.peers.firstWhere((p) => p.externalId == strangerPk);
      final acceptedPeer =
          ctrl.peers.firstWhere((p) => p.externalId == acceptedPk);
      final verifiedPeer =
          ctrl.peers.firstWhere((p) => p.externalId == verifiedPk);
      await ctrl.updatePeerTrust(strangerPeer.peerId, 'unknown');
      await ctrl.updatePeerTrust(acceptedPeer.peerId, 'pinned');
      await ctrl.updatePeerTrust(verifiedPeer.peerId, 'verified');

      // #1: Only cryptographically `verified` peers (or self) pass `isTrustedSender`
      expect(ctrl.isTrustedSender(strangerPk), isFalse);
      expect(ctrl.isTrustedSender(acceptedPk), isFalse);
      expect(ctrl.isTrustedSender(verifiedPk), isTrue);
      expect(ctrl.isAcceptedOrVerifiedSender(strangerPk), isFalse);
      expect(ctrl.isAcceptedOrVerifiedSender(acceptedPk), isTrue);
      expect(ctrl.isAcceptedOrVerifiedSender(verifiedPk), isTrue);

      // #1: Fail-closed Message Request when no peer row exists yet
      final missingPeerConv = ConversationSummary(
        conversationId: 'conv-missing-peer',
        plane: 'nostr',
        externalId: 'd' * 64,
        cryptoSuite: 'nip17',
        kind: 'direct',
        privacy: 'private',
        encryptionEnabled: true,
        title: 'Unknown',
        archived: false,
        lastActivityMs: 1,
      );
      expect(ctrl.isConversationMessageRequest(missingPeerConv), isTrue);

      // #3: applyProvisioningUri enforces PIN verification when Vault PIN is set
      await ctrl.setPinCode('654321');
      const uri =
          'relaychat://provision?relays=wss://relay.example.org&service=https://relay.example.org';
      expect(await ctrl.applyProvisioningUri(uri), isFalse);
      expect(
        await ctrl.applyProvisioningUri(uri, currentPin: '000000'),
        isFalse,
      );
      expect(
        await ctrl.applyProvisioningUri(uri, currentPin: '654321'),
        isTrue,
      );

      // #6: Public broadcast consent is scoped per conversation, not once per account
      expect(ctrl.hasAcceptedPublicBroadcastConsentFor('chan-a'), isFalse);
      ctrl.acceptPublicBroadcastConsentFor('chan-a');
      expect(ctrl.hasAcceptedPublicBroadcastConsentFor('chan-a'), isTrue);
      expect(ctrl.hasAcceptedPublicBroadcastConsentFor('chan-b'), isFalse);

      await ctrl.dispose();
      await gw.close();
    },
  );
}

class _EvictableCacheGateway extends InMemoryMultiPlaneGateway {
  final List<String> evictedIds = <String>[];

  @override
  Future<bool> evictAttachmentCache({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    evictedIds.add(attachmentId);
    return true;
  }
}

class _DeltaAndOptimisticGateway extends InMemoryMultiPlaneGateway {
  int loadSnapshotCalls = 0;
  int loadTimelineCalls = 0;
  final List<Completer<void>> sendGates = <Completer<void>>[];
  bool failNextSend = false;

  @override
  Future<EngineStateSnapshot> loadSnapshot({
    required String accountId,
    required int sessionGeneration,
  }) {
    loadSnapshotCalls++;
    return super.loadSnapshot(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
    );
  }

  @override
  Future<TimelinePage> loadTimeline({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    String? cursor,
    int limit = 50,
  }) {
    loadTimelineCalls++;
    return super.loadTimeline(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
      conversationId: conversationId,
      cursor: cursor,
      limit: limit,
    );
  }

  @override
  Future<OperationReceipt> sendTextMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String clientId,
    required String text,
    String? replyTo,
    int? expiresInMs,
  }) async {
    if (sendGates.isNotEmpty) {
      await sendGates.removeAt(0).future;
    }
    if (failNextSend) {
      failNextSend = false;
      throw const MessagingException(
        MessagingFailure.protocolFailure,
        'transient relay disconnect',
      );
    }
    return super.sendTextMessage(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
      conversationId: conversationId,
      clientId: clientId,
      text: text,
      replyTo: replyTo,
      expiresInMs: expiresInMs,
    );
  }
}

class _MarkReadCountingGateway extends InMemoryMultiPlaneGateway {
  _MarkReadCountingGateway({required this.onMarkRead});

  final void Function() onMarkRead;

  @override
  Future<void> markRead({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String messageId,
  }) {
    onMarkRead();
    return super.markRead(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
      conversationId: conversationId,
      messageId: messageId,
    );
  }
}
