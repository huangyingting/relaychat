import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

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

  // Reusable per-isolate C scratch buffer (up to 64 KiB) to avoid per-call
  // calloc/free churn on high-frequency FFI calls while still zeroing all
  // bytes immediately after every request.
  static const int _maxReusableScratchBytes = 65536;
  Pointer<Uint8> _scratchPtr = nullptr;
  int _scratchCap = 0;

  void dispose() {
    if (_scratchPtr != nullptr) {
      calloc.free(_scratchPtr);
      _scratchPtr = nullptr;
      _scratchCap = 0;
    }
  }

  String invoke(String encodedJson) {
    final bytes = utf8.encode(encodedJson);
    final need = bytes.isEmpty ? 1 : bytes.length;
    final Pointer<Uint8> ptr;
    var tempAlloc = false;
    if (need <= _maxReusableScratchBytes) {
      if (_scratchCap < need) {
        if (_scratchPtr != nullptr) calloc.free(_scratchPtr);
        final nextCap = need <= 1024
            ? 1024
            : need <= 8192
                ? 8192
                : need;
        _scratchPtr = calloc<Uint8>(nextCap);
        _scratchCap = nextCap;
      }
      ptr = _scratchPtr;
    } else {
      ptr = calloc<Uint8>(need);
      tempAlloc = true;
    }
    Pointer<Utf8> out = nullptr;
    try {
      if (bytes.isNotEmpty) {
        ptr.asTypedList(bytes.length).setAll(0, bytes);
      }
      out = request(ptr, bytes.length);
      if (out == nullptr) {
        return '{"ok":false,"error":"protocol_failure"}';
      }
      return out.toDartString();
    } finally {
      if (bytes.isNotEmpty) {
        ptr.asTypedList(bytes.length).fillRange(0, bytes.length, 0);
        bytes.fillRange(0, bytes.length, 0);
      }
      if (out != nullptr) free(out);
      if (tempAlloc) calloc.free(ptr);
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
      bindings.dispose();
      inbox.close();
      return;
    }
    if (message is List<Object?> && message.length == 3) {
      final id = message[0] as int;
      final replyPort = message[1] as SendPort;
      final payload = message[2] as String;
      try {
        final rawResponse = bindings.invoke(payload);
        // Decode JSON OFF the Flutter UI isolate so large state snapshots and
        // timelines never stall frame rasterization.
        final Object? decoded = jsonDecode(rawResponse);
        replyPort.send([id, true, decoded]);
      } on FormatException {
        replyPort.send([id, false, 'protocol_failure']);
      } catch (e) {
        replyPort.send([id, false, e.toString()]);
      }
    }
  });
}

const int _kForegroundEventWaitMs = 5000;
const int _kBackgroundEventWaitMs = 25000;

void _eventPumpEntry(List<Object?> args) {
  final eventOutPort = args[0] as SendPort;
  final controlInitPort = args[1] as SendPort;
  final libraryPath = args[2] as String;
  final engineHandle = args[3] as int;

  final controlPort = ReceivePort();
  var running = true;
  var waitTimeoutMs = _kForegroundEventWaitMs;
  controlPort.listen((Object? msg) {
    if (msg == 'stop') {
      running = false;
      controlPort.close();
    } else if (msg is List<Object?> &&
        msg.length == 2 &&
        msg[0] == 'background') {
      waitTimeoutMs =
          msg[1] == true ? _kBackgroundEventWaitMs : _kForegroundEventWaitMs;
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
  var retryBackoffMs = 50;
  Future<void>(() async {
    while (running) {
      final req = jsonEncode({
        'command': 'events_wait',
        'engine_handle': engineHandle,
        'after_sequence': afterSequence,
        'timeout_ms': waitTimeoutMs,
      });
      final raw = bindings.invoke(req);
      if (!running) break;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          if (decoded['ok'] == true) {
            retryBackoffMs = 50;
            final list = decoded['result'];
            if (list is List<dynamic> && list.isNotEmpty) {
              final batch = <BridgeEvent>[];
              for (final item in list) {
                if (item is Map<String, dynamic>) {
                  final seq = (item['sequence'] as num?)?.toInt() ?? 0;
                  if (seq > afterSequence) afterSequence = seq;
                  // Construct BridgeEvent inside the background Event-Pump isolate
                  // to eliminate double jsonEncode/jsonDecode on the UI isolate.
                  batch.add(BridgeEvent.fromJson(item));
                }
              }
              if (batch.length == 1) {
                eventOutPort.send(batch.first);
              } else if (batch.isNotEmpty) {
                // Send multi-event bursts in a single IPC message so UI coalescing
                // collapses reconnect catch-up bursts into one frame rebuild.
                eventOutPort.send(batch);
              }
            }
          } else if (decoded['error'] == 'session_closed') {
            break;
          } else {
            await Future<void>.delayed(Duration(milliseconds: retryBackoffMs));
            retryBackoffMs = retryBackoffMs < 500
                ? (retryBackoffMs * 2).clamp(50, 500)
                : 500;
          }
        }
      } catch (_) {
        await Future<void>.delayed(Duration(milliseconds: retryBackoffMs));
        retryBackoffMs =
            retryBackoffMs < 500 ? (retryBackoffMs * 2).clamp(50, 500) : 500;
      }
      // Yield briefly to allow 'stop' control messages on the isolate event loop.
      await Future<void>.delayed(Duration.zero);
    }
    bindings.dispose();
    controlPort.close();
  });
}

String _sanitizeLibraryCandidate(String candidate) {
  final trimmed = candidate.trim();
  if (trimmed.isEmpty || RegExp(r'[\x00-\x1f\x7f]').hasMatch(trimmed)) {
    throw const MessagingException(
      MessagingFailure.nativeUnavailable,
      'Invalid native library path',
    );
  }
  return trimmed;
}

/// Resolves the best available `relaychat_nostr` shared library path across
/// Linux, macOS, Windows, Android, and iOS.
String resolveNativeLibraryPath({String? overridePath}) {
  if (overridePath != null && overridePath.trim().isNotEmpty) {
    return _sanitizeLibraryCandidate(overridePath);
  }
  const envPath = String.fromEnvironment('RELAYCHAT_NATIVE_LIBRARY');
  if (envPath.isNotEmpty) return _sanitizeLibraryCandidate(envPath);
  final runtimeEnv = Platform.environment['RELAYCHAT_NATIVE_LIBRARY'];
  if (runtimeEnv != null && runtimeEnv.trim().isNotEmpty) {
    return _sanitizeLibraryCandidate(runtimeEnv);
  }

  if (Platform.isIOS) return ':process:';
  if (Platform.isAndroid) return 'librelaychat_nostr.so';

  final libFileName = Platform.isMacOS
      ? 'librelaychat_nostr.dylib'
      : Platform.isWindows
          ? 'relaychat_nostr.dll'
          : 'librelaychat_nostr.so';

  final exeDir = File(Platform.resolvedExecutable).parent.path;
  const isProductMode = bool.fromEnvironment('dart.vm.product');
  final bundledCandidates = <String>[
    if (Platform.isMacOS) '$exeDir/../Frameworks/$libFileName',
    '$exeDir/lib/$libFileName',
    '$exeDir/$libFileName',
  ];
  for (final candidate in bundledCandidates) {
    if (File(candidate).existsSync()) {
      return File(candidate).absolute.path;
    }
  }
  if (!isProductMode) {
    final devCandidates = <File>[
      File('native/relaychat_nostr/target/release/$libFileName'),
      File('native/relaychat_nostr/target/debug/$libFileName'),
      File('../../native/relaychat_nostr/target/release/$libFileName'),
      File('../../native/relaychat_nostr/target/debug/$libFileName'),
    ].where((f) => f.existsSync()).toList();
    if (devCandidates.isNotEmpty) {
      devCandidates.sort(
        (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
      );
      return devCandidates.first.absolute.path;
    }
  }
  return bundledCandidates.first;
}

int _sourceTagToU16(String sourceTag) {
  final parsed = int.tryParse(sourceTag);
  if (parsed != null) {
    final masked = parsed & 0xffff;
    return masked == 0 ? 1 : masked;
  }
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(sourceTag)) {
    hash ^= byte & 0xff;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  final folded = ((hash >> 16) ^ hash) & 0xffff;
  return folded == 0 ? 1 : folded;
}

/// Production multi-plane gateway backed by 4 concurrent FFI worker lanes plus
/// a dedicated Event-Pump Isolate to eliminate head-of-line blocking:
/// 1. Command Lane: low-latency chat sends, edits, reactions, settings, and calls.
/// 2. Media Lane: heavy Blossom attachment uploads/downloads, voice notes, backups, and pairing.
/// 3. Sync Lane: network-bound NIP-46 bunker RPC, NIP-05/NIP-65/profile/contacts sync, aux API, diagnostics, and outbox flush.
/// 4. Realtime Lane: ultra-fast local vault queries, BLE GATT frames, and SFrame call frames.
/// 5. Event-Pump Isolate: continuous push stream of Rust `BridgeEvent`s over `events`.
class WorkerIsolateEngineGateway implements RelayChatEngineGateway {
  WorkerIsolateEngineGateway._({
    required this.libraryPath,
    required this.commandTimeout,
    required bool lazyMediaLane,
    required int engineHandle,
    required Isolate commandIsolate,
    required SendPort commandSendPort,
    required ReceivePort commandReplyPort,
    required ReceivePort commandExitPort,
    Isolate? mediaIsolate,
    SendPort? mediaSendPort,
    ReceivePort? mediaExitPort,
    required Isolate syncIsolate,
    required SendPort syncSendPort,
    required ReceivePort syncExitPort,
    required Isolate realtimeIsolate,
    required SendPort realtimeSendPort,
    required ReceivePort realtimeExitPort,
    required Isolate eventIsolate,
    required SendPort eventStopPort,
    required ReceivePort eventReceivePort,
    required ReceivePort eventExitPort,
  })  : _lazyMediaLane = lazyMediaLane,
        _engineHandle = engineHandle,
        _commandIsolate = commandIsolate,
        _commandSendPort = commandSendPort,
        _commandReplyPort = commandReplyPort,
        _commandExitPort = commandExitPort,
        _mediaIsolate = mediaIsolate,
        _mediaSendPort = mediaSendPort,
        _mediaExitPort = mediaExitPort,
        _syncIsolate = syncIsolate,
        _syncSendPort = syncSendPort,
        _syncExitPort = syncExitPort,
        _realtimeIsolate = realtimeIsolate,
        _realtimeSendPort = realtimeSendPort,
        _realtimeExitPort = realtimeExitPort,
        _eventIsolate = eventIsolate,
        _eventStopPort = eventStopPort,
        _eventReceivePort = eventReceivePort,
        _eventExitPort = eventExitPort {
    _commandReplyPort.listen(_onWorkerReply);
    _commandExitPort.listen(_onWorkerExit);
    _mediaExitPort?.listen(_onMediaWorkerExit);
    _syncExitPort.listen(_onWorkerExit);
    _realtimeExitPort.listen(_onWorkerExit);
    _eventReceivePort.listen(_onPumpEvent);
    _eventExitPort.listen(_onEventPumpExit);
  }

  static const int _maxControlRequestBytes = 65536;
  static const int _maxMediaEngineRequestBytes = 4 * 1024 * 1024;
  static const int _maxPendingRequests = 512;
  static const Set<String> _largePayloadCommands = {
    'attachments_send_voice_note',
    'accounts_restore',
    'devices_pair_accept',
    'calls_encrypt_frame',
    'calls_decrypt_frame',
    'calls_send_mesh_frame',
    'mesh_ingest_gatt_frame',
  };
  static const Set<String> _realtimeCommands = {
    'attachments_cancel_upload',
    'state_snapshot',
    'timeline_page',
    'conversations_list',
    'conversations_members',
    'messages_mark_read',
    'messages_search',
    'peers_list',
    'peers_safety_number',
    'settings_get',
    'accounts_has_duress_pin',
    'mesh_status',
    'mesh_list_bindings',
    'mesh_ingest_gatt_frame',
    'mesh_drain_gatt_frames',
    'mesh_encode_lora_frame',
    'mesh_ingest_lora_frame',
    'devices_list_local',
    'calls_encrypt_frame',
    'calls_decrypt_frame',
    'calls_send_mesh_frame',
  };
  static const Set<String> _mediaCommands = {
    'attachments_send',
    'attachments_download',
    'attachments_read_bytes',
    'attachments_delete',
    'attachments_evict_cache',
    'attachments_send_voice_note',
    'accounts_backup',
    'accounts_restore',
    'devices_pair_export',
    'devices_pair_accept',
  };
  static const Set<String> _syncCommands = {
    'outbox_flush',
    'maintenance_sweep',
    'accounts_connect_nip46',
    'profile_publish',
    'profile_fetch',
    'contacts_publish',
    'contacts_sync',
    'nip05_resolve',
    'relays_publish_nip65',
    'relays_fetch_nip65',
    'mls_publish_key_package',
    'proxy_test',
    'diagnostics_run',
    'services_bootstrap_relays',
    'services_register_device',
    'services_refresh_session',
    'services_revoke_current_session',
    'services_list_devices',
    'services_rename_device',
    'services_revoke_device',
    'services_upsert_push',
    'services_delete_push',
    'services_get_preferences',
    'services_put_preferences',
    'services_submit_diagnostics',
    'services_wake_push',
    'engine_set_power_state',
  };

  /// Returns the dedicated worker lane name (`realtime`, `media`, `sync`, or `command`)
  /// responsible for executing [command] without head-of-line blocking other lanes.
  static String laneForCommand(String command) {
    if (_realtimeCommands.contains(command)) return 'realtime';
    if (_mediaCommands.contains(command)) return 'media';
    if (_syncCommands.contains(command)) return 'sync';
    return 'command';
  }

  final String libraryPath;
  final Duration commandTimeout;
  final bool _lazyMediaLane;
  int? _engineHandle;
  final Isolate _commandIsolate;
  final SendPort _commandSendPort;
  final ReceivePort _commandReplyPort;
  final ReceivePort _commandExitPort;
  Isolate? _mediaIsolate;
  SendPort? _mediaSendPort;
  ReceivePort? _mediaExitPort;
  Future<SendPort>? _mediaSpawnFuture;
  int _inFlightMediaRequests = 0;
  final Isolate _syncIsolate;
  final SendPort _syncSendPort;
  final ReceivePort _syncExitPort;
  final Isolate _realtimeIsolate;
  final SendPort _realtimeSendPort;
  final ReceivePort _realtimeExitPort;
  final Isolate _eventIsolate;
  final SendPort _eventStopPort;
  final ReceivePort _eventReceivePort;
  final ReceivePort _eventExitPort;

  final _eventsController = StreamController<BridgeEvent>.broadcast();
  final _pending = <int, Completer<Object?>>{};
  final _mediaPendingIds = <int>{};
  int _nextReqId = 1;
  Future<void>? _closing;

  /// Current number of live background isolates (command + sync + realtime +
  /// event-pump + optional lazy media lane). Exposed for power/memory tests.
  int get activeIsolateCount => 4 + (_mediaIsolate != null ? 1 : 0);

  static Future<(Isolate, SendPort)> _spawnWorkerLane(
    String resolvedLib,
    String debugName,
    Duration timeout,
  ) async {
    final initPort = ReceivePort();
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(
        _commandWorkerEntry,
        [initPort.sendPort, resolvedLib],
        debugName: debugName,
      );
      final msg = await initPort.first.timeout(timeout) as List<Object?>;
      initPort.close();
      if (msg[0] != 'ok') {
        isolate.kill(priority: Isolate.immediate);
        throw MessagingException(
          MessagingFailure.nativeUnavailable,
          'Native $debugName unavailable ($resolvedLib): ${msg[1]}',
        );
      }
      return (isolate, msg[1] as SendPort);
    } catch (_) {
      initPort.close();
      isolate?.kill(priority: Isolate.immediate);
      rethrow;
    }
  }

  int _allocateReqId() {
    for (var attempts = 0; attempts < _maxPendingRequests + 8; attempts++) {
      final id = _nextReqId;
      _nextReqId = _nextReqId >= 0x7ffffffe ? 1 : _nextReqId + 1;
      if (!_pending.containsKey(id)) {
        return id;
      }
    }
    throw const MessagingException(
      MessagingFailure.resourceLimit,
      'Unable to allocate unique native request ID',
    );
  }

  @override
  Stream<BridgeEvent> get events => _eventsController.stream;

  static Future<WorkerIsolateEngineGateway> open({
    String? libraryPath,
    String? dataDir,
    String? vaultKekBase64,
    bool requireKek = false,
    Duration commandTimeout = const Duration(seconds: 30),
    bool? lazyMediaLane,
  }) async {
    final resolvedLib = resolveNativeLibraryPath(overridePath: libraryPath);
    // On mobile (Android/iOS), lazily spawn the heavy Media/Backup isolate only
    // when needed and reclaim it when backgrounded idle (cuts startup Dart
    // isolates from 5 -> 4 and lowers RSS/cold-boot latency).
    final useLazyMedia =
        lazyMediaLane ?? (Platform.isAndroid || Platform.isIOS);
    Isolate? cmdIsolate;
    Isolate? mediaIsolate;
    Isolate? syncIsolate;
    Isolate? rtIsolate;
    Isolate? eventIsolate;
    ReceivePort? replyPort;
    ReceivePort? steadyReplyPort;
    ReceivePort? cmdExitPort;
    ReceivePort? mediaExitPort;
    ReceivePort? syncExitPort;
    ReceivePort? rtExitPort;
    ReceivePort? eventRecvPort;
    ReceivePort? eventExitPort;
    ReceivePort? eventCtrlInit;
    StreamSubscription<Object?>? bootstrapSub;
    int? openedHandle;
    SendPort? cmdSendPort;
    SendPort? mediaSendPort;
    SendPort? syncSendPort;
    SendPort? rtSendPort;

    try {
      // Spawn core worker lanes concurrently (omitting media lane on mobile until first use).
      final lanes = await Future.wait<(Isolate, SendPort)>([
        _spawnWorkerLane(resolvedLib, 'relaychat-ffi-command', commandTimeout),
        _spawnWorkerLane(resolvedLib, 'relaychat-ffi-sync', commandTimeout),
        _spawnWorkerLane(resolvedLib, 'relaychat-ffi-realtime', commandTimeout),
        if (!useLazyMedia)
          _spawnWorkerLane(resolvedLib, 'relaychat-ffi-media', commandTimeout),
      ]);
      cmdIsolate = lanes[0].$1;
      cmdSendPort = lanes[0].$2;
      syncIsolate = lanes[1].$1;
      syncSendPort = lanes[1].$2;
      rtIsolate = lanes[2].$1;
      rtSendPort = lanes[2].$2;
      if (!useLazyMedia) {
        mediaIsolate = lanes[3].$1;
        mediaSendPort = lanes[3].$2;
      }
      replyPort = ReceivePort();

      // Open engine via the persistent command worker isolate.
      final openCompleter = Completer<Object?>();
      bootstrapSub = replyPort.listen((Object? raw) {
        if (raw is List<Object?> && raw[0] == 0) {
          if (raw[1] == true) {
            openCompleter.complete(raw[2]);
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
        if (vaultKekBase64 != null && vaultKekBase64.trim().isNotEmpty)
          'vault_kek_b64': vaultKekBase64.trim(),
        if (requireKek) 'require_kek': true,
      });
      cmdSendPort.send([0, replyPort.sendPort, openPayload]);
      final openRaw = await openCompleter.future.timeout(commandTimeout);
      await bootstrapSub.cancel();
      bootstrapSub = null;
      replyPort.close();
      replyPort = null;

      final openDecoded =
          _unwrapDecodedEnvelope(openRaw) as Map<String, dynamic>;
      openedHandle = (openDecoded['engine_handle'] as num).toInt();

      // Create fresh replyPort & exitPorts for steady-state command multiplexing.
      steadyReplyPort = ReceivePort();
      cmdExitPort = ReceivePort();
      cmdIsolate.addOnExitListener(cmdExitPort.sendPort);
      if (mediaIsolate != null) {
        mediaExitPort = ReceivePort();
        mediaIsolate.addOnExitListener(mediaExitPort.sendPort);
      }
      syncExitPort = ReceivePort();
      syncIsolate.addOnExitListener(syncExitPort.sendPort);
      rtExitPort = ReceivePort();
      rtIsolate.addOnExitListener(rtExitPort.sendPort);

      // Spawn dedicated background Event-Pump Isolate.
      eventRecvPort = ReceivePort();
      eventCtrlInit = ReceivePort();
      eventIsolate = await Isolate.spawn(
        _eventPumpEntry,
        [
          eventRecvPort.sendPort,
          eventCtrlInit.sendPort,
          resolvedLib,
          openedHandle,
        ],
        debugName: 'relaychat-event-pump',
      );
      final eventStopPort =
          await eventCtrlInit.first.timeout(commandTimeout) as SendPort;
      eventCtrlInit.close();
      eventCtrlInit = null;
      eventExitPort = ReceivePort();
      eventIsolate.addOnExitListener(eventExitPort.sendPort);

      return WorkerIsolateEngineGateway._(
        libraryPath: resolvedLib,
        commandTimeout: commandTimeout,
        lazyMediaLane: useLazyMedia,
        engineHandle: openedHandle,
        commandIsolate: cmdIsolate,
        commandSendPort: cmdSendPort,
        commandReplyPort: steadyReplyPort,
        commandExitPort: cmdExitPort,
        mediaIsolate: mediaIsolate,
        mediaSendPort: mediaSendPort,
        mediaExitPort: mediaExitPort,
        syncIsolate: syncIsolate,
        syncSendPort: syncSendPort,
        syncExitPort: syncExitPort,
        realtimeIsolate: rtIsolate,
        realtimeSendPort: rtSendPort,
        realtimeExitPort: rtExitPort,
        eventIsolate: eventIsolate,
        eventStopPort: eventStopPort,
        eventReceivePort: eventRecvPort,
        eventExitPort: eventExitPort,
      );
    } catch (_) {
      await bootstrapSub?.cancel();
      replyPort?.close();
      steadyReplyPort?.close();
      if (cmdExitPort != null) {
        cmdIsolate?.removeOnExitListener(cmdExitPort.sendPort);
        cmdExitPort.close();
      }
      if (mediaExitPort != null) {
        mediaIsolate?.removeOnExitListener(mediaExitPort.sendPort);
        mediaExitPort.close();
      }
      if (syncExitPort != null) {
        syncIsolate?.removeOnExitListener(syncExitPort.sendPort);
        syncExitPort.close();
      }
      if (rtExitPort != null) {
        rtIsolate?.removeOnExitListener(rtExitPort.sendPort);
        rtExitPort.close();
      }
      if (eventExitPort != null) {
        eventIsolate?.removeOnExitListener(eventExitPort.sendPort);
        eventExitPort.close();
      }
      eventRecvPort?.close();
      eventCtrlInit?.close();
      if (openedHandle != null && cmdSendPort != null) {
        try {
          final cleanupPort = ReceivePort();
          cmdSendPort.send([
            999999,
            cleanupPort.sendPort,
            jsonEncode(
                {'command': 'engine_close', 'engine_handle': openedHandle}),
          ]);
          await cleanupPort.first
              .timeout(const Duration(milliseconds: 500))
              .catchError((Object _) => null);
          cleanupPort.close();
        } catch (_) {}
      }
      eventIsolate?.kill(priority: Isolate.immediate);
      rtIsolate?.kill(priority: Isolate.immediate);
      syncIsolate?.kill(priority: Isolate.immediate);
      mediaIsolate?.kill(priority: Isolate.immediate);
      cmdIsolate?.kill(priority: Isolate.immediate);
      rethrow;
    }
  }

  Future<SendPort> _ensureMediaLane() {
    final existing = _mediaSendPort;
    if (existing != null) return Future<SendPort>.value(existing);
    final inflight = _mediaSpawnFuture;
    if (inflight != null) return inflight;
    final fut = () async {
      final (iso, port) = await _spawnWorkerLane(
        libraryPath,
        'relaychat-ffi-media',
        commandTimeout,
      );
      if (_closing != null) {
        port.send('shutdown');
        iso.kill(priority: Isolate.immediate);
        throw const MessagingException(
          MessagingFailure.sessionChanged,
          'Engine gateway is closed',
        );
      }
      final exitPort = ReceivePort();
      iso.addOnExitListener(exitPort.sendPort);
      exitPort.listen(_onMediaWorkerExit);
      _mediaIsolate = iso;
      _mediaSendPort = port;
      _mediaExitPort = exitPort;
      return port;
    }();
    _mediaSpawnFuture = fut;
    fut.whenComplete(() {
      if (identical(_mediaSpawnFuture, fut)) {
        _mediaSpawnFuture = null;
      }
    });
    return fut;
  }

  void _releaseIdleMediaLane() {
    if (!_lazyMediaLane || _inFlightMediaRequests > 0) return;
    final iso = _mediaIsolate;
    final port = _mediaSendPort;
    final exitPort = _mediaExitPort;
    if (iso == null) return;
    _mediaIsolate = null;
    _mediaSendPort = null;
    _mediaExitPort = null;
    if (exitPort != null) {
      iso.removeOnExitListener(exitPort.sendPort);
      exitPort.close();
    }
    port?.send('shutdown');
    iso.kill(priority: Isolate.immediate);
  }

  void _onMediaWorkerExit(Object? _) {
    _mediaIsolate = null;
    _mediaSendPort = null;
    _mediaExitPort?.close();
    _mediaExitPort = null;
    for (final id in _mediaPendingIds.toList(growable: false)) {
      _mediaPendingIds.remove(id);
      final c = _pending.remove(id);
      if (c != null && !c.isCompleted) {
        c.completeError(
          const MessagingException(
            MessagingFailure.sessionChanged,
            'Native media worker isolate terminated',
          ),
        );
      }
    }
  }

  void _onWorkerExit(Object? _) {
    _engineHandle = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(
          const MessagingException(
            MessagingFailure.sessionChanged,
            'Native command worker isolate terminated',
          ),
        );
      }
    }
    _pending.clear();
    _mediaPendingIds.clear();
  }

  void _onWorkerReply(Object? raw) {
    if (raw is! List<Object?> || raw.length != 3) return;
    final id = raw[0] as int;
    final ok = raw[1] as bool;
    final body = raw[2];
    _mediaPendingIds.remove(id);
    final completer = _pending.remove(id);
    if (completer == null) return;
    if (ok) {
      completer.complete(body);
    } else {
      completer.completeError(
        MessagingException(MessagingFailure.protocolFailure, body.toString()),
      );
    }
  }

  void _onPumpEvent(Object? raw) {
    if (_closing != null || _eventsController.isClosed) {
      return;
    }
    if (raw is BridgeEvent) {
      _eventsController.add(raw);
    } else if (raw is List<BridgeEvent>) {
      for (final ev in raw) {
        if (_closing != null || _eventsController.isClosed) break;
        _eventsController.add(ev);
      }
    } else if (raw is String) {
      try {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        _eventsController.add(BridgeEvent.fromJson(map));
      } catch (_) {}
    }
  }

  void _onEventPumpExit(Object? _) {
    if (_closing != null ||
        _engineHandle == null ||
        _eventsController.isClosed) {
      return;
    }
    _eventsController.add(
      const BridgeEvent(
        accountId: '',
        sessionGeneration: 0,
        sequence: 0,
        type: 'resyncRequired',
        payload: {'reason': 'event_pump_exited'},
      ),
    );
  }

  static Object? _unwrapDecodedEnvelope(Object? decoded) {
    if (decoded is! Map<String, dynamic>) {
      throw const MessagingException(MessagingFailure.protocolFailure);
    }
    if (decoded['ok'] != true) {
      final code = decoded['error']?.toString() ?? 'protocol_failure';
      final failure = switch (code) {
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
        'upload_cancelled' => MessagingFailure.uploadCancelled,
        'idempotency_conflict' ||
        'conflict' =>
          MessagingFailure.idempotencyConflict,
        'session_closed' => MessagingFailure.sessionChanged,
        'account_locked' => MessagingFailure.accountLocked,
        'permission_required' ||
        'unauthorized' =>
          MessagingFailure.permissionRequired,
        'identity_changed' => MessagingFailure.identityChanged,
        'crypto_failure' => MessagingFailure.cryptoFailure,
        'unsupported_capability' => MessagingFailure.unsupportedCapability,
        'resource_limit' || 'rate_limited' => MessagingFailure.resourceLimit,
        'internal_error' || _ => MessagingFailure.protocolFailure,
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
    if (_closing != null) {
      throw const MessagingException(
        MessagingFailure.sessionChanged,
        'Engine gateway is closed',
      );
    }
    final handle = _engineHandle;
    if (includeHandle && handle == null) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
    if (_pending.length >= _maxPendingRequests) {
      throw const MessagingException(
        MessagingFailure.resourceLimit,
        'Too many concurrent native engine requests',
      );
    }
    final payloadMap = <String, Object?>{
      'command': command,
      if (includeHandle) 'engine_handle': handle,
      ...args,
    };
    final encoded = jsonEncode(payloadMap);
    final maxBytes = _largePayloadCommands.contains(command)
        ? _maxMediaEngineRequestBytes
        : _maxControlRequestBytes;
    if (encoded.length * 3 > maxBytes &&
        utf8.encode(encoded).length > maxBytes) {
      throw const MessagingException(MessagingFailure.payloadTooLarge);
    }
    final lane = laneForCommand(command);
    final isMedia = lane == 'media';
    final SendPort targetPort;
    if (isMedia) {
      _inFlightMediaRequests++;
      try {
        targetPort = await _ensureMediaLane();
      } catch (_) {
        _inFlightMediaRequests--;
        rethrow;
      }
    } else {
      targetPort = switch (lane) {
        'realtime' => _realtimeSendPort,
        'sync' => _syncSendPort,
        _ => _commandSendPort,
      };
    }
    final reqId = _allocateReqId();
    final completer = Completer<Object?>();
    _pending[reqId] = completer;
    if (isMedia) _mediaPendingIds.add(reqId);
    targetPort.send([reqId, _commandReplyPort.sendPort, encoded]);
    final Object? decoded;
    try {
      decoded = await completer.future.timeout(commandTimeout);
    } on TimeoutException {
      _pending.remove(reqId);
      _mediaPendingIds.remove(reqId);
      throw MessagingException(
        MessagingFailure.deliveryUnknown,
        'Engine command timed out: $command',
      );
    } finally {
      if (isMedia) {
        _inFlightMediaRequests--;
        if (_appBackgrounded && _inFlightMediaRequests == 0) {
          _releaseIdleMediaLane();
        }
      }
    }
    return _unwrapDecodedEnvelope(decoded);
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
    String? currentPin,
  }) async {
    final map = await _invoke('accounts_backup', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'passphrase': passphrase,
      if (currentPin != null && currentPin.isNotEmpty)
        'current_pin': currentPin,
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
  Future<ConversationSummary> setConversationArchived({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool archived,
  }) async {
    final map = await _invoke('conversations_set_archived', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'archived': archived,
    }) as Map<String, dynamic>;
    return ConversationSummary.fromJson(map);
  }

  @override
  Future<void> deleteConversation({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
  }) async {
    await _invoke('conversations_delete', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
    });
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
    String peer = '',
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
    int? expiresInMs,
    String? thumbnailB64,
  }) async {
    final map = await _invoke('attachments_send', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'client_id': clientId,
      'file_path': filePath,
      if (mimeType != null && mimeType.isNotEmpty) 'mime_type': mimeType,
      if (expiresInMs != null) 'expires_in_ms': expiresInMs,
      if (thumbnailB64 != null && thumbnailB64.isNotEmpty)
        'thumbnail_b64': thumbnailB64,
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

  @override
  Future<Uint8List?> readAttachmentBytes({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    final map = await _invoke('attachments_read_bytes', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'attachment_id': attachmentId,
    }) as Map<String, dynamic>;
    final b64 = map['bytes_b64'] as String?;
    if (b64 == null || b64.isEmpty) return null;
    return base64Decode(b64);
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
    final numericTag = _sourceTagToU16(sourceTag);
    await _invoke('mesh_ingest_gatt_frame', {
      'account_id': accountId,
      'source_tag': numericTag,
      'frame_b64': frameBase64,
    });
  }

  @override
  Future<List<String>> drainGattFrames() async {
    final list = await _invoke('mesh_drain_gatt_frames') as List<dynamic>;
    return list.map((e) => e.toString()).toList(growable: false);
  }

  @override
  Future<LoraEncodedFrame> encodeLoraFrame({
    required String accountId,
    required int sessionGeneration,
    required String text,
    int hopTtl = 3,
  }) async {
    final res = await _invoke('mesh_encode_lora_frame', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'text': text,
      'hop_ttl': hopTtl,
    });
    return LoraEncodedFrame.fromJson(res as Map<String, dynamic>);
  }

  @override
  Future<MessageItem?> ingestLoraFrame({
    required String accountId,
    required int sessionGeneration,
    required String frameBase64,
  }) async {
    final res = await _invoke('mesh_ingest_lora_frame', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'frame_b64': frameBase64,
    }) as Map<String, dynamic>;
    final msg = res['message'];
    return msg is Map<String, dynamic> ? MessageItem.fromJson(msg) : null;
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

  // === v2 Capabilities ===
  @override
  Future<AccountSummary> connectNip46Account({
    required String bunkerUri,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    final map = await _invoke('accounts_connect_nip46', {
      'bunker_uri': bunkerUri.trim(),
      if (displayName != null && displayName.trim().isNotEmpty)
        'display_name': displayName.trim(),
      'endpoints': endpoints.toJson(),
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<AccountSummary> setAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String pin,
    String? currentPin,
  }) async {
    final map = await _invoke('accounts_set_pin', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'pin': pin,
      if (currentPin != null && currentPin.isNotEmpty)
        'current_pin': currentPin,
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<AccountSummary> clearAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String currentPin,
  }) async {
    final map = await _invoke('accounts_clear_pin', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'current_pin': currentPin,
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<bool> verifyAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String pin,
  }) async {
    final map = await _invoke('accounts_verify_pin', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'pin': pin,
    }) as Map<String, dynamic>;
    return map['verified'] == true;
  }

  @override
  Future<AccountSummary> lockAccount(String accountId) async {
    final map = await _invoke('accounts_lock', {
      'account_id': accountId,
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<AccountSummary> unlockAccount({
    required String accountId,
    required String pin,
  }) async {
    final map = await _invoke('accounts_unlock', {
      'account_id': accountId,
      'pin': pin,
    }) as Map<String, dynamic>;
    return AccountSummary.fromJson(map);
  }

  @override
  Future<Map<String, dynamic>> publishProfile({
    required String accountId,
    required int sessionGeneration,
    required ProfileMetadata profile,
  }) async {
    final map = await _invoke('profile_publish', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'profile': profile.toJson(),
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<ProfileMetadata> fetchProfile({
    required String accountId,
    required int sessionGeneration,
    required String pubkey,
  }) async {
    final map = await _invoke('profile_fetch', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'pubkey': pubkey.trim(),
    }) as Map<String, dynamic>;
    return ProfileMetadata.fromJson(map);
  }

  @override
  Future<Map<String, dynamic>> publishContacts({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('contacts_publish', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<List<PeerSummary>> syncContacts({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final list = await _invoke('contacts_sync', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as List<dynamic>;
    return list
        .map((e) => PeerSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<Nip05Verification> resolveNip05(String identifier) async {
    final map = await _invoke(
      'nip05_resolve',
      {'identifier': identifier.trim()},
      false,
    ) as Map<String, dynamic>;
    return Nip05Verification.fromJson(map);
  }

  @override
  Future<Map<String, dynamic>> publishNip65Relays({
    required String accountId,
    required int sessionGeneration,
    required List<RelayPolicyEntry> relays,
  }) async {
    final map = await _invoke('relays_publish_nip65', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'relays': relays.map((r) => r.toJson()).toList(growable: false),
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<List<RelayPolicyEntry>> fetchNip65Relays({
    required String accountId,
    required int sessionGeneration,
    required String pubkey,
  }) async {
    final list = await _invoke('relays_fetch_nip65', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'pubkey': pubkey.trim(),
    }) as List<dynamic>;
    return list
        .map((e) => RelayPolicyEntry.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<List<PairedDeviceSummary>> listLocalDevices({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final list = await _invoke('devices_list_local', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as List<dynamic>;
    return list
        .map((e) => PairedDeviceSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<PairedDeviceSummary> revokeLocalDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  }) async {
    final map = await _invoke('devices_revoke_local', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'device_id': deviceId,
    }) as Map<String, dynamic>;
    return PairedDeviceSummary.fromJson(map);
  }

  @override
  Future<({String pairingToken, String pairingCode})> exportDevicePairing({
    required String accountId,
    required int sessionGeneration,
    bool includeAccountKeys = true,
    String? currentPin,
    String? passphrase,
  }) async {
    final map = await _invoke('devices_pair_export', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'include_account_keys': includeAccountKeys,
      if (currentPin != null && currentPin.isNotEmpty)
        'current_pin': currentPin,
      if (passphrase != null && passphrase.isNotEmpty) 'passphrase': passphrase,
    }) as Map<String, dynamic>;
    return (
      pairingToken: map['pairing_token'] as String? ?? '',
      pairingCode: map['pairing_code'] as String? ?? '',
    );
  }

  @override
  Future<Map<String, dynamic>> acceptDevicePairing({
    String? accountId,
    required String pairingToken,
    String? passphrase,
  }) async {
    final map = await _invoke('devices_pair_accept', {
      if (accountId != null && accountId.isNotEmpty) 'account_id': accountId,
      'pairing_token': pairingToken.trim(),
      if (passphrase != null && passphrase.isNotEmpty)
        'passphrase': passphrase.trim(),
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<bool> cancelUpload({
    required String accountId,
    required int sessionGeneration,
    required String clientId,
  }) async {
    final result = await _invoke('attachments_cancel_upload', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'client_id': clientId,
    });
    return result is Map && result['cancelled'] == true;
  }

  @override
  Future<bool> evictAttachmentCache({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    final result = await _invoke('attachments_evict_cache', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'attachment_id': attachmentId,
    });
    return result is Map && result['evicted'] == true;
  }

  @override
  Future<void> deleteAttachment({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    await _invoke('attachments_delete', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'attachment_id': attachmentId,
    });
  }

  @override
  Future<(OperationReceipt, AttachmentSummary)> sendVoiceNote({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String clientId,
    String? pcmBase64,
    String? pcmPath,
    int sampleRateHz = 16000,
    int durationMs = 1500,
    int? expiresInMs,
  }) async {
    final map = await _invoke('attachments_send_voice_note', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'client_id': clientId,
      if (pcmBase64 != null && pcmBase64.isNotEmpty) 'pcm_b64': pcmBase64,
      if (pcmPath != null && pcmPath.isNotEmpty) 'pcm_path': pcmPath,
      'sample_rate_hz': sampleRateHz,
      'duration_ms': durationMs,
      if (expiresInMs != null) 'expires_in_ms': expiresInMs,
    }) as Map<String, dynamic>;
    return (
      OperationReceipt.fromJson(map['operation'] as Map<String, dynamic>),
      AttachmentSummary.fromJson(map['attachment'] as Map<String, dynamic>),
    );
  }

  @override
  Future<MeshStatus> setMeshCourierPolicy({
    required String accountId,
    required int sessionGeneration,
    required bool optIn,
  }) async {
    final map = await _invoke('mesh_set_courier_policy', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'opt_in': optIn,
    }) as Map<String, dynamic>;
    return MeshStatus.fromJson(map);
  }

  @override
  Future<CallSessionView> rejectCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    bool busy = false,
  }) async {
    final map = await _invoke('calls_reject', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'busy': busy,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<CallSessionView> updateCallMembership({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    List<String> addParticipants = const [],
    List<String> removeParticipants = const [],
  }) async {
    final map = await _invoke('calls_update_membership', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'add_participants': addParticipants,
      'remove_participants': removeParticipants,
    }) as Map<String, dynamic>;
    return CallSessionView.fromJson(map);
  }

  @override
  Future<String> decryptCallFrame({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String ciphertextBase64,
  }) async {
    final map = await _invoke('calls_decrypt_frame', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'ciphertext_b64': ciphertextBase64,
    }) as Map<String, dynamic>;
    return map['frame_b64'] as String;
  }

  @override
  Future<int> sendMeshCallFrame({
    bool pcm16 = false,
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String frameBase64,
  }) async {
    final map = await _invoke('calls_send_mesh_frame', {
      if (pcm16) 'pcm16': true,
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'call_id': callId,
      'frame_b64': frameBase64,
    }) as Map<String, dynamic>;
    return (map['sent_frames'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<int> maintenanceSweep({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('maintenance_sweep', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return (map['purged_messages'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<Map<String, dynamic>> refreshDeviceSession({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('services_refresh_session', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<void> revokeCurrentDeviceSession({
    required String accountId,
    required int sessionGeneration,
  }) async {
    await _invoke('services_revoke_current_session', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    });
  }

  @override
  Future<List<PairedDeviceSummary>> listServiceDevices({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final res = await _invoke('services_list_devices', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    });
    final list = res is List<dynamic>
        ? res
        : (res is Map<String, dynamic>
            ? ((res['items'] ?? res['devices']) as List<dynamic>? ?? const [])
            : const <dynamic>[]);
    return list
        .map((e) => PairedDeviceSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<Map<String, dynamic>> renameServiceDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
    required String label,
    required int expectedRevision,
  }) async {
    final map = await _invoke('services_rename_device', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'device_id': deviceId,
      'label': label,
      'expected_revision': expectedRevision,
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<void> revokeServiceDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  }) async {
    await _invoke('services_revoke_device', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'device_id': deviceId,
    });
  }

  @override
  Future<Map<String, dynamic>> upsertPushRegistration({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
    required String platform,
    required String token,
  }) async {
    final map = await _invoke('services_upsert_push', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'device_id': deviceId,
      'platform': platform,
      'token': token,
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<void> deletePushRegistration({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  }) async {
    await _invoke('services_delete_push', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'device_id': deviceId,
    });
  }

  @override
  Future<SyncedPreferences> getServicePreferences({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('services_get_preferences', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return SyncedPreferences.fromJson(map);
  }

  @override
  Future<SyncedPreferences> putServicePreferences({
    required String accountId,
    required int sessionGeneration,
    required int expectedRevision,
    required Map<String, dynamic> preferences,
  }) async {
    final map = await _invoke('services_put_preferences', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'expected_revision': expectedRevision,
      'preferences': preferences,
    }) as Map<String, dynamic>;
    return SyncedPreferences.fromJson(map);
  }

  @override
  Future<Map<String, dynamic>> submitDiagnostics({
    required String accountId,
    required int sessionGeneration,
    required String summary,
    List<String> entries = const [],
  }) async {
    final map = await _invoke('services_submit_diagnostics', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'summary': summary,
      'entries': entries,
    }) as Map<String, dynamic>;
    return map;
  }

  @override
  Future<OutboxFlushResult> flushOutbox({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('outbox_flush', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return OutboxFlushResult.fromJson(map);
  }

  @override
  Future<Map<String, dynamic>> triggerWakePush({
    required String accountId,
    required int sessionGeneration,
    required List<String> recipients,
    String? reason,
  }) async {
    final map = await _invoke('services_wake_push', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'recipients': recipients,
      if (reason != null && reason.isNotEmpty) 'reason': reason,
    }) as Map<String, dynamic>;
    return map;
  }

  // === v5 Capabilities: Pin/Mute, Identity Binding Revocation & Cross-Plane Share Guard ===
  @override
  Future<ConversationSummary> setConversationPinned({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool pinned,
  }) async {
    final map = await _invoke('conversations_pin', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'pinned': pinned,
    }) as Map<String, dynamic>;
    return ConversationSummary.fromJson(map);
  }

  @override
  Future<ConversationSummary> setConversationMuted({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool muted,
  }) async {
    final map = await _invoke('conversations_mute', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'muted': muted,
    }) as Map<String, dynamic>;
    return ConversationSummary.fromJson(map);
  }

  @override
  Future<ConversationSummary> renameConversation({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String title,
  }) async {
    final map = await _invoke('conversations_rename', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'conversation_id': conversationId,
      'title': title,
    }) as Map<String, dynamic>;
    return ConversationSummary.fromJson(map);
  }

  @override
  Future<List<IdentityBindingSummary>> listIdentityBindings({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final list = await _invoke('mesh_list_bindings', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as List<dynamic>;
    return list
        .map((e) => IdentityBindingSummary.fromJson(e as Map<String, dynamic>))
        .toList(growable: false);
  }

  @override
  Future<bool> revokeIdentityBinding({
    required String accountId,
    required int sessionGeneration,
    required String bindingId,
  }) async {
    final map = await _invoke('mesh_revoke_binding', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'binding_id': bindingId,
    }) as Map<String, dynamic>;
    return map['revoked'] as bool? ?? false;
  }

  @override
  Future<OperationReceipt> shareMessageCrossPlane({
    required String accountId,
    required int sessionGeneration,
    required String sourceMessageId,
    required String targetConversationId,
    required String clientId,
    required bool audienceConfirmed,
  }) async {
    final map = await _invoke('messages_share_cross_plane', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'source_message_id': sourceMessageId,
      'target_conversation_id': targetConversationId,
      'client_id': clientId,
      'audience_confirmed': audienceConfirmed,
    }) as Map<String, dynamic>;
    return OperationReceipt.fromJson(map);
  }

  @override
  Future<bool> setDuressPin({
    required String accountId,
    required int sessionGeneration,
    required String primaryPin,
    required String duressPin,
    String action = 'wipe',
  }) async {
    final map = await _invoke('accounts_set_duress_pin', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'primary_pin': primaryPin,
      'duress_pin': duressPin,
      'action': action,
    }) as Map<String, dynamic>;
    return map['configured'] as bool? ?? false;
  }

  @override
  Future<bool> clearDuressPin({
    required String accountId,
    required int sessionGeneration,
    required String primaryPin,
  }) async {
    final map = await _invoke('accounts_clear_duress_pin', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'primary_pin': primaryPin,
    }) as Map<String, dynamic>;
    return map['cleared'] as bool? ?? false;
  }

  @override
  Future<bool> hasDuressPin({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('accounts_has_duress_pin', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return map['has_duress_pin'] as bool? ?? false;
  }

  @override
  Future<ProxyTestResult> testSocks5Proxy({
    required String accountId,
    required int sessionGeneration,
    String? proxyUrl,
  }) async {
    final map = await _invoke('proxy_test', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      if (proxyUrl != null && proxyUrl.trim().isNotEmpty)
        'proxy_url': proxyUrl.trim(),
    }) as Map<String, dynamic>;
    return ProxyTestResult.fromJson(map);
  }

  @override
  Future<DiagnosticsReport> runDiagnostics({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final map = await _invoke('diagnostics_run', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
    }) as Map<String, dynamic>;
    return DiagnosticsReport.fromJson(map);
  }

  @override
  Future<String> computeSafetyNumber({
    required String accountId,
    required int sessionGeneration,
    required String peerKey,
    String? plane,
  }) async {
    final map = await _invoke('peers_safety_number', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'peer_key': peerKey.trim(),
      if (plane != null && plane.trim().isNotEmpty) 'plane': plane.trim(),
    }) as Map<String, dynamic>;
    return map['safety_number'] as String? ?? '';
  }

  @override
  Future<MessageItem> sendMeshSos({
    required String accountId,
    required int sessionGeneration,
    String note = '',
    double? lat,
    double? lon,
    double? accuracyM,
  }) async {
    final map = await _invoke('mesh_send_sos', {
      'account_id': accountId,
      'session_generation': sessionGeneration,
      'note': note,
      if (lat != null) 'lat': lat,
      if (lon != null) 'lon': lon,
      if (accuracyM != null) 'accuracy_m': accuracyM,
    }) as Map<String, dynamic>;
    return MessageItem.fromJson(map);
  }

  bool _appBackgrounded = false;

  /// Whether the FFI event-pump isolate is currently in low-wakeup background
  /// sleep mode (25s idle timeout vs 5s foreground timeout; zero added event
  /// latency via Rust `tokio::sync::Notify`, #56).
  bool get isAppBackgrounded => _appBackgrounded;

  @override
  void setAppBackgrounded(bool backgrounded) {
    if (_closing != null || _appBackgrounded == backgrounded) return;
    _appBackgrounded = backgrounded;
    _eventStopPort.send(['background', backgrounded]);
    if (backgrounded) {
      _releaseIdleMediaLane();
    }
  }

  @override
  Future<void> setEnginePowerState({required bool backgrounded}) async {
    if (_closing != null || _engineHandle == null) return;
    await _invoke('engine_set_power_state', {
      'backgrounded': backgrounded,
    });
  }

  @override
  Future<void> close() => _closing ??= _doClose();

  Future<void> _doClose() async {
    _eventStopPort.send('stop');
    final handle = _engineHandle;
    _engineHandle = null;
    if (handle != null) {
      const closeReqId = -1;
      try {
        final completer = Completer<Object?>();
        _pending[closeReqId] = completer;
        _commandSendPort.send([
          closeReqId,
          _commandReplyPort.sendPort,
          jsonEncode({'command': 'engine_close', 'engine_handle': handle}),
        ]);
        await completer.future.timeout(const Duration(seconds: 3));
      } catch (_) {
        _pending.remove(closeReqId);
      }
    }
    _realtimeSendPort.send('shutdown');
    _syncSendPort.send('shutdown');
    _mediaSendPort?.send('shutdown');
    _commandSendPort.send('shutdown');
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(
            const MessagingException(MessagingFailure.sessionChanged));
      }
    }
    _pending.clear();
    _mediaPendingIds.clear();
    _commandIsolate.removeOnExitListener(_commandExitPort.sendPort);
    if (_mediaIsolate != null && _mediaExitPort != null) {
      _mediaIsolate!.removeOnExitListener(_mediaExitPort!.sendPort);
    }
    _syncIsolate.removeOnExitListener(_syncExitPort.sendPort);
    _realtimeIsolate.removeOnExitListener(_realtimeExitPort.sendPort);
    _eventIsolate.removeOnExitListener(_eventExitPort.sendPort);
    _commandReplyPort.close();
    _commandExitPort.close();
    _mediaExitPort?.close();
    _syncExitPort.close();
    _realtimeExitPort.close();
    _eventExitPort.close();
    _eventReceivePort.close();
    await _eventsController.close();
    _eventIsolate.kill(priority: Isolate.immediate);
    _realtimeIsolate.kill(priority: Isolate.immediate);
    _syncIsolate.kill(priority: Isolate.immediate);
    _mediaIsolate?.kill(priority: Isolate.immediate);
    _commandIsolate.kill(priority: Isolate.immediate);
  }
}
