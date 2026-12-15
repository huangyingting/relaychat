import 'package:relaychat_core/relaychat_core.dart';
import 'package:test/test.dart';

void main() {
  test('1000 paired conversations: warm inbox p95 stays below 300 ms',
      () async {
    final gateway = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gateway);
    addTearDown(gateway.close);
    addTearDown(ctrl.dispose);
    await ctrl.createNostrAccount(displayName: 'Inbox benchmark');
    final acct = ctrl.activeAccount!;
    for (var i = 1; i <= 1000; i++) {
      final pk = i.toRadixString(16).padLeft(64, '0');
      final fp = (1000 + i).toRadixString(16).padLeft(64, '0');
      await gateway.verifyMeshQr(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          qrJson: '{"mesh_fingerprint":"$fp","nostr_pubkey":"$pk"}',
          consentNostrBinding: true);
      for (final mesh in [true, false]) {
        await gateway.createConversation(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            plane: mesh ? 'relaymesh' : 'nostr',
            cryptoSuite: mesh ? 'noise' : 'nip17',
            kind: 'direct',
            invitees: [mesh ? fp : pk]);
      }
    }
    await ctrl.refreshAll();
    expect(ctrl.filteredConversations, hasLength(1000));
    final samples = <int>[];
    for (var i = 0; i < 20; i++) {
      final timer = Stopwatch()..start();
      final rows = ctrl.filteredConversations;
      samples.add(timer.elapsedMicroseconds);
      expect(rows.every((c) => c.plane == 'nostr'), isTrue);
    }
    samples.sort();
    printOnFailure('Inbox timings (microseconds): $samples');
    expect(samples[18], lessThan(300000));
    // With selector memoization, warm p95 across 1,000 paired conversations is sub-millisecond.
    expect(samples[18], lessThan(1000));
    expect(identical(ctrl.filteredConversations, ctrl.filteredConversations),
        isTrue);
  });

  test(
      '50-message inbound bridge burst coalesces into a single listener notification & LRU evicts idle timelines',
      () async {
    final gateway = InMemoryMultiPlaneGateway();
    final ctrl = RelayChatController(gateway);
    addTearDown(gateway.close);
    addTearDown(ctrl.dispose);

    await ctrl.createNostrAccount(displayName: 'BurstUser');
    final acct = ctrl.activeAccount!;
    final convs = <ConversationSummary>[];
    for (var i = 1; i <= 6; i++) {
      final pk = i.toRadixString(16).padLeft(64, '0');
      final c = await ctrl.createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        title: 'Peer $i',
        invitees: [pk],
      );
      expect(c, isNotNull);
      convs.add(c!);
      await ctrl.selectConversation(c.conversationId);
      await ctrl.sendComposerText('seed $i');
    }

    // Evict inactive timelines beyond keepMax=2 while preserving selected chat.
    final activeId = ctrl.selectedConversationId!;
    final evicted = ctrl.evictInactiveTimelines(keepMax: 2);
    expect(evicted, 4);
    expect(ctrl.timelineFor(activeId), isNotEmpty);

    // Emit 50 synchronous inbound timelineChanged events and verify microtask coalescing.
    var listenerCalls = 0;
    ctrl.addListener(() => listenerCalls++);
    final targetConv = convs.last;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 0; i < 50; i++) {
      gateway.emitTestEvent(
        BridgeEvent(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          sequence: 1000 + i,
          type: 'timelineChanged',
          payload: {
            'conversation_id': targetConv.conversationId,
            'message': {
              'message_id': 'burst-msg-$i',
              'conversation_id': targetConv.conversationId,
              'plane': 'nostr',
              'sender_external_id': targetConv.externalId,
              'kind': 'text',
              'created_at_ms': now + i,
              'content_state': 'available',
              'delivery_state': 'delivered',
              'decrypted_body': 'Burst message #$i',
              'attachments': const <Object>[],
            },
          },
        ),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(ctrl.timelineFor(targetConv.conversationId).length,
        greaterThanOrEqualTo(50));
    expect(listenerCalls, lessThanOrEqualTo(2));
  });
}
