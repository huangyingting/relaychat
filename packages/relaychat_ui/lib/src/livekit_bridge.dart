import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:relaychat_core/relaychat_core.dart';

/// Fail-closed LiveKit WebRTC E2EE (SFrame AES-GCM) session bridge (#7).
///
/// Connects automatically when an active Nostr/Marmot [CallSessionView] carries a
/// real `sfuUrl` + `joinToken`, seeds [lk.BaseKeyProvider] with `discardFrameWhenCryptorNotReady: true`
/// from the call's epoch key material, ratchets the SFrame key whenever [CallSessionView.keyEpoch]
/// advances, and exposes live local & remote [lk.VideoTrack] instances for [lk.VideoTrackRenderer].
class RelayChatLiveKitBridge extends ChangeNotifier {
  RelayChatLiveKitBridge({this.enabled = true});

  final bool enabled;
  lk.Room? _room;
  lk.EventsListener<lk.RoomEvent>? _listener;
  lk.BaseKeyProvider? _keyProvider;
  String? _activeCallId;
  CallSessionView? _desiredCall;
  int _connectGen = 0;
  int _lastKeyEpoch = 0;
  bool _lastMuted = false;
  bool _lastCamera = false;
  lk.CameraPosition _cameraPosition = lk.CameraPosition.front;
  bool _connecting = false;
  bool _connected = false;
  bool _disposed = false;
  String? _failedCallId;
  bool _failedDueToProxy = false;
  String? _statusNote;

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  bool get isConnected => _connected;
  bool get isConnecting => _connecting;
  String? get failedCallId => _failedCallId;
  String? get statusNote => _statusNote;
  lk.CameraPosition get cameraPosition => _cameraPosition;

  lk.LocalVideoTrack? get localVideoTrack {
    final pubs = _room?.localParticipant?.videoTrackPublications;
    if (pubs == null) return null;
    for (final pub in pubs) {
      final track = pub.track;
      if (track is lk.LocalVideoTrack && !pub.muted) {
        return track;
      }
    }
    return null;
  }

  List<({String identity, lk.RemoteVideoTrack track})> get remoteVideoTracks {
    final room = _room;
    if (room == null) return const [];
    final out = <({String identity, lk.RemoteVideoTrack track})>[];
    for (final p in room.remoteParticipants.values) {
      for (final pub in p.videoTrackPublications) {
        final track = pub.track;
        // Never render unencrypted tracks in mandatory E2EE calls.
        if (track is lk.RemoteVideoTrack &&
            !pub.muted &&
            pub.encryptionType != lk.EncryptionType.kNone) {
          out.add((identity: p.identity, track: track));
        }
      }
    }
    return out;
  }

  static bool isConnectableSfuUrl(String? raw) {
    final s = raw?.trim() ?? '';
    if (s.isEmpty) return false;
    final uri = Uri.tryParse(s);
    if (uri == null || uri.host.isEmpty) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'wss' && scheme != 'ws') return false;
    final host = uri.host.toLowerCase();
    // Skip RFC-2606 / placeholder test hosts so offline/unit tests never stall.
    if (host.endsWith('.example') || host.endsWith('.invalid')) {
      return false;
    }
    return true;
  }

  static String deriveEpochKeyMaterial(CallSessionView call) {
    // Prefer dedicated domain-separated HKDF SFrame key derived inside Rust from
    // `media_secret` (independent of public `keyFingerprint`, Alert #15).
    final dedicated = call.sframeKeyB64?.trim() ?? '';
    if (dedicated.isNotEmpty) {
      return 'relaychat-sframe-v2:${call.callId}:${call.keyEpoch}:$dedicated';
    }
    final cap = call.invitationCapability?.trim() ?? '';
    return 'relaychat-sframe-v1:${call.callId}:${call.keyEpoch}:${call.keyFingerprint}:$cap';
  }

  Future<void> syncCall(
    CallSessionView? call, {
    bool proxyActive = false,
  }) async {
    if (!enabled || _disposed) return;
    _desiredCall = call;
    // Block direct WebRTC SFU connections when Tor/SOCKS5 proxy is configured to prevent IP leaks.
    if (proxyActive) {
      if (_room != null || _activeCallId != null || _connecting) {
        await disconnect();
      }
      if (call != null) {
        _failedCallId = call.callId;
        _failedDueToProxy = true;
        _statusNote = 'LiveKit blocked while SOCKS5/Tor proxy is active';
        _safeNotify();
      }
      return;
    }
    if (_failedDueToProxy) {
      _failedCallId = null;
      _failedDueToProxy = false;
    }
    if (call == null ||
        !isConnectableSfuUrl(call.sfuUrl) ||
        (call.joinToken?.trim().isEmpty ?? true)) {
      if (_room != null ||
          _activeCallId != null ||
          _connecting ||
          _failedCallId != null ||
          _statusNote != null) {
        await disconnect();
      }
      return;
    }

    if (_activeCallId != call.callId) {
      if (_failedCallId == call.callId) return;
      await _connect(call);
      return;
    }

    if (_room == null || !_connected) return;
    await _applyLiveState(call);
  }

  Future<void> _applyLiveState(CallSessionView call) async {
    final room = _room;
    if (room == null || !_connected || _disposed) return;
    if (call.keyEpoch != _lastKeyEpoch && _keyProvider != null) {
      _lastKeyEpoch = call.keyEpoch;
      final idx = call.keyEpoch % 16;
      try {
        await _keyProvider!.setSharedKey(
          deriveEpochKeyMaterial(call),
          keyIndex: idx,
        );
        await room.e2eeManager?.setKeyIndex(idx);
      } catch (_) {}
    }
    if (call.muted != _lastMuted) {
      _lastMuted = call.muted;
      try {
        await room.localParticipant?.setMicrophoneEnabled(!call.muted);
      } catch (_) {}
    }
    if (call.cameraEnabled != _lastCamera) {
      _lastCamera = call.cameraEnabled;
      try {
        await room.localParticipant?.setCameraEnabled(
          call.cameraEnabled,
          cameraCaptureOptions: lk.CameraCaptureOptions(
            cameraPosition: _cameraPosition,
          ),
        );
      } catch (_) {}
      _safeNotify();
    }
  }

  Future<void> switchCamera() async {
    final track = localVideoTrack;
    if (track == null || _disposed) return;
    _cameraPosition = _cameraPosition == lk.CameraPosition.front
        ? lk.CameraPosition.back
        : lk.CameraPosition.front;
    try {
      await track.setCameraPosition(_cameraPosition);
    } catch (_) {}
    _safeNotify();
  }

  Future<void> _connect(CallSessionView call) async {
    final gen = ++_connectGen;
    _activeCallId = call.callId;
    _connecting = true;
    _connected = false;
    _statusNote = 'Connecting E2EE SFU…';
    await _disposeRoom();
    if (gen != _connectGen || _disposed) return;

    final url = call.sfuUrl!.trim();
    final token = call.joinToken!.trim();
    _lastKeyEpoch = call.keyEpoch;
    _lastMuted = call.muted;
    _lastCamera = call.cameraEnabled;
    _safeNotify();

    lk.Room? localRoom;
    lk.EventsListener<lk.RoomEvent>? localListener;
    lk.BaseKeyProvider? localKp;
    try {
      final idx = call.keyEpoch % 16;
      final kp = await lk.BaseKeyProvider.create(
        sharedKey: true,
        discardFrameWhenCryptorNotReady: true,
      );
      localKp = kp;
      await kp.setSharedKey(deriveEpochKeyMaterial(call), keyIndex: idx);
      if (gen != _connectGen || _disposed) {
        try {
          await kp.keyProvider.dispose();
        } catch (_) {}
        return;
      }

      final room = lk.Room(
        roomOptions: lk.RoomOptions(
          adaptiveStream: true,
          dynacast: true,
          e2eeOptions: lk.E2EEOptions(keyProvider: kp),
        ),
      );
      localRoom = room;
      final listener = room.createListener();
      localListener = listener;
      listener
        ..on<lk.RoomDisconnectedEvent>((_) {
          if (gen != _connectGen || _disposed) return;
          _connected = false;
          _activeCallId = null;
          _statusNote = 'SFU disconnected';
          _safeNotify();
        })
        ..on<lk.TrackPublishedEvent>((ev) {
          if (gen != _connectGen || _disposed) return;
          // Mandatory E2EE: only subscribe to tracks explicitly advertising encryption.
          if (ev.publication.encryptionType != lk.EncryptionType.kNone) {
            unawaited(ev.publication.subscribe().catchError((_) {}));
          }
        })
        ..on<lk.TrackSubscribedEvent>((ev) {
          if (gen != _connectGen || _disposed) return;
          if (ev.publication.encryptionType == lk.EncryptionType.kNone) {
            unawaited(ev.publication.unsubscribe().catchError((_) {}));
            return;
          }
          _safeNotify();
        })
        ..on<lk.TrackUnsubscribedEvent>((_) => _safeNotify())
        ..on<lk.LocalTrackPublishedEvent>((_) => _safeNotify())
        ..on<lk.LocalTrackUnpublishedEvent>((_) => _safeNotify())
        ..on<lk.ParticipantConnectedEvent>((_) => _safeNotify())
        ..on<lk.ParticipantDisconnectedEvent>((_) => _safeNotify());

      _keyProvider = kp;
      _room = room;
      _listener = listener;

      await room
          .connect(
            url,
            token,
            connectOptions: const lk.ConnectOptions(autoSubscribe: false),
          )
          .timeout(const Duration(seconds: 8));
      if (gen != _connectGen || _disposed) {
        try {
          await listener.dispose();
        } catch (_) {}
        try {
          await room.disconnect();
        } catch (_) {}
        try {
          await room.dispose();
        } catch (_) {}
        try {
          await kp.keyProvider.dispose();
        } catch (_) {}
        return;
      }
      _connected = true;
      _connecting = false;
      _failedCallId = null;
      _failedDueToProxy = false;
      _statusNote = 'LiveKit E2EE Connected';
      await room.e2eeManager?.setKeyIndex(idx);
      // Subscribe only to already-published E2EE remote tracks.
      for (final p in room.remoteParticipants.values) {
        for (final pub in p.trackPublications.values) {
          if (pub.encryptionType != lk.EncryptionType.kNone &&
              !pub.subscribed) {
            unawaited(pub.subscribe().catchError((_) {}));
          }
        }
      }
      final latestForMic = (_desiredCall?.callId == call.callId)
          ? _desiredCall!
          : call;
      _lastMuted = latestForMic.muted;
      await room.localParticipant
          ?.setMicrophoneEnabled(!latestForMic.muted)
          .catchError((_) => null);
      if (gen != _connectGen || _disposed) return;
      // Re-read desired state AFTER await so disabling camera mid-connect never publishes video.
      final latestForCam = (_desiredCall?.callId == call.callId)
          ? _desiredCall!
          : call;
      _lastCamera = latestForCam.cameraEnabled;
      if (latestForCam.cameraEnabled) {
        await room.localParticipant
            ?.setCameraEnabled(
              true,
              cameraCaptureOptions: lk.CameraCaptureOptions(
                cameraPosition: _cameraPosition,
              ),
            )
            .catchError((_) => null);
      }
      final latestFinal = (_desiredCall?.callId == call.callId)
          ? _desiredCall!
          : call;
      if (latestFinal.keyEpoch != _lastKeyEpoch ||
          latestFinal.muted != _lastMuted ||
          latestFinal.cameraEnabled != _lastCamera) {
        await _applyLiveState(latestFinal);
      }
      _safeNotify();
    } catch (_) {
      if (gen == _connectGen) {
        _connecting = false;
        _connected = false;
        _activeCallId = null;
        _failedCallId = call.callId;
        _failedDueToProxy = false;
        _statusNote = 'SFrame Fallback';
        await _disposeRoom();
        _safeNotify();
      } else {
        if (localListener != null) {
          try {
            await localListener.dispose();
          } catch (_) {}
        }
        if (localRoom != null) {
          try {
            await localRoom.disconnect();
          } catch (_) {}
          try {
            await localRoom.dispose();
          } catch (_) {}
        }
        if (localKp != null) {
          try {
            await localKp.keyProvider.dispose();
          } catch (_) {}
        }
      }
    }
  }

  Future<void> disconnect() async {
    _connectGen++;
    _activeCallId = null;
    _failedCallId = null;
    _failedDueToProxy = false;
    _connecting = false;
    _connected = false;
    _statusNote = null;
    await _disposeRoom();
    _safeNotify();
  }

  Future<void> _disposeRoom() async {
    final l = _listener;
    _listener = null;
    if (l != null) {
      await l.dispose();
    }
    final r = _room;
    _room = null;
    final kp = _keyProvider;
    _keyProvider = null;
    if (r != null) {
      try {
        await r.disconnect();
      } catch (_) {}
      try {
        await r.dispose();
      } catch (_) {}
    }
    if (kp != null) {
      try {
        await kp.keyProvider.dispose();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _connectGen++;
    unawaited(_disposeRoom());
    super.dispose();
  }
}
