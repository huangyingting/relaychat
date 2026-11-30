import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:relaychat_core/relaychat_core.dart';

typedef _NativeReqFn = Pointer<Utf8> Function(Pointer<Uint8>, UintPtr);
typedef _DartReqFn = Pointer<Utf8> Function(Pointer<Uint8>, int);
typedef _NativeFreeFn = Void Function(Pointer<Utf8>);
typedef _DartFreeFn = void Function(Pointer<Utf8>);

class _NativeBindings {
  _NativeBindings(String libraryPath) {
    final DynamicLibrary lib;
    if (libraryPath == ':process:') {
      lib = DynamicLibrary.process();
    } else {
      lib = DynamicLibrary.open(libraryPath);
    }
    request =
        lib.lookupFunction<_NativeReqFn, _DartReqFn>('relaychat_nostr_request');
    free =
        lib.lookupFunction<_NativeFreeFn, _DartFreeFn>('relaychat_nostr_free');
  }

  late final _DartReqFn request;
  late final _DartFreeFn free;

  String invoke(String encodedJson) {
    final bytes = utf8.encode(encodedJson);
    final ptr = calloc<Uint8>(bytes.length);
    ptr.asTypedList(bytes.length).setAll(0, bytes);
    Pointer<Utf8> out = nullptr;
    try {
      out = request(ptr, bytes.length);
      if (out == nullptr) {
        return '{"ok":false,"error":"protocol_failure"}';
      }
      return out.toDartString();
    } finally {
      if (out != nullptr) free(out);
      calloc.free(ptr);
    }
  }
}

void _commandWorkerEntry(List<Object?> args) {
  final replyInit = args[0] as SendPort;
  final libraryPath = args[1] as String;
  final inbox = ReceivePort();

  _NativeBindings bindings;
  try {
    bindings = _NativeBindings(libraryPath);
  } catch (e) {
    replyInit.send(['error', e.toString()]);
    inbox.close();
    return;
  }

  replyInit.send(['ok', inbox.sendPort]);

  inbox.listen((Object? message) {
    if (message == 'shutdown') {
      inbox.close();
      return;
    }
    if (message is List<Object?> && message.length == 3) {
      final id = message[0] as int;
      final replyPort = message[1] as SendPort;
      final payload = message[2] as String;
      try {
        final rawResponse = bindings.invoke(payload);
        replyPort.send([id, true, rawResponse]);
      } catch (e) {
        replyPort.send([id, false, e.toString()]);
      }
    }
  });
}

void _eventPumpEntry(List<Object?> args) {
  final eventOutPort = args[0] as SendPort;
  final controlInitPort = args[1] as SendPort;
  final libraryPath = args[2] as String;
  final engineHandle = args[3] as int;

  final controlPort = ReceivePort();
  var running = true;
  controlPort.listen((Object? msg) {
    if (msg == 'stop') {
      running = false;
      controlPort.close();
    }
  });
  controlInitPort.send(controlPort.sendPort);

  _NativeBindings bindings;
  try {
    bindings = _NativeBindings(libraryPath);
  } catch (_) {
    controlPort.close();
    return;
  }

  var afterSequence = 0;
  Future<void>(() async {
    while (running) {
      final req = jsonEncode({
        'command': 'events_wait',
        'engine_handle': engineHandle,
        'after_sequence': afterSequence,
        'timeout_ms': 250,
      });
      final raw = bindings.invoke(req);
      if (!running) break;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          if (decoded['ok'] == true) {
            final list = decoded['result'];
            if (list is List<dynamic> && list.isNotEmpty) {
              for (final item in list) {
                if (item is Map<String, dynamic>) {
                  final seq = (item['sequence'] as num?)?.toInt() ?? 0;
                  if (seq > afterSequence) afterSequence = seq;
                  eventOutPort.send(jsonEncode(item));
                }
              }
            }
          } else if (decoded['error'] == 'session_closed') {
            break;
          }
        }
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      // Yield briefly to allow 'stop' control messages on the isolate event loop.
      await Future<void>.delayed(Duration.zero);
    }
    controlPort.close();
  });
}

/// Resolves the best available `relaychat_nostr` shared library path across
/// Linux, macOS, Windows, Android, and iOS.
String resolveNativeLibraryPath({String? overridePath}) {
  if (overridePath != null && overridePath.trim().isNotEmpty) {
    return overridePath.trim();
  }
  const envPath = String.fromEnvironment('RELAYCHAT_NATIVE_LIBRARY');
  if (envPath.isNotEmpty) return envPath;

  if (Platform.isIOS) return ':process:';
  if (Platform.isAndroid) return 'librelaychat_nostr.so';

  final libFileName = Platform.isMacOS
      ? 'librelaychat_nostr.dylib'
      : Platform.isWindows
          ? 'relaychat_nostr.dll'
          : 'librelaychat_nostr.so';

  final exeDir = File(Platform.resolvedExecutable).parent.path;
  final candidates = <String>[
    '$exeDir/lib/$libFileName',
    '$exeDir/$libFileName',
    'native/relaychat_nostr/target/release/$libFileName',
    'native/relaychat_nostr/target/debug/$libFileName',
    '../../native/relaychat_nostr/target/release/$libFileName',
    '../../native/relaychat_nostr/target/debug/$libFileName',
  ];
  for (final candidate in candidates) {
    if (File(candidate).existsSync()) {
      return File(candidate).absolute.path;
    }
  }
  return candidates[2];
}

/// Production multi-plane gateway backed by:
/// 1. A persistent background Command Worker Isolate (zero per-call isolate spawn cost, zero UI jank).
/// 2. A dedicated Event-Pump Isolate pushing real-time `BridgeEvent`s over `events`.
class WorkerIsolateEngineGateway implements RelayChatEngineGateway {
  WorkerIsolateEngineGateway._({
    required this.libraryPath,
    required int engineHandle,
    required Isolate commandIsolate,
    required SendPort commandSendPort,
    required ReceivePort commandReplyPort,
    required Isolate eventIsolate,
    required SendPort eventStopPort,
    required ReceivePort eventReceivePort,
  })  : _engineHandle = engineHandle,
        _commandIsolate = commandIsolate,
        _commandSendPort = commandSendPort,
        _commandReplyPort = commandReplyPort,
        _eventIsolate = eventIsolate,
        _eventStopPort = eventStopPort,
        _eventReceivePort = eventReceivePort {
    _commandReplyPort.listen(_onWorkerReply);
    _eventReceivePort.listen(_onPumpEvent);
  }

  final String libraryPath;
  int? _engineHandle;
  final Isolate _commandIsolate;
  final SendPort _commandSendPort;
  final ReceivePort _commandReplyPort;
  final Isolate _eventIsolate;
  final SendPort _eventStopPort;
  final ReceivePort _eventReceivePort;

  final _eventsController = StreamController<BridgeEvent>.broadcast();
  final _pending = <int, Completer<String>>{};
  int _nextReqId = 1;
  Future<void>? _closing;

  @override
  Stream<BridgeEvent> get events => _eventsController.stream;

  static Future<WorkerIsolateEngineGateway> open({
    String? libraryPath,
    String? dataDir,
  }) async {
    final resolvedLib = resolveNativeLibraryPath(overridePath: libraryPath);
    final initPort = ReceivePort();
    final cmdIsolate = await Isolate.spawn(
      _commandWorkerEntry,
      [initPort.sendPort, resolvedLib],
      debugName: 'relaychat-ffi-worker',
    );
    final initMsg = await initPort.first as List<Object?>;
    initPort.close();
    if (initMsg[0] != 'ok') {
      cmdIsolate.kill(priority: Isolate.immediate);
      throw MessagingException(
        MessagingFailure.nativeUnavailable,
        'Native library unavailable ($resolvedLib): ${initMsg[1]}',
      );
    }
    final cmdSendPort = initMsg[1] as SendPort;
    final replyPort = ReceivePort();

    // Open engine via the persistent command worker isolate.
    final openCompleter = Completer<String>();
    late final StreamSubscription<Object?> bootstrapSub;
    bootstrapSub = replyPort.listen((Object? raw) {
      if (raw is List<Object?> && raw[0] == 0) {
        if (raw[1] == true) {
          openCompleter.complete(raw[2] as String);
        } else {
          openCompleter.completeError(
            MessagingException(
                MessagingFailure.protocolFailure, raw[2].toString()),
          );
        }
      }
    });

    final openPayload = jsonEncode({
      'command': 'engine_open',
      if (dataDir != null && dataDir.trim().isNotEmpty) 'data_dir': dataDir,
    });
    cmdSendPort.send([0, replyPort.sendPort, openPayload]);
    final openRaw = await openCompleter.future;
    await bootstrapSub.cancel();

    // Create fresh replyPort for steady-state command multiplexing.
    replyPort.close();
    final steadyReplyPort = ReceivePort();

    final openDecoded = _unwrapEnvelope(openRaw) as Map<String, dynamic>;
    final handle = (openDecoded['engine_handle'] as num).toInt();

    // Spawn dedicated background Event-Pump Isolate.
    final eventRecvPort = ReceivePort();
    final eventCtrlInit = ReceivePort();
    final eventIsolate = await Isolate.spawn(
      _eventPumpEntry,
      [eventRecvPort.sendPort, eventCtrlInit.sendPort, resolvedLib, handle],
      debugName: 'relaychat-event-pump',
    );
    final eventStopPort = await eventCtrlInit.first as SendPort;
    eventCtrlInit.close();

    return WorkerIsolateEngineGateway._(
      libraryPath: resolvedLib,
      engineHandle: handle,
      commandIsolate: cmdIsolate,
      commandSendPort: cmdSendPort,
      commandReplyPort: steadyReplyPort,
      eventIsolate: eventIsolate,
      eventStopPort: eventStopPort,
      eventReceivePort: eventRecvPort,
    );
  }

  void _onWorkerReply(Object? raw) {
    if (raw is! List<Object?> || raw.length != 3) return;
    final id = raw[0] as int;
    final ok = raw[1] as bool;
    final body = raw[2] as String;
    final completer = _pending.remove(id);
    if (completer == null) return;
    if (ok) {
      completer.complete(body);
    } else {
      completer.completeError(
        MessagingException(MessagingFailure.protocolFailure, body),
      );
    }
  }

  void _onPumpEvent(Object? raw) {
    if (raw is! String || _eventsController.isClosed) return;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      _eventsController.add(BridgeEvent.fromJson(map));
    } catch (_) {}
  }

  static Object? _unwrapEnvelope(String rawResponse) {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawResponse);
    } on FormatException {
      throw const MessagingException(MessagingFailure.protocolFailure);
    }
    if (decoded is! Map<String, dynamic>) {
      throw const MessagingException(MessagingFailure.protocolFailure);
    }
    if (decoded['ok'] != true) {
      final code = decoded['error']?.toString() ?? 'protocol_failure';
      final failure = switch (code) {
        'invalid_recipient' => MessagingFailure.invalidRecipient,
        'empty_message' => MessagingFailure.emptyMessage,
        'payload_too_large' => MessagingFailure.payloadTooLarge,
        'recipient_not_ready' => MessagingFailure.recipientNotReady,
        'invalid_relay' => MessagingFailure.invalidRelay,
        'relay_rejected' => MessagingFailure.relayRejected,
        'delivery_unknown' => MessagingFailure.deliveryUnknown,
        'session_closed' => MessagingFailure.sessionChanged,
        'resource_limit' => MessagingFailure.resourceLimit,
        _ => MessagingFailure.protocolFailure,
      };
      throw MessagingException(failure, 'Engine error: $code');
    }
    return decoded['result'];
  }

  Future<Object?> _invoke(
    String command, [
    Map<String, Object?> args = const {},
    bool includeHandle = true,
  ]) async {
    final handle = _engineHandle;
    if (includeHandle && handle == null) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
    final payloadMap = <String, Object?>{
      'command': command,
      if (includeHandle) 'engine_handle': handle,
      ...args,
    };
    final encoded = jsonEncode(payloadMap);
    if (utf8.encode(encoded).length > 65536) {
      throw const MessagingException(MessagingFailure.payloadTooLarge);
    }
    final reqId = _nextReqId++;
    final completer = Completer<String>();
    _pending[reqId] = completer;
    _commandSendPort.send([reqId, _commandReplyPort.sendPort, encoded]);
    final raw = await completer.future;
    return _unwrapEnvelope(raw);
  }

  // === Accounts & Vault ===
  @override
  Future<List<AccountSummary>> listAccounts() async {
    final list = await _invoke('accounts_list') as List<dynamic>;
    return list
        .map((e) => AccountSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<AccountSummary> createNostrAccount({
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    final map = await _invoke('accounts_create_nostr', {
      if (displayName != null && displayName.trim().isNotEmpty)
        'display_name': displayName.trim(),
      'endpoints': endpoints.toJson(),
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<AccountSummary> importNostrAccount({
    required String secretInput,
    String? password,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    final map = await _invoke('accounts_import_nostr', {
      'secret_input': secretInput.trim(),
      if (password != null && password.isNotEmpty) 'password': password,
      if (displayName != null && displayName.trim().isNotEmpty)
        'display_name': displayName.trim(),
      'endpoints': endpoints.toJson(),
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<AccountSummary> createLocalMeshAccount({String? displayName}) async {
    final map = await _invoke('accounts_create_local', {
      if (displayName != null && displayName.trim().isNotEmpty)
        'display_name': displayName.trim(),
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<AccountSummary> activateAccount(String accountId) async {
    final map = await _invoke('accounts_activate', {
      'account_id': accountId,
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<void> logoutAccount(
    String accountId, {
    bool eraseLocalData = false,
  }) async {
    await _invoke('accounts_logout', {
      'account_id': accountId,
      'erase_local_data': eraseLocalData,
    });
  }

  @override
  Future<BackupExportBundle> exportBackup({
    required String accountId,
    required int sessionGeneration,
    required String passphrase,
  }) async {
    final map = await _invoke('accounts_backup', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'passphrase': passphrase,
    }) as Map<String, dynamic>;
    return BackupExportBundle.fromJson(map);
  }

  @override
  Future<AccountSummary> restoreBackup({
    required String passphrase,
    required String encryptedBundle,
  }) async {
    final map = await _invoke('accounts_restore', {
      'passphrase': passphrase,
      'encrypted_bundle': encryptedBundle.trim(),
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  // === Endpoints, Auxiliary Services & Settings ===
  @override
  Future<OperationReceipt> configureEndpoints({
    required String accountId,
    required int sessionGeneration,
    required EndpointConfig endpoints,
  }) async {
    final map = await _invoke('endpoints_configure', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'endpoints': endpoints.toJson(),
    }) as Map<String, dynamic>;
    return OperationReceipt.fromJson(map);
  }

  @override
  Future<List<String>> bootstrapRelays(String serviceUrl) async {
    final map = await _invoke(
      'services_bootstrap_relays',
      {'service_url': serviceUrl.trim()},
      false,
    ) as Map<String, dynamic>;
    final list = map['relays'] as List<dynamic>? ?? const [];
    return list.map((e) => e.toString()).toList(growable: false);
  }

  @override
  Future<Map<String, dynamic>> registerDeviceSession({
    required String accountId,
    required int sessionGeneration,
    required String platform,
  }) async {
    final map = await _invoke('services_register_device', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'platform': platform,
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<void> putSetting({
    required String accountId,
    required int sessionGeneration,
    required String name,
    required String value,
  }) async {
    await _invoke('settings_put', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'name': name,
      'value': value,
    });
  }

  @override
  Future<String?> getSetting({
    required String accountId,
    required int sessionGeneration,
    required String name,
  }) async {
    final map = await _invoke('settings_get', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'name': name,
    }) as Map<String, dynamic>;
    return map['value'] as String?;
  }

  // === State & Conversations ===
  @override
  Future<EngineStateSnapshot> loadSnapshot({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('state_snapshot', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return EngineStateSnapshot.fromJson(map);
  }

  @override
  Future<List<ConversationSummary>> listConversations({
    required String accountId,
    required int sessionGeneration,
    bool includeArchived = false,
  }) async {
    final list = await _invoke('conversations_list', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'include_archived': includeArchived,
    }) as List<dynamic>;
    return list
        .map((e) => ConversationSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<ConversationSummary> createConversation({
    required String accountId,
    required int sessionGeneration,
    required String plane,
    required String cryptoSuite,
    required String kind,
    String title = '',
    List<String> invitees = const [],
  }) async {
    final map = await _invoke('conversations_create', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'plane': plane,
      'crypto_suite': cryptoSuite,
      'kind': kind,
      'title': title,
      'invitees': invitees,
    }) as Map<String, dynamic>;
    return ConversationSummary.fromJson(map);
  }

  @override
  Future<List<ParticipantSummary>> listMembers({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
  }) async {
    final list = await _invoke('conversations_members', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
    }) as List<dynamic>;
    return list
        .map((e) => ParticipantSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<OperationReceipt> modifyMembership({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String action,
    required String peer,
  }) async {
    final map = await _invoke('conversations_modify_membership', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'action': action,
      'peer': peer.trim(),
    }) as Map<String, dynamic>;
    return OperationReceipt.fromJson(map);
  }

  @override
  Future<String> publishMlsKeyPackage({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('mls_publish_key_package', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return map['key_package_ref'] as String? ?? '';
  }

  // === Rich Timeline, Search & Encrypted Blossom Media ===
  @override
  Future<TimelinePage> loadTimeline({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    String? cursor,
    int limit = 50,
  }) async {
    final map = await _invoke('timeline_page', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      if (cursor != null) 'cursor': cursor,
      'limit': limit,
    }) as Map<String, dynamic>;
    return TimelinePage.fromJson(map);
  }

  @override
  Future<OperationReceipt> sendTextMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String clientId,
    required String text,
    String? replyTo,
    int? expiresInMs,
  }) async {
    final map = await _invoke('messages_send_text', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'client_id': clientId,
      'text': text,
      if (replyTo != null) 'reply_to': replyTo,
      if (expiresInMs != null) 'expires_in_ms': expiresInMs,
    }) as Map<String, dynamic>;
    return OperationReceipt.fromJson(map);
  }

  @override
  Future<OperationReceipt> reactToMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
    required String reaction,
  }) async {
    final map = await _invoke('messages_react', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'target_id': targetId,
      'reaction': reaction,
    }) as Map<String, dynamic>;
    return OperationReceipt.fromJson(map);
  }

  @override
  Future<OperationReceipt> editMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
    required String replacementText,
  }) async {
    final map = await _invoke('messages_edit', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'target_id': targetId,
      'replacement_text': replacementText,
    }) as Map<String, dynamic>;
    return OperationReceipt.fromJson(map);
  }

  @override
  Future<OperationReceipt> redactMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
  }) async {
    final map = await _invoke('messages_redact', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'target_id': targetId,
    }) as Map<String, dynamic>;
    return OperationReceipt.fromJson(map);
  }

  @override
  Future<void> markRead({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String messageId,
  }) async {
    await _invoke('messages_mark_read', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'message_id': messageId,
    });
  }

  @override
  Future<List<MessageItem>> searchMessages({
    required String accountId,
    required int sessionGeneration,
    required String query,
    int limit = 50,
  }) async {
    final list = await _invoke('messages_search', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'query': query,
      'limit': limit,
    }) as List<dynamic>;
    return list
        .map((e) => MessageItem.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<(OperationReceipt, AttachmentSummary)> sendAttachment({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String clientId,
    required String filePath,
    String? mimeType,
  }) async {
    final map = await _invoke('attachments_send', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'client_id': clientId,
      'file_path': filePath,
      if (mimeType != null && mimeType.isNotEmpty) 'mime_type': mimeType,
    }) as Map<String, dynamic>;
    return (
      OperationReceipt.fromJson(map['operation'] as Map<String, dynamic>),
      AttachmentSummary.fromJson(map['attachment'] as Map<String, dynamic>),
    );
  }

  @override
  Future<AttachmentSummary> downloadAttachment({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    final map = await _invoke('attachments_download', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'attachment_id': attachmentId,
    }) as Map<String, dynamic>;
    return AttachmentSummary.fromJson(map);
  }

  // === RelayMesh v1 & BitChat Offline Mesh ===
  @override
  Future<MeshStatus> startMesh({
    required String accountId,
    required int sessionGeneration,
    String mode = 'balanced',
    List<String> peerUdpAddrs = const [],
  }) async {
    final map = await _invoke('mesh_start', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'mode': mode,
      'peer_udp_addrs': peerUdpAddrs,
    }) as Map<String, dynamic>;
    return MeshStatus.fromJson(map);
  }

  @override
  Future<MeshStatus> stopMesh({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('mesh_stop', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return MeshStatus.fromJson(map);
  }

  @override
  Future<MeshStatus> getMeshStatus({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('mesh_status', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return MeshStatus.fromJson(map);
  }

  @override
  Future<String> generateMeshQr({
    required String accountId,
    required int sessionGeneration,
    bool includeNostrBinding = true,
  }) async {
    final map = await _invoke('mesh_generate_qr', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'include_nostr_binding': includeNostrBinding,
    }) as Map<String, dynamic>;
    return map['qr_json'] as String;
  }

  @override
  Future<PeerSummary> verifyMeshQr({
    required String accountId,
    required int sessionGeneration,
    required String qrJson,
    bool consentNostrBinding = true,
  }) async {
    final map = await _invoke('mesh_verify_qr', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'qr_json': qrJson,
      'consent_nostr_binding': consentNostrBinding,
    }) as Map<String, dynamic>;
    return PeerSummary.fromJson(map);
  }

  @override
  Future<void> ingestGattFrame({
    required String accountId,
    required String sourceTag,
    required String frameBase64,
  }) async {
    await _invoke('mesh_ingest_gatt_frame', {
      'account_id': accountId,
      'source_tag': sourceTag,
      'frame_b64': frameBase64,
    });
  }

  @override
  Future<List<String>> drainGattFrames() async {
    final list = await _invoke('mesh_drain_gatt_frames') as List<dynamic>;
    return list.map((e) => e.toString()).toList(growable: false);
  }

  // === Contacts & Trust ===
  @override
  Future<List<PeerSummary>> listPeers({
    required String accountId,
    required int sessionGeneration,
    String? plane,
  }) async {
    final list = await _invoke('peers_list', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      if (plane != null) 'plane': plane,
    }) as List<dynamic>;
    return list
        .map((e) => PeerSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<PeerSummary> upsertPeer({
    required String accountId,
    required int sessionGeneration,
    required String plane,
    required String externalId,
    String? name,
  }) async {
    final map = await _invoke('peers_upsert', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'plane': plane,
      'external_id': externalId.trim(),
      if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
    }) as Map<String, dynamic>;
    return PeerSummary.fromJson(map);
  }

  @override
  Future<PeerSummary> setPeerTrust({
    required String accountId,
    required int sessionGeneration,
    required String peerId,
    required String trust,
  }) async {
    final map = await _invoke('peers_set_trust', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'peer_id': peerId,
      'trust': trust,
    }) as Map<String, dynamic>;
    return PeerSummary.fromJson(map);
  }

  // === E2EE Calls ===
  @override
  Future<CallSessionView> startCall({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    bool video = false,
  }) async {
    final map = await _invoke('calls_start', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'video': video,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<CallSessionView> joinCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String conversationId,
    String? invitationCapability,
  }) async {
    final map = await _invoke('calls_join', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'conversation_id': conversationId,
      if (invitationCapability != null && invitationCapability.isNotEmpty)
        'invitation_capability': invitationCapability,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<CallSessionView> endCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    bool endForAll = false,
  }) async {
    final map = await _invoke('calls_end', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'end_for_all': endForAll,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<CallSessionView> setCallMute({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required bool muted,
  }) async {
    final map = await _invoke('calls_set_mute', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'muted': muted,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<CallSessionView> setCallCamera({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required bool cameraEnabled,
  }) async {
    final map = await _invoke('calls_set_camera', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'camera_enabled': cameraEnabled,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<CallSessionView> rotateCallKeys({
    required String accountId,
    required int sessionGeneration,
    required String callId,
  }) async {
    final map = await _invoke('calls_rotate_keys', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<String> encryptCallFrame({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String frameBase64,
  }) async {
    final map = await _invoke('calls_encrypt_frame', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'frame_b64': frameBase64,
    }) as Map<String, dynamic>;
    return map['ciphertext_b64'] as String;
  }

  @override
  Future<void> close() => _closing ??= _doClose();

  Future<void> _doClose() async {
    _eventStopPort.send('stop');
    final handle = _engineHandle;
    _engineHandle = null;
    if (handle != null) {
      try {
        final reqId = _nextReqId++;
        final completer = Completer<String>();
        _pending[reqId] = completer;
        _commandSendPort.send([
          reqId,
          _commandReplyPort.sendPort,
          jsonEncode({'command': 'engine_close', 'engine_handle': handle}),
        ]);
        await completer.future.timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    _commandSendPort.send('shutdown');
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(
            const MessagingException(MessagingFailure.sessionChanged));
      }
    }
    _pending.clear();
    _commandReplyPort.close();
    _eventReceivePort.close();
    await _eventsController.close();
    _eventIsolate.kill(priority: Isolate.immediate);
    _commandIsolate.kill(priority: Isolate.immediate);
  }
}
