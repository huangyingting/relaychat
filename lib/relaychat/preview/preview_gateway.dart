import 'package:relaychat_core/relaychat_core.dart';

class PreviewGateway implements MessagingGateway {
  final _messages = <DirectMessage>[];
  int _sequence = 0;

  @override
  String get currentPublicKey => 'a' * 64;

  @override
  String resolvePublicKey(String input) => input.trim().toLowerCase();

  @override
  Future<List<Contact>> loadContacts() async => [
        Contact(publicKey: 'b' * 64, name: 'Preview contact'),
      ];

  @override
  Future<List<DirectMessage>> loadMessages(String peer,
          {int limit = 100}) async =>
      List.of(_messages);

  @override
  Future<SendReceipt> sendText(String peer, String text) async {
    final id = 'preview-${++_sequence}';
    _messages.add(DirectMessage(
      id: id,
      sender: currentPublicKey,
      recipient: peer,
      text: text,
      createdAt: DateTime.now().toUtc(),
      delivery: DeliveryState.pending,
    ));
    return SendReceipt(id);
  }
}
