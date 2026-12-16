import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'livekit_bridge.dart';

import 'cohere_transcribe_nano.dart';
import 'crash_diagnostics.dart';
import 'l10n.dart';
import 'ui_asset_cache.dart';
import 'wechat_theme.dart';

/// Bridges Android (`BluetoothLeScanner` + `BluetoothGattServer`) and iOS
/// (`CoreBluetooth`) host plugins to the Rust `RelayMesh v1` GATT frame pipes.
class RelayMeshBleHostBridge {
  RelayMeshBleHostBridge(this.controller, {bool? mobilePlatformOverride}) {
    _mobilePlatformOverride = mobilePlatformOverride;
  }

  static const MethodChannel _control = MethodChannel('io.relaychat.mesh/ble');
  static const EventChannel _incomingFrames = EventChannel(
    'io.relaychat.mesh/ble_frames',
  );

  final RelayChatController controller;
  late final bool? _mobilePlatformOverride;
  StreamSubscription<dynamic>? _frameSub;
  Timer? _outboundPump;
  bool _active = false;
  bool _draining = false;
  bool _backgrounded = false;
  int _idleMs = 120;
  int _radioSession = 0;
  bool _wakePending = false;

  int get idleDrainCeilingMs => _backgrounded ? 60000 : 15000;

  void setBackgrounded(bool backgrounded) {
    _backgrounded = backgrounded;
    if (!backgrounded && _active && _idleMs > 15000) {
      _idleMs = 15000;
    }
  }

  void wakeOutbound() {
    if (!_active) return;
    _idleMs = 120;
    if (_draining) {
      _wakePending = true;
      return;
    }
    _outboundPump?.cancel();
    _outboundPump = Timer(Duration.zero, _drain);
  }

  Future<void> _drain() async {
    if (!_active || _draining) return;
    final session = _radioSession;
    _draining = true;
    _wakePending = false;
    try {
      final frames = await controller.gateway.drainGattFrames();
      if (!_active || session != _radioSession) return;
      _idleMs = frames.isEmpty
          ? (_idleMs * 2).clamp(120, idleDrainCeilingMs)
          : 120;
      for (final frame in frames) {
        if (!_active || session != _radioSession) break;
        await _control.invokeMethod<void>('broadcastFrame', {
          'frame_b64': frame,
        });
      }
    } on Exception {
      _idleMs = 1000;
    } finally {
      _draining = false;
      if (_active) {
        _outboundPump = Timer(
          Duration(milliseconds: _wakePending ? 0 : _idleMs),
          _drain,
        );
      }
    }
  }

  int _generation = 0;
  final Map<String, int> _peerRssi = <String, int>{};

  Map<String, int> get peerRssi => Map<String, int>.unmodifiable(_peerRssi);

  bool get isSupportedMobilePlatform =>
      _mobilePlatformOverride ??
      (!kIsWeb &&
          !Platform.environment.containsKey('FLUTTER_TEST') &&
          (Platform.isAndroid || Platform.isIOS));

  Future<Map<String, dynamic>?> getBleRadioStatus() async {
    if (!isSupportedMobilePlatform) return null;
    try {
      return await _control.invokeMapMethod<String, dynamic>('getStatus');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Issue #17: Starts or stops Android Wi-Fi Direct P2P discovery for
  /// high-bandwidth offline media/voice transport alongside BLE GATT.
  /// Requires a >=8-char shared pairing secret so mutual HMAC + TXT gating
  /// prevents unauthorized P2P hijacking (Round-2 #5).
  Future<bool> setWifiDirectEnabled(
    bool enabled, {
    String pairingSecret = '',
  }) async {
    if (!isSupportedMobilePlatform) return false;
    final cleanSecret = pairingSecret.trim();
    if (enabled && cleanSecret.length < 8) return false;
    try {
      return await _control.invokeMethod<bool>(
            enabled ? 'startWifiDirect' : 'stopWifiDirect',
            enabled ? {'pairing_secret': cleanSecret} : null,
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> syncWithMode(String mode) async {
    if (!isSupportedMobilePlatform) return;
    if (mode == 'off') {
      await stop();
      return;
    }
    final gen = ++_generation;
    try {
      final status = await _control.invokeMethod<String>('startMesh', {
        'mode': mode,
      });
      if (gen != _generation) {
        return;
      }
      if (status == 'poweredOff' ||
          status == 'unauthorized' ||
          status == 'unsupported') {
        await stop();
        return;
      }
      if (!_active) {
        _active = true;
        _outboundPump?.cancel();
        await _frameSub?.cancel();
        if (gen != _generation || !_active) {
          return;
        }
        _frameSub = _incomingFrames.receiveBroadcastStream().listen((event) {
          final acct = controller.activeAccount;
          if (acct == null || acct.locked || event is! Map) return;
          final sourceTag = (event['source_tag'] ?? 'ble-peer').toString();
          final rssi = event['rssi'];
          if (rssi is num) {
            if (_peerRssi.length >= 512 && !_peerRssi.containsKey(sourceTag)) {
              _peerRssi.remove(_peerRssi.keys.first);
            }
            _peerRssi[sourceTag] = rssi.toInt();
          }
          final frameB64 = (event['frame_b64'] ?? '').toString();
          if (frameB64.isNotEmpty && frameB64.length <= 88000) {
            unawaited(
              controller.gateway
                  .ingestGattFrame(
                    accountId: acct.accountId,
                    sourceTag: sourceTag,
                    frameBase64: frameB64,
                  )
                  .then((_) => wakeOutbound())
                  .catchError((Object _) {}),
            );
          }
        }, onError: (Object _) {});
        wakeOutbound();
      }
    } on MissingPluginException {
      // Running in widget tests or desktop targets without mobile BLE plugin.
    } on PlatformException {
      // Ignore transient BLE permission / adapter errors from mobile radio.
    }
  }

  Future<void> stop() async {
    final wasPendingOrActive = _active || _generation > 0;
    _generation++;
    _active = false;
    _outboundPump?.cancel();
    _outboundPump = null;
    _radioSession++;
    await _frameSub?.cancel();
    _frameSub = null;
    _peerRssi.clear();
    if (wasPendingOrActive && isSupportedMobilePlatform) {
      try {
        await _control.invokeMethod<void>('stopMesh');
      } on MissingPluginException {
        // Ignore when host plugin is absent.
      } on PlatformException {
        // Ignore transient adapter errors while stopping radio.
      }
    }
  }
}

/// Native host bridge for camera QR scanning, file picking, 16kHz PCM voice
/// recording/playback, biometric keystore PIN unlock, and CallKit /
/// ConnectionService system call notifications.
class RelayChatMediaHostBridge {
  RelayChatMediaHostBridge({bool? mobileHostOverride}) {
    _mobileHostOverride = mobileHostOverride;
  }

  static const MethodChannel _media = MethodChannel('io.relaychat.media/host');
  static const MethodChannel _scanner = MethodChannel(
    'io.relaychat.media/scanner',
  );
  static const MethodChannel _biometrics = MethodChannel(
    'io.relaychat.security/biometrics',
  );
  static const MethodChannel _callkit = MethodChannel(
    'io.relaychat.rtc/callkit',
  );
  static const EventChannel _callkitEvents = EventChannel(
    'io.relaychat.rtc/callkit_events',
  );

  late final bool? _mobileHostOverride;
  Process? _linuxAudioProcess;
  String? _linuxAudioTempPath;
  Process? _linuxRecordProcess;
  String? _linuxRecordTempPath;
  DateTime? _linuxRecordStartTime;
  String? _privateLinuxTempDirPath;
  Timer? _clipboardClearTimer;
  int _clipboardSeq = 0;
  final StreamController<String> _droppedFilesController =
      StreamController<String>.broadcast();
  final StreamController<String> _deepLinksController =
      StreamController<String>.broadcast();
  final StreamController<({String callId, String frameB64})>
  _capturedCallAudioController = StreamController.broadcast();
  final StreamController<bool> _pttController =
      StreamController<bool>.broadcast();
  final StreamController<String> _nsdPeersController =
      StreamController<String>.broadcast();
  final StreamController<String> _unifiedPushEndpointController =
      StreamController<String>.broadcast();
  final StreamController<void> _wakeSyncController =
      StreamController<void>.broadcast();
  final StreamController<
    ({bool powerSave, bool? charging, String thermalState})
  >
  _powerStateController = StreamController.broadcast();
  Process? _linuxCallRecProcess;
  Process? _linuxCallPlayProcess;
  StreamSubscription<List<int>>? _linuxCallRecSub;
  int _linuxCallAudioGen = 0;
  String? _bufferedDeepLink;
  bool _incomingHandlerBound = false;

  Stream<String> get droppedFiles => _droppedFilesController.stream;
  Stream<String> get deepLinks => _deepLinksController.stream;
  Stream<({String callId, String frameB64})> get capturedCallAudio =>
      _capturedCallAudioController.stream;
  Stream<bool> get pttState => _pttController.stream;
  Stream<String> get nsdPeers => _nsdPeersController.stream;
  Stream<String> get unifiedPushEndpoints =>
      _unifiedPushEndpointController.stream;
  Stream<void> get wakeSyncRequests => _wakeSyncController.stream;
  Stream<({bool powerSave, bool? charging, String thermalState})>
  get powerStateChanges => _powerStateController.stream;

  @visibleForTesting
  void emitPowerStateChanged({
    required bool powerSave,
    bool? charging,
    String thermalState = 'nominal',
  }) {
    if (_powerStateController.isClosed) return;
    _powerStateController.add((
      powerSave: powerSave,
      charging: charging,
      thermalState: thermalState,
    ));
  }

  @visibleForTesting
  void emitDroppedFile(String path) {
    final clean = path.trim();
    if (clean.isEmpty || _droppedFilesController.isClosed) return;
    _droppedFilesController.add(clean);
  }

  @visibleForTesting
  void emitDeepLink(String uri) {
    final clean = uri.trim();
    if (clean.isEmpty || _deepLinksController.isClosed) return;
    if (_deepLinksController.hasListener) {
      _deepLinksController.add(clean);
    } else {
      _bufferedDeepLink = clean;
    }
  }

  void bindIncomingHostEvents() {
    if (_incomingHandlerBound || !_hasNativeMediaChannel) return;
    _incomingHandlerBound = true;
    _media.setMethodCallHandler((call) async {
      if (call.method == 'fileDropped') {
        final args = call.arguments;
        final path = args is Map ? args['path']?.toString().trim() : null;
        if (path != null &&
            path.isNotEmpty &&
            !_droppedFilesController.isClosed) {
          _droppedFilesController.add(path);
        }
      } else if (call.method == 'deepLinkReceived') {
        final args = call.arguments;
        final uri = args is Map ? args['uri']?.toString().trim() : null;
        if (uri != null && uri.isNotEmpty && !_deepLinksController.isClosed) {
          if (_deepLinksController.hasListener) {
            _deepLinksController.add(uri);
          } else {
            _bufferedDeepLink = uri;
          }
        }
      } else if (call.method == 'callAudioCaptured') {
        final args = call.arguments;
        if (args is Map && !_capturedCallAudioController.isClosed) {
          final cid = args['call_id']?.toString() ?? '';
          final b64 = args['frame_b64']?.toString() ?? '';
          if (cid.isNotEmpty && b64.isNotEmpty) {
            _capturedCallAudioController.add((callId: cid, frameB64: b64));
          }
        }
      } else if (call.method == 'pttPressed') {
        if (!_pttController.isClosed) _pttController.add(true);
      } else if (call.method == 'pttReleased') {
        if (!_pttController.isClosed) _pttController.add(false);
      } else if (call.method == 'nsdPeerDiscovered') {
        final args = call.arguments;
        final addr = args is Map ? args['addr']?.toString().trim() : null;
        if (addr != null && addr.isNotEmpty && !_nsdPeersController.isClosed) {
          _nsdPeersController.add(addr);
        }
      } else if (call.method == 'unifiedPushEndpointChanged') {
        final args = call.arguments;
        final ep = args is Map
            ? (args['endpoint']?.toString().trim() ?? '')
            : '';
        if (!_unifiedPushEndpointController.isClosed) {
          _unifiedPushEndpointController.add(ep);
        }
      } else if (call.method == 'wakeSyncRequested') {
        if (!_wakeSyncController.isClosed) {
          _wakeSyncController.add(null);
        }
      } else if (call.method == 'powerStateChanged') {
        final args = call.arguments;
        if (args is Map && !_powerStateController.isClosed) {
          final powerSave = args['power_save'] == true;
          final rawCharging = args['charging'];
          final charging = rawCharging is bool ? rawCharging : null;
          final thermal = (args['thermal_state'] ?? 'nominal')
              .toString()
              .trim()
              .toLowerCase();
          _powerStateController.add((
            powerSave: powerSave,
            charging: charging,
            thermalState: thermal.isEmpty ? 'nominal' : thermal,
          ));
        }
      }
      return null;
    });
  }

  Future<String?> getInitialDeepLink() async {
    final buffered = _bufferedDeepLink;
    if (buffered != null) {
      _bufferedDeepLink = null;
      return buffered;
    }
    if (!_hasNativeMediaChannel) return null;
    try {
      final raw = await _media.invokeMethod<String>('getInitialDeepLink');
      return (raw != null && raw.trim().isNotEmpty) ? raw.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> requestPermissions(String scope) async {
    if (!_hasMobileHostPlugin) return true;
    try {
      final ok = await _media.invokeMethod<bool>('requestPermissions', {
        'scope': scope,
      });
      return ok ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setAudioRoute(String route) async {
    if (!_hasNativeMediaChannel) return;
    try {
      await _media.invokeMethod<bool>('setAudioRoute', {'route': route});
    } catch (_) {}
  }

  Future<void> setPlaybackSpeed(double speed) async {
    if (!_hasNativeMediaChannel) return;
    try {
      await _media.invokeMethod<bool>('setPlaybackSpeed', {'speed': speed});
    } catch (_) {}
  }

  Future<void> seekAudio(int positionMs) async {
    if (!_hasNativeMediaChannel) return;
    try {
      await _media.invokeMethod<bool>('seekAudio', {'position_ms': positionMs});
    } catch (_) {}
  }

  Future<String> getNetworkTransport() async {
    if (!_hasMobileHostPlugin) return 'unknown';
    try {
      final raw = await _media.invokeMethod<String>('getNetworkTransport');
      return (raw ?? 'unknown').trim().toLowerCase();
    } catch (_) {
      return 'unknown';
    }
  }

  Future<String?> getOrCreateVaultKek() async {
    if (!_hasNativeMediaChannel) return null;
    try {
      final raw = await _media.invokeMethod<String>('getOrCreateVaultKek');
      return (raw != null && raw.trim().isNotEmpty) ? raw.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> compressImageIfNeeded(
    String path, {
    int maxDim = 1600,
    int quality = 82,
  }) async {
    if (!_hasNativeMediaChannel) return null;
    try {
      final out = await _media.invokeMethod<String>('compressImage', {
        'path': path,
        'max_dim': maxDim,
        'quality': quality,
      });
      return (out != null && out.trim().isNotEmpty) ? out.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Future<String?> makeImageThumbnail(String path) async {
    if (!_hasNativeMediaChannel) return null;
    try {
      final b64 = await _media.invokeMethod<String>('makeImageThumbnail', {
        'path': path,
      });
      return (b64 != null && b64.trim().isNotEmpty) ? b64.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Future<int?> batteryPercent() async {
    if (!_hasMobileHostPlugin) return null;
    try {
      final value = await _media.invokeMethod<int>('batteryPercent');
      return value != null && value >= 0 && value <= 100 ? value : null;
    } on Exception {
      return null;
    }
  }

  Future<bool> isPowerSaveMode() async {
    if (!_hasMobileHostPlugin) return false;
    try {
      return (await _media.invokeMethod<bool>('isPowerSaveMode')) ?? false;
    } on Exception {
      return false;
    }
  }

  Future<bool?> isCharging() async {
    if (!_hasMobileHostPlugin) return null;
    try {
      return await _media.invokeMethod<bool>('isCharging');
    } on Exception {
      return null;
    }
  }

  Future<String> getThermalState() async {
    if (!_hasMobileHostPlugin) return 'nominal';
    try {
      final raw = await _media.invokeMethod<String>('getThermalState');
      final clean = (raw ?? 'nominal').trim().toLowerCase();
      return clean.isEmpty ? 'nominal' : clean;
    } on Exception {
      return 'nominal';
    }
  }

  Future<Map<String, dynamic>?> getEnergyMetricsSummary() async {
    if (!_hasMobileHostPlugin) return null;
    try {
      return await _media.invokeMapMethod<String, dynamic>(
        'getEnergyMetricsSummary',
      );
    } on Exception {
      return null;
    }
  }

  Future<({double lat, double lon, double? accuracyM, int? ageSeconds})?>
  getOfflineLocation() async {
    if (!_hasMobileHostPlugin) return null;
    try {
      final granted = await requestPermissions('location');
      if (!granted) return null;
      final res = await _media.invokeMethod<dynamic>('getOfflineLocation');
      if (res is Map) {
        final lat = (res['lat'] as num?)?.toDouble();
        final lon = (res['lon'] as num?)?.toDouble();
        final acc = (res['accuracy_m'] as num?)?.toDouble();
        if (lat != null &&
            lon != null &&
            lat.isFinite &&
            lon.isFinite &&
            lat >= -90 &&
            lat <= 90 &&
            lon >= -180 &&
            lon <= 180) {
          return (
            lat: lat,
            lon: lon,
            accuracyM: acc,
            ageSeconds: (res['age_s'] as num?)?.toInt(),
          );
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> setWalkieTalkiePtt(bool enabled) async {
    if (!_hasMobileHostPlugin) return;
    try {
      await _media.invokeMethod<bool>('setWalkieTalkiePtt', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  Future<void> startNsdDiscovery({int? port}) async {
    if (!_hasMobileHostPlugin) return;
    try {
      await _media.invokeMethod<bool>(
        'startNsdDiscovery',
        port != null && port > 0 && port <= 65535 ? {'port': port} : null,
      );
    } catch (_) {}
  }

  Future<void> stopNsdDiscovery() async {
    if (!_hasMobileHostPlugin) return;
    try {
      await _media.invokeMethod<bool>('stopNsdDiscovery');
    } catch (_) {}
  }

  Future<String?> exportFileToDownloads(String path, String fileName) async {
    if (!_hasNativeMediaChannel) return null;
    try {
      final out = await _media.invokeMethod<String>('exportFileToDownloads', {
        'path': path,
        'file_name': fileName,
      });
      return (out != null && out.trim().isNotEmpty) ? out.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> startCallAudioStream(String callId) async {
    if (_hasMobileHostPlugin) {
      try {
        final ok = await _media.invokeMethod<bool>('startCallAudioStream', {
          'call_id': callId,
        });
        return ok ?? false;
      } catch (_) {
        return false;
      }
    }
    if (!kIsWeb && Platform.isLinux) {
      await stopCallAudioStream();
      final gen = ++_linuxCallAudioGen;
      try {
        final rec = await Process.start('arecord', const [
          '-q',
          '-f',
          'S16_LE',
          '-r',
          '16000',
          '-c',
          '1',
          '-t',
          'raw',
        ]);
        if (gen != _linuxCallAudioGen) {
          rec.kill();
          return false;
        }
        unawaited(rec.stderr.drain<void>().catchError((_) {}));
        _linuxCallRecProcess = rec;
        final pending = <int>[];
        _linuxCallRecSub = rec.stdout.listen((chunk) {
          pending.addAll(chunk);
          while (pending.length >= 640) {
            final frame = Uint8List.fromList(pending.sublist(0, 640));
            pending.removeRange(0, 640);
            if (!_capturedCallAudioController.isClosed) {
              _capturedCallAudioController.add((
                callId: callId,
                frameB64: base64Encode(frame),
              ));
            }
          }
        }, onError: (_) {});
        final play = await Process.start('aplay', const [
          '-q',
          '-f',
          'S16_LE',
          '-r',
          '16000',
          '-c',
          '1',
          '-t',
          'raw',
        ]);
        if (gen != _linuxCallAudioGen) {
          play.kill();
          rec.kill();
          return false;
        }
        unawaited(play.stdout.drain<void>().catchError((_) {}));
        unawaited(play.stderr.drain<void>().catchError((_) {}));
        unawaited(play.stdin.done.catchError((_) {}));
        _linuxCallPlayProcess = play;
        return true;
      } catch (_) {
        await stopCallAudioStream();
        return false;
      }
    }
    return false;
  }

  Future<void> stopCallAudioStream() async {
    _linuxCallAudioGen++;
    if (_hasMobileHostPlugin) {
      try {
        await _media.invokeMethod<bool>('stopCallAudioStream');
      } catch (_) {}
      return;
    }
    await _linuxCallRecSub?.cancel();
    _linuxCallRecSub = null;
    _linuxCallRecProcess?.kill();
    _linuxCallRecProcess = null;
    final play = _linuxCallPlayProcess;
    _linuxCallPlayProcess = null;
    if (play != null) {
      try {
        await play.stdin.close().catchError((_) {});
      } catch (_) {}
      play.kill();
    }
  }

  Future<void> playCallAudioFrame(String frameB64) async {
    if (frameB64.isEmpty) return;
    if (_hasMobileHostPlugin) {
      try {
        await _media.invokeMethod<bool>('playCallAudioFrame', {
          'frame_b64': frameB64,
        });
      } catch (_) {}
      return;
    }
    final proc = _linuxCallPlayProcess;
    if (proc != null) {
      try {
        proc.stdin.add(base64Decode(frameB64));
      } catch (_) {}
    }
  }

  Future<String?> getUnifiedPushEndpoint() async {
    if (!_hasMobileHostPlugin) return null;
    try {
      final ep = await _media.invokeMethod<String>('getUnifiedPushEndpoint');
      return (ep != null && ep.trim().isNotEmpty) ? ep.trim() : null;
    } catch (_) {
      return null;
    }
  }

  Future<List<Map<String, dynamic>>> listUnifiedPushDistributors() async {
    if (!_hasMobileHostPlugin) return const <Map<String, dynamic>>[];
    try {
      final raw = await _media.invokeListMethod<dynamic>(
        'listUnifiedPushDistributors',
      );
      if (raw == null) return const <Map<String, dynamic>>[];
      return raw
          .whereType<Map>()
          .map((m) => m.map((k, v) => MapEntry(k.toString(), v)))
          .toList(growable: false);
    } catch (_) {
      return const <Map<String, dynamic>>[];
    }
  }

  Future<bool> registerUnifiedPush({String? distributorPackage}) async {
    if (!_hasMobileHostPlugin) return false;
    try {
      return (await _media.invokeMethod<bool>('registerUnifiedPush', {
            if (distributorPackage != null &&
                distributorPackage.trim().isNotEmpty)
              'distributor_package': distributorPackage.trim(),
          })) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<String> _ensurePrivateLinuxTempDir() async {
    final cached = _privateLinuxTempDirPath;
    if (cached != null && await Directory(cached).exists()) {
      return cached;
    }
    final runtimeDir = Platform.environment['XDG_RUNTIME_DIR']?.trim();
    final homeDir = Platform.environment['HOME']?.trim();
    final base = (runtimeDir != null && runtimeDir.isNotEmpty)
        ? '$runtimeDir/relaychat-tmp'
        : (homeDir != null && homeDir.isNotEmpty)
        ? '$homeDir/.cache/relaychat-tmp'
        : '${Directory.systemTemp.path}/relaychat-tmp-$pid';
    final dir = Directory(base);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    try {
      await Process.run('chmod', ['0700', base]);
    } catch (_) {}
    _privateLinuxTempDirPath = base;
    return base;
  }

  String _randomTempFilename(String prefix, String ext) {
    final rng = Random.secure();
    final hex = List<String>.generate(
      12,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return '${prefix}_$hex.$ext';
  }

  Future<void> _secureScrubLocalFile(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return;
    try {
      final type = await FileSystemEntity.type(trimmed, followLinks: false);
      if (type != FileSystemEntityType.file) return;
      final f = File(trimmed);
      final len = await f.length();
      if (len > 0 && len <= 20 * 1024 * 1024) {
        final raf = await f.open(mode: FileMode.writeOnlyAppend);
        try {
          await raf.setPosition(0);
          final zeros = Uint8List(min(len, 65536));
          var remaining = len;
          while (remaining > 0) {
            final n = remaining < zeros.length ? remaining : zeros.length;
            await raf.writeFrom(zeros, 0, n);
            remaining -= n;
          }
          await raf.flush();
        } finally {
          await raf.close();
        }
      }
      await f.delete();
    } catch (_) {}
  }

  Future<void> scrubTempFile(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return;
    if (_hasMobileHostPlugin) {
      try {
        await _media.invokeMethod<void>('scrubTempFile', {'path': trimmed});
        return;
      } catch (_) {}
    }
    final privDir = _privateLinuxTempDirPath;
    if ((privDir != null && trimmed.startsWith('$privDir/')) ||
        trimmed.contains('relaychat_pick_') ||
        trimmed.contains('relaychat_paste_') ||
        trimmed.contains('relaychat_play_') ||
        trimmed.contains('relaychat_rec_')) {
      await _secureScrubLocalFile(trimmed);
    }
  }

  /// Zero-overwrites and deletes every staged picked/temp file across the host
  /// sandbox (called on Account Wipe and Duress Wipe, Round-3 #8).
  Future<void> scrubAllPickedTempFiles() async {
    if (_hasMobileHostPlugin) {
      try {
        await _media.invokeMethod<void>('scrubAllPickedTempFiles');
      } catch (_) {}
    }
    final privDir = _privateLinuxTempDirPath;
    if (privDir != null) {
      try {
        final dir = Directory(privDir);
        if (await dir.exists()) {
          await for (final entity in dir.list(followLinks: false)) {
            if (entity is File) {
              await _secureScrubLocalFile(entity.path);
            }
          }
        }
      } catch (_) {}
    }
  }

  Future<Map<String, dynamic>> getDeviceSecurityPosture() async {
    if (!_hasMobileHostPlugin) {
      return const <String, dynamic>{
        'rooted': false,
        'debugger_attached': false,
        'hooking_detected': false,
        'compromised': false,
      };
    }
    try {
      final raw = await _media.invokeMapMethod<String, dynamic>(
        'getDeviceSecurityPosture',
      );
      if (raw != null) return raw;
    } catch (_) {}
    return const <String, dynamic>{
      'rooted': false,
      'debugger_attached': false,
      'hooking_detected': false,
      'compromised': false,
    };
  }

  Future<void> playAudioBytes(Uint8List bytes) async {
    if (bytes.isEmpty) return;
    if (_hasMobileHostPlugin) {
      try {
        await _media.invokeMethod<void>('playAudioBytes', {
          'audio_b64': base64Encode(bytes),
        });
        return;
      } on MissingPluginException {
        // Desktop fallback below.
      } on PlatformException {
        return;
      }
    }
    if (!kIsWeb &&
        !Platform.environment.containsKey('FLUTTER_TEST') &&
        Platform.isLinux) {
      _cleanupLinuxAudioTemp();
      final dir = await _ensurePrivateLinuxTempDir();
      final tmpPath = '$dir/${_randomTempFilename('relaychat_play', 'wav')}';
      final tmp = File(tmpPath);
      try {
        await tmp.writeAsBytes(bytes, flush: true);
        try {
          await Process.run('chmod', ['0600', tmpPath]);
        } catch (_) {}
        _linuxAudioTempPath = tmpPath;
        await playAudioFile(tmpPath);
        if (_linuxAudioProcess == null) {
          _cleanupLinuxAudioTemp();
        }
      } catch (_) {
        _cleanupLinuxAudioTemp();
      }
    }
  }

  Future<bool> isIgnoringBatteryOptimizations() async {
    if (!_hasMobileHostPlugin) return true;
    try {
      return (await _media.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          )) ??
          true;
    } catch (_) {
      return true;
    }
  }

  Future<void> requestIgnoreBatteryOptimizations() async {
    if (!_hasMobileHostPlugin) return;
    try {
      await _media.invokeMethod<bool>('requestIgnoreBatteryOptimizations');
    } catch (_) {}
  }

  void dispose() {
    cancelClipboardTimer();
    _linuxAudioProcess?.kill();
    _linuxAudioProcess = null;
    _cleanupLinuxAudioTemp();
    _linuxRecordProcess?.kill();
    _linuxRecordProcess = null;
    _cleanupLinuxRecordTemp();
    if (_incomingHandlerBound) {
      _media.setMethodCallHandler(null);
      _incomingHandlerBound = false;
    }
    if (!_droppedFilesController.isClosed) {
      unawaited(_droppedFilesController.close());
    }
    if (!_deepLinksController.isClosed) {
      unawaited(_deepLinksController.close());
    }
    if (!_capturedCallAudioController.isClosed) {
      unawaited(_capturedCallAudioController.close());
    }
    if (!_pttController.isClosed) {
      unawaited(_pttController.close());
    }
    if (!_nsdPeersController.isClosed) {
      unawaited(_nsdPeersController.close());
    }
    if (!_unifiedPushEndpointController.isClosed) {
      unawaited(_unifiedPushEndpointController.close());
    }
    if (!_wakeSyncController.isClosed) {
      unawaited(_wakeSyncController.close());
    }
    if (!_powerStateController.isClosed) {
      unawaited(_powerStateController.close());
    }
    unawaited(_linuxCallRecSub?.cancel() ?? Future<void>.value());
    _linuxCallRecProcess?.kill();
    _linuxCallPlayProcess?.kill();
  }

  void _cleanupLinuxAudioTemp() {
    final p = _linuxAudioTempPath;
    _linuxAudioTempPath = null;
    if (p != null) {
      unawaited(_secureScrubLocalFile(p));
    }
  }

  void _cleanupLinuxRecordTemp() {
    final p = _linuxRecordTempPath;
    _linuxRecordTempPath = null;
    if (p != null) {
      unawaited(_secureScrubLocalFile(p));
    }
  }

  bool get _hasMobileHostPlugin =>
      _mobileHostOverride ??
      (!kIsWeb &&
          !Platform.environment.containsKey('FLUTTER_TEST') &&
          (Platform.isAndroid || Platform.isIOS));

  bool get _hasNativeMediaChannel =>
      _hasMobileHostPlugin ||
      (!kIsWeb &&
          !Platform.environment.containsKey('FLUTTER_TEST') &&
          Platform.isLinux);

  Future<String?> getVaultDirectory() async {
    if (!_hasNativeMediaChannel) return null;
    try {
      final path = await _media.invokeMethod<String>('getVaultDir');
      if (path != null && path.trim().isNotEmpty) {
        return path.trim();
      }
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
    return null;
  }

  Future<void> copySensitiveToClipboard(
    String secret, {
    Duration clearAfter = const Duration(seconds: 45),
  }) async {
    if (secret.isEmpty) return;
    final seq = ++_clipboardSeq;
    _clipboardClearTimer?.cancel();
    _clipboardClearTimer = null;
    var usedNativeSensitive = false;
    if (_hasMobileHostPlugin) {
      try {
        usedNativeSensitive =
            (await _media.invokeMethod<bool>('copySensitiveClipboard', {
              'text': secret,
              'clear_after_ms': clearAfter.inMilliseconds,
            })) ??
            false;
      } catch (_) {}
    }
    if (!usedNativeSensitive) {
      await Clipboard.setData(ClipboardData(text: secret));
    }
    if (seq != _clipboardSeq) return;
    _clipboardClearTimer = Timer(clearAfter, () async {
      try {
        if (usedNativeSensitive) {
          await _media.invokeMethod<void>('clearClipboard', {
            'expected_text': secret,
          });
          return;
        }
        final current = await Clipboard.getData(Clipboard.kTextPlain);
        if (current?.text == secret) {
          await Clipboard.setData(const ClipboardData(text: ''));
        }
      } catch (_) {}
    });
  }

  void cancelClipboardTimer() {
    _clipboardSeq++;
    _clipboardClearTimer?.cancel();
    _clipboardClearTimer = null;
  }

  StreamSubscription<dynamic>? listenSystemCallActions(
    void Function(Map<String, dynamic> event) onAction,
  ) {
    if (!_hasMobileHostPlugin) return null;
    try {
      return _callkitEvents.receiveBroadcastStream().listen((dynamic raw) {
        if (raw is Map) {
          onAction(raw.map((key, value) => MapEntry(key.toString(), value)));
        }
      }, onError: (Object _) {});
    } on MissingPluginException {
      return null;
    }
  }

  Future<String?> scanQrCode() async {
    if (!_hasMobileHostPlugin) return null;
    try {
      return await _scanner.invokeMethod<String>('scanQrCode');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<String?> pickAttachmentFile() async {
    if (_hasNativeMediaChannel) {
      try {
        final picked = await _media.invokeMethod<String>('pickFile');
        return (picked != null && picked.isNotEmpty) ? picked : null;
      } on MissingPluginException {
        // Fall back below.
      } on PlatformException {
        return null;
      }
    }
    if (!kIsWeb &&
        !Platform.environment.containsKey('FLUTTER_TEST') &&
        Platform.isLinux) {
      try {
        final res = await Process.run('zenity', ['--file-selection']);
        if (res.exitCode == 0) {
          final out = res.stdout.toString().trim();
          if (out.isNotEmpty &&
              await FileSystemEntity.type(out, followLinks: false) ==
                  FileSystemEntityType.file) {
            return out;
          }
        }
      } catch (_) {}
    }
    return null;
  }

  /// Captures 16kHz 16-bit mono PCM audio via mobile host recorder, Linux ALSA
  /// `arecord`, or deterministic synthetic tone fallback when headless.
  Future<({String pcmBase64, int durationMs})> captureVoiceNotePcm({
    int durationMs = 1800,
  }) async {
    final safeDurationMs = durationMs.clamp(100, 300000);
    if (_hasMobileHostPlugin) {
      try {
        final res = await _media.invokeMapMethod<String, dynamic>(
          'recordVoicePcm',
          {'duration_ms': safeDurationMs, 'sample_rate_hz': 16000},
        );
        final b64 = res?['pcm_base64'] as String?;
        if (b64 != null && b64.isNotEmpty) {
          return (
            pcmBase64: b64,
            durationMs:
                ((res?['duration_ms'] as num?)?.toInt() ?? safeDurationMs)
                    .clamp(100, 300000),
          );
        }
      } on MissingPluginException {
        // Headless / desktop fallback below.
      } on PlatformException {
        // Fallback below.
      }
    }

    // Generate clean 16kHz 16-bit little-endian harmonic voice envelope so
    // desktop/CI environments without physical microphones can still record
    // and test real encrypted WAV voice notes end-to-end.
    const sampleRate = 16000;
    final sampleCount = max(1, (sampleRate * safeDurationMs) ~/ 1000);
    final bytes = ByteData(sampleCount * 2);
    for (var i = 0; i < sampleCount; i++) {
      final t = i / sampleRate;
      final env = sin(pi * (i / sampleCount));
      final wave =
          sin(2 * pi * 440.0 * t) * 0.6 + sin(2 * pi * 660.0 * t) * 0.3;
      final sample = (wave * env * 14000).round().clamp(-32768, 32767);
      bytes.setInt16(i * 2, sample, Endian.little);
    }
    return (
      pcmBase64: base64Encode(bytes.buffer.asUint8List()),
      durationMs: safeDurationMs,
    );
  }

  Future<void> playAudioFile(String filePath) async {
    final trimmed = filePath.trim();
    if (trimmed.isEmpty || trimmed.startsWith('-')) return;
    if (_hasMobileHostPlugin) {
      try {
        await _media.invokeMethod<void>('playAudio', {'path': trimmed});
        return;
      } on MissingPluginException {
        // Desktop fallback below.
      } on PlatformException {
        return;
      }
    }
    if (!kIsWeb &&
        !Platform.environment.containsKey('FLUTTER_TEST') &&
        Platform.isLinux &&
        await FileSystemEntity.type(trimmed, followLinks: false) ==
            FileSystemEntityType.file) {
      _linuxAudioProcess?.kill();
      _linuxAudioProcess = null;
      for (final player in const ['paplay', 'aplay']) {
        try {
          final proc = await Process.start(player, ['--', trimmed]);
          _linuxAudioProcess = proc;
          unawaited(
            proc.exitCode.then((_) {
              if (identical(_linuxAudioProcess, proc)) {
                _linuxAudioProcess = null;
                if (_linuxAudioTempPath == trimmed) {
                  _cleanupLinuxAudioTemp();
                }
              }
            }),
          );
          return;
        } on ProcessException {
          continue;
        } catch (_) {
          continue;
        }
      }
    }
  }

  Future<void> stopAudioPlayback() async {
    _linuxAudioProcess?.kill();
    _linuxAudioProcess = null;
    _cleanupLinuxAudioTemp();
    if (!_hasNativeMediaChannel) return;
    try {
      await _media.invokeMethod<void>('stopAudio');
    } on MissingPluginException {
      // Ignore on non-mobile targets.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  /// Starts an interactive hold-to-talk 16 kHz mono PCM recording session.
  /// Returns `true` when real microphone capture started (Android AudioRecord
  /// or Linux `arecord`), or `false` when falling back to synthetic test audio.
  Future<bool> startInteractiveVoiceRecording({
    int sampleRateHz = 16000,
  }) async {
    if (_hasMobileHostPlugin) {
      try {
        final ok = await _media.invokeMethod<bool>('startVoiceRecording', {
          'sample_rate_hz': sampleRateHz,
        });
        if (ok == true) return true;
      } on MissingPluginException {
        // Fall through.
      } on PlatformException {
        // Fall through.
      }
    }
    if (!kIsWeb &&
        !Platform.environment.containsKey('FLUTTER_TEST') &&
        Platform.isLinux) {
      try {
        _linuxRecordProcess?.kill();
        _cleanupLinuxRecordTemp();
        final dir = await _ensurePrivateLinuxTempDir();
        final tmpPath = '$dir/${_randomTempFilename('relaychat_rec', 'pcm')}';
        final proc = await Process.start('arecord', [
          '-q',
          '-f',
          'S16_LE',
          '-r',
          '$sampleRateHz',
          '-c',
          '1',
          '-t',
          'raw',
          tmpPath,
        ]);
        _linuxRecordProcess = proc;
        _linuxRecordTempPath = tmpPath;
        _linuxRecordStartTime = DateTime.now();
        return true;
      } catch (_) {
        _linuxRecordProcess = null;
        _cleanupLinuxRecordTemp();
      }
    }
    _linuxRecordStartTime = DateTime.now();
    return false;
  }

  Future<double> pollVoiceRecordingLevel() async {
    if (_hasMobileHostPlugin) {
      try {
        final level = await _media.invokeMethod<double>(
          'getVoiceRecordingLevel',
        );
        if (level != null) return level.clamp(0.0, 1.0);
      } catch (_) {}
    }
    return 0.25 + (Random().nextDouble() * 0.55);
  }

  Future<({String pcmBase64, int durationMs})?> stopInteractiveVoiceRecording({
    bool cancel = false,
  }) async {
    final elapsedMs = _linuxRecordStartTime == null
        ? 1500
        : DateTime.now()
              .difference(_linuxRecordStartTime!)
              .inMilliseconds
              .clamp(400, 60000);
    _linuxRecordStartTime = null;

    if (_hasMobileHostPlugin) {
      try {
        final res = await _media.invokeMapMethod<String, dynamic>(
          cancel ? 'cancelVoiceRecording' : 'stopVoiceRecording',
        );
        if (cancel) return null;
        final b64 = res?['pcm_base64'] as String?;
        if (b64 != null && b64.isNotEmpty) {
          return (
            pcmBase64: b64,
            durationMs: ((res?['duration_ms'] as num?)?.toInt() ?? elapsedMs)
                .clamp(300, 60000),
          );
        }
      } catch (_) {
        if (cancel) return null;
      }
    }

    if (_linuxRecordProcess != null) {
      final proc = _linuxRecordProcess!;
      final tmpPath = _linuxRecordTempPath;
      _linuxRecordProcess = null;
      proc.kill(ProcessSignal.sigterm);
      await proc.exitCode
          .timeout(const Duration(milliseconds: 400), onTimeout: () => 0)
          .catchError((Object _) => 0);
      if (cancel) {
        _cleanupLinuxRecordTemp();
        return null;
      }
      if (tmpPath != null) {
        try {
          final f = File(tmpPath);
          if (await f.exists() && await f.length() > 640) {
            final bytes = await f.readAsBytes();
            _cleanupLinuxRecordTemp();
            return (pcmBase64: base64Encode(bytes), durationMs: elapsedMs);
          }
        } catch (_) {}
        _cleanupLinuxRecordTemp();
      }
    }

    if (cancel) return null;
    return captureVoiceNotePcm(durationMs: elapsedMs);
  }

  /// Extracts a PNG image from the Linux desktop clipboard (`Ctrl+V` screenshot
  /// paste) into a temporary file, returning `null` if no image is present.
  Future<String?> pasteClipboardImageFile() async {
    if (kIsWeb ||
        Platform.environment.containsKey('FLUTTER_TEST') ||
        !Platform.isLinux) {
      return null;
    }
    final dir = await _ensurePrivateLinuxTempDir();
    final tmpPath = '$dir/${_randomTempFilename('relaychat_paste', 'png')}';
    for (final (cmd, args) in const <(String, List<String>)>[
      ('wl-paste', ['--type', 'image/png']),
      ('xclip', ['-selection', 'clipboard', '-t', 'image/png', '-o']),
    ]) {
      try {
        final res = await Process.run(cmd, args, stdoutEncoding: null);
        if (res.exitCode == 0 && res.stdout is List<int>) {
          final bytes = res.stdout as List<int>;
          if (bytes.length > 64 && bytes.length <= 20 * 1024 * 1024) {
            final f = File(tmpPath);
            await f.writeAsBytes(bytes, flush: true);
            try {
              await Process.run('chmod', ['0600', tmpPath]);
            } catch (_) {}
            return f.path;
          }
        }
      } catch (_) {}
    }
    return null;
  }

  Future<void> showMessageNotification({
    required String title,
    required String body,
    String? conversationId,
  }) async {
    if (!_hasNativeMediaChannel) return;
    try {
      await _media.invokeMethod<bool>('showMessageNotification', {
        'title': title,
        'body': body,
        if (conversationId != null && conversationId.isNotEmpty)
          'conversation_id': conversationId,
      });
    } catch (_) {}
  }

  Future<void> setUnreadBadge(int count) async {
    if (!_hasNativeMediaChannel) return;
    try {
      await _media.invokeMethod<bool>('setUnreadBadge', {'count': count});
    } catch (_) {}
  }

  Future<bool> saveBiometricPin({
    required String accountId,
    required String pin,
  }) async {
    if (!_hasNativeMediaChannel || accountId.isEmpty || pin.isEmpty) {
      return false;
    }
    try {
      final ok = await _biometrics.invokeMethod<bool>('savePin', {
        'account_id': accountId,
        'pin': pin,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<String?> authenticateBiometricPin({required String accountId}) async {
    if (!_hasNativeMediaChannel) return null;
    try {
      return await _biometrics.invokeMethod<String>('unlockPin', {
        'account_id': accountId,
      });
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<bool> clearBiometricPin({required String accountId}) async {
    if (!_hasNativeMediaChannel || accountId.isEmpty) return false;
    try {
      final ok = await _biometrics.invokeMethod<bool>('clearPin', {
        'account_id': accountId,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Purges ALL saved biometric PIN entries and deletes the hardware biometric
  /// keypair across Android Keystore & iOS Keychain on Duress wipe (Alert #5).
  Future<bool> clearAllBiometricPins() async {
    if (!_hasNativeMediaChannel) return false;
    try {
      final ok = await _biometrics.invokeMethod<bool>('clearAllPins');
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<bool> setScreenPrivacy({required bool enabled}) async {
    if (!_hasMobileHostPlugin) return false;
    try {
      final ok = await _biometrics.invokeMethod<bool>('setScreenPrivacy', {
        'enabled': enabled,
      });
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Synchronizes the native Linux GTK window chrome (HeaderBar & native file
  /// picker) with RelayChat's active Light / Dark theme.
  Future<void> setNativeWindowDarkTheme({required bool dark}) async {
    if (kIsWeb ||
        Platform.environment.containsKey('FLUTTER_TEST') ||
        !Platform.isLinux) {
      return;
    }
    try {
      await _media.invokeMethod<bool>('setWindowTheme', {'dark': dark});
    } on MissingPluginException {
      // Ignore on hosts without the Linux window theme channel.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  /// Issue #15: Configures desktop minimize-to-tray persistence on window close.
  Future<void> setMinimizeToTray({required bool enabled}) async {
    if (kIsWeb ||
        Platform.environment.containsKey('FLUTTER_TEST') ||
        !Platform.isLinux) {
      return;
    }
    try {
      await _media.invokeMethod<bool>('setMinimizeToTray', {
        'enabled': enabled,
      });
    } on MissingPluginException {
      // Ignore on hosts without tray bridge.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  Future<void> updateTrayStatus({
    required int unread,
    required bool locked,
  }) async {
    if (kIsWeb ||
        Platform.environment.containsKey('FLUTTER_TEST') ||
        !Platform.isLinux) {
      return;
    }
    try {
      await _media.invokeMethod<bool>('updateTrayStatus', {
        'unread': unread,
        'locked': locked,
      });
    } on MissingPluginException {
      // Ignore on hosts without tray bridge.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  /// Issue #18 + SenseVoice: 100% local offline voice-to-text transcription
  /// powered by **SenseVoice Small (INT8 ONNX via `sherpa-onnx`)** or
  /// **Cohere Transcribe 2.0 Nano (Q5_K GGUF via `crispasr`)** on desktop and
  /// strict on-device speech recognition fallback on iOS/Android.
  Future<OfflineTranscriptResult> transcribeAudioOffline(
    String wavPath, {
    String? locale,
    String? modelId,
    CohereTranscribeNanoService? cohereNano,
  }) async {
    final nano = cohereNano ?? CohereTranscribeNanoService();
    final nanoResult = await nano.transcribeWavFile(
      wavPath,
      locale: locale,
      modelId: modelId,
    );
    if (nanoResult.ok) return nanoResult;
    if (_hasMobileHostPlugin) {
      try {
        final raw = await _media.invokeMapMethod<String, dynamic>(
          'transcribeAudioOffline',
          {'path': wavPath, 'locale': ?locale},
        );
        if (raw != null && raw['ok'] == true) {
          final text = (raw['text'] ?? '').toString().trim();
          if (text.isNotEmpty) {
            return OfflineTranscriptResult(
              ok: true,
              text: text,
              backend: 'os-on-device-stt',
            );
          }
        }
      } on MissingPluginException {
        // Fall through to Cohere Nano status reason below.
      } on PlatformException {
        // Fall through to Cohere Nano status reason below.
      }
    }
    return nanoResult;
  }

  Future<void> syncIncomingCallSystemUi(
    IncomingCallInvitation? invite, {
    String? dismissedCallId,
  }) async {
    if (!_hasMobileHostPlugin) return;
    try {
      if (dismissedCallId != null &&
          dismissedCallId.isNotEmpty &&
          dismissedCallId != invite?.callId) {
        await _callkit.invokeMethod<void>('dismissIncomingCall', {
          'call_id': dismissedCallId,
        });
      }
      if (invite == null) {
        if (dismissedCallId == null || dismissedCallId.isEmpty) {
          await _callkit.invokeMethod<void>('dismissIncomingCall');
        }
      } else {
        await _callkit.invokeMethod<void>('reportIncomingCall', {
          'call_id': invite.callId,
          'conversation_id': invite.conversationId,
          'caller_pubkey': invite.callerPubkey,
          'video': invite.video,
        });
      }
    } on MissingPluginException {
      // Host platform without CallKit / ConnectionService plugin.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }
}

/// Flutter [ChangeNotifier] binding [RelayChatController] to declarative Material 3 widgets.
/// Immutable value-equality slice representing only the state that affects the
/// top-level adaptive shell (navigation rail/bar, lock/onboarding routing,
/// unread/quarantine badges, incoming-call banner, and error bar).
///
/// Using structural equality guarantees that high-frequency events (active chat
/// messages, upload/download progress ticks, LiveKit video state, SFrame audio
/// frames) never rebuild `MaterialApp` or the surrounding shell chrome.
@immutable
class RelayChatShellSlice {
  const RelayChatShellSlice({
    required this.accountId,
    required this.accountName,
    required this.accountLocked,
    required this.accountHasPin,
    required this.totalUnreadCount,
    required this.quarantinedCount,
    required this.meshEnabled,
    required this.relayConnected,
    required this.incomingCallId,
    required this.incomingCallVideo,
    required this.incomingCallCaller,
    required this.errorMessage,
    required this.localePreference,
    required this.avatarPath,
    required this.hasSelectedConversation,
    required this.isAccountBusy,
    required this.isSyncing,
  });

  final String? accountId;
  final String? accountName;
  final bool accountLocked;
  final bool accountHasPin;
  final int totalUnreadCount;
  final int quarantinedCount;
  final bool meshEnabled;
  final bool relayConnected;
  final String? incomingCallId;
  final bool incomingCallVideo;
  final String? incomingCallCaller;
  final String? errorMessage;
  final String localePreference;
  final String? avatarPath;
  final bool hasSelectedConversation;
  final bool isAccountBusy;
  final bool isSyncing;

  @override
  bool operator ==(Object other) =>
      other is RelayChatShellSlice &&
      other.accountId == accountId &&
      other.accountName == accountName &&
      other.accountLocked == accountLocked &&
      other.accountHasPin == accountHasPin &&
      other.totalUnreadCount == totalUnreadCount &&
      other.quarantinedCount == quarantinedCount &&
      other.meshEnabled == meshEnabled &&
      other.relayConnected == relayConnected &&
      other.incomingCallId == incomingCallId &&
      other.incomingCallVideo == incomingCallVideo &&
      other.incomingCallCaller == incomingCallCaller &&
      other.errorMessage == errorMessage &&
      other.localePreference == localePreference &&
      other.avatarPath == avatarPath &&
      other.hasSelectedConversation == hasSelectedConversation &&
      other.isAccountBusy == isAccountBusy &&
      other.isSyncing == isSyncing;

  @override
  int get hashCode => Object.hash(
    accountId,
    accountName,
    accountLocked,
    accountHasPin,
    totalUnreadCount,
    quarantinedCount,
    meshEnabled,
    relayConnected,
    incomingCallId,
    incomingCallVideo,
    incomingCallCaller,
    errorMessage,
    localePreference,
    avatarPath,
    hasSelectedConversation,
    isAccountBusy,
    isSyncing,
  );
}

/// Per-attachment voice transcription status tracked by [RelayChatStore] so
/// progress survives conversation navigation and queued taps run smoothly.
enum VoiceTranscriptionState { idle, queued, transcribing }

class _VoiceTranscriptionJob {
  _VoiceTranscriptionJob(this.attachment, this.completer);

  final AttachmentSummary attachment;
  final Completer<OfflineTranscriptResult> completer;
}

class RelayChatStore extends ChangeNotifier {
  RelayChatStore(
    this.controller, {
    RelayMeshBleHostBridge? bleBridge,
    RelayChatMediaHostBridge? mediaBridge,
    RelayChatLiveKitBridge? livekitBridge,
    UiAssetCache? assetCache,
    CohereTranscribeNanoService? cohereNanoService,
  }) : bleBridge = bleBridge ?? RelayMeshBleHostBridge(controller),
       mediaBridge = mediaBridge ?? RelayChatMediaHostBridge(),
       livekitBridge = livekitBridge ?? RelayChatLiveKitBridge(),
       assetCache = assetCache ?? UiAssetCache.shared,
       cohereNanoService = cohereNanoService ?? CohereTranscribeNanoService() {
    _offlineAsrModel = this.cohereNanoService.activeModelId;
    if ((Platform.isAndroid || Platform.isIOS) &&
        this.cohereNanoService.modelsRootDir == null) {
      unawaited(
        this.mediaBridge.getVaultDirectory().then((dir) {
          if (dir != null && dir.trim().isNotEmpty) {
            final clean = dir.trim().replaceAll(RegExp(r'[/\\]+$'), '');
            this.cohereNanoService.setModelsRootDir(
              '$clean${Platform.pathSeparator}models',
            );
          }
        }),
      );
    }
    _lastAccountRev = controller.accountRev;
    _lastConversationsRev = controller.conversationsRev;
    _lastTimelineRev = controller.timelineRev;
    _lastCallsRev = controller.callsRev;
    _lastMeshPeersRev = controller.meshPeersRev;
    _lastTransfersRev = controller.transfersRev;
    _lastStatusRev = controller.statusRev;
    _shellNotifier = ValueNotifier<RelayChatShellSlice>(_computeShellSlice());

    this.mediaBridge.bindIncomingHostEvents();
    controller.addListener(_onControllerChanged);
    _reminderSub = controller.reminderEvents.listen((event) {
      if (controller.activeAccount == null || controller.isAccountLocked) {
        return;
      }
      unawaited(
        this.mediaBridge.showMessageNotification(
          title: strings.t('消息提醒', 'Message reminder'),
          body: strings.t(
            '请打开微联查看提醒的消息',
            'Open RelayChat to review your message.',
          ),
          conversationId: event,
        ),
      );
    });
    this.livekitBridge.addListener(_onLiveKitChanged);
    _callkitEventSub = this.mediaBridge.listenSystemCallActions(
      _handleSystemCallAction,
    );
    _callAudioSub = this.mediaBridge.capturedCallAudio.listen(
      _onCapturedCallAudio,
    );
    _nsdSub = this.mediaBridge.nsdPeers.listen(_onNsdPeerDiscovered);
    _upSub = this.mediaBridge.unifiedPushEndpoints.listen(
      _onUnifiedPushEndpointChanged,
    );
    _wakeSub = this.mediaBridge.wakeSyncRequests.listen((_) {
      if (controller.activeAccount != null && !controller.isAccountLocked) {
        unawaited(controller.refreshAll());
      }
    });
    _powerStateSub = this.mediaBridge.powerStateChanges.listen(
      _onHostPowerStateChanged,
    );
    unawaited(_refreshDeviceSecurityPosture());
  }

  Map<String, dynamic> _deviceSecurityPosture = const <String, dynamic>{
    'rooted': false,
    'debugger_attached': false,
    'hooking_detected': false,
    'compromised': false,
  };
  bool _securityPostureDismissed = false;
  Timer? _inactivityLockTimer;
  Duration foregroundInactivityTimeout = const Duration(minutes: 5);
  @visibleForTesting
  bool? inactivityLockEnabledOverride;

  Map<String, dynamic> get deviceSecurityPosture =>
      Map<String, dynamic>.unmodifiable(_deviceSecurityPosture);
  bool get isDeviceCompromised =>
      !_securityPostureDismissed &&
      _deviceSecurityPosture['compromised'] == true;

  void dismissDeviceSecurityWarning() {
    if (!_securityPostureDismissed) {
      _securityPostureDismissed = true;
      _statusNotifier.value++;
      notifyListeners();
    }
  }

  Future<void> _refreshDeviceSecurityPosture() async {
    final posture = await mediaBridge.getDeviceSecurityPosture();
    _deviceSecurityPosture = posture;
    if (posture['compromised'] == true) {
      _statusNotifier.value++;
      notifyListeners();
    }
  }

  /// Resets the foreground inactivity auto-lock timer when a PIN-protected
  /// vault is unlocked in the foreground (Alert #12).
  void recordUserActivity() {
    _inactivityLockTimer?.cancel();
    _inactivityLockTimer = null;
    final enabled =
        inactivityLockEnabledOverride ??
        (!Platform.environment.containsKey('FLUTTER_TEST'));
    if (!enabled) return;
    final acct = controller.activeAccount;
    if (acct == null ||
        acct.locked ||
        !acct.hasPin ||
        _appBackgroundedNotifier.value) {
      return;
    }
    _inactivityLockTimer = Timer(foregroundInactivityTimeout, () {
      _inactivityLockTimer = null;
      final cur = controller.activeAccount;
      if (cur != null &&
          !cur.locked &&
          cur.hasPin &&
          controller.activeCall == null) {
        unawaited(controller.lockCurrentAccount());
      }
    });
  }

  final RelayChatController controller;
  final RelayMeshBleHostBridge bleBridge;
  final RelayChatMediaHostBridge mediaBridge;
  final RelayChatLiveKitBridge livekitBridge;
  final UiAssetCache assetCache;
  final CohereTranscribeNanoService cohereNanoService;

  final ValueNotifier<ThemeMode> _themeModeNotifier = ValueNotifier<ThemeMode>(
    ThemeMode.light,
  );
  final ValueNotifier<RelayChatVisualStyle> _visualStyleNotifier =
      ValueNotifier<RelayChatVisualStyle>(RelayChatVisualStyle.pineTeal);
  final ValueNotifier<double> _fontScaleNotifier = ValueNotifier<double>(1.0);
  late final ValueNotifier<RelayChatShellSlice> _shellNotifier;
  final ValueNotifier<int> _accountNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _conversationsNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _timelineNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _callsNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _meshPeersNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _transfersNotifier = ValueNotifier<int>(0);
  final ValueNotifier<int> _statusNotifier = ValueNotifier<int>(0);
  final ValueNotifier<bool> _accountBusyNotifier = ValueNotifier<bool>(false);

  int _lastAccountRev = 0;
  int _lastConversationsRev = 0;
  int _lastTimelineRev = 0;
  int _lastCallsRev = 0;
  int _lastMeshPeersRev = 0;
  int _lastTransfersRev = 0;
  int _lastStatusRev = 0;

  /// Fine-grained listenables for scoped widget rebuilds.
  ValueListenable<ThemeMode> get themeModeListenable => _themeModeNotifier;
  ValueListenable<RelayChatVisualStyle> get visualStyleListenable =>
      _visualStyleNotifier;
  ValueListenable<double> get fontScaleListenable => _fontScaleNotifier;
  double get fontScale => _fontScaleNotifier.value;
  ValueListenable<RelayChatShellSlice> get shellListenable => _shellNotifier;
  ValueListenable<int> get accountListenable => _accountNotifier;
  ValueListenable<int> get conversationsListenable => _conversationsNotifier;
  ValueListenable<int> get timelineListenable => _timelineNotifier;
  ValueListenable<int> get callsListenable => _callsNotifier;
  ValueListenable<int> get meshPeersListenable => _meshPeersNotifier;
  ValueListenable<int> get transfersListenable => _transfersNotifier;
  ValueListenable<int> get statusListenable => _statusNotifier;
  ValueListenable<bool> get accountBusyListenable => _accountBusyNotifier;

  RelayChatShellSlice _computeShellSlice() {
    final acct = controller.activeAccount;
    final incoming = controller.incomingCall;
    return RelayChatShellSlice(
      accountId: acct?.accountId,
      accountName: acct?.displayName,
      accountLocked: acct?.locked ?? false,
      accountHasPin: acct?.hasPin ?? false,
      totalUnreadCount: controller.totalUnreadCount,
      quarantinedCount: controller.quarantinedPeers.length,
      meshEnabled: controller.mesh.enabled,
      relayConnected: controller.relayHealth.isConnected,
      incomingCallId: incoming?.callId,
      incomingCallVideo: incoming?.video ?? false,
      incomingCallCaller: incoming?.callerPubkey,
      errorMessage: controller.errorMessage,
      localePreference: _localePreference,
      avatarPath: avatarPath,
      hasSelectedConversation: controller.selectedConversation != null,
      isAccountBusy: controller.isAccountBusy,
      isSyncing: controller.isSyncing,
    );
  }

  void _syncShellSlice() {
    _shellNotifier.value = _computeShellSlice();
  }

  StreamSubscription<dynamic>? _callkitEventSub;
  StreamSubscription<({String callId, String frameB64})>? _callAudioSub;
  StreamSubscription<String>? _nsdSub;
  StreamSubscription<String>? _upSub;
  StreamSubscription<void>? _wakeSub;
  StreamSubscription<({bool powerSave, bool? charging, String thermalState})>?
  _powerStateSub;
  late final StreamSubscription<String> _reminderSub;
  final Set<String> _discoveredNsdPeers = <String>{};
  String? _lastRegisteredUpKey;
  String? _lastObservedServiceUrl;
  String? _pendingUpEndpoint;
  bool _upRegistrationInFlight = false;
  String? _lastSyncedCallId;
  String? _lastActiveCallId;
  int _lastPlayedRxCount = 0;
  Timer? _speakerTimeout;
  String? _speaker;
  String? get currentSpeaker => _speaker;
  int _outstandingAudio = 0;
  int _callSframeTxCount = 0;
  String _lastSyncedBleMode = 'off';
  bool _nsdActive = false;
  bool _lastProxyActive = false;
  bool _lowBatteryMode = false;
  String _thermalState = 'nominal';
  Timer? _nostrSuspendTimer;
  bool _nostrSuspendedForBackground = false;
  Duration nostrBackgroundSuspendGrace = const Duration(seconds: 20);
  final ValueNotifier<bool> _appBackgroundedNotifier = ValueNotifier<bool>(
    false,
  );
  ValueListenable<bool> get appBackgroundedListenable =>
      _appBackgroundedNotifier;
  bool get isAppBackgrounded => _appBackgroundedNotifier.value;
  bool get isLowBatteryMode => _lowBatteryMode;
  String get thermalState => _thermalState;
  bool get isThermalThrottled =>
      _thermalState == 'severe' || _thermalState == 'critical';
  bool get isNostrSuspendedForBackground => _nostrSuspendedForBackground;
  String? _prefsLoadedForAccountId;
  int _lastUnreadCount = 0;

  ThemeMode _themeMode = ThemeMode.light;
  RelayChatVisualStyle _visualStyle = RelayChatVisualStyle.pineTeal;
  String _localePreference = 'zh';
  bool _screenPrivacyEnabled = true;
  String _imageQuality = 'standard'; // 'standard' | 'original'
  bool _walkieTalkieEnabled = false;
  bool _minimizeToTray = false;
  bool _wifiDirectEnabled = false;
  bool _autoTranscribe = false;
  bool get autoTranscribe => _autoTranscribe;
  String _offlineAsrModel =
      CohereTranscribeNanoService.recommendedDefaultModelId;
  String get offlineAsrModel => _offlineAsrModel;
  String _glitchtipDsn = '';
  String get glitchtipDsn => _glitchtipDsn;
  bool _crashReportingOptIn = false;
  bool get crashReportingOptIn => _crashReportingOptIn;

  // Cached offline ASR runtime readiness + Store-hosted background download
  // state (#37, #38) so navigating across tabs never loses download progress
  // or repeatedly spawns probe isolates.
  CohereNanoRuntimeStatus? _asrStatus;
  CohereNanoRuntimeStatus? get asrStatus => _asrStatus;
  bool _probingAsrStatus = false;
  bool _downloadingAsrModel = false;
  String? _downloadingAsrModelId;
  double _asrDownloadProgress = 0.0;
  String? _asrDownloadFeedback;
  bool get isDownloadingAsrModel => _downloadingAsrModel;
  String? get downloadingAsrModelId => _downloadingAsrModelId;
  double get asrDownloadProgress => _asrDownloadProgress;
  String? get asrDownloadFeedback => _asrDownloadFeedback;

  // Bounded FIFO voice transcription queue (max 5: 1 running + 4 queued) (#38).
  static const int maxVoiceTranscriptionQueue = 5;
  final List<_VoiceTranscriptionJob> _transcriptionQueue =
      <_VoiceTranscriptionJob>[];
  String? _activeTranscribingAttachmentId;
  final Map<String, String> _transcriptionErrors = <String, String>{};

  VoiceTranscriptionState transcriptionStateFor(String attachmentId) {
    if (_activeTranscribingAttachmentId == attachmentId) {
      return VoiceTranscriptionState.transcribing;
    }
    if (_transcriptionQueue.any(
      (j) => j.attachment.attachmentId == attachmentId,
    )) {
      return VoiceTranscriptionState.queued;
    }
    return VoiceTranscriptionState.idle;
  }

  String? transcriptionErrorFor(String attachmentId) =>
      _transcriptionErrors[attachmentId];

  void clearTranscriptionError(String attachmentId) {
    if (_transcriptionErrors.remove(attachmentId) != null) {
      _timelineNotifier.value++;
      notifyListeners();
    }
  }

  String? _lastAutoAttachment;
  bool _autoBusy = false;
  (String, int)? _hostSession;
  String? _pttCallId;
  bool get transmitting => _pttCallId != null;

  bool get meshPtt =>
      _walkieTalkieEnabled &&
      controller.activeCall != null &&
      controller.allConversations.any(
        (c) =>
            c.conversationId == controller.activeCall?.conversationId &&
            c.plane == 'relaymesh',
      );

  void holdMeshPtt(bool pressed) {
    final call = controller.activeCall;
    final id =
        pressed &&
            meshPtt &&
            call != null &&
            !call.muted &&
            !controller.isAccountLocked
        ? call.callId
        : null;
    if (id == _pttCallId) return;
    _pttCallId = id;
    _callsNotifier.value++;
  }

  void setAutoTranscribe(bool enabled) {
    _autoTranscribe = enabled;
    unawaited(
      controller.saveLocalSetting('ui_auto_transcribe', enabled ? '1' : '0'),
    );
    _statusNotifier.value++;
  }

  void setOfflineAsrModel(String modelId) {
    final normalized = CohereTranscribeNanoService.normalizeModelId(modelId);
    if (_offlineAsrModel == normalized &&
        cohereNanoService.activeModelId == normalized) {
      return;
    }
    _offlineAsrModel = normalized;
    cohereNanoService.activeModelId = normalized;
    _asrDownloadFeedback = null;
    unawaited(controller.saveLocalSetting('ui_offline_asr_model', normalized));
    _statusNotifier.value++;
    notifyListeners();
    unawaited(refreshAsrStatus(force: true));
  }

  /// Refreshes cached offline ASR model & runtime status without repeatedly
  /// spawning native probes unless [force] is true or no snapshot is cached.
  Future<CohereNanoRuntimeStatus> refreshAsrStatus({bool force = false}) async {
    if (!force && _asrStatus != null) return _asrStatus!;
    if (_probingAsrStatus && _asrStatus != null) return _asrStatus!;
    _probingAsrStatus = true;
    try {
      final st = await cohereNanoService.probeStatus();
      _asrStatus = st;
      _statusNotifier.value++;
      notifyListeners();
      return st;
    } finally {
      _probingAsrStatus = false;
    }
  }

  /// Downloads the active (or specified) offline ASR voice pack in a
  /// background isolate, keeping progress alive across page navigation (#38).
  Future<CohereModelDownloadResult> startAsrModelDownload({
    String? modelId,
  }) async {
    // Prevent direct unproxied Hugging Face downloads while Tor/SOCKS5 proxy is active (Alert #7).
    if (controller.proxyUrl.trim().isNotEmpty) {
      _asrDownloadFeedback = strings.t(
        '已启用 Tor/SOCKS5 代理，为防 IP 泄露已阻止直连下载语音包',
        'Direct voice-pack download blocked while Tor/SOCKS5 proxy is active',
      );
      _statusNotifier.value++;
      notifyListeners();
      return const CohereModelDownloadResult(
        ok: false,
        reason: 'blocked_by_tor_proxy',
      );
    }
    if (_downloadingAsrModel) {
      return const CohereModelDownloadResult(
        ok: false,
        reason: 'download_in_progress',
      );
    }
    final target = CohereTranscribeNanoService.normalizeModelId(
      modelId ?? _offlineAsrModel,
    );
    _downloadingAsrModel = true;
    _downloadingAsrModelId = target;
    _asrDownloadProgress = 0.0;
    _asrDownloadFeedback = null;
    _statusNotifier.value++;
    notifyListeners();
    var lastReportedPct = -1;
    void handleProgress(double p) {
      _asrDownloadProgress = p;
      final pct = (p * 100).floor();
      if (pct != lastReportedPct || p >= 1.0) {
        lastReportedPct = pct;
        _statusNotifier.value++;
        notifyListeners();
      }
    }

    try {
      final res = target == SenseVoiceSmallSpec.modelId
          ? await cohereNanoService.downloadSenseVoiceModel(
              onProgress: handleProgress,
            )
          : await cohereNanoService.downloadModel(onProgress: handleProgress);
      await refreshAsrStatus(force: true);
      final s = strings;
      _asrDownloadFeedback = res.ok
          ? s.t('离线语音包已就绪', 'Offline voice pack is ready')
          : res.reason == 'download_cancelled'
          ? s.t('已取消下载', 'Download cancelled')
          : CohereTranscribeNanoService.describeFailureReason(
              res.reason,
              isEnglish: s.isEnglish,
            );
      return res;
    } finally {
      _downloadingAsrModel = false;
      _downloadingAsrModelId = null;
      _asrDownloadProgress = 0.0;
      _statusNotifier.value++;
      notifyListeners();
    }
  }

  /// Cancels any active offline ASR model download immediately.
  void cancelAsrModelDownload() {
    if (!_downloadingAsrModel) return;
    cohereNanoService.cancelActiveDownload();
  }

  /// Deletes an owned local offline ASR model to reclaim disk space.
  Future<bool> deleteAsrModel({String? modelId}) async {
    final target = CohereTranscribeNanoService.normalizeModelId(
      modelId ?? _offlineAsrModel,
    );
    final removed = target == SenseVoiceSmallSpec.modelId
        ? await cohereNanoService.deleteInstalledSenseVoiceModel()
        : await cohereNanoService.deleteInstalledModel();
    await refreshAsrStatus(force: true);
    if (removed) {
      _asrDownloadFeedback = strings.t(
        '已删除离线语音包，释放本地空间',
        'Removed offline voice pack to free space',
      );
      _statusNotifier.value++;
      notifyListeners();
    }
    return removed;
  }

  /// Issue #39: One-tap in-chat setup — downloads the active voice pack in a
  /// background isolate and automatically transcribes [att] once complete.
  Future<OfflineTranscriptResult> downloadModelAndTranscribe(
    AttachmentSummary att, {
    String? modelId,
  }) async {
    final target = CohereTranscribeNanoService.normalizeModelId(
      modelId ?? _offlineAsrModel,
    );
    if (target != _offlineAsrModel) {
      setOfflineAsrModel(target);
    }
    final dl = await startAsrModelDownload(modelId: target);
    if (!dl.ok) {
      final err = CohereTranscribeNanoService.describeFailureReason(
        dl.reason,
        isEnglish: strings.isEnglish,
      );
      _transcriptionErrors[att.attachmentId] = err;
      _timelineNotifier.value++;
      notifyListeners();
      return OfflineTranscriptResult(ok: false, reason: dl.reason);
    }
    return transcribeVoiceAttachment(att);
  }

  Future<void> _maybeTranscribe() async {
    if (!Platform.isLinux ||
        !_autoTranscribe ||
        _autoBusy ||
        _appBackgroundedNotifier.value ||
        _lowBatteryMode ||
        isThermalThrottled ||
        controller.activeCall != null) {
      return;
    }
    final conv = controller.selectedConversation;
    final account = controller.activeAccount;
    if (conv == null ||
        account == null ||
        account.locked ||
        !conv.encryptionEnabled ||
        controller.isConversationMessageRequest(conv)) {
      return;
    }
    final message = controller.timelineFor(conv.conversationId).lastOrNull;
    if (message == null ||
        message.isRedacted ||
        message.expiresAtMs != null ||
        account.ownsExternalId(message.senderExternalId)) {
      return;
    }
    final att = message.attachments
        .where((a) => a.isAudio && a.isDownloaded && a.bytes <= 3905536)
        .firstOrNull;
    if (att == null ||
        att.attachmentId == _lastAutoAttachment ||
        controller.transcriptForAttachment(att.attachmentId) != null) {
      return;
    }
    _lastAutoAttachment = att.attachmentId;
    final session = _hostSession;
    _autoBusy = true;
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        final charging = await mediaBridge.isCharging();
        if (charging != true) return;
      } else {
        await for (final device in Directory(
          '/sys/class/power_supply',
        ).list()) {
          final type = await File('${device.path}/type').readAsString();
          if (type.trim() != 'Battery') continue;
          final state = (await File(
            '${device.path}/status',
          ).readAsString()).trim();
          if (state != 'Charging' && state != 'Full') return;
        }
      }
      if (_autoTranscribe &&
          session == _hostSession &&
          controller.activeCall == null &&
          controller.selectedConversationId == conv.conversationId) {
        await transcribeVoiceAttachment(att);
      }
    } on FileSystemException {
      // Do not start background inference when power state cannot be determined.
    } finally {
      _autoBusy = false;
    }
  }

  String? _userStatus;
  String? _avatarPath;

  ThemeMode get themeMode => _themeMode;
  RelayChatVisualStyle get visualStyle => _visualStyle;
  String get localePreference => _localePreference;
  RelayChatStrings get strings =>
      RelayChatStrings.forPreference(_localePreference);
  bool get screenPrivacyEnabled => _screenPrivacyEnabled;
  String get imageQuality => _imageQuality;
  bool get walkieTalkieEnabled => _walkieTalkieEnabled;
  bool get minimizeToTray => _minimizeToTray;
  bool get wifiDirectEnabled => _wifiDirectEnabled;
  int get callSframeTxCount => _callSframeTxCount;
  int get callSframeRxCount => controller.receivedMeshCallFramesCount;
  String? get userStatus =>
      controller.activeAccount?.accountId == _prefsLoadedForAccountId
      ? _userStatus
      : null;
  String? get avatarPath =>
      controller.activeAccount?.accountId == _prefsLoadedForAccountId
      ? _avatarPath
      : null;

  void _onCapturedCallAudio(({String callId, String frameB64}) frame) {
    final acct = controller.activeAccount;
    final active = controller.activeCall;
    if (acct == null ||
        acct.locked ||
        active == null ||
        active.callId != frame.callId ||
        active.muted ||
        (meshPtt && active.callId != _pttCallId)) {
      return;
    }
    _callSframeTxCount += 1;
    _callsNotifier.value++;
    final conv = controller.allConversations
        .where((c) => c.conversationId == active.conversationId)
        .firstOrNull;
    if (conv != null && conv.plane == 'relaymesh') {
      // Do not allow stale audio to queue behind a saturated transport.
      if (_outstandingAudio >= 3) return;
      _outstandingAudio++;
      unawaited(
        controller.gateway
            .sendMeshCallFrame(
              pcm16: true,
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
              callId: active.callId,
              frameBase64: frame.frameB64,
            )
            .then((_) => bleBridge.wakeOutbound())
            .catchError((Object _) {})
            .whenComplete(() => _outstandingAudio--),
      );
    } else {
      unawaited(
        controller.gateway
            .encryptCallFrame(
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
              callId: active.callId,
              frameBase64: frame.frameB64,
            )
            .catchError((_) => ''),
      );
    }
  }

  void setImageQuality(String quality) {
    if (quality != 'standard' && quality != 'original') return;
    if (_imageQuality == quality) return;
    _imageQuality = quality;
    unawaited(controller.saveLocalSetting('ui_image_quality', quality));
    _statusNotifier.value++;
    notifyListeners();
  }

  void _onNsdPeerDiscovered(String addr) {
    if (_discoveredNsdPeers.length >= 16 || !_discoveredNsdPeers.add(addr)) {
      return;
    }
    final acct = controller.activeAccount;
    if (acct == null ||
        controller.isAccountLocked ||
        !controller.mesh.enabled) {
      return;
    }
    unawaited(
      controller.configureMesh(
        mode: controller.mesh.mode,
        peerUdpAddrs: _discoveredNsdPeers.toList(growable: false),
      ),
    );
  }

  void _onUnifiedPushEndpointChanged(String endpoint) {
    final ep = endpoint.trim();
    if (ep.isEmpty) {
      _pendingUpEndpoint = null;
      _lastRegisteredUpKey = null;
      return;
    }
    _pendingUpEndpoint = ep;
    final acct = controller.activeAccount;
    final svcUrl = controller.endpoints.serviceUrl.trim();
    if (acct == null ||
        controller.isAccountLocked ||
        svcUrl.isEmpty ||
        _upRegistrationInFlight) {
      return;
    }
    final key = '${acct.accountId}|$svcUrl|$ep';
    if (key == _lastRegisteredUpKey) return;
    _upRegistrationInFlight = true;
    unawaited(
      controller
          .registerPushToken(deviceId: '', platform: 'unifiedpush', token: ep)
          .then((_) {
            if (controller.errorMessage == null) {
              _lastRegisteredUpKey = key;
            }
          })
          .catchError((_) {})
          .whenComplete(() {
            _upRegistrationInFlight = false;
          }),
    );
  }

  void _reconcileUnifiedPush() {
    final acct = controller.activeAccount;
    final svcUrl = controller.endpoints.serviceUrl.trim();
    if (acct == null || controller.isAccountLocked || svcUrl.isEmpty) return;
    if (_pendingUpEndpoint != null && _pendingUpEndpoint!.isNotEmpty) {
      _onUnifiedPushEndpointChanged(_pendingUpEndpoint!);
      return;
    }
    unawaited(
      mediaBridge.getUnifiedPushEndpoint().then((ep) {
        if (ep != null && ep.isNotEmpty) {
          _onUnifiedPushEndpointChanged(ep);
        }
      }),
    );
  }

  void setWalkieTalkieEnabled(bool enabled) {
    if (_walkieTalkieEnabled == enabled) return;
    holdMeshPtt(false);
    _walkieTalkieEnabled = enabled;
    unawaited(mediaBridge.setWalkieTalkiePtt(enabled));
    unawaited(
      controller.saveLocalSetting('ui_walkie_talkie', enabled ? '1' : '0'),
    );
    _timelineNotifier.value++;
    _statusNotifier.value++;
    notifyListeners();
  }

  void setMinimizeToTray(bool enabled) {
    if (_minimizeToTray == enabled) return;
    _minimizeToTray = enabled;
    unawaited(mediaBridge.setMinimizeToTray(enabled: enabled));
    unawaited(
      controller.saveLocalSetting('ui_minimize_to_tray', enabled ? '1' : '0'),
    );
    _statusNotifier.value++;
    notifyListeners();
  }

  Future<void> setWifiDirectEnabled(
    bool enabled, {
    String pairingSecret = '',
  }) async {
    final session = _hostSession;
    if (enabled && (session == null || !controller.mesh.enabled)) return;
    final ok = await bleBridge.setWifiDirectEnabled(
      enabled,
      pairingSecret: pairingSecret,
    );
    if (enabled && (session != _hostSession || !controller.mesh.enabled)) {
      await bleBridge.setWifiDirectEnabled(false);
      return;
    }
    if (!ok && enabled) return;
    _wifiDirectEnabled = enabled;
    _meshPeersNotifier.value++;
    _statusNotifier.value++;
    notifyListeners();
  }

  void _clearTranscriptionQueue(String reason) {
    for (final job in _transcriptionQueue) {
      if (!job.completer.isCompleted) {
        job.completer.complete(
          OfflineTranscriptResult(ok: false, reason: reason),
        );
      }
    }
    _transcriptionQueue.clear();
    _activeTranscribingAttachmentId = null;
    _transcriptionErrors.clear();
  }

  /// Cancels a queued or active voice transcription cleanly (#38).
  void cancelTranscription(String attachmentId) {
    final idx = _transcriptionQueue.indexWhere(
      (j) => j.attachment.attachmentId == attachmentId,
    );
    if (idx != -1) {
      final job = _transcriptionQueue.removeAt(idx);
      if (!job.completer.isCompleted) {
        job.completer.complete(
          const OfflineTranscriptResult(
            ok: false,
            reason: 'transcription_cancelled',
          ),
        );
      }
      _timelineNotifier.value++;
      notifyListeners();
      return;
    }
    if (_activeTranscribingAttachmentId == attachmentId) {
      cohereNanoService.cancelPending();
    }
  }

  Future<OfflineTranscriptResult> transcribeVoiceAttachment(
    AttachmentSummary att,
  ) async {
    final account = controller.activeAccount;
    if (account == null || controller.isAccountLocked) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'session_changed',
      );
    }
    final cached = await controller.loadAttachmentTranscript(att.attachmentId);
    if (cached != null && cached.isNotEmpty) {
      _transcriptionErrors.remove(att.attachmentId);
      return OfflineTranscriptResult(ok: true, text: cached);
    }
    final path = att.localCachePath;
    if (path == null || path.isEmpty) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'audio_file_missing',
      );
    }
    // Deduplicate if already running or queued.
    if (_activeTranscribingAttachmentId == att.attachmentId) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'transcription_busy',
      );
    }
    for (final existing in _transcriptionQueue) {
      if (existing.attachment.attachmentId == att.attachmentId) {
        return existing.completer.future;
      }
    }
    final totalPending =
        (_activeTranscribingAttachmentId != null ? 1 : 0) +
        _transcriptionQueue.length;
    if (totalPending >= maxVoiceTranscriptionQueue) {
      return const OfflineTranscriptResult(
        ok: false,
        reason: 'transcription_queue_full',
      );
    }

    _transcriptionErrors.remove(att.attachmentId);
    final job = _VoiceTranscriptionJob(
      att,
      Completer<OfflineTranscriptResult>(),
    );
    _transcriptionQueue.add(job);
    _timelineNotifier.value++;
    notifyListeners();
    if (_activeTranscribingAttachmentId == null) {
      unawaited(_drainTranscriptionQueue());
    }
    return job.completer.future;
  }

  Future<void> _drainTranscriptionQueue() async {
    if (_activeTranscribingAttachmentId != null) return;
    while (_transcriptionQueue.isNotEmpty) {
      final job = _transcriptionQueue.removeAt(0);
      final att = job.attachment;
      final account = controller.activeAccount;
      bool current() =>
          account != null &&
          !controller.isAccountLocked &&
          controller.activeAccount?.accountId == account.accountId &&
          controller.activeAccount?.sessionGeneration ==
              account.sessionGeneration;
      const stale = OfflineTranscriptResult(
        ok: false,
        reason: 'session_changed',
      );
      if (!current()) {
        if (!job.completer.isCompleted) job.completer.complete(stale);
        continue;
      }
      _activeTranscribingAttachmentId = att.attachmentId;
      _timelineNotifier.value++;
      notifyListeners();
      try {
        final path = att.localCachePath;
        if (path == null || path.isEmpty) {
          if (!job.completer.isCompleted) {
            job.completer.complete(
              const OfflineTranscriptResult(
                ok: false,
                reason: 'audio_file_missing',
              ),
            );
          }
          continue;
        }
        final res = await mediaBridge.transcribeAudioOffline(
          path,
          locale: _localePreference,
          modelId: _offlineAsrModel,
          cohereNano: cohereNanoService,
        );
        if (!current()) {
          if (!job.completer.isCompleted) job.completer.complete(stale);
          continue;
        }
        if (res.ok && res.text != null && res.text!.trim().isNotEmpty) {
          await controller.saveAttachmentTranscript(
            att.attachmentId,
            res.text!,
          );
          _transcriptionErrors.remove(att.attachmentId);
        } else if (res.reason != 'transcription_cancelled') {
          _transcriptionErrors[att.attachmentId] =
              CohereTranscribeNanoService.describeFailureReason(
                res.reason,
                isEnglish: strings.isEnglish,
              );
        }
        if (!job.completer.isCompleted) job.completer.complete(res);
      } catch (_) {
        const fail = OfflineTranscriptResult(
          ok: false,
          reason: 'transcription_failed',
        );
        if (!job.completer.isCompleted) job.completer.complete(fail);
      } finally {
        if (_activeTranscribingAttachmentId == att.attachmentId) {
          _activeTranscribingAttachmentId = null;
        }
        _timelineNotifier.value++;
        notifyListeners();
      }
    }
  }

  void _syncNativeDarkTheme(ThemeMode mode) {
    final platformDark =
        WidgetsBinding.instance.platformDispatcher.platformBrightness ==
        Brightness.dark;
    final dark = switch (mode) {
      ThemeMode.dark => true,
      ThemeMode.light => false,
      ThemeMode.system => platformDark,
    };
    unawaited(mediaBridge.setNativeWindowDarkTheme(dark: dark));
  }

  void setThemeMode(ThemeMode mode) {
    if (_themeMode == mode) return;
    _themeMode = mode;
    _themeModeNotifier.value = mode;
    _syncNativeDarkTheme(mode);
    final raw = switch (mode) {
      ThemeMode.dark => 'dark',
      ThemeMode.light => 'light',
      ThemeMode.system => 'system',
    };
    unawaited(controller.saveLocalSetting('ui_theme_mode', raw));
    _statusNotifier.value++;
    notifyListeners();
  }

  void setVisualStyle(RelayChatVisualStyle style) {
    if (_visualStyle == style) return;
    _visualStyle = style;
    _visualStyleNotifier.value = style;
    unawaited(controller.saveLocalSetting('ui_visual_style', style.storageKey));
    _statusNotifier.value++;
    notifyListeners();
  }

  /// Issue #43: Persists user-chosen font scaling (`1.0` Standard, `1.15` Large,
  /// `1.3` Extra Large) without breaking layout geometry.
  void setFontScale(double scale) {
    final clamped = scale.clamp(0.9, 1.35);
    if ((_fontScaleNotifier.value - clamped).abs() < 0.001) return;
    _fontScaleNotifier.value = clamped;
    unawaited(
      controller.saveLocalSetting('ui_font_scale', clamped.toStringAsFixed(2)),
    );
    _statusNotifier.value++;
    notifyListeners();
  }

  /// Issue #47: Persists optional self-hosted GlitchTip/Sentry DSN and opt-in
  /// native crash reporting preference (strictly disabled by default).
  Future<bool> setCrashReportingConfig({
    required bool optIn,
    required String dsn,
  }) async {
    final cleanDsn = dsn.trim();
    final validOptIn =
        optIn && RelayChatDiagnosticsLog.parseSelfHostedDsn(cleanDsn) != null;
    _glitchtipDsn = cleanDsn;
    _crashReportingOptIn = validOptIn;
    await controller.saveLocalSetting('ui_glitchtip_dsn', cleanDsn);
    await controller.saveLocalSetting(
      'ui_crash_reporting_opt_in',
      validOptIn ? '1' : '0',
    );
    final active = await RelayChatDiagnosticsLog.configureNativeCrashCapture(
      enabled: validOptIn,
      dsn: cleanDsn,
      proxyActive: controller.proxyUrl.trim().isNotEmpty,
    );
    _statusNotifier.value++;
    notifyListeners();
    return active;
  }

  void setLocalePreference(String pref) {
    if (_localePreference == pref) return;
    _localePreference = pref;
    unawaited(controller.saveLocalSetting('ui_locale', pref));
    _syncShellSlice();
    _conversationsNotifier.value++;
    _timelineNotifier.value++;
    _meshPeersNotifier.value++;
    _statusNotifier.value++;
    notifyListeners();
  }

  void setScreenPrivacyEnabled(bool enabled) {
    _screenPrivacyEnabled = enabled;
    unawaited(mediaBridge.setScreenPrivacy(enabled: enabled));
    unawaited(
      controller.saveLocalSetting('ui_screen_privacy', enabled ? '1' : '0'),
    );
    _statusNotifier.value++;
    notifyListeners();
  }

  void setUserStatus(String? status) {
    _userStatus = status;
    unawaited(controller.saveLocalSetting('ui_user_status', status ?? ''));
    _statusNotifier.value++;
    notifyListeners();
  }

  void setAvatarPath(String? path) {
    final prev = _avatarPath;
    _avatarPath = (path != null && path.trim().isNotEmpty) ? path.trim() : null;
    if (prev != null && prev != _avatarPath) {
      assetCache.invalidateFile(prev);
      if (prev.contains('relaychat_pick_')) {
        unawaited(mediaBridge.scrubTempFile(prev));
      }
    }
    if (_avatarPath != null && !_avatarPath!.startsWith('vault-b64:')) {
      assetCache.invalidateFile(_avatarPath);
    }
    unawaited(controller.saveLocalSetting('ui_avatar_path', _avatarPath ?? ''));
    _syncShellSlice();
    _statusNotifier.value++;
    notifyListeners();
  }

  /// Imports a picked avatar image into encrypted vault `settings` (`vault-b64:...`)
  /// and immediately zero-overwrites & deletes the plaintext temp copy so zero
  /// unencrypted avatar files persist on disk or survive wipe (Round-3 #8).
  Future<bool> setAvatarFromPickedFile(String pickedPath) async {
    final trimmed = pickedPath.trim();
    if (trimmed.isEmpty) return false;
    String? compressedPath;
    try {
      compressedPath = await mediaBridge.compressImageIfNeeded(
        trimmed,
        maxDim: 256,
        quality: 78,
      );
      final sourcePath = compressedPath ?? trimmed;
      final f = File(sourcePath);
      if (await f.exists()) {
        final len = await f.length();
        if (len > 0 && len <= 96 * 1024) {
          final bytes = await f.readAsBytes();
          setAvatarPath('vault-b64:${base64Encode(bytes)}');
          return true;
        }
      }
      return false;
    } catch (_) {
      return false;
    } finally {
      if (compressedPath != null && compressedPath != trimmed) {
        await mediaBridge.scrubTempFile(compressedPath);
      }
      if (trimmed.contains('relaychat_pick_')) {
        await mediaBridge.scrubTempFile(trimmed);
      }
    }
  }

  Future<void> _loadPersistedPreferences(String accountId) async {
    final results = await Future.wait<String?>([
      controller.loadLocalSetting('ui_theme_mode'),
      controller.loadLocalSetting('ui_locale'),
      controller.loadLocalSetting('ui_screen_privacy'),
      controller.loadLocalSetting('ui_user_status'),
      controller.loadLocalSetting('ui_avatar_path'),
      controller.loadLocalSetting('ui_image_quality'),
      controller.loadLocalSetting('ui_walkie_talkie'),
      controller.loadLocalSetting('ui_visual_style'),
      controller.loadLocalSetting('ui_minimize_to_tray'),
      controller.loadLocalSetting('ui_auto_transcribe'),
      controller.loadLocalSetting('ui_offline_asr_model'),
      controller.loadLocalSetting('ui_font_scale'),
      controller.loadLocalSetting('ui_glitchtip_dsn'),
      controller.loadLocalSetting('ui_crash_reporting_opt_in'),
    ]);
    final themeRaw = results[0];
    final localeRaw = results[1];
    final privacyRaw = results[2];
    final statusRaw = results[3];
    final avatarRaw = results[4];
    final qualityRaw = results[5];
    final wtRaw = results[6];
    final styleRaw = results[7];
    final trayRaw = results[8];
    final asrModelRaw = results[10];
    final fontScaleRaw = results[11];
    final glitchtipRaw = results[12];
    final crashOptInRaw = results[13];
    if (controller.activeAccount?.accountId != accountId ||
        controller.isAccountLocked) {
      return;
    }
    var changed = _autoTranscribe != (results[9] == '1');
    _autoTranscribe = results[9] == '1';
    final nextDsn = (glitchtipRaw ?? '').trim();
    final nextCrashOptIn =
        crashOptInRaw == '1' &&
        RelayChatDiagnosticsLog.parseSelfHostedDsn(nextDsn) != null;
    if (nextDsn != _glitchtipDsn || nextCrashOptIn != _crashReportingOptIn) {
      _glitchtipDsn = nextDsn;
      _crashReportingOptIn = nextCrashOptIn;
      changed = true;
      if (nextCrashOptIn) {
        unawaited(
          RelayChatDiagnosticsLog.configureNativeCrashCapture(
            enabled: true,
            dsn: nextDsn,
            proxyActive: controller.proxyUrl.trim().isNotEmpty,
          ),
        );
      }
    }
    if (fontScaleRaw != null && fontScaleRaw.isNotEmpty) {
      final parsedScale = double.tryParse(fontScaleRaw.trim());
      if (parsedScale != null) {
        final clamped = parsedScale.clamp(0.9, 1.35);
        if ((_fontScaleNotifier.value - clamped).abs() >= 0.001) {
          _fontScaleNotifier.value = clamped;
          changed = true;
        }
      }
    }
    if (asrModelRaw != null && asrModelRaw.isNotEmpty) {
      final normModel = CohereTranscribeNanoService.normalizeModelId(
        asrModelRaw,
      );
      if (normModel != _offlineAsrModel) {
        _offlineAsrModel = normModel;
        cohereNanoService.activeModelId = normModel;
        changed = true;
      }
    }
    var localeChanged = false;
    var avatarChanged = false;
    var walkieChanged = false;
    if (trayRaw == '0' || trayRaw == '1') {
      final v = trayRaw == '1';
      unawaited(mediaBridge.setMinimizeToTray(enabled: v));
      if (v != _minimizeToTray) {
        _minimizeToTray = v;
        changed = true;
      }
    }
    if (styleRaw != null && styleRaw.isNotEmpty) {
      final parsedStyle = RelayChatVisualStyle.fromStorageKey(styleRaw.trim());
      if (parsedStyle != _visualStyle) {
        _visualStyle = parsedStyle;
        _visualStyleNotifier.value = parsedStyle;
        changed = true;
      }
    }
    if (qualityRaw == 'standard' || qualityRaw == 'original') {
      if (qualityRaw != _imageQuality) {
        _imageQuality = qualityRaw!;
        changed = true;
      }
    }
    if (wtRaw == '0' || wtRaw == '1') {
      final v = wtRaw == '1';
      unawaited(mediaBridge.setWalkieTalkiePtt(v));
      if (v != _walkieTalkieEnabled) {
        _walkieTalkieEnabled = v;
        changed = true;
        walkieChanged = true;
      }
    } else {
      unawaited(mediaBridge.setWalkieTalkiePtt(_walkieTalkieEnabled));
    }
    if (themeRaw != null && themeRaw.isNotEmpty) {
      final parsed = switch (themeRaw) {
        'dark' => ThemeMode.dark,
        'system' => ThemeMode.system,
        _ => ThemeMode.light,
      };
      if (parsed != _themeMode) {
        _themeMode = parsed;
        _themeModeNotifier.value = parsed;
        _syncNativeDarkTheme(parsed);
        changed = true;
      }
    }
    if (localeRaw != null &&
        (localeRaw == 'zh' || localeRaw == 'en' || localeRaw == 'system') &&
        localeRaw != _localePreference) {
      _localePreference = localeRaw;
      changed = true;
      localeChanged = true;
    }
    if (privacyRaw == '0' || privacyRaw == '1') {
      final val = privacyRaw == '1';
      if (val != _screenPrivacyEnabled) {
        _screenPrivacyEnabled = val;
        unawaited(mediaBridge.setScreenPrivacy(enabled: val));
        changed = true;
      }
    }
    if (statusRaw != null) {
      final nextStatus = statusRaw.trim().isEmpty ? null : statusRaw.trim();
      if (nextStatus != _userStatus) {
        _userStatus = nextStatus;
        changed = true;
      }
    }
    if (avatarRaw != null) {
      final nextAvatar = avatarRaw.trim().isEmpty ? null : avatarRaw.trim();
      if (nextAvatar != _avatarPath) {
        _avatarPath = nextAvatar;
        changed = true;
        avatarChanged = true;
      }
    }
    if (changed) {
      if (localeChanged || avatarChanged) {
        _syncShellSlice();
      }
      if (localeChanged) {
        _conversationsNotifier.value++;
        _timelineNotifier.value++;
        _meshPeersNotifier.value++;
      } else if (walkieChanged) {
        _timelineNotifier.value++;
      }
      _statusNotifier.value++;
      notifyListeners();
    }
  }

  void _onLiveKitChanged() {
    final acct = controller.activeAccount;
    final activeCall = (acct != null && !controller.isAccountLocked)
        ? controller.activeCall
        : null;
    _syncCallAudioFallback(activeCall);
    _callsNotifier.value++;
    notifyListeners();
  }

  void _syncCallAudioFallback(CallSessionView? activeCall) {
    final activeCallId = activeCall?.callId;
    final proxyActive = controller.proxyUrl.trim().isNotEmpty;
    final usingLiveKitSfu =
        activeCall != null &&
        !proxyActive &&
        livekitBridge.failedCallId != activeCall.callId &&
        RelayChatLiveKitBridge.isConnectableSfuUrl(activeCall.sfuUrl) &&
        (activeCall.joinToken?.trim().isNotEmpty ?? false);
    if (controller.receivedMeshCallFramesCount < _lastPlayedRxCount) {
      _lastPlayedRxCount = controller.receivedMeshCallFramesCount;
    }
    final desiredPcmCallId = usingLiveKitSfu ? null : activeCallId;
    if (_lastActiveCallId != desiredPcmCallId) {
      _speakerTimeout?.cancel();
      _speaker = null;
    }
    if (_lastActiveCallId != null && desiredPcmCallId == null) {
      unawaited(mediaBridge.stopCallAudioStream());
      if (activeCallId == null) {
        unawaited(mediaBridge.setAudioRoute('reset'));
      }
      _callSframeTxCount = 0;
      _lastPlayedRxCount = controller.receivedMeshCallFramesCount;
    } else if (_lastActiveCallId != desiredPcmCallId &&
        desiredPcmCallId != null) {
      _callSframeTxCount = 0;
      _lastPlayedRxCount = controller.receivedMeshCallFramesCount;
      unawaited(mediaBridge.startCallAudioStream(desiredPcmCallId));
    }
    _lastActiveCallId = desiredPcmCallId;
    if (desiredPcmCallId != null &&
        controller.receivedMeshCallFramesCount > _lastPlayedRxCount) {
      _lastPlayedRxCount = controller.receivedMeshCallFramesCount;
      final rxFrame = controller.lastMeshCallFrame;
      if (rxFrame?['call_id'] != desiredPcmCallId) return;
      final b64 = rxFrame?['frame_b64']?.toString() ?? '';
      if (b64.isNotEmpty) {
        _speaker = rxFrame?['sender_fingerprint']?.toString();
        _speakerTimeout?.cancel();
        _speakerTimeout = Timer(const Duration(milliseconds: 650), () {
          _speaker = null;
          _callsNotifier.value++;
        });
        unawaited(mediaBridge.playCallAudioFrame(b64));
      }
    }
  }

  void _onControllerChanged() {
    final acct = controller.activeAccount;
    final session = acct == null || acct.locked
        ? null
        : (acct.accountId, acct.sessionGeneration);
    if (session != _hostSession) {
      cohereNanoService.cancelPending();
      _clearTranscriptionQueue('session_changed');
      // Immediately clear decoded decrypted images & thumbnails from GPU/RAM on
      // every vault lock, logout, or account switch (Alert #12).
      assetCache.clear();
      final imgCache = PaintingBinding.instance.imageCache;
      imgCache.clear();
      imgCache.clearLiveImages();
      _hostSession = session;
      _lastAutoAttachment = null;
      _autoTranscribe = false;
      _prefsLoadedForAccountId = null;
      _pttCallId = null;
      _wifiDirectEnabled = false;
    }
    if (controller.activeCall?.callId != _pttCallId ||
        controller.activeCall?.muted == true) {
      _pttCallId = null;
    }
    if (acct == null || controller.isAccountLocked) {
      _inactivityLockTimer?.cancel();
      _inactivityLockTimer = null;
      unawaited(mediaBridge.stopAudioPlayback());
      unawaited(mediaBridge.setWalkieTalkiePtt(false));
      if (_lastUnreadCount != 0) {
        _lastUnreadCount = 0;
        unawaited(mediaBridge.setUnreadBadge(0));
        unawaited(mediaBridge.updateTrayStatus(unread: 0, locked: true));
      }
    } else {
      final curSvcUrl = controller.endpoints.serviceUrl.trim();
      if (_prefsLoadedForAccountId != acct.accountId) {
        _prefsLoadedForAccountId = acct.accountId;
        _userStatus = null;
        _avatarPath = null;
        _lastRegisteredUpKey = null;
        _lastObservedServiceUrl = curSvcUrl;
        _discoveredNsdPeers.clear();
        unawaited(_loadPersistedPreferences(acct.accountId));
        _reconcileUnifiedPush();
      } else if (curSvcUrl != _lastObservedServiceUrl) {
        _lastObservedServiceUrl = curSvcUrl;
        _reconcileUnifiedPush();
      }
      final unread = controller.totalUnreadCount;
      if (unread != _lastUnreadCount) {
        final increased = unread > _lastUnreadCount;
        _lastUnreadCount = unread;
        unawaited(mediaBridge.setUnreadBadge(unread));
        unawaited(mediaBridge.updateTrayStatus(unread: unread, locked: false));
        if (increased) {
          final latestUnread = controller.allConversations
              .where((c) => c.unreadCount > 0 && !c.muted && !c.archived)
              .fold<ConversationSummary?>(
                null,
                (best, cur) =>
                    best == null || cur.lastActivityMs > best.lastActivityMs
                    ? cur
                    : best,
              );
          unawaited(
            mediaBridge.showMessageNotification(
              title: strings.t('微联新消息', 'New RelayChat Message'),
              body: strings.t(
                '你有 $unread 条未读加密消息',
                'You have $unread unread encrypted message(s)',
              ),
              conversationId: latestUnread?.conversationId,
            ),
          );
        }
      }
    }
    final incoming = controller.incomingCall;
    if (incoming?.callId != _lastSyncedCallId) {
      final prevCallId = _lastSyncedCallId;
      _lastSyncedCallId = incoming?.callId;
      unawaited(
        mediaBridge.syncIncomingCallSystemUi(
          incoming,
          dismissedCallId: prevCallId,
        ),
      );
    }
    final activeCall = (acct != null && !controller.isAccountLocked)
        ? controller.activeCall
        : null;
    final proxyActive = controller.proxyUrl.trim().isNotEmpty;
    if (proxyActive != _lastProxyActive) {
      _lastProxyActive = proxyActive;
      if (proxyActive) {
        // Immediately close any already-initialized Sentry SDK AND cancel any
        // in-flight direct HuggingFace ASR model download when Tor/SOCKS5 proxy
        // is enabled at runtime so zero direct WAN traffic leaks (Round-2 #4 / Round-3 #10).
        cancelAsrModelDownload();
        unawaited(
          RelayChatDiagnosticsLog.configureNativeCrashCapture(
            enabled: false,
            dsn: '',
            proxyActive: true,
          ),
        );
      } else if (_crashReportingOptIn && _glitchtipDsn.isNotEmpty) {
        unawaited(
          RelayChatDiagnosticsLog.configureNativeCrashCapture(
            enabled: true,
            dsn: _glitchtipDsn,
            proxyActive: false,
          ),
        );
      }
    }
    unawaited(livekitBridge.syncCall(activeCall, proxyActive: proxyActive));
    _syncCallAudioFallback(activeCall);
    final desiredBleMode = _computeEffectiveBleMode();
    if (proxyActive && _nsdActive) {
      // Stop LAN mDNS/NSD immediately whenever Tor/SOCKS5 proxy is active (Alert #7).
      _nsdActive = false;
      _discoveredNsdPeers.clear();
      unawaited(mediaBridge.stopNsdDiscovery());
    }
    if (desiredBleMode != _lastSyncedBleMode) {
      _lastSyncedBleMode = desiredBleMode;
      unawaited(bleBridge.syncWithMode(desiredBleMode));
      if (desiredBleMode == 'off') {
        _wifiDirectEnabled = false;
        _discoveredNsdPeers.clear();
        _nsdActive = false;
        unawaited(mediaBridge.stopNsdDiscovery());
      } else if (!_appBackgroundedNotifier.value &&
          !_nsdActive &&
          !proxyActive) {
        _nsdActive = true;
        final udpAddr = controller.mesh.localUdpAddr ?? '';
        final colonIdx = udpAddr.lastIndexOf(':');
        final boundPort = colonIdx != -1
            ? int.tryParse(udpAddr.substring(colonIdx + 1))
            : null;
        unawaited(mediaBridge.startNsdDiscovery(port: boundPort));
      }
    }

    // Propagate ONLY the fine-grained slices whose underlying domain revision
    // actually advanced, so unaffected subtrees skip rebuild entirely.
    if (controller.accountRev != _lastAccountRev) {
      _lastAccountRev = controller.accountRev;
      _accountNotifier.value++;
    }
    if (controller.conversationsRev != _lastConversationsRev) {
      _lastConversationsRev = controller.conversationsRev;
      _conversationsNotifier.value++;
    }
    if (controller.timelineRev != _lastTimelineRev) {
      bleBridge.wakeOutbound();
      _lastTimelineRev = controller.timelineRev;
      unawaited(_maybeTranscribe());
      _timelineNotifier.value++;
    }
    if (controller.callsRev != _lastCallsRev) {
      bleBridge.wakeOutbound();
      _lastCallsRev = controller.callsRev;
      _callsNotifier.value++;
    }
    if (controller.meshPeersRev != _lastMeshPeersRev) {
      _lastMeshPeersRev = controller.meshPeersRev;
      _meshPeersNotifier.value++;
    }
    if (controller.transfersRev != _lastTransfersRev) {
      _lastTransfersRev = controller.transfersRev;
      _transfersNotifier.value++;
    }
    if (controller.statusRev != _lastStatusRev) {
      _lastStatusRev = controller.statusRev;
      _statusNotifier.value++;
    }
    _accountBusyNotifier.value = controller.busy;
    _syncShellSlice();
    notifyListeners();
  }

  void _handleSystemCallAction(Map<String, dynamic> event) {
    final action = (event['action'] ?? event['event'] ?? '').toString();
    final callId = event['call_id']?.toString() ?? '';
    switch (action) {
      case 'answer':
        if (controller.activeAccount != null &&
            !controller.isAccountLocked &&
            controller.incomingCall != null &&
            (callId.isEmpty || controller.incomingCall!.callId == callId)) {
          unawaited(controller.acceptIncomingCall());
        }
      case 'reject':
        if (controller.incomingCall != null &&
            (callId.isEmpty || controller.incomingCall!.callId == callId)) {
          unawaited(controller.declineIncomingCall());
        }
      case 'end':
        if (controller.incomingCall != null &&
            (callId.isEmpty || controller.incomingCall!.callId == callId)) {
          unawaited(controller.declineIncomingCall());
        } else {
          final active = controller.activeCall;
          if (active != null && (callId.isEmpty || active.callId == callId)) {
            unawaited(controller.endCall(active.callId));
          }
        }
      case 'mute':
        if (controller.activeAccount == null || controller.isAccountLocked) {
          return;
        }
        final muted = event['muted'] == true;
        final active = controller.activeCall;
        if (active != null && (callId.isEmpty || active.callId == callId)) {
          unawaited(controller.setCallMuteExplicit(active.callId, muted));
        }
    }
  }

  void _onHostPowerStateChanged(
    ({bool powerSave, bool? charging, String thermalState}) event,
  ) {
    final prevLow = _lowBatteryMode;
    final prevThermal = _thermalState;
    _thermalState = event.thermalState;
    _lowBatteryMode = event.powerSave || isThermalThrottled;
    if (isThermalThrottled) {
      cohereNanoService.releaseIdleModels();
      if (_nsdActive) {
        _nsdActive = false;
        unawaited(mediaBridge.stopNsdDiscovery());
      }
    }
    final effectiveMode = _computeEffectiveBleMode();
    if (effectiveMode != _lastSyncedBleMode) {
      _lastSyncedBleMode = effectiveMode;
      unawaited(bleBridge.syncWithMode(effectiveMode));
    }
    if (prevLow != _lowBatteryMode || prevThermal != _thermalState) {
      _statusNotifier.value++;
      notifyListeners();
    }
  }

  String _computeEffectiveBleMode() {
    if (controller.activeAccount == null ||
        controller.isAccountLocked ||
        !controller.mesh.enabled) {
      return 'off';
    }
    final raw = controller.mesh.mode;
    // Automatically step normal foreground BLE down to low-power background
    // duty cycle when backgrounded, <=20% battery, OS Battery Saver, or severe
    // thermal pressure — while never throttling explicit emergency SOS mode.
    if ((_appBackgroundedNotifier.value ||
            _lowBatteryMode ||
            isThermalThrottled) &&
        raw == 'foreground') {
      return 'background';
    }
    return raw;
  }

  /// Coordinates mobile battery & RAM savings on app pause/resume (#56):
  /// - Elongates FFI event-pump sleep (5s -> 25s, 100x fewer idle wakeups)
  /// - Steps active foreground BLE down to low-power background duty cycle
  /// - Raises idle BLE GATT drain ceiling from 15s -> 60s in background
  /// - Pauses NSD LAN discovery while backgrounded
  /// - Unloads idle 228-339 MB native ASR model weights + inactive timelines
  /// - Refreshes mobile battery/power-save/thermal state on resume
  Future<void> setAppBackgrounded(bool backgrounded) async {
    if (_appBackgroundedNotifier.value == backgrounded) return;
    _appBackgroundedNotifier.value = backgrounded;
    controller.gateway.setAppBackgrounded(backgrounded);
    bleBridge.setBackgrounded(backgrounded);

    if (backgrounded) {
      _inactivityLockTimer?.cancel();
      _inactivityLockTimer = null;
      cohereNanoService.releaseIdleModels();
      controller.evictInactiveTimelines(keepMax: 4);
      if (_nsdActive) {
        _nsdActive = false;
        unawaited(mediaBridge.stopNsdDiscovery());
      }
      // Signal/WhatsApp mobile pattern (#56): suspend persistent Nostr relay
      // WebSockets after a short grace period so cellular modems enter deep
      // sleep (push / JobScheduler handles background wakeups). Never suspend
      // while an active E2EE voice/video call is running.
      _nostrSuspendTimer?.cancel();
      if (bleBridge.isSupportedMobilePlatform) {
        _nostrSuspendTimer = Timer(nostrBackgroundSuspendGrace, () {
          if (_appBackgroundedNotifier.value && controller.activeCall == null) {
            _nostrSuspendedForBackground = true;
            unawaited(
              controller.gateway
                  .setEnginePowerState(backgrounded: true)
                  .catchError((Object _) {}),
            );
          }
        });
      }
    } else {
      _nostrSuspendTimer?.cancel();
      _nostrSuspendTimer = null;
      if (_nostrSuspendedForBackground) {
        _nostrSuspendedForBackground = false;
        unawaited(
          controller.gateway
              .setEnginePowerState(backgrounded: false)
              .then<void>((_) async {
                await controller.flushPendingOutbox();
              })
              .catchError((Object _) {}),
        );
      }
      final pct = await mediaBridge.batteryPercent();
      final powerSave = await mediaBridge.isPowerSaveMode();
      _thermalState = await mediaBridge.getThermalState();
      _lowBatteryMode =
          powerSave || isThermalThrottled || (pct != null && pct <= 20);
    }

    final effectiveMode = _computeEffectiveBleMode();
    if (effectiveMode != _lastSyncedBleMode) {
      _lastSyncedBleMode = effectiveMode;
      await bleBridge.syncWithMode(effectiveMode);
    }
    if (!backgrounded &&
        effectiveMode != 'off' &&
        !_nsdActive &&
        controller.proxyUrl.trim().isEmpty) {
      _nsdActive = true;
      final udpAddr = controller.mesh.localUdpAddr ?? '';
      final colonIdx = udpAddr.lastIndexOf(':');
      final boundPort = colonIdx != -1
          ? int.tryParse(udpAddr.substring(colonIdx + 1))
          : null;
      unawaited(mediaBridge.startNsdDiscovery(port: boundPort));
    }
  }

  /// Responds to OS memory-pressure notifications (`didHaveMemoryPressure`, #56)
  /// by reclaiming decoded thumbnails, GPU image textures, and idle ASR RAM.
  void handleMemoryPressure() {
    UiAssetCache.shared.clear();
    controller.evictInactiveTimelines(keepMax: 1);
    final imageCache = PaintingBinding.instance.imageCache;
    imageCache.clear();
    imageCache.clearLiveImages();
    cohereNanoService.releaseIdleModels();
  }

  Future<void> setMeshMode(
    String mode, {
    List<String> peerUdpAddrs = const [],
  }) async {
    if (mode != 'off') {
      final granted = await mediaBridge.requestPermissions('bluetooth');
      if (!granted) return;
    }
    await controller.configureMesh(mode: mode, peerUdpAddrs: peerUdpAddrs);
    final effectiveMode = _computeEffectiveBleMode();
    if (effectiveMode != _lastSyncedBleMode) {
      _lastSyncedBleMode = effectiveMode;
      await bleBridge.syncWithMode(effectiveMode);
    }
  }

  @override
  void dispose() {
    _inactivityLockTimer?.cancel();
    _inactivityLockTimer = null;
    _nostrSuspendTimer?.cancel();
    _nostrSuspendTimer = null;
    _appBackgroundedNotifier.dispose();
    controller.removeListener(_onControllerChanged);
    _speakerTimeout?.cancel();
    _hostSession = null;
    _autoTranscribe = false;
    unawaited(_reminderSub.cancel());
    cohereNanoService.cancelActiveDownload();
    cohereNanoService.cancelPending();
    _clearTranscriptionQueue('session_changed');
    livekitBridge.removeListener(_onLiveKitChanged);
    livekitBridge.dispose();
    unawaited(mediaBridge.stopCallAudioStream());
    unawaited(mediaBridge.stopAudioPlayback());
    mediaBridge.dispose();
    unawaited(_callAudioSub?.cancel() ?? Future<void>.value());
    unawaited(_callkitEventSub?.cancel() ?? Future<void>.value());
    unawaited(_nsdSub?.cancel() ?? Future<void>.value());
    unawaited(_upSub?.cancel() ?? Future<void>.value());
    unawaited(_wakeSub?.cancel() ?? Future<void>.value());
    unawaited(_powerStateSub?.cancel() ?? Future<void>.value());
    unawaited(mediaBridge.stopNsdDiscovery());
    unawaited(bleBridge.stop());
    _themeModeNotifier.dispose();
    _visualStyleNotifier.dispose();
    _fontScaleNotifier.dispose();
    _shellNotifier.dispose();
    _accountNotifier.dispose();
    _conversationsNotifier.dispose();
    _timelineNotifier.dispose();
    _callsNotifier.dispose();
    _meshPeersNotifier.dispose();
    _transfersNotifier.dispose();
    _statusNotifier.dispose();
    _accountBusyNotifier.dispose();
    super.dispose();
  }
}
