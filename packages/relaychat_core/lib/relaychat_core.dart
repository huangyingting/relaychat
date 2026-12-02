export 'src/engine_gateway.dart';
export 'src/models.dart';
export 'src/qr_matrix.dart';
export 'src/reactive_controller.dart';

enum DeliveryState { pending, relayAccepted, failed, unknown }

enum MessagingFailure {
  sessionRequired,
  sessionChanged,
  accountLocked,
  invalidRequest,
  invalidRecipient,
  emptyMessage,
  relayRejected,
  deliveryUnknown,
  recipientNotReady,
  payloadTooLarge,
  invalidRelay,
  idempotencyConflict,
  permissionRequired,
  identityChanged,
  cryptoFailure,
  unsupportedCapability,
  nativeUnavailable,
  resourceLimit,
  protocolFailure,
}

class MessagingException implements Exception {
  const MessagingException(this.failure, [this.detail]);

  final MessagingFailure failure;
  final String? detail;

  @override
  String toString() =>
      detail ??
      switch (failure) {
        MessagingFailure.sessionRequired =>
          'Create or import an identity first.',
        MessagingFailure.sessionChanged =>
          'Your identity changed. Return to the inbox before continuing.',
        MessagingFailure.accountLocked =>
          'The encrypted vault is locked. Unlock it with your PIN first.',
        MessagingFailure.invalidRequest =>
          'The request parameters were invalid or malformed.',
        MessagingFailure.invalidRecipient =>
          'Enter a valid npub or 64-character public key.',
        MessagingFailure.emptyMessage => 'Enter a message first.',
        MessagingFailure.relayRejected =>
          'The relay did not accept the message.',
        MessagingFailure.deliveryUnknown =>
          'Relay confirmation timed out. The message may still arrive; check '
              'history before sending it again.',
        MessagingFailure.recipientNotReady =>
          'No usable NIP-17 inbox relay list (kind 10050) was found for this peer.',
        MessagingFailure.payloadTooLarge =>
          'This prototype supports at most 4096 UTF-8 bytes per message.',
        MessagingFailure.invalidRelay =>
          'Use wss:// relay URLs, or ws:// with a loopback IP for local testing.',
        MessagingFailure.idempotencyConflict =>
          'Client message ID already exists with different parameters.',
        MessagingFailure.permissionRequired =>
          'Explicit user audience confirmation is required before sharing across planes.',
        MessagingFailure.identityChanged =>
          'Peer cryptographic identity changed; re-verify QR before continuing.',
        MessagingFailure.cryptoFailure =>
          'Cryptographic verification or decryption failed.',
        MessagingFailure.unsupportedCapability =>
          'This transport plane does not support the requested capability.',
        MessagingFailure.nativeUnavailable =>
          'The native engine could not be loaded. Build it and check the library path.',
        MessagingFailure.resourceLimit =>
          'This in-memory demo reached its resource limit. Do not use it for important conversations.',
        MessagingFailure.protocolFailure =>
          'The native protocol operation failed.',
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
      : identity = gateway.currentPublicKey?.trim().toLowerCase(),
        peer = gateway.resolvePublicKey(recipient).trim().toLowerCase() {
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
    if (limit < 1 || limit > 100) throw ArgumentError.value(limit, 'limit');
    final messages = await gateway.loadMessages(peer, limit: limit);
    _checkSession();
    final byId = <String, DirectMessage>{};
    for (final message in messages) {
      final sender = message.sender.trim().toLowerCase();
      final recipientKey = message.recipient.trim().toLowerCase();
      if ((sender == identity && recipientKey == peer) ||
          (sender == peer && recipientKey == identity)) {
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
    if (gateway.currentPublicKey?.trim().toLowerCase() != identity) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
  }
}
