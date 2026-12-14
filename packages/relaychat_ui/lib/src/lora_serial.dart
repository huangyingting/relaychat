import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' hide Hmac;
import 'package:ffi/ffi.dart';

/// Pair one A endpoint with one B endpoint using a unique random 32-byte PSK.
/// Each serial record is Base64(version | nonce | ciphertext | tag) + LF.
/// The encrypted payload is a big-endian sequence followed by the RL frame.
class LoraSerialCodec {
  LoraSerialCodec._(this._tx, this._rx, this._state);

  factory LoraSerialCodec({
    required String keyBase64,
    required bool sideB,
    required Directory stateDirectory,
  }) {
    if (keyBase64.length != 44) throw const FormatException('Invalid PSK');
    final key = base64Decode(keyBase64);
    if (key.length != 32 ||
        base64Encode(key) != keyBase64 ||
        key.every((byte) => byte == key.first)) {
      throw const FormatException('Invalid PSK');
    }
    Digest derive(String label) =>
        Hmac(sha256, key).convert(ascii.encode('RelayChat/LoRa/v1/$label'));
    final a = SecretKey(derive('A->B').bytes);
    final b = SecretKey(derive('B->A').bytes);
    return LoraSerialCodec._(
      sideB ? b : a,
      sideB ? a : b,
      '${stateDirectory.path}/${derive('state')}-${sideB ? 'B' : 'A'}',
    );
  }

  final SecretKey _tx;
  final SecretKey _rx;
  final String _state;
  final _cipher = Chacha20.poly1305Aead();
  static const _version = 1;
  static const _maxLine = 216; // Largest Base64 multiple of four + LF ≤220 B.
  static const maxMessageBytes = 105; // 162 - version/nonce/tag/seq/RL header.

  // Reserve before send; persist only authenticated inbound sequence numbers.
  // Use a separate lock inode so replacing the checkpoint stays atomic.
  Future<int?> _advance(String direction, [int? received]) =>
      _persist('$_state.$direction', received);

  static Future<int?> _persist(String path, int? received) => Isolate.run(() {
    File(path).parent.createSync(recursive: true);
    final lock = File('$path.lock').openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      final file = File(path);
      final last = file.existsSync() ? int.parse(file.readAsStringSync()) : 0;
      if (last < 0 || last == 0x7fffffffffffffff) {
        throw StateError('Rotate radio key');
      }
      final next = received ?? last + 1;
      if (next <= last) return null;
      File('$path.new')
        ..writeAsStringSync('$next', flush: true)
        ..renameSync(path);
      return next;
    } finally {
      lock.closeSync();
    }
  });

  Future<List<int>> encode(String frameBase64) async {
    final frame = base64Decode(frameBase64);
    if (frame.length <= 20 || frame.length > maxMessageBytes + 20) {
      throw const FormatException('Invalid radio frame size');
    }
    final seq = ByteData(8)..setInt64(0, (await _advance('tx'))!);
    final box = await _cipher.encrypt(
      [...seq.buffer.asUint8List(), ...frame],
      secretKey: _tx,
      aad: [_version],
    );
    return ascii.encode(
      '${base64Encode([_version, ...box.concatenation()])}\n',
    );
  }

  Future<String?> _decode(List<int> line) async {
    final List<int> payload;
    try {
      final bytes = base64Decode(ascii.decode(line));
      if (bytes.length < 58 || bytes.first != _version) return null;
      final box = SecretBox.fromConcatenation(
        bytes.sublist(1),
        nonceLength: 12,
        macLength: 16,
      );
      payload = await _cipher.decrypt(box, secretKey: _rx, aad: [_version]);
    } on FormatException {
      return null;
    } on SecretBoxAuthenticationError {
      return null;
    }

    final seq = ByteData.sublistView(Uint8List.fromList(payload)).getInt64(0);
    if (await _advance('rx', seq) == null) return null;
    return base64Encode(payload.sublist(8));
  }

  /// Ignore malformed, unauthenticated and stale records. Consume an entire
  /// oversized record before resynchronizing, without buffering arbitrary data.
  Stream<String> decode(Stream<List<int>> input) async* {
    final line = <int>[];
    await for (final chunk in input) {
      for (final byte in chunk) {
        if (byte == 10) {
          if (line.length <= _maxLine) {
            final frame = await _decode(line);
            if (frame != null) yield frame;
          }
          line.clear();
        } else if (line.length <= _maxLine) {
          line.add(byte);
        }
      }
    }
  }
}

typedef _IoNative = IntPtr Function(Int32, Pointer<Uint8>, IntPtr);
typedef _Io = int Function(int, Pointer<Uint8>, int);

/// Linux transparent serial modem, raw 115200 8N1. Nonblocking I/O keeps an
/// unplugged or silent device from holding a Dart file worker indefinitely.
class LoraSerialPort {
  LoraSerialPort._(this._fd);

  static final _lib = DynamicLibrary.process();
  static final _open = _lib
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Int32),
        int Function(Pointer<Utf8>, int)
      >('open');
  static final _close = _lib
      .lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static final _read = _lib.lookupFunction<_IoNative, _Io>('read');
  static final _write = _lib.lookupFunction<_IoNative, _Io>('write');
  static final _errno = _lib
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        '__errno_location',
      );
  int _fd;

  static Future<LoraSerialPort> open(String path) async {
    if (!Platform.isLinux ||
        !RegExp(r'^/dev/(tty(USB|ACM|S)[0-9]+|pts/[0-9]+)$').hasMatch(path)) {
      throw const FormatException('Invalid serial port');
    }
    final fd = using(
      (arena) => _open(
        path.toNativeUtf8(allocator: arena),
        2 |
            0x100 |
            0x800 |
            0x80000, // O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC
      ),
    );
    if (fd < 0) throw const FileSystemException('Cannot open serial port');
    try {
      final result = await Process.run('/usr/bin/stty', [
        '-F',
        '/proc/$pid/fd/$fd',
        '115200',
        'raw',
        '-echo',
        'cs8',
        '-cstopb',
        '-parenb',
        '-crtscts',
        'clocal',
        'min',
        '1',
        'time',
        '0',
      ]);
      if (result.exitCode != 0) {
        throw const FileSystemException('Serial configuration failed');
      }
      return LoraSerialPort._(fd);
    } catch (_) {
      _close(fd);
      rethrow;
    }
  }

  Stream<List<int>> read() async* {
    final buffer = calloc<Uint8>(1024);
    try {
      while (_fd >= 0) {
        final count = _read(_fd, buffer, 1024);
        if (count > 0) {
          yield Uint8List.fromList(buffer.asTypedList(count));
        } else if (count < 0 && _errno().value == 11) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        } else {
          throw const FileSystemException('Serial read failed');
        }
      }
    } finally {
      calloc.free(buffer);
    }
  }

  void write(List<int> bytes) {
    using((arena) {
      final data = arena<Uint8>(bytes.length);
      data.asTypedList(bytes.length).setAll(0, bytes);
      if (_fd < 0 || _write(_fd, data, bytes.length) != bytes.length) {
        throw const FileSystemException('Incomplete serial write');
      }
    });
  }

  void close() {
    if (_fd >= 0) _close(_fd);
    _fd = -1;
  }
}
