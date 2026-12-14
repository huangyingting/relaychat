import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_ui/src/lora_serial.dart';

void main() {
  late Directory state;
  final key = base64Encode(List.generate(32, (i) => i));
  final frame = base64Encode([
    0x52,
    0x4c,
    1,
    3,
    ...List.generate(16, (i) => i),
    ...utf8.encode('test radio'),
  ]);
  LoraSerialCodec codec(bool sideB, {String? psk}) => LoraSerialCodec(
    keyBase64: psk ?? key,
    sideB: sideB,
    stateDirectory: state,
  );
  setUp(() {
    state = Directory(
      'build/lora-test-$pid-${DateTime.now().microsecondsSinceEpoch}',
    )..createSync(recursive: true);
  });
  tearDown(() => state.deleteSync(recursive: true));

  test(
    'rejects wrong key, reflection, modification, plaintext and replay',
    () async {
      final a = codec(false);
      final wire = await a.encode(frame);
      final bad = [...wire];
      bad[30] = bad[30] == 65 ? 66 : 65;
      final wrong = codec(
        true,
        psk: base64Encode(List.generate(32, (i) => i + 1)),
      );
      for (final receiver in [a, wrong]) {
        expect(await receiver.decode(Stream.value(wire)).toList(), isEmpty);
      }
      final incoming = Stream.fromIterable([
        bad,
        ascii.encode('$frame\n'),
        [255, 10, ...List.filled(1000, 65), ...wire],
        wire.sublist(0, 8),
        [...wire.sublist(8), ...wire],
      ]);
      expect(await codec(true).decode(incoming).toList(), [frame]);
      expect(await codec(true).decode(Stream.value(wire)).toList(), isEmpty);
      final next = await codec(false).encode(frame);
      expect(
        await codec(true).decode(Stream.value([...wire, ...next])).toList(),
        [frame],
      );
    },
  );

  test('rejects missing PSK and oversize frames before serial write', () async {
    expect(() => codec(true, psk: ''), throwsFormatException);
    final a = codec(false);
    final max = await a.encode(base64Encode(List.filled(125, 1)));
    expect(max.length, lessThanOrEqualTo(220));
    await expectLater(
      a.encode(base64Encode(List.filled(126, 1))),
      throwsFormatException,
    );
  });

  test(
    'Linux pseudo-terminal loops encrypted records between opposite sides',
    () async {
      final sender = RelayChatController(InMemoryMultiPlaneGateway());
      final receiver = RelayChatController(InMemoryMultiPlaneGateway());
      for (final controller in [sender, receiver]) {
        addTearDown(controller.dispose);
        await controller.initialize();
        await controller.createNostrAccount(
          displayName: controller == sender ? 'Alice' : 'Bob',
        );
      }
      final outgoing = await sender.encodeLoraMessage('Serial loopback ✓');
      final echo = await Process.start('python3', [
        '-u',
        '-c',
        '''
import os, pty
master, slave = pty.openpty()
print(os.ttyname(slave))
while True:
    os.write(master, os.read(master, 1024))
''',
      ]);
      try {
        final path = await echo.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        final port = await LoraSerialPort.open(path);
        try {
          port.write(await codec(false).encode(outgoing!.frameBase64));
          final received = await codec(true)
              .decode(port.read())
              .first
              .timeout(const Duration(seconds: 5));
          final message = await receiver.ingestLoraFrame(received);
          expect(message?.decryptedBody, 'Serial loopback ✓');
        } finally {
          port.close();
        }
      } finally {
        echo.kill();
        await echo.exitCode;
      }
    },
    skip: !Platform.isLinux,
  );
}
