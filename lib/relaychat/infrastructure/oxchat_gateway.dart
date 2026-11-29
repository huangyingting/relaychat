import 'dart:async';

import 'package:chatcore/chat-core.dart';
import 'package:nostr_core_dart/nostr.dart';
import 'package:relaychat_core/relaychat_core.dart' as app;

class OxchatGateway implements app.MessagingGateway {
  @override
  String? get currentPublicKey {
    final account = Account.sharedInstance;
    return account.me == null || account.currentPubkey.isEmpty
        ? null
        : account.currentPubkey;
  }

  @override
  String resolvePublicKey(String input) {
    final value = input.trim();
    try {
      if (value.startsWith('npub1')) {
        final decoded = Nip19.decodePubkey(value).toLowerCase();
        if (RegExp(r'^[0-9a-f]{64}$').hasMatch(decoded)) return decoded;
      }
      if (RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(value)) {
        return value.toLowerCase();
      }
    } catch (_) {
      // A failed bech32 checksum must not become a usable recipient.
    }
    throw const app.MessagingException(app.MessagingFailure.invalidRecipient);
  }

  @override
  Future<List<app.Contact>> loadContacts() async => [
        for (final contact in Contacts.sharedInstance.allContacts.values)
          app.Contact(
            publicKey: contact.pubKey,
            name: contact.nickName ?? contact.name ?? contact.pubKey,
          ),
      ]..sort((a, b) => a.name.compareTo(b.name));

  @override
  Future<List<app.DirectMessage>> loadMessages(String peer,
      {int limit = 100}) async {
    final result = await Messages.loadMessagesFromDB(
      receiver: peer,
      messageTypes: [MessageType.text],
      limit: limit,
    );
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return [
      for (final message in (result['messages'] as List).cast<MessageDBISAR>())
        if (message.chatType == 0 &&
            message.groupId.isEmpty &&
            message.sessionId.isEmpty &&
            message.type == 'text' &&
            (message.expiration == null || message.expiration! > now))
          app.DirectMessage(
            id: message.messageId,
            sender: message.sender,
            recipient: message.receiver,
            text: message.decryptContent,
            createdAt: DateTime.fromMillisecondsSinceEpoch(
                message.createTime * 1000,
                isUtc: true),
            delivery: switch (message.status) {
              0 => app.DeliveryState.pending,
              1 => app.DeliveryState.relayAccepted,
              _ => app.DeliveryState.failed,
            },
          ),
    ];
  }

  @override
  Future<app.SendReceipt> sendText(String peer, String text) async {
    final OKEvent result;
    try {
      result = await Contacts.sharedInstance
          .sendPrivateMessage(peer, '', '', MessageType.text, text)
          .timeout(const Duration(seconds: 30));
    } on TimeoutException {
      // Timing out does not cancel the upstream publish operation.
      throw const app.MessagingException(app.MessagingFailure.deliveryUnknown);
    }
    if (!result.status) {
      throw const app.MessagingException(app.MessagingFailure.relayRejected);
    }
    return app.SendReceipt(result.eventId);
  }
}
