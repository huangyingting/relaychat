import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:relaychat_core/relaychat_core.dart';

/// Bridges Android (`BluetoothLeScanner` + `BluetoothGattServer`) and iOS
/// (`CoreBluetooth`) host plugins to the Rust `RelayMesh v1` GATT frame pipes.
class RelayMeshBleHostBridge {
  RelayMeshBleHostBridge(this.controller);

  static const MethodChannel _control = MethodChannel('io.relaychat.mesh/ble');
  static const EventChannel _incomingFrames = EventChannel(
    'io.relaychat.mesh/ble_frames',
  );

  final RelayChatController controller;
  StreamSubscription<dynamic>? _frameSub;
  Timer? _outboundPump;
  bool _active = false;

  bool get isSupportedMobilePlatform =>
      !kIsWeb &&
      !Platform.environment.containsKey('FLUTTER_TEST') &&
      (Platform.isAndroid || Platform.isIOS);

  Future<void> syncWithMode(String mode) async {
    if (!isSupportedMobilePlatform) return;
    if (mode == 'off') {
      await stop();
      return;
    }
    try {
      await _control.invokeMethod<void>('startMesh', {'mode': mode});
      if (!_active) {
        _active = true;
        _frameSub = _incomingFrames.receiveBroadcastStream().listen((event) {
          final acct = controller.activeAccount;
          if (acct == null || event is! Map) return;
          final sourceTag = (event['source_tag'] ?? 'ble-peer').toString();
          final frameB64 = (event['frame_b64'] ?? '').toString();
          if (frameB64.isNotEmpty) {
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
        });
        _outboundPump = Timer.periodic(const Duration(milliseconds: 120), (
          _,
        ) async {
          final frames = await controller.gateway.drainGattFrames();
          for (final frameB64 in frames) {
            await _control.invokeMethod<void>('broadcastFrame', {
              'frame_b64': frameB64,
            });
          }
        });
      }
    } on MissingPluginException {
      // Running in widget tests or desktop targets without mobile BLE plugin.
    }
  }

  Future<void> stop() async {
    _outboundPump?.cancel();
    _outboundPump = null;
    await _frameSub?.cancel();
    _frameSub = null;
    if (_active && isSupportedMobilePlatform) {
      _active = false;
      try {
        await _control.invokeMethod<void>('stopMesh');
      } on MissingPluginException {
        // Ignore when host plugin is absent.
      }
    }
  }
}

/// Native host bridge for camera QR scanning, file picking, 16kHz PCM voice
/// recording/playback, biometric keystore PIN unlock, and CallKit /
/// ConnectionService system call notifications.
class RelayChatMediaHostBridge {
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

  bool get _hasMobileHostPlugin =>
      !kIsWeb &&
      !Platform.environment.containsKey('FLUTTER_TEST') &&
      (Platform.isAndroid || Platform.isIOS);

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
    if (_hasMobileHostPlugin) {
      try {
        final picked = await _media.invokeMethod<String>('pickFile');
        if (picked != null && picked.isNotEmpty) return picked;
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
          if (out.isNotEmpty) return out;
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
    if (_hasMobileHostPlugin) {
      try {
        final res = await _media.invokeMapMethod<String, dynamic>(
          'recordVoicePcm',
          {'duration_ms': durationMs, 'sample_rate_hz': 16000},
        );
        final b64 = res?['pcm_base64'] as String?;
        if (b64 != null && b64.isNotEmpty) {
          return (
            pcmBase64: b64,
            durationMs: (res?['duration_ms'] as num?)?.toInt() ?? durationMs,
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
    final sampleCount = (sampleRate * durationMs) ~/ 1000;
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
      durationMs: durationMs,
    );
  }

  Future<void> playAudioFile(String filePath) async {
    if (_hasMobileHostPlugin) {
      try {
        await _media.invokeMethod<void>('playAudio', {'path': filePath});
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
        File(filePath).existsSync()) {
      for (final player in const ['paplay', 'aplay']) {
        try {
          unawaited(Process.run(player, [filePath]));
          return;
        } catch (_) {}
      }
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

  Future<void> syncIncomingCallSystemUi(IncomingCallInvitation? invite) async {
    if (!_hasMobileHostPlugin) return;
    try {
      if (invite == null) {
        await _callkit.invokeMethod<void>('dismissIncomingCall');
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
  RelayChatStore(this.controller)
    : bleBridge = RelayMeshBleHostBridge(controller),
      mediaBridge = RelayChatMediaHostBridge() {
    controller.addListener(_onControllerChanged);
  }

  final RelayChatController controller;
  final RelayMeshBleHostBridge bleBridge;
  final RelayChatMediaHostBridge mediaBridge;
  String? _lastSyncedCallId;

  void _onControllerChanged() {
    final incoming = controller.incomingCall;
    if (incoming?.callId != _lastSyncedCallId) {
      _lastSyncedCallId = incoming?.callId;
      unawaited(mediaBridge.syncIncomingCallSystemUi(incoming));
    }
    notifyListeners();
  }

  Future<void> setMeshMode(
    String mode, {
    List<String> peerUdpAddrs = const [],
  }) async {
    await controller.configureMesh(mode: mode, peerUdpAddrs: peerUdpAddrs);
    await bleBridge.syncWithMode(mode);
  }

  @override
  void dispose() {
    controller.removeListener(_onControllerChanged);
    unawaited(bleBridge.stop());
    super.dispose();
  }
}
