import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nostr_core_dart/nostr.dart';
import 'package:relaychat_native/relaychat_native.dart';

import '../packages/relaychat_native/test/support/relay.dart';

void main() {
  test('independent Dart NIP-17 crypto and native Rust exchange real envelopes',
      () async {
    final relay = await LocalRelay.start();
    addTearDown(relay.close);
    final alice = await NativeNip17Gateway.open(
        libraryPath: nativeTestLibrary, relays: [relay.url], timeoutSeconds: 2);
    addTearDown(alice.close);
    final bob = Keychain.generate();
    final socket = await WebSocket.connect(relay.url);
    addTearDown(() => socket.close());
    final packets = socket
        .map((value) => jsonDecode(value as String) as List<dynamic>)
        .asBroadcastStream();
    final challenge = await packets
        .firstWhere((packet) => packet[0] == 'AUTH')
        .timeout(const Duration(seconds: 5));
    final auth = await Event.from(
      kind: 22242,
      tags: [
        ['challenge', challenge[1] as String],
        ['relay', relay.url]
      ],
      content: '',
      pubkey: bob.public,
      privkey: bob.private,
    );
    final authenticated = packets
        .firstWhere((packet) => packet[0] == 'OK' && packet[1] == auth.id);
    socket.add(jsonEncode(['AUTH', auth]));
    expect(
        (await authenticated.timeout(const Duration(seconds: 5)))[2], isTrue);

    Future<void> publish(Event event) async {
      final acknowledged = packets
          .firstWhere((packet) => packet[0] == 'OK' && packet[1] == event.id);
      socket.add(jsonEncode(['EVENT', event]));
      expect(
          (await acknowledged.timeout(const Duration(seconds: 5)))[2], isTrue);
    }

    await publish(
        await Nip17.encodeDMRelays([relay.url], bob.public, bob.private));
    final incoming = packets.firstWhere(
        (packet) => packet[0] == 'EVENT' && packet[1] == 'dart-inbox');
    socket.add(jsonEncode([
      'REQ',
      'dart-inbox',
      {
        'kinds': [1059],
        '#p': [bob.public]
      },
    ]));
    await alice.sendText(bob.public, 'Rust to Dart: 你好');
    final packet = await incoming.timeout(const Duration(seconds: 5));
    final outer = await Event.fromJson(packet[2] as Map<String, dynamic>);
    expect(await outer.isValid(), isTrue);
    final rumor = await Nip17.decode(outer, bob.public, bob.private);
    expect(rumor, isNotNull);
    expect(rumor!.pubkey, alice.currentPublicKey);
    expect(rumor.kind, 14);
    expect(rumor.content, 'Rust to Dart: 你好');
    expect(rumor.id, (await alice.loadMessages(bob.public)).single.id);

    final reply = await Nip17.encodeSealedGossipDM(alice.currentPublicKey!,
        'Dart to Rust: 你好', '', '', bob.public, bob.private);
    await publish(reply);
    await Future<void>(() async {
      while (!(await alice.loadMessages(bob.public))
          .any((message) => message.text == 'Dart to Rust: 你好')) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }).timeout(const Duration(seconds: 5));
  }, timeout: const Timeout(Duration(seconds: 30)));
}
