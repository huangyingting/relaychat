enum DeliveryState { pending, relayAccepted, failed }

enum MessagingFailure {
  sessionRequired,
  sessionChanged,
  invalidRecipient,
  emptyMessage,
  relayRejected,
  deliveryUnknown,
}

class MessagingException implements Exception {
  const MessagingException(this.failure);

  final MessagingFailure failure;

  @override
  String toString() => switch (failure) {
        MessagingFailure.sessionRequired =>
          'Create or import an identity first.',
        MessagingFailure.sessionChanged =>
          'Your identity changed. Return to the inbox before continuing.',
        MessagingFailure.invalidRecipient =>
          'Enter a valid npub or 64-character public key.',
        MessagingFailure.emptyMessage => 'Enter a message first.',
        MessagingFailure.relayRejected =>
          'The relay did not accept the message.',
        MessagingFailure.deliveryUnknown =>
          'Relay confirmation timed out. The message may still arrive; check '
              'history before sending it again.',
      };
}

class Contact {
  const Contact({required this.publicKey, required this.name});

  final String publicKey;
  final String name;
}

class DirectMessage {
  const DirectMessage({
    required this.id,
    required this.sender,
    required this.recipient,
    required this.text,
    required this.createdAt,
    required this.delivery,
  });

  final String id;
  final String sender;
  final String recipient;
  final String text;
  final DateTime createdAt;
  final DeliveryState delivery;
}

class SendReceipt {
  const SendReceipt(this.eventId);

  final String eventId;
}

abstract interface class MessagingGateway {
  String? get currentPublicKey;
  String resolvePublicKey(String input);
  Future<List<Contact>> loadContacts();
  Future<List<DirectMessage>> loadMessages(String peer, {int limit = 100});
  Future<SendReceipt> sendText(String peer, String text);
}

class ConversationService {
  ConversationService(this.gateway, String recipient)
      : identity = gateway.currentPublicKey,
        peer = gateway.resolvePublicKey(recipient) {
    _checkSession();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(peer)) {
      throw const MessagingException(MessagingFailure.invalidRecipient);
    }
  }

  final MessagingGateway gateway;
  final String? identity;
  final String peer;

  Future<List<DirectMessage>> history({int limit = 100}) async {
    _checkSession();
    if (limit < 1) throw ArgumentError.value(limit, 'limit');
    final messages = await gateway.loadMessages(peer, limit: limit);
    _checkSession();
    final byId = <String, DirectMessage>{};
    for (final message in messages) {
      if ((message.sender == identity && message.recipient == peer) ||
          (message.sender == peer && message.recipient == identity)) {
        byId[message.id] = message;
      }
    }
    final result = byId.values.toList()
      ..sort((a, b) {
        final time = a.createdAt.compareTo(b.createdAt);
        return time != 0 ? time : a.id.compareTo(b.id);
      });
    return List.unmodifiable(
      result.length > limit ? result.sublist(result.length - limit) : result,
    );
  }

  Future<SendReceipt> send(String text) async {
    _checkSession();
    if (text.trim().isEmpty) {
      throw const MessagingException(MessagingFailure.emptyMessage);
    }
    final receipt = await gateway.sendText(peer, text);
    _checkSession();
    return receipt;
  }

  void _checkSession() {
    if (identity == null || identity!.isEmpty) {
      throw const MessagingException(MessagingFailure.sessionRequired);
    }
    if (gateway.currentPublicKey != identity) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
  }
}
