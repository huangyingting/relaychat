import 'dart:async';

import 'package:relaychat_core/relaychat_core.dart';
import 'package:test/test.dart';

final me = 'a' * 64;
final peer = 'b' * 64;
final other = 'c' * 64;

class FakeGateway implements MessagingGateway {
  @override
  String? currentPublicKey = me;
  List<DirectMessage> messages = [];
  String? sentText;
  MessagingException? sendError;
  Completer<List<DirectMessage>>? pendingHistory;

  @override
  String resolvePublicKey(String input) => input.trim().toLowerCase();

  @override
  Future<List<Contact>> loadContacts() async => [];

  @override
  Future<List<DirectMessage>> loadMessages(String peer,
      {int limit = 100}) async {
    if (pendingHistory != null) return pendingHistory!.future;
    return messages;
  }

  @override
  Future<SendReceipt> sendText(String peer, String text) async {
    if (sendError != null) throw sendError!;
    sentText = text;
    return const SendReceipt('event');
  }
}

DirectMessage message(
        String id, String sender, String recipient, int seconds) =>
    DirectMessage(
      id: id,
      sender: sender,
      recipient: recipient,
      text: id,
      createdAt:
          DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true),
      delivery: DeliveryState.relayAccepted,
    );

Matcher failure(MessagingFailure value) => isA<MessagingException>()
    .having((error) => error.failure, 'failure', value);

void main() {
  test('filters other conversations, deduplicates and returns latest in order',
      () async {
    final gateway = FakeGateway()
      ..messages = [
        message('new', peer, me, 3),
        message('foreign', other, me, 4),
        message('old', me, peer, 1),
        message('middle', me, peer, 2),
        message('new', peer, me, 3),
      ];
    final history = await ConversationService(gateway, peer).history(limit: 2);
    expect(history.map((item) => item.id), ['middle', 'new']);
  });

  test('rejects private keys and malformed recipients', () {
    expect(() => ConversationService(FakeGateway(), 'nsec1secret'),
        throwsA(failure(MessagingFailure.invalidRecipient)));
  });

  test('requires a session and prevents sending after an identity switch',
      () async {
    final gateway = FakeGateway()..currentPublicKey = null;
    expect(() => ConversationService(gateway, peer),
        throwsA(failure(MessagingFailure.sessionRequired)));
    gateway.currentPublicKey = me;
    final service = ConversationService(gateway, peer);
    gateway.currentPublicKey = other;
    await expectLater(service.send('hello'),
        throwsA(failure(MessagingFailure.sessionChanged)));
    expect(gateway.sentText, isNull);
  });

  test('rejects history completed for a different identity', () async {
    final gateway = FakeGateway()
      ..pendingHistory = Completer<List<DirectMessage>>();
    final history = ConversationService(gateway, peer).history();
    gateway.currentPublicKey = other;
    gateway.pendingHistory!.complete([message('old', me, peer, 1)]);
    await expectLater(
        history, throwsA(failure(MessagingFailure.sessionChanged)));
  });

  test('rejects blank messages and preserves intentional whitespace', () async {
    final gateway = FakeGateway();
    final service = ConversationService(gateway, peer);
    await expectLater(
        service.send(' \n '), throwsA(failure(MessagingFailure.emptyMessage)));
    expect(gateway.sentText, isNull);
    await service.send('  hello\n');
    expect(gateway.sentText, '  hello\n');
  });

  test('propagates uncertain delivery instead of treating it as success',
      () async {
    final gateway = FakeGateway()
      ..sendError = const MessagingException(MessagingFailure.deliveryUnknown);
    await expectLater(ConversationService(gateway, peer).send('hello'),
        throwsA(failure(MessagingFailure.deliveryUnknown)));
  });
}
