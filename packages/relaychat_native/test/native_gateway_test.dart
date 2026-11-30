import 'dart:async';
import 'dart:io';

import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_native/relaychat_native.dart';
import 'package:test/test.dart';

import 'support/relay.dart';

void main() {
  late LocalRelay relay;
  final sessions = <NativeNip17Gateway>[];

  Future<NativeNip17Gateway> open() async {
    final session = await NativeNip17Gateway.open(
        libraryPath: nativeTestLibrary, relays: [relay.url], timeoutSeconds: 1);
    sessions.add(session);
    return session;
  }

  Future<List<DirectMessage>> waitForMessages(
          NativeNip17Gateway session, String peer, int count) =>
      Future<List<DirectMessage>>(() async {
        while (true) {
          final messages = await session.loadMessages(peer);
          if (messages.length == count) return messages;
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }).timeout(const Duration(seconds: 5));

  setUpAll(() async => relay = await LocalRelay.start());
  tearDownAll(() => relay.close());
  tearDown(() async {
    await Future.wait(sessions.map((session) => session.close()));
    sessions.clear();
  });

  test('C ABI shares native sessions across isolates and sends both ways',
      () async {
    final alice = await open();
    final bob = await open();
    final aliceKey = alice.currentPublicKey!;
    final bobKey = bob.currentPublicKey!;
    expect(alice.resolvePublicKey(bob.npub), bobKey);
    expect(alice.resolvePublicKey(bobKey.toUpperCase()), bobKey);

    await ConversationService(alice, bob.npub).send('hello from Dart to Rust');
    final received = await waitForMessages(bob, aliceKey, 1);
    expect(received.single.text, 'hello from Dart to Rust');
    expect(received.single.sender, aliceKey);
    expect((await alice.loadMessages(bobKey)).single.delivery,
        DeliveryState.relayAccepted);
    await bob.sendText(aliceKey, 'reply');
    final history = await waitForMessages(alice, bobKey, 2);
    expect(history.map((message) => message.text),
        containsAll(['hello from Dart to Rust', 'reply']));
    expect((await alice.loadContacts()).single.publicKey, bobKey);

    await alice.sendText(bobKey, 'hello from Dart to Rust');
    final repeated = await waitForMessages(bob, aliceKey, 3);
    final copies = repeated
        .where((message) => message.text == 'hello from Dart to Rust')
        .toList();
    expect(copies.length, 2);
    expect(copies.first.id, isNot(copies.last.id));
  });

  test('missing recipient readiness and oversized UTF-8 stay explicit',
      () async {
    final alice = await open();
    const peer =
        '79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798';
    await expectLater(
        alice.sendText(peer, 'not ready'),
        throwsA(isA<MessagingException>().having((error) => error.failure,
            'failure', MessagingFailure.recipientNotReady)));
    await expectLater(
        alice.sendText(peer, '中' * 1366),
        throwsA(isA<MessagingException>().having((error) => error.failure,
            'failure', MessagingFailure.payloadTooLarge)));
    expect(await alice.loadMessages(peer), isEmpty);
    expect(() => alice.resolvePublicKey('nsec1not-a-public-key'),
        throwsA(isA<MessagingException>()));
  });

  test(
      'closing invalidates the captured conversation and a new identity is new',
      () async {
    final alice = await open();
    final bob = await open();
    final key = alice.currentPublicKey;
    final conversation = ConversationService(alice, bob.npub);
    await Future.wait([alice.close(), alice.close()]);
    expect(alice.currentPublicKey, isNull);
    await expectLater(
        conversation.history(),
        throwsA(isA<MessagingException>().having((error) => error.failure,
            'failure', MessagingFailure.sessionChanged)));
    final replacement = await open();
    expect(replacement.currentPublicKey, isNot(key));
  });

  test('uncertain UI retries reuse the same native message identity', () async {
    final unavailable =
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(unavailable.close);
    final alice = await open();
    final bob = await NativeNip17Gateway.open(
        libraryPath: nativeTestLibrary,
        relays: [relay.url],
        inboxRelays: ['ws://127.0.0.1:${unavailable.port}/'],
        timeoutSeconds: 1);
    sessions.add(bob);
    final peer = bob.currentPublicKey!;
    final unknown = throwsA(isA<MessagingException>().having(
        (error) => error.failure, 'failure', MessagingFailure.deliveryUnknown));
    await expectLater(alice.sendText(peer, 'retry safely'), unknown);
    final first = (await alice.loadMessages(peer)).single;
    expect(first.delivery, DeliveryState.unknown);
    await expectLater(alice.sendText(peer, 'retry safely'), unknown);
    final second = (await alice.loadMessages(peer)).single;
    expect(second.id, first.id);
  });
}
