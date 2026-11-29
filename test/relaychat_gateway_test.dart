import 'package:flutter_test/flutter_test.dart';
import 'package:nostr_core_dart/nostr.dart';
import 'package:ox_chat_project/relaychat/infrastructure/oxchat_gateway.dart';
import 'package:relaychat_core/relaychat_core.dart';

void main() {
  final gateway = OxchatGateway();
  final publicKey = 'a' * 64;

  test('resolves npub through the upstream NIP-19 implementation', () {
    final encoded = Nip19.encodePubkey(publicKey) as String;
    expect(gateway.resolvePublicKey(' $encoded '), publicKey);
    expect(gateway.resolvePublicKey(publicKey.toUpperCase()), publicKey);
  });

  test('rejects malformed checksums, private keys and short public keys', () {
    final encoded = Nip19.encodePubkey(publicKey) as String;
    final corrupted =
        '${encoded.substring(0, encoded.length - 1)}${encoded.endsWith('q') ? 'p' : 'q'}';
    for (final input in [corrupted, 'npub1invalid', 'nsec1secret', 'abc']) {
      expect(
        () => gateway.resolvePublicKey(input),
        throwsA(isA<MessagingException>().having((error) => error.failure,
            'failure', MessagingFailure.invalidRecipient)),
      );
    }
  });
}
