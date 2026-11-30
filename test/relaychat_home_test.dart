import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ox_chat_project/relaychat/presentation/relaychat_home.dart';
import 'package:ox_chat_project/relaychat/preview/preview_gateway.dart';
import 'package:relaychat_core/relaychat_core.dart';

class RejectingGateway extends PreviewGateway {
  @override
  Future<SendReceipt> sendText(String peer, String text) async =>
      throw const MessagingException(MessagingFailure.deliveryUnknown);
}

class UnknownGateway extends PreviewGateway {
  @override
  Future<List<DirectMessage>> loadMessages(String peer,
          {int limit = 100}) async =>
      [
        DirectMessage(
            id: 'uncertain',
            sender: currentPublicKey,
            recipient: peer,
            text: 'uncertain message',
            createdAt: DateTime.utc(2026),
            delivery: DeliveryState.unknown)
      ];
}

Future<void> openChat(WidgetTester tester, MessagingGateway gateway) async {
  await tester.pumpWidget(
      MaterialApp(home: RelayChatHome(gateway: gateway, preview: true)));
  await tester.pump();
  await tester.tap(find.text('Preview contact'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the native session can be closed from the inbox app bar',
      (tester) async {
    var closed = false;
    await tester.pumpWidget(MaterialApp(
        home: RelayChatHome(
            gateway: PreviewGateway(),
            notice: 'Memory-only native session',
            onCloseSession: () => closed = true)));
    await tester.pump();
    await tester.tap(find.byTooltip('End demo session'));
    expect(closed, isTrue);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('unknown delivery is not presented as acceptance',
      (tester) async {
    await openChat(tester, UnknownGateway());
    expect(find.text('Confirmation unknown; may still arrive'), findsOneWidget);
    expect(find.text('Accepted by relay'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('opens our inbox and sends through the injected gateway',
      (tester) async {
    await openChat(tester, PreviewGateway());
    await tester.enterText(find.byKey(const Key('message-draft')), 'hello');
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(find.text('hello'), findsOneWidget);
    expect(find.text('Awaiting relay confirmation'), findsOneWidget);
    final draft =
        tester.widget<TextField>(find.byKey(const Key('message-draft')));
    expect(draft.controller!.text, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('preserves the draft and warns when delivery is uncertain',
      (tester) async {
    await openChat(tester, RejectingGateway());
    await tester.enterText(find.byKey(const Key('message-draft')), 'keep me');
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(find.textContaining('may still arrive'), findsOneWidget);
    final draft =
        tester.widget<TextField>(find.byKey(const Key('message-draft')));
    expect(draft.controller!.text, 'keep me');
    await tester.pumpWidget(const SizedBox());
  });
}
