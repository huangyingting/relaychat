import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';

import 'package:bech32/bech32.dart';
import 'package:ffi/ffi.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:uuid/uuid.dart';

export 'src/worker_isolate_gateway.dart';

typedef _RequestNative = Pointer<Utf8> Function(Pointer<Uint8>, UintPtr);
typedef _RequestDart = Pointer<Utf8> Function(Pointer<Uint8>, int);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeDart = void Function(Pointer<Utf8>);

final Map<String, (_RequestDart, _FreeDart)> _isolateBindingCache = {};

(_RequestDart, _FreeDart) _resolveIsolateBindings(String libraryPath) {
  final cached = _isolateBindingCache[libraryPath];
  if (cached != null) return cached;
  if (libraryPath.trim().isEmpty ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(libraryPath)) {
    throw const MessagingException(MessagingFailure.nativeUnavailable);
  }
  try {
    final library = libraryPath == ':process:'
        ? DynamicLibrary.process()
        : DynamicLibrary.open(libraryPath);
    final request = library.lookupFunction<_RequestNative, _RequestDart>(
        'relaychat_nostr_request');
    final free =
        library.lookupFunction<_FreeNative, _FreeDart>('relaychat_nostr_free');
    final pair = (request, free);
    _isolateBindingCache[libraryPath] = pair;
    return pair;
  } on Object {
    throw const MessagingException(MessagingFailure.nativeUnavailable);
  }
}

String _callNative(String libraryPath, String encoded) {
  final (request, free) = _resolveIsolateBindings(libraryPath);
  final bytes = utf8.encode(encoded);
  final input = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
  Pointer<Utf8> output = nullptr;
  try {
    if (bytes.isNotEmpty) {
      input.asTypedList(bytes.length).setAll(0, bytes);
    }
    output = request(input, bytes.length);
    if (output == nullptr) {
      throw const MessagingException(MessagingFailure.protocolFailure);
    }
    return output.toDartString();
  } finally {
    if (bytes.isNotEmpty) {
      input.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
      bytes.fillRange(0, bytes.length, 0);
    }
    if (output != nullptr) free(output);
    calloc.free(input);
  }
}

Future<Object?> _rpc(String libraryPath, Map<String, Object?> request) async {
  final encoded = jsonEncode(request);
  if (encoded.length * 3 > 65536 && utf8.encode(encoded).length > 65536) {
    throw const MessagingException(MessagingFailure.payloadTooLarge);
  }
  // Only strings cross the isolate boundary, never native pointers or `this`.
  final response = await Isolate.run(() => _callNative(libraryPath, encoded));
  final Object? decoded;
  try {
    decoded = jsonDecode(response);
  } on FormatException {
    throw const MessagingException(MessagingFailure.protocolFailure);
  }
  if (decoded is! Map<String, dynamic>) {
    throw const MessagingException(MessagingFailure.protocolFailure);
  }
  if (decoded['ok'] != true) {
    throw MessagingException(switch (decoded['error']) {
      'invalid_request' ||
      'invalid_argument' ||
      'invalid_pin' ||
      'expired' ||
      'not_found' =>
        MessagingFailure.invalidRequest,
      'invalid_recipient' => MessagingFailure.invalidRecipient,
      'empty_message' => MessagingFailure.emptyMessage,
      'payload_too_large' => MessagingFailure.payloadTooLarge,
      'recipient_not_ready' => MessagingFailure.recipientNotReady,
      'invalid_relay' => MessagingFailure.invalidRelay,
      'relay_rejected' => MessagingFailure.relayRejected,
      'delivery_unknown' => MessagingFailure.deliveryUnknown,
      'idempotency_conflict' ||
      'conflict' =>
        MessagingFailure.idempotencyConflict,
      'permission_required' ||
      'unauthorized' =>
        MessagingFailure.permissionRequired,
      'identity_changed' => MessagingFailure.identityChanged,
      'account_locked' => MessagingFailure.accountLocked,
      'crypto_failure' => MessagingFailure.cryptoFailure,
      'unsupported_capability' => MessagingFailure.unsupportedCapability,
      'session_closed' => MessagingFailure.sessionChanged,
      'resource_limit' || 'rate_limited' => MessagingFailure.resourceLimit,
      'internal_error' || _ => MessagingFailure.protocolFailure,
    });
  }
  return decoded['result'];
}

String _resolvePeer(String value) {
  final input = value.trim();
  if (RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(input)) {
    return input.toLowerCase();
  }
  try {
    if (input.startsWith('npub1')) {
      final decoded = bech32.decode(input);
      if (decoded.hrp == 'npub') {
        var accumulator = 0;
        var bits = 0;
        final bytes = <int>[];
        for (final value in decoded.data) {
          accumulator = ((accumulator << 5) | value) & 0xffff;
          bits += 5;
          while (bits >= 8) {
            bits -= 8;
            bytes.add((accumulator >> bits) & 0xff);
          }
        }
        if (bytes.length == 32 &&
            bits < 5 &&
            ((accumulator << (8 - bits)) & 0xff) == 0) {
          return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
        }
      }
    }
  } catch (_) {
    // Bech32 checksum and encoding failures are invalid public-key inputs.
  }
  throw const MessagingException(MessagingFailure.invalidRecipient);
}

class NativeNip17Gateway implements MessagingGateway {
  NativeNip17Gateway._(
      this.libraryPath, this._handle, this._publicKey, this.npub);

  final String libraryPath;
  final String npub;
  int? _handle;
  String? _publicKey;
  Future<void>? _closing;
  final _retryIds = <(String, String), String>{};

  static Future<NativeNip17Gateway> open({
    required String libraryPath,
    required List<String> relays,
    List<String> inboxRelays = const [],
    int timeoutSeconds = 5,
  }) async {
    final result = await _rpc(libraryPath, {
      'command': 'open',
      'config': {
        'relays': relays,
        'inbox_relays': inboxRelays,
        'timeout_seconds': timeoutSeconds,
      },
    }) as Map<String, dynamic>;
    return NativeNip17Gateway._(libraryPath, result['handle'] as int,
        result['public_key'] as String, result['npub'] as String);
  }

  @override
  String? get currentPublicKey => _publicKey;

  @override
  String resolvePublicKey(String input) => _resolvePeer(input);

  Future<Object?> _request(String command,
      [Map<String, Object?> arguments = const {}]) {
    final handle = _handle;
    if (handle == null) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
    return _rpc(
        libraryPath, {'command': command, 'handle': handle, ...arguments});
  }

  @override
  Future<List<Contact>> loadContacts() async {
    final result = await _request('contacts') as List<dynamic>;
    return result.map((key) {
      final publicKey = key as String;
      return Contact(
          publicKey: publicKey, name: '${publicKey.substring(0, 12)}...');
    }).toList(growable: false);
  }

  @override
  Future<List<DirectMessage>> loadMessages(String peer,
      {int limit = 100}) async {
    if (limit < 1 || limit > 100) throw ArgumentError.value(limit, 'limit');
    final result = await _request('history', {
      'peer': resolvePublicKey(peer),
      'limit': limit,
    }) as List<dynamic>;
    return result.map((value) {
      final message = value as Map<String, dynamic>;
      return DirectMessage(
        id: message['id'] as String,
        sender: message['sender'] as String,
        recipient: message['recipient'] as String,
        text: message['text'] as String,
        createdAt: DateTime.fromMillisecondsSinceEpoch(
            (message['created_at'] as int) * 1000,
            isUtc: true),
        delivery: switch (message['delivery']) {
          'pending' => DeliveryState.pending,
          'relay_accepted' => DeliveryState.relayAccepted,
          'failed' => DeliveryState.failed,
          _ => DeliveryState.unknown,
        },
      );
    }).toList(growable: false);
  }

  @override
  Future<SendReceipt> sendText(String peer, String text) async {
    if (text.trim().isEmpty) {
      throw const MessagingException(MessagingFailure.emptyMessage);
    }
    if (utf8.encode(text).length > 4096) {
      throw const MessagingException(MessagingFailure.payloadTooLarge);
    }
    final key = (resolvePublicKey(peer), text);
    if (!_retryIds.containsKey(key) && _retryIds.length >= 100) {
      throw const MessagingException(MessagingFailure.resourceLimit);
    }
    final clientId = _retryIds.putIfAbsent(key, () => const Uuid().v4());
    try {
      final result = await _request('send_text', {
        'peer': key.$1,
        'client_id': clientId,
        'text': text,
      }) as Map<String, dynamic>;
      if (_retryIds[key] == clientId) _retryIds.remove(key);
      return SendReceipt(result['event_id'] as String);
    } on MessagingException catch (error) {
      if (error.failure != MessagingFailure.deliveryUnknown &&
          error.failure != MessagingFailure.relayRejected) {
        if (_retryIds[key] == clientId) _retryIds.remove(key);
      }
      rethrow;
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    final handle = _handle;
    _handle = null;
    _publicKey = null;
    _retryIds.clear();
    if (handle != null) {
      try {
        await _rpc(libraryPath, {'command': 'close', 'handle': handle});
      } on MessagingException catch (e) {
        if (e.failure != MessagingFailure.sessionChanged &&
            e.failure != MessagingFailure.nativeUnavailable) {
          rethrow;
        }
      }
    }
  }
}
