import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:relaychat_ui/native_demo.dart';

void main() {
  testWidgets(
    'starts without opening an identity or connecting automatically',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: NativeRelayChat()));
      await tester.pump();
      expect(
        find.textContaining('identity and history are memory-only'),
        findsOneWidget,
      );
      expect(find.text('Create ephemeral identity'), findsOneWidget);
      expect(find.textContaining('Your public key:'), findsNothing);
      expect(find.byType(TextField), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox());
    },
  );
}
