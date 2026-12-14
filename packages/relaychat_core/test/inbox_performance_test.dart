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
  });
}
