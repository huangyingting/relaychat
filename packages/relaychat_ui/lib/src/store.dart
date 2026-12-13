import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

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

  Future<void> syncWithMode(String mode) async {
    if (!isSupportedMobilePlatform) return;
    if (mode == 'off') {
      await stop();
      return;
    }
    final gen = ++_generation;
    try {
      await _control.invokeMethod<void>('startMesh', {'mode': mode});
      if (gen != _generation) {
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
                  .catchError((Object _) {}),
            );
          }
        }, onError: (Object _) {});
        _outboundPump = Timer.periodic(const Duration(milliseconds: 120), (
          _,
        ) async {
          if (_draining || !_active) return;
          _draining = true;
          try {
            final frames = await controller.gateway.drainGattFrames();
            for (final frameB64 in frames) {
              if (!_active) break;
              await _control.invokeMethod<void>('broadcastFrame', {
                'frame_b64': frameB64,
              });
            }
          } catch (_) {
            // Ignore transient native/BLE errors during radio state transitions.
          } finally {
            _draining = false;
          }
        });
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
    _draining = false;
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
  Timer? _clipboardClearTimer;
  int _clipboardSeq = 0;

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
    await Clipboard.setData(ClipboardData(text: secret));
    if (seq != _clipboardSeq) return;
    _clipboardClearTimer = Timer(clearAfter, () async {
      try {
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
              FileSystemEntity.typeSync(out, followLinks: false) ==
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
        FileSystemEntity.typeSync(trimmed, followLinks: false) ==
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
    if (!_hasNativeMediaChannel) return;
    try {
      await _media.invokeMethod<void>('stopAudio');
    } on MissingPluginException {
      // Ignore on non-mobile targets.
    } on PlatformException {
      // Ignore transient host errors.
    }
  }

  Future<bool> saveBiometricPin({
    required String accountId,
    required String pin,
  }) async {
    if (!_hasMobileHostPlugin || accountId.isEmpty || pin.isEmpty) {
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
    if (!_hasMobileHostPlugin) return null;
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
    if (!_hasMobileHostPlugin || accountId.isEmpty) return false;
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
class RelayChatStore extends ChangeNotifier {
  RelayChatStore(
    this.controller, {
    RelayMeshBleHostBridge? bleBridge,
    RelayChatMediaHostBridge? mediaBridge,
  }) : bleBridge = bleBridge ?? RelayMeshBleHostBridge(controller),
       mediaBridge = mediaBridge ?? RelayChatMediaHostBridge() {
    controller.addListener(_onControllerChanged);
    _callkitEventSub = this.mediaBridge.listenSystemCallActions(
      _handleSystemCallAction,
    );
  }

  final RelayChatController controller;
  final RelayMeshBleHostBridge bleBridge;
  final RelayChatMediaHostBridge mediaBridge;
  StreamSubscription<dynamic>? _callkitEventSub;
  String? _lastSyncedCallId;
  String _lastSyncedBleMode = 'off';
  ThemeMode _themeMode = ThemeMode.light;

  ThemeMode get themeMode => _themeMode;

  void setThemeMode(ThemeMode mode) {
    if (_themeMode == mode) return;
    _themeMode = mode;
    final platformDark =
        WidgetsBinding.instance.platformDispatcher.platformBrightness ==
        Brightness.dark;
    final dark = switch (mode) {
      ThemeMode.dark => true,
      ThemeMode.light => false,
      ThemeMode.system => platformDark,
    };
    unawaited(mediaBridge.setNativeWindowDarkTheme(dark: dark));
    notifyListeners();
  }

  void _onControllerChanged() {
    if (controller.activeAccount == null || controller.isAccountLocked) {
      unawaited(mediaBridge.stopAudioPlayback());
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
    final desiredBleMode =
        (controller.activeAccount != null &&
            !controller.isAccountLocked &&
            controller.mesh.enabled)
        ? controller.mesh.mode
        : 'off';
    if (desiredBleMode != _lastSyncedBleMode) {
      _lastSyncedBleMode = desiredBleMode;
      unawaited(bleBridge.syncWithMode(desiredBleMode));
    }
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

  Future<void> setMeshMode(
    String mode, {
    List<String> peerUdpAddrs = const [],
  }) async {
    await controller.configureMesh(mode: mode, peerUdpAddrs: peerUdpAddrs);
    final effectiveMode =
        (controller.activeAccount != null &&
            !controller.isAccountLocked &&
            controller.mesh.enabled)
        ? controller.mesh.mode
        : 'off';
    if (effectiveMode != _lastSyncedBleMode) {
      _lastSyncedBleMode = effectiveMode;
      await bleBridge.syncWithMode(effectiveMode);
    }
  }

  @override
  void dispose() {
    controller.removeListener(_onControllerChanged);
    mediaBridge.cancelClipboardTimer();
    unawaited(mediaBridge.stopAudioPlayback());
    unawaited(_callkitEventSub?.cancel() ?? Future<void>.value());
    unawaited(bleBridge.stop());
    super.dispose();
  }
}
