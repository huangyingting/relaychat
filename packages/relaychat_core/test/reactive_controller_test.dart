import 'package:relaychat_core/relaychat_core.dart';
import 'package:test/test.dart';

void main() {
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
}
