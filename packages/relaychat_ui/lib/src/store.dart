import 'dart:async';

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
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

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

/// Flutter [ChangeNotifier] binding [RelayChatController] to declarative Material 3 widgets.
class RelayChatStore extends ChangeNotifier {
  RelayChatStore(this.controller)
    : bleBridge = RelayMeshBleHostBridge(controller) {
    controller.addListener(_onControllerChanged);
  }

  final RelayChatController controller;
  final RelayMeshBleHostBridge bleBridge;

  void _onControllerChanged() {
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
