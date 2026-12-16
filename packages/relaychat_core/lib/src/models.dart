// Immutable multi-plane domain models matching Rust `relaychat_nostr` FFI DTOs.

import 'dart:convert';
import 'dart:math' as math;

final RegExp _bidiOverrideControls = RegExp(
  r'[\u0000-\u001F\u007F\u200E\u200F\u202A-\u202E\u2066-\u2069]',
);

String _sanitizeDisplayLabel(String input) =>
    input.replaceAll(_bidiOverrideControls, '').trim();

int _nonNegativeInt(num? value, [int fallback = 0]) {
  final v = value?.toInt() ?? fallback;
  return v < 0 ? 0 : v;
}

String _truncateRunesMiddle(String input, {int head = 12, int tail = 6}) {
  final runes = input.runes.toList(growable: false);
  if (runes.length <= head + tail + 1) return input;
  return '${String.fromCharCodes(runes.take(head))}…'
      '${String.fromCharCodes(runes.skip(runes.length - tail))}';
}

class AccountSummary {
  const AccountSummary({
    required this.accountId,
    required this.kind,
    required this.sessionGeneration,
    required this.meshFingerprint,
    this.nostrPublicKey,
    this.npub,
    this.displayName,
    this.locked = false,
    this.hasPin = false,
    this.nip05,
    this.signerMode,
  });

  factory AccountSummary.fromJson(Map<String, dynamic> json) => AccountSummary(
        accountId: json['account_id'] as String? ?? '',
        kind: json['kind'] as String? ?? 'nostr',
        sessionGeneration: (json['session_generation'] as num?)?.toInt() ?? 1,
        meshFingerprint: json['mesh_fingerprint'] as String? ?? '',
        nostrPublicKey: json['nostr_public_key'] as String?,
        npub: json['npub'] as String?,
        displayName: json['display_name'] as String?,
        locked: json['locked'] as bool? ?? false,
        hasPin: json['has_pin'] as bool? ?? false,
        nip05: json['nip05'] as String?,
        signerMode: json['signer_mode'] as String?,
      );

  final String accountId;
  final String kind; // 'nostr' | 'local'
  final int sessionGeneration;
  final String meshFingerprint;
  final String? nostrPublicKey;
  final String? npub;
  final String? displayName;
  final bool locked;
  final bool hasPin;
  final String? nip05;
  final String? signerMode;

  bool get isNostr => kind == 'nostr' && nostrPublicKey != null;
  bool get isRemoteSigner =>
      signerMode == 'nip46' || signerMode == 'nip46_bunker';

  AccountSummary copyWith({
    int? sessionGeneration,
    String? displayName,
    bool? locked,
    bool? hasPin,
    String? nip05,
    String? signerMode,
  }) =>
      AccountSummary(
        accountId: accountId,
        kind: kind,
        sessionGeneration: sessionGeneration ?? this.sessionGeneration,
        meshFingerprint: meshFingerprint,
        nostrPublicKey: nostrPublicKey,
        npub: npub,
        displayName: displayName ?? this.displayName,
        locked: locked ?? this.locked,
        hasPin: hasPin ?? this.hasPin,
        nip05: nip05 ?? this.nip05,
        signerMode: signerMode ?? this.signerMode,
      );

  String get title {
    if (displayName != null) {
      final clean = _sanitizeDisplayLabel(displayName!);
      if (clean.isNotEmpty) return clean;
    }
    if (npub != null && npub!.runes.length > 16) {
      return _truncateRunesMiddle(npub!, head: 12, tail: 6);
    }
    if (meshFingerprint.runes.length >= 12) {
      final head = String.fromCharCodes(meshFingerprint.runes.take(12));
      return 'Mesh $head…';
    }
    return accountId;
  }

  String get primaryExternalId => nostrPublicKey ?? meshFingerprint;

  /// Returns `true` when [externalId] belongs to this account on any plane
  /// (Nostr hex pubkey, `npub`, or RelayMesh/BitChat fingerprint).
  bool ownsExternalId(String externalId) {
    final trimmed = externalId.trim();
    if (trimmed.isEmpty) return false;
    return trimmed == meshFingerprint ||
        (nostrPublicKey != null && trimmed == nostrPublicKey) ||
        (npub != null && trimmed == npub);
  }

  Map<String, Object?> toJson() => {
        'account_id': accountId,
        'kind': kind,
        'session_generation': sessionGeneration,
        'mesh_fingerprint': meshFingerprint,
        'locked': locked,
        'has_pin': hasPin,
        if (nostrPublicKey != null) 'nostr_public_key': nostrPublicKey,
        if (npub != null) 'npub': npub,
        if (displayName != null) 'display_name': displayName,
        if (nip05 != null) 'nip05': nip05,
        if (signerMode != null) 'signer_mode': signerMode,
      };
}

class EndpointConfig {
  const EndpointConfig({
    this.relays = const [],
    this.dmRelays = const [],
    this.blossomUrl = '',
    this.serviceUrl = '',
    this.callUrl = '',
  });

  factory EndpointConfig.fromJson(Map<String, dynamic> json) => EndpointConfig(
        relays: (json['relays'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        dmRelays: (json['dm_relays'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        blossomUrl: json['blossom_url'] as String? ?? '',
        serviceUrl: json['service_url'] as String? ?? '',
        callUrl: json['call_url'] as String? ?? '',
      );

  final List<String> relays;
  final List<String> dmRelays;
  final String blossomUrl;
  final String serviceUrl;
  final String callUrl;

  EndpointConfig copyWith({
    List<String>? relays,
    List<String>? dmRelays,
    String? blossomUrl,
    String? serviceUrl,
    String? callUrl,
  }) =>
      EndpointConfig(
        relays: relays ?? this.relays,
        dmRelays: dmRelays ?? this.dmRelays,
        blossomUrl: blossomUrl ?? this.blossomUrl,
        serviceUrl: serviceUrl ?? this.serviceUrl,
        callUrl: callUrl ?? this.callUrl,
      );

  Map<String, Object?> toJson() => {
        'relays': relays,
        'dm_relays': dmRelays,
        'blossom_url': blossomUrl,
        'service_url': serviceUrl,
        'call_url': callUrl,
      };
}

class CapabilitySet {
  const CapabilitySet({
    required this.plane,
    required this.authenticated,
    required this.features,
    required this.maxTextUtf8Bytes,
    required this.maxAttachmentBytes,
  });

  factory CapabilitySet.fromJson(Map<String, dynamic> json) => CapabilitySet(
        plane: json['plane'] as String? ?? 'nostr',
        authenticated: json['authenticated'] as bool? ?? false,
        features: (json['features'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        maxTextUtf8Bytes:
            (json['max_text_utf8_bytes'] as num?)?.toInt() ?? 4096,
        maxAttachmentBytes:
            (json['max_attachment_bytes'] as num?)?.toInt() ?? 0,
      );

  final String plane;
  final bool authenticated;
  final List<String> features;
  final int maxTextUtf8Bytes;
  final int maxAttachmentBytes;
}

class ConversationSummary {
  const ConversationSummary({
    required this.conversationId,
    required this.plane,
    required this.externalId,
    required this.cryptoSuite,
    required this.kind,
    required this.privacy,
    required this.encryptionEnabled,
    required this.title,
    required this.archived,
    required this.lastActivityMs,
    this.pinned = false,
    this.muted = false,
    this.unreadCount = 0,
    this.mlsEpoch,
  });

  factory ConversationSummary.fromJson(Map<String, dynamic> json) =>
      ConversationSummary(
        conversationId: json['conversation_id'] as String? ?? '',
        plane: json['plane'] as String? ?? 'nostr',
        externalId: json['external_id'] as String? ?? '',
        cryptoSuite: json['crypto_suite'] as String? ?? 'nip17',
        kind: json['kind'] as String? ?? 'direct',
        privacy: json['privacy'] as String? ?? 'encrypted',
        encryptionEnabled: json['encryption_enabled'] as bool? ?? true,
        title: json['title'] as String? ?? '',
        archived: json['archived'] as bool? ?? false,
        lastActivityMs: _nonNegativeInt(json['last_activity_ms'] as num?),
        pinned: json['pinned'] as bool? ?? false,
        muted: json['muted'] as bool? ?? false,
        unreadCount: _nonNegativeInt(json['unread_count'] as num?),
        mlsEpoch: (json['mls_epoch'] as num?)?.toInt(),
      );

  final String conversationId;
  final String plane; // 'nostr' | 'marmot' | 'relaymesh' | 'bitchat'
  final String externalId;
  final String cryptoSuite;
  final String kind; // 'direct' | 'group' | 'channel'
  final String privacy;
  final bool encryptionEnabled;
  final String title;
  final bool archived;
  final int lastActivityMs;
  final bool pinned;
  final bool muted;
  final int unreadCount;
  final int? mlsEpoch;

  ConversationSummary copyWith({
    String? title,
    bool? archived,
    int? lastActivityMs,
    bool? pinned,
    bool? muted,
    int? unreadCount,
    int? mlsEpoch,
  }) =>
      ConversationSummary(
        conversationId: conversationId,
        plane: plane,
        externalId: externalId,
        cryptoSuite: cryptoSuite,
        kind: kind,
        privacy: privacy,
        encryptionEnabled: encryptionEnabled,
        title: title ?? this.title,
        archived: archived ?? this.archived,
        lastActivityMs: lastActivityMs ?? this.lastActivityMs,
        pinned: pinned ?? this.pinned,
        muted: muted ?? this.muted,
        unreadCount: unreadCount ?? this.unreadCount,
        mlsEpoch: mlsEpoch ?? this.mlsEpoch,
      );

  String get displayTitle {
    final cleanTitle = _sanitizeDisplayLabel(title);
    if (cleanTitle.isNotEmpty) return cleanTitle;
    final cleanExt = _sanitizeDisplayLabel(externalId);
    if (cleanExt.runes.length > 16) {
      return _truncateRunesMiddle(cleanExt, head: 10, tail: 6);
    }
    return cleanExt.isEmpty ? conversationId : cleanExt;
  }

  String get protocolBadge => switch ((plane, cryptoSuite)) {
        ('nostr', 'nip17') => 'NIP-17 私密封装',
        ('nostr', 'public') || ('nostr', 'nip28_public') => 'NIP-28 公共频道',
        ('marmot', _) =>
          mlsEpoch != null ? 'Marmot MLS · Epoch #$mlsEpoch' : 'Marmot OpenMLS',
        ('relaymesh', 'noise') ||
        ('relaymesh', 'noise_xx_25519_chachapoly') =>
          'RelayMesh · Noise XX',
        ('relaymesh', _) => 'RelayMesh 离线广播',
        ('bitchat', 'bitchat') ||
        ('bitchat', 'noise') =>
          'BitChat · Noise XX 私聊',
        ('bitchat', _) => 'BitChat ≤255B 公开广播',
        _ => '$plane · $cryptoSuite',
      };

  bool get supportsAttachments =>
      encryptionEnabled &&
      (plane == 'nostr' || plane == 'marmot' || plane == 'relaymesh');

  bool get supportsCalls =>
      encryptionEnabled &&
      (plane == 'nostr' || plane == 'marmot' || plane == 'relaymesh');

  bool get isPublicBroadcast => !encryptionEnabled;
  bool get isBitchatPublic => plane == 'bitchat' && !encryptionEnabled;
  bool get isMarmotGroup => plane == 'marmot';
}

class ParticipantSummary {
  const ParticipantSummary({
    required this.peerId,
    required this.externalId,
    required this.membership,
    required this.role,
    required this.trust,
  });

  factory ParticipantSummary.fromJson(Map<String, dynamic> json) =>
      ParticipantSummary(
        peerId: json['peer_id'] as String? ?? '',
        externalId: json['external_id'] as String? ?? '',
        membership: json['membership'] as String? ?? 'active',
        role: json['role'] as String? ?? 'member',
        trust: json['trust'] as String? ?? 'unknown',
      );

  final String peerId;
  final String externalId;
  final String membership;
  final String role;
  final String trust;
}

class PeerSummary {
  const PeerSummary({
    required this.peerId,
    required this.plane,
    required this.externalId,
    required this.trust,
    this.fingerprint,
    this.name,
    this.lastSeenMs,
  });

  factory PeerSummary.fromJson(Map<String, dynamic> json) => PeerSummary(
        peerId: json['peer_id'] as String? ?? '',
        plane: json['plane'] as String? ?? 'nostr',
        externalId: json['external_id'] as String? ?? '',
        trust: json['trust'] as String? ?? 'unknown',
        fingerprint: json['fingerprint'] as String?,
        name: json['name'] as String?,
        lastSeenMs: (json['last_seen_ms'] as num?)?.toInt(),
      );

  final String peerId;
  final String plane;
  final String externalId;
  final String
      trust; // 'unknown' | 'unverified' | 'verified' | 'quarantined' | 'blocked'
  final String? fingerprint;
  final String? name;
  final int? lastSeenMs;

  bool get isQuarantined => trust == 'changed' || trust == 'quarantined';

  String get displayName {
    if (name != null) {
      final clean = _sanitizeDisplayLabel(name!);
      if (clean.isNotEmpty) return clean;
    }
    final cleanExt = _sanitizeDisplayLabel(externalId);
    if (cleanExt.runes.length > 16) {
      return _truncateRunesMiddle(cleanExt, head: 12, tail: 6);
    }
    return cleanExt;
  }
}

class AttachmentSummary {
  const AttachmentSummary({
    required this.attachmentId,
    required this.messageId,
    required this.fileName,
    required this.mimeType,
    required this.url,
    required this.ciphertextSha256,
    required this.bytes,
    required this.state,
    this.localCachePath,
    this.durationMs,
    this.waveform = const [],
    this.thumbnailB64,
  });

  factory AttachmentSummary.fromJson(Map<String, dynamic> json) {
    final rawName = _sanitizeDisplayLabel(
      json['file_name'] as String? ?? 'attachment.bin',
    );
    return AttachmentSummary(
      attachmentId: json['attachment_id'] as String? ?? '',
      messageId: json['message_id'] as String? ?? '',
      fileName: rawName.isEmpty ? 'attachment.bin' : rawName,
      mimeType: json['mime_type'] as String? ?? 'application/octet-stream',
      url: json['url'] as String? ?? '',
      ciphertextSha256: json['ciphertext_sha256'] as String? ?? '',
      bytes: _nonNegativeInt(json['bytes'] as num?),
      state: json['state'] as String? ?? 'remote',
      localCachePath: json['local_cache_path'] as String?,
      durationMs: json['duration_ms'] != null
          ? _nonNegativeInt(json['duration_ms'] as num?)
          : null,
      waveform: (json['waveform'] as List<dynamic>? ?? const [])
          .map((e) => (e as num).toInt().clamp(0, 255))
          .toList(growable: false),
      thumbnailB64:
          (json['thumbnail_b64'] as String?)?.trim().isNotEmpty == true
              ? (json['thumbnail_b64'] as String).trim()
              : null,
    );
  }

  final String attachmentId;
  final String messageId;
  final String fileName;
  final String mimeType;
  final String url;
  final String ciphertextSha256;
  final int bytes;
  final String state;
  final String? localCachePath;
  final int? durationMs;
  final List<int> waveform;
  final String? thumbnailB64;

  bool get isDownloaded => localCachePath != null && localCachePath!.isNotEmpty;
  bool get isImage => mimeType.toLowerCase().startsWith('image/');
  bool get isVideo => mimeType.toLowerCase().startsWith('video/');
  bool get isAudio => mimeType.toLowerCase().startsWith('audio/');
  bool get isRelayMeshInline =>
      url.startsWith('mesh://') || url.startsWith('relaymesh://');

  String get formattedDuration {
    final ms = durationMs;
    if (ms == null || ms <= 0) return '';
    if (ms < 60000) {
      return '${(ms / 1000).toStringAsFixed(1)}s';
    }
    final totalSec = ms ~/ 1000;
    final mins = totalSec ~/ 60;
    final secs = (totalSec % 60).toString().padLeft(2, '0');
    return '$mins:$secs';
  }

  Map<String, dynamic> toJson() => {
        'attachment_id': attachmentId,
        'message_id': messageId,
        'file_name': fileName,
        'mime_type': mimeType,
        'url': url,
        'ciphertext_sha256': ciphertextSha256,
        'bytes': bytes,
        'state': state,
        if (localCachePath != null) 'local_cache_path': localCachePath,
        if (durationMs != null) 'duration_ms': durationMs,
        if (waveform.isNotEmpty) 'waveform': waveform,
        if (thumbnailB64 != null) 'thumbnail_b64': thumbnailB64,
      };
}

class MessageItem {
  const MessageItem({
    required this.messageId,
    required this.conversationId,
    required this.plane,
    required this.senderExternalId,
    required this.kind,
    required this.createdAtMs,
    required this.contentState,
    required this.deliveryState,
    this.providerEventId,
    this.clientId,
    this.expiresAtMs,
    this.decryptedBody,
    this.replyToId,
    this.reactions = const {},
    this.edited = false,
    this.attachments = const [],
  });

  factory MessageItem.fromJson(Map<String, dynamic> json) {
    final rawReactions = json['reactions'] as Map<String, dynamic>? ?? const {};
    final reactions = <String, List<String>>{};
    for (final entry in rawReactions.entries) {
      final list = (entry.value as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList(growable: false);
      if (list.isNotEmpty) {
        reactions[entry.key] = list;
      }
    }
    return MessageItem(
      messageId: json['message_id'] as String? ?? '',
      conversationId: json['conversation_id'] as String? ?? '',
      plane: json['plane'] as String? ?? 'nostr',
      providerEventId: json['provider_event_id'] as String?,
      clientId: json['client_id'] as String?,
      senderExternalId: json['sender_external_id'] as String? ?? '',
      kind: json['kind'] as String? ?? 'text',
      createdAtMs: _nonNegativeInt(json['created_at_ms'] as num?),
      expiresAtMs: json['expires_at_ms'] != null
          ? _nonNegativeInt(json['expires_at_ms'] as num?)
          : null,
      contentState: json['content_state'] as String? ?? 'decrypted',
      deliveryState: json['delivery_state'] as String? ?? 'accepted',
      decryptedBody: json['decrypted_body'] as String?,
      replyToId: json['reply_to_id'] as String?,
      reactions: Map.unmodifiable(reactions),
      edited: json['edited'] as bool? ?? false,
      attachments: (json['attachments'] as List<dynamic>? ?? const [])
          .map((e) => AttachmentSummary.fromJson(e as Map<String, dynamic>))
          .toList(growable: false),
    );
  }

  final String messageId;
  final String conversationId;
  final String plane;
  final String? providerEventId;
  final String? clientId;
  final String senderExternalId;
  final String kind;
  final int createdAtMs;
  final int? expiresAtMs;
  final String contentState;
  final String deliveryState;
  final String? decryptedBody;
  final String? replyToId;
  final Map<String, List<String>> reactions;
  final bool edited;
  final List<AttachmentSummary> attachments;

  MessageItem copyWith({
    String? messageId,
    String? providerEventId,
    String? clientId,
    int? createdAtMs,
    int? expiresAtMs,
    String? contentState,
    String? deliveryState,
    String? decryptedBody,
    String? replyToId,
    Map<String, List<String>>? reactions,
    bool? edited,
    List<AttachmentSummary>? attachments,
  }) =>
      MessageItem(
        messageId: messageId ?? this.messageId,
        conversationId: conversationId,
        plane: plane,
        providerEventId: providerEventId ?? this.providerEventId,
        clientId: clientId ?? this.clientId,
        senderExternalId: senderExternalId,
        kind: kind,
        createdAtMs: createdAtMs ?? this.createdAtMs,
        expiresAtMs: expiresAtMs ?? this.expiresAtMs,
        contentState: contentState ?? this.contentState,
        deliveryState: deliveryState ?? this.deliveryState,
        decryptedBody: decryptedBody ?? this.decryptedBody,
        replyToId: replyToId ?? this.replyToId,
        reactions: reactions ?? this.reactions,
        edited: edited ?? this.edited,
        attachments: attachments ?? this.attachments,
      );

  Map<String, dynamic> toJson() => {
        'message_id': messageId,
        'conversation_id': conversationId,
        'plane': plane,
        if (providerEventId != null) 'provider_event_id': providerEventId,
        if (clientId != null) 'client_id': clientId,
        'sender_external_id': senderExternalId,
        'kind': kind,
        'created_at_ms': createdAtMs,
        if (expiresAtMs != null) 'expires_at_ms': expiresAtMs,
        'content_state': contentState,
        'delivery_state': deliveryState,
        if (decryptedBody != null) 'decrypted_body': decryptedBody,
        if (replyToId != null) 'reply_to_id': replyToId,
        'reactions': reactions,
        'edited': edited,
        'attachments':
            attachments.map((a) => a.toJson()).toList(growable: false),
      };

  bool get isRedacted => contentState == 'redacted';

  bool mentionsAccount(AccountSummary? acct) {
    if (isRedacted || acct == null || acct.ownsExternalId(senderExternalId)) {
      return false;
    }
    final text = displayText;
    if (!text.contains('@')) return false;
    final lower = text.toLowerCase();
    if (lower.contains('@all') ||
        text.contains('@所有人') ||
        text.contains('@我')) {
      return true;
    }
    final name = acct.displayName?.trim();
    if (name != null &&
        name.isNotEmpty &&
        lower.contains('@${name.toLowerCase()}')) {
      return true;
    }
    return false;
  }

  bool isExpiredAt(int nowMs) => expiresAtMs != null && expiresAtMs! <= nowMs;

  String get displayText {
    if (isRedacted) return '🚫 消息已撤回 / 已销毁';
    return decryptedBody ?? '';
  }

  /// Protocol-honest delivery status label (never fakes end-to-end delivery
  /// when only relay acceptance or BLE broadcast occurred).
  String get honestDeliveryLabel => switch ((plane, deliveryState)) {
        (_, 'queued') => '待发队列',
        (_, 'sending') => '加密发送中…',
        (_, 'uncertain') => '确认超时 · 待重发',
        (_, 'failed') => '发送失败',
        (_, 'expired') => '到期已销毁',
        ('relaymesh', 'carried') || (_, 'carried') => '信使携行中',
        ('bitchat', 'accepted') => '近场已广播 (无回执)',
        ('relaymesh', 'accepted') => '近场已发出',
        (_, 'accepted') => '中继已接收',
        (_, 'delivered') => '对端已送达',
        (_, 'read') => '对端已读',
        _ => deliveryState,
      };
}

class TimelinePage {
  const TimelinePage({
    required this.items,
    required this.hasMore,
    this.nextCursor,
  });

  factory TimelinePage.fromJson(Map<String, dynamic> json) => TimelinePage(
        items: (json['items'] as List<dynamic>? ?? const [])
            .map((e) => MessageItem.fromJson(e as Map<String, dynamic>))
            .toList(growable: false),
        hasMore: json['has_more'] as bool? ?? false,
        nextCursor: json['next_cursor'] as String?,
      );

  final List<MessageItem> items;
  final bool hasMore;
  final String? nextCursor;
}

class OperationReceipt {
  const OperationReceipt({
    required this.operationId,
    required this.clientId,
    required this.state,
    this.messageId,
    this.providerEventId,
  });

  factory OperationReceipt.fromJson(Map<String, dynamic> json) =>
      OperationReceipt(
        operationId: json['operation_id'] as String? ?? '',
        clientId: json['client_id'] as String? ?? '',
        state: json['state'] as String? ?? 'accepted',
        messageId: json['message_id'] as String?,
        providerEventId: json['provider_event_id'] as String?,
      );

  final String operationId;
  final String clientId;
  final String state;
  final String? messageId;
  final String? providerEventId;
}

class MeshStatus {
  const MeshStatus({
    this.enabled = false,
    this.mode = 'off',
    this.bluetoothState = 'ready',
    this.nearbyPeerCount = 0,
    this.courierQueueLen = 0,
    this.courierEnabled = false,
    this.localUdpAddr,
  });

  factory MeshStatus.fromJson(Map<String, dynamic> json) => MeshStatus(
        enabled: json['enabled'] as bool? ?? false,
        mode: json['mode'] as String? ?? 'off',
        bluetoothState: json['bluetooth_state'] as String? ?? 'ready',
        nearbyPeerCount: _nonNegativeInt(json['nearby_peer_count'] as num?),
        courierQueueLen: _nonNegativeInt(json['courier_queue_len'] as num?),
        courierEnabled: json['courier_enabled'] as bool? ?? false,
        localUdpAddr: json['local_udp_addr'] as String?,
      );

  final bool enabled;
  final String mode; // 'off' | 'foreground' | 'balanced' | 'emergency'
  final String bluetoothState;
  final int nearbyPeerCount;
  final int courierQueueLen;
  final bool courierEnabled;
  final String? localUdpAddr;
}

class CallSessionView {
  const CallSessionView({
    required this.callId,
    required this.conversationId,
    required this.state,
    required this.mediaE2ee,
    required this.muted,
    required this.cameraEnabled,
    required this.revision,
    required this.keyEpoch,
    required this.keyFingerprint,
    this.sframeKeyB64,
    this.participants = const [],
    this.participantId,
    this.invitationCapability,
    this.sfuUrl,
    this.joinToken,
  });

  factory CallSessionView.fromJson(Map<String, dynamic> json) =>
      CallSessionView(
        callId: json['call_id'] as String? ?? '',
        conversationId: json['conversation_id'] as String? ?? '',
        state: json['state'] as String? ?? 'ringing',
        mediaE2ee: json['media_e2ee'] as bool? ?? true,
        muted: json['muted'] as bool? ?? false,
        cameraEnabled: json['camera_enabled'] as bool? ?? false,
        revision: (json['revision'] as num?)?.toInt() ?? 1,
        keyEpoch: (json['key_epoch'] as num?)?.toInt() ?? 1,
        keyFingerprint: json['key_fingerprint'] as String? ?? '',
        sframeKeyB64: json['sframe_key_b64'] as String?,
        participants: (json['participants'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        participantId: json['participant_id'] as String?,
        invitationCapability: json['invitation_capability'] as String?,
        sfuUrl: json['sfu_url'] as String?,
        joinToken: json['join_token'] as String?,
      );

  final String callId;
  final String conversationId;
  final String state;
  final bool mediaE2ee;
  final bool muted;
  final bool cameraEnabled;
  final int revision;
  final int keyEpoch;
  final String keyFingerprint;
  final String? sframeKeyB64;
  final List<String> participants;
  final String? participantId;
  final String? invitationCapability;
  final String? sfuUrl;
  final String? joinToken;

  bool get isActive => state != 'ended' && state != 'failed';
}

class BackupExportBundle {
  const BackupExportBundle({
    required this.encryptedBundle,
    this.ncryptsec,
  });

  factory BackupExportBundle.fromJson(Map<String, dynamic> json) =>
      BackupExportBundle(
        encryptedBundle: json['encrypted_bundle'] as String,
        ncryptsec: json['ncryptsec'] as String?,
      );

  final String encryptedBundle;
  final String? ncryptsec;
}

class BridgeEvent {
  const BridgeEvent({
    required this.accountId,
    required this.sessionGeneration,
    required this.sequence,
    required this.type,
    required this.payload,
  });

  factory BridgeEvent.fromJson(Map<String, dynamic> json) {
    final rawPayload = json['payload'];
    return BridgeEvent(
      accountId: json['account_id'] as String? ?? '',
      sessionGeneration: (json['session_generation'] as num?)?.toInt() ?? 0,
      sequence: (json['sequence'] as num?)?.toInt() ?? 0,
      type: (json['type'] ?? json['event_type'] ?? 'unknown').toString(),
      payload: rawPayload is Map<String, dynamic>
          ? rawPayload
          : <String, dynamic>{'value': rawPayload},
    );
  }

  final String accountId;
  final int sessionGeneration;
  final int sequence;
  final String type;
  final Map<String, dynamic> payload;
}

class RelayHealth {
  const RelayHealth({
    this.connected = 0,
    this.total = 0,
    this.status = 'offline',
  });

  factory RelayHealth.fromJson(Map<String, dynamic> json) => RelayHealth(
        connected: (json['connected'] as num?)?.toInt() ?? 0,
        total: (json['total'] as num?)?.toInt() ?? 0,
        status: json['status'] as String? ?? 'offline',
      );

  final int connected;
  final int total;
  final String status; // 'connected' | 'connecting' | 'offline'

  bool get isConnected => status == 'connected' && connected > 0;
}

/// Validated one-scan self-host provisioning bundle (`relaychat://provision?...`)
/// for teams or families running their own `relaychatd` + private Nostr relay.
class ProvisioningBundle {
  const ProvisioningBundle({
    required this.relays,
    this.dmRelays = const [],
    this.blossomUrl = '',
    this.serviceUrl = '',
    this.callUrl = '',
    this.label = '',
  });

  final List<String> relays;
  final List<String> dmRelays;
  final String blossomUrl;
  final String serviceUrl;
  final String callUrl;
  final String label;

  EndpointConfig toEndpointConfig() => EndpointConfig(
        relays: relays,
        dmRelays: dmRelays.isEmpty ? relays : dmRelays,
        blossomUrl: blossomUrl.isNotEmpty ? blossomUrl : serviceUrl,
        serviceUrl: serviceUrl,
        callUrl: callUrl.isNotEmpty ? callUrl : serviceUrl,
      );

  String toUri() {
    final params = <String, String>{};
    if (relays.isNotEmpty) params['relays'] = relays.join(',');
    if (dmRelays.isNotEmpty) params['dm_relays'] = dmRelays.join(',');
    if (blossomUrl.isNotEmpty) params['blossom'] = blossomUrl;
    if (serviceUrl.isNotEmpty) params['service'] = serviceUrl;
    if (callUrl.isNotEmpty) params['call'] = callUrl;
    if (label.isNotEmpty) params['label'] = label;
    return Uri(
      scheme: 'relaychat',
      host: 'provision',
      queryParameters: params,
    ).toString();
  }

  static String _canonicalHost(String host) {
    var clean = host.trim().toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
    while (clean.endsWith('.')) {
      clean = clean.substring(0, clean.length - 1);
    }
    return clean;
  }

  static bool _isBlockedIpv4Octets(int a, int b, int c) =>
      a == 0 ||
      a == 10 ||
      a == 127 ||
      (a == 100 && (b & 0xC0) == 0x40) || // RFC 6598 CGNAT
      (a == 169 && b == 254) || // Link-local / cloud metadata
      (a == 172 && b >= 16 && b <= 31) || // RFC 1918
      (a == 192 && b == 0 && c == 0) || // RFC 6890 IETF protocol assignments
      (a == 192 && b == 0 && c == 2) || // TEST-NET-1
      (a == 192 && b == 168) || // RFC 1918
      (a == 198 && (b == 18 || b == 19)) || // RFC 2544 benchmarking
      (a == 198 && b == 51 && c == 100) || // TEST-NET-2
      (a == 203 && b == 0 && c == 113) || // TEST-NET-3
      a >= 224;

  static List<int>? _tryParseIpv4Octets(String clean) {
    final parts = clean.split('.');
    if (parts.length != 4) return null;
    final octets = <int>[];
    for (final p in parts) {
      if (p.isEmpty || (p.length > 1 && p.startsWith('0'))) return null;
      final n = int.tryParse(p);
      if (n == null || n < 0 || n > 255) return null;
      octets.add(n);
    }
    return octets;
  }

  static List<int>? _tryParseIpv6Bytes(String clean) {
    if (!clean.contains(':')) return null;
    try {
      return Uri.parseIPv6Address(clean);
    } catch (_) {
      return null;
    }
  }

  /// Canonical loopback detector catching `localhost`, `localhost.`, `*.localhost`,
  /// `127.0.0.0/8`, `::1`, `[0:0:0:0:0:0:0:1]`, `[::ffff:127.0.0.1]`, and
  /// `[::127.0.0.1]` (Round-2 #6).
  static bool isLoopbackHost(String host) {
    final clean = _canonicalHost(host);
    if (clean.isEmpty) return false;
    if (clean == 'localhost' || clean.endsWith('.localhost')) return true;
    final v4 = _tryParseIpv4Octets(clean);
    if (v4 != null) return v4[0] == 127;
    final v6 = _tryParseIpv6Bytes(clean);
    if (v6 != null && v6.length == 16) {
      final isV6Loopback =
          v6.sublist(0, 15).every((b) => b == 0) && v6[15] == 1;
      if (isV6Loopback) return true;
      final isV4Mapped = v6.sublist(0, 10).every((b) => b == 0) &&
          v6[10] == 0xff &&
          v6[11] == 0xff;
      if (isV4Mapped && v6[12] == 127) return true;
      final isV4Compat =
          v6.sublist(0, 12).every((b) => b == 0) && v6[12] == 127;
      if (isV4Compat) return true;
    }
    return false;
  }

  static bool isLoopbackUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.host.isEmpty) return false;
    return isLoopbackHost(uri.host);
  }

  static bool _isBlockedPrivateHost(String host) {
    final clean = _canonicalHost(host);
    if (clean.isEmpty) return true;
    if (isLoopbackHost(clean)) {
      // Allow canonical localhost/127.0.0.1/::1 only (reject subdomains like sub.localhost
      // and non-canonical IPv4-mapped/compatible loopback forms).
      return clean != 'localhost' && clean != '127.0.0.1' && clean != '::1';
    }
    if (clean.endsWith('.local') || clean.endsWith('.internal')) {
      return true;
    }
    // Reject obfuscated numeric/hex/octal IPv4 literals (e.g. 2130706433, 0x7f000001).
    final labels = clean.split('.');
    if (labels.every((l) =>
        l.isNotEmpty &&
        (RegExp(r'^[0-9]+$').hasMatch(l) ||
            RegExp(r'^0x[0-9a-f]+$').hasMatch(l)))) {
      final v4 = _tryParseIpv4Octets(clean);
      if (v4 == null) return true;
      return _isBlockedIpv4Octets(v4[0], v4[1], v4[2]);
    }
    if (clean.contains(':')) {
      final v6 = _tryParseIpv6Bytes(clean);
      if (v6 == null || v6.length != 16) return true;
      final isUnspecified = v6.every((b) => b == 0);
      if (isUnspecified) return true;
      final b0 = v6[0], b1 = v6[1], b2 = v6[2], b3 = v6[3];
      // Multicast ff00::/8, ULA fc00::/7, link-local fe80::/10, site-local fec0::/10
      if (b0 == 0xff ||
          (b0 & 0xfe) == 0xfc ||
          (b0 == 0xfe && (b1 & 0xc0) == 0x80) ||
          (b0 == 0xfe && (b1 & 0xc0) == 0xc0)) {
        return true;
      }
      // NAT64, 6to4, Teredo, documentation, discard, IPv4-compatible, IPv4-translated
      final isNat64 = b0 == 0x00 &&
          b1 == 0x64 &&
          b2 == 0xff &&
          b3 == 0x9b &&
          (v6.sublist(4, 12).every((b) => b == 0) ||
              (v6[4] == 0 && v6[5] == 1));
      if (isNat64 ||
          (b0 == 0x20 && b1 == 0x02) ||
          (b0 == 0x20 && b1 == 0x01 && b2 == 0x00 && b3 == 0x00) ||
          (b0 == 0x20 && b1 == 0x01 && b2 == 0x0d && b3 == 0xb8) ||
          (b0 == 0x01 && b1 == 0x00 && v6.sublist(2, 8).every((b) => b == 0))) {
        return true;
      }
      final isV4Compat = v6.sublist(0, 12).every((b) => b == 0);
      final isV4Translated = v6.sublist(0, 8).every((b) => b == 0) &&
          v6[8] == 0xff &&
          v6[9] == 0xff &&
          v6[10] == 0 &&
          v6[11] == 0;
      if (isV4Compat || isV4Translated) return true;
      final isV4Mapped = v6.sublist(0, 10).every((b) => b == 0) &&
          v6[10] == 0xff &&
          v6[11] == 0xff;
      if (isV4Mapped && _isBlockedIpv4Octets(v6[12], v6[13], v6[14])) {
        return true;
      }
    }
    return false;
  }

  static bool _hasControlChars(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c < 0x20 || c == 0x7F) return true;
    }
    return false;
  }

  static bool _isSafeRelayUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > 512 || _hasControlChars(trimmed)) {
      return false;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        _isBlockedPrivateHost(uri.host)) {
      return false;
    }
    if (uri.scheme == 'wss') return true;
    return uri.scheme == 'ws' &&
        (uri.host == '127.0.0.1' ||
            uri.host == 'localhost' ||
            uri.host == '::1');
  }

  static bool _isSafeHttpUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return true;
    if (trimmed.length > 512 || _hasControlChars(trimmed)) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        _isBlockedPrivateHost(uri.host)) {
      return false;
    }
    if (uri.scheme == 'https') return true;
    return uri.scheme == 'http' &&
        (uri.host == '127.0.0.1' ||
            uri.host == 'localhost' ||
            uri.host == '::1');
  }

  static ProvisioningBundle? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > 4096) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme != 'relaychat' || uri.host != 'provision') {
      return null;
    }
    List<String> parseRelays(String? v) => (v ?? '')
        .split(RegExp(r'[\s,]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    final relays = parseRelays(uri.queryParameters['relays']);
    final dmRelays = parseRelays(uri.queryParameters['dm_relays']);
    final blossom = (uri.queryParameters['blossom'] ?? '').trim();
    final service = (uri.queryParameters['service'] ?? '').trim();
    final call = (uri.queryParameters['call'] ?? '').trim();
    final label = _sanitizeDisplayLabel(uri.queryParameters['label'] ?? '');

    if (relays.isEmpty && service.isEmpty && blossom.isEmpty && call.isEmpty) {
      return null;
    }
    if (relays.length > 8 || dmRelays.length > 8) return null;
    if (!relays.every(_isSafeRelayUrl) || !dmRelays.every(_isSafeRelayUrl)) {
      return null;
    }
    if (!_isSafeHttpUrl(blossom) ||
        !_isSafeHttpUrl(service) ||
        !_isSafeHttpUrl(call)) {
      return null;
    }
    return ProvisioningBundle(
      relays: relays,
      dmRelays: dmRelays,
      blossomUrl: blossom,
      serviceUrl: service,
      callUrl: call,
      label: label,
    );
  }
}

enum DeepLinkKind { provision, addContact, joinChannel, invite }

/// Validated `relaychat://` OS deep link (`provision`, `add`, `join`, or combined `invite`).
class RelayChatDeepLink {
  const RelayChatDeepLink({
    required this.kind,
    this.provisioning,
    this.targetId = '',
    this.displayName = '',
    this.plane = 'nostr',
    this.channelId = '',
    this.groupTitle = '',
  });

  final DeepLinkKind kind;
  final ProvisioningBundle? provisioning;
  final String targetId;
  final String displayName;
  final String plane;
  final String channelId;
  final String groupTitle;

  /// Builds a shareable HTTPS `/invite` URL backed by [serviceUrl] (Issue #14).
  static String? buildWebInviteUrl({
    required String serviceUrl,
    String? peerId,
    String? displayName,
    String? channelId,
    String? groupTitle,
  }) {
    final trimmed = serviceUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return null;
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null ||
        (parsed.scheme != 'https' &&
            !(parsed.scheme == 'http' &&
                (parsed.host == '127.0.0.1' ||
                    parsed.host == 'localhost' ||
                    parsed.host == '::1'))) ||
        parsed.host.isEmpty) {
      return null;
    }
    final qp = <String, String>{};
    if (peerId != null && peerId.trim().isNotEmpty) {
      qp['peer'] = peerId.trim();
    }
    if (channelId != null && channelId.trim().isNotEmpty) {
      qp['channel'] = channelId.trim();
    }
    if (groupTitle != null && groupTitle.trim().isNotEmpty) {
      qp['group'] = _sanitizeDisplayLabel(groupTitle);
    }
    if (displayName != null && displayName.trim().isNotEmpty) {
      qp['name'] = _sanitizeDisplayLabel(displayName);
    }
    return parsed.replace(path: '/invite', queryParameters: qp).toString();
  }

  static RelayChatDeepLink? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > 4096) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme != 'relaychat') return null;
    switch (uri.host.toLowerCase()) {
      case 'provision':
        final bundle = ProvisioningBundle.tryParse(trimmed);
        if (bundle == null) return null;
        return RelayChatDeepLink(
          kind: DeepLinkKind.provision,
          provisioning: bundle,
          displayName: bundle.label,
        );
      case 'invite':
        final peer = (uri.queryParameters['peer'] ??
                uri.queryParameters['id'] ??
                uri.queryParameters['npub'] ??
                '')
            .trim();
        final channel = (uri.queryParameters['channel'] ?? '').trim();
        final group = _sanitizeDisplayLabel(uri.queryParameters['group'] ?? '');
        final name = _sanitizeDisplayLabel(uri.queryParameters['name'] ?? '');
        if (peer.length > 160 ||
            channel.length > 160 ||
            _containsControlChars(peer) ||
            _containsControlChars(channel)) {
          return null;
        }
        // Re-validate optional embedded server provisioning fields via ProvisioningBundle.
        ProvisioningBundle? bundle;
        final hasProvisionKeys = uri.queryParameters.containsKey('relays') ||
            uri.queryParameters.containsKey('service') ||
            uri.queryParameters.containsKey('blossom') ||
            uri.queryParameters.containsKey('call');
        if (hasProvisionKeys) {
          final provUri = Uri(
            scheme: 'relaychat',
            host: 'provision',
            queryParameters: {
              if (uri.queryParameters['relays'] != null)
                'relays': uri.queryParameters['relays']!,
              if (uri.queryParameters['dm_relays'] != null)
                'dm_relays': uri.queryParameters['dm_relays']!,
              if (uri.queryParameters['service'] != null)
                'service': uri.queryParameters['service']!,
              if (uri.queryParameters['blossom'] != null)
                'blossom': uri.queryParameters['blossom']!,
              if (uri.queryParameters['call'] != null)
                'call': uri.queryParameters['call']!,
              if (uri.queryParameters['label'] != null)
                'label': uri.queryParameters['label']!,
            },
          ).toString();
          bundle = ProvisioningBundle.tryParse(provUri);
          if (bundle == null) return null;
        }
        if (bundle == null &&
            peer.isEmpty &&
            channel.isEmpty &&
            group.isEmpty) {
          return null;
        }
        return RelayChatDeepLink(
          kind: DeepLinkKind.invite,
          provisioning: bundle,
          targetId: peer,
          displayName: name.isNotEmpty ? name : group,
          channelId: channel,
          groupTitle: group,
        );
      case 'add':
        final id = (uri.queryParameters['id'] ??
                uri.queryParameters['npub'] ??
                uri.queryParameters['pubkey'] ??
                '')
            .trim();
        if (id.isEmpty || id.length > 160 || _containsControlChars(id)) {
          return null;
        }
        final name = _sanitizeDisplayLabel(uri.queryParameters['name'] ?? '');
        final planeRaw = (uri.queryParameters['plane'] ?? 'nostr').trim();
        final plane = planeRaw == 'relaymesh' ? 'relaymesh' : 'nostr';
        return RelayChatDeepLink(
          kind: DeepLinkKind.addContact,
          targetId: id,
          displayName: name,
          plane: plane,
        );
      case 'join':
        final channel =
            (uri.queryParameters['channel'] ?? uri.queryParameters['id'] ?? '')
                .trim();
        final title = _sanitizeDisplayLabel(uri.queryParameters['title'] ?? '');
        if ((channel.isEmpty && title.isEmpty) ||
            channel.length > 160 ||
            _containsControlChars(channel)) {
          return null;
        }
        return RelayChatDeepLink(
          kind: DeepLinkKind.joinChannel,
          targetId: channel,
          displayName: title,
        );
      default:
        return null;
    }
  }

  static bool _containsControlChars(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c < 0x20 || c == 0x7F) return true;
    }
    return false;
  }
}

class EngineStateSnapshot {
  const EngineStateSnapshot({
    required this.account,
    required this.endpoints,
    required this.capabilities,
    required this.conversations,
    required this.peers,
    required this.mesh,
    required this.calls,
    required this.sequence,
    this.relayHealth = const RelayHealth(),
  });

  factory EngineStateSnapshot.fromJson(Map<String, dynamic> json) =>
      EngineStateSnapshot(
        account:
            AccountSummary.fromJson(json['account'] as Map<String, dynamic>),
        endpoints: EndpointConfig.fromJson(
            json['endpoints'] as Map<String, dynamic>? ?? const {}),
        capabilities: (json['capabilities'] as List<dynamic>? ?? const [])
            .map((e) => CapabilitySet.fromJson(e as Map<String, dynamic>))
            .toList(growable: false),
        conversations: (json['conversations'] as List<dynamic>? ?? const [])
            .map((e) => ConversationSummary.fromJson(e as Map<String, dynamic>))
            .toList(growable: false),
        peers: (json['peers'] as List<dynamic>? ?? const [])
            .map((e) => PeerSummary.fromJson(e as Map<String, dynamic>))
            .toList(growable: false),
        mesh: MeshStatus.fromJson(
            json['mesh'] as Map<String, dynamic>? ?? const {}),
        calls: (json['calls'] as List<dynamic>? ?? const [])
            .map((e) => CallSessionView.fromJson(e as Map<String, dynamic>))
            .toList(growable: false),
        sequence: (json['sequence'] as num?)?.toInt() ?? 0,
        relayHealth: json['relay_health'] is Map<String, dynamic>
            ? RelayHealth.fromJson(
                json['relay_health'] as Map<String, dynamic>,
              )
            : const RelayHealth(),
      );

  final AccountSummary account;
  final EndpointConfig endpoints;
  final List<CapabilitySet> capabilities;
  final List<ConversationSummary> conversations;
  final List<PeerSummary> peers;
  final MeshStatus mesh;
  final List<CallSessionView> calls;
  final int sequence;
  final RelayHealth relayHealth;
}

class ProfileMetadata {
  const ProfileMetadata({
    this.name,
    this.displayName,
    this.about,
    this.picture,
    this.nip05,
    this.lud16,
  });

  factory ProfileMetadata.fromJson(Map<String, dynamic> json) =>
      ProfileMetadata(
        name: json['name'] as String?,
        displayName: json['display_name'] as String?,
        about: json['about'] as String?,
        picture: json['picture'] as String?,
        nip05: json['nip05'] as String?,
        lud16: json['lud16'] as String?,
      );

  final String? name;
  final String? displayName;
  final String? about;
  final String? picture;
  final String? nip05;
  final String? lud16;

  Map<String, Object?> toJson() => {
        if (name != null && name!.isNotEmpty) 'name': name,
        if (displayName != null && displayName!.isNotEmpty)
          'display_name': displayName,
        if (about != null && about!.isNotEmpty) 'about': about,
        if (picture != null && picture!.isNotEmpty) 'picture': picture,
        if (nip05 != null && nip05!.isNotEmpty) 'nip05': nip05,
        if (lud16 != null && lud16!.isNotEmpty) 'lud16': lud16,
      };
}

class RelayPolicyEntry {
  const RelayPolicyEntry({
    required this.url,
    this.read = true,
    this.write = true,
  });

  factory RelayPolicyEntry.fromJson(Map<String, dynamic> json) =>
      RelayPolicyEntry(
        url: json['url'] as String? ?? '',
        read: json['read'] as bool? ?? true,
        write: json['write'] as bool? ?? true,
      );

  final String url;
  final bool read;
  final bool write;

  Map<String, Object?> toJson() => {
        'url': url,
        'read': read,
        'write': write,
      };
}

class Nip05Verification {
  const Nip05Verification({
    required this.identifier,
    required this.pubkeyHex,
    required this.relays,
    required this.verified,
  });

  factory Nip05Verification.fromJson(Map<String, dynamic> json) =>
      Nip05Verification(
        identifier: json['identifier'] as String? ?? '',
        pubkeyHex: json['pubkey_hex'] as String? ?? '',
        relays: (json['relays'] as List<dynamic>? ?? const [])
            .map((e) => e.toString())
            .toList(growable: false),
        verified: json['verified'] as bool? ?? false,
      );

  final String identifier;
  final String pubkeyHex;
  final List<String> relays;
  final bool verified;
}

class PairedDeviceSummary {
  const PairedDeviceSummary({
    required this.deviceId,
    required this.label,
    this.platform = 'unknown',
    this.publicKey = '',
    this.verified = false,
    this.revoked = false,
    this.current = false,
    this.revision = 1,
  });

  factory PairedDeviceSummary.fromJson(Map<String, dynamic> json) =>
      PairedDeviceSummary(
        deviceId: json['device_id'] as String? ?? '',
        label: (json['label'] ??
                json['mdk_device_ref'] ??
                json['device_id'] ??
                'Device')
            .toString(),
        platform: json['platform'] as String? ?? 'local-mls',
        publicKey:
            (json['public_key'] ?? json['device_pubkey'] ?? '').toString(),
        verified: json['verified'] as bool? ?? true,
        revoked: (json['revoked'] as bool?) ??
            (json['revoked_at_ms'] != null || json['revoked_at'] != null),
        current: json['current'] as bool? ?? false,
        revision: (json['revision'] as num?)?.toInt() ?? 1,
      );

  final String deviceId;
  final String label;
  final String platform;
  final String publicKey;
  final bool verified;
  final bool revoked;
  final bool current;
  final int revision;
}

class SyncedPreferences {
  const SyncedPreferences({
    required this.revision,
    required this.preferences,
  });

  factory SyncedPreferences.fromJson(Map<String, dynamic> json) {
    final raw = json['preferences'];
    return SyncedPreferences(
      revision: (json['revision'] as num?)?.toInt() ?? 0,
      preferences: raw is Map<String, dynamic>
          ? Map<String, dynamic>.unmodifiable(raw)
          : const {},
    );
  }

  final int revision;
  final Map<String, dynamic> preferences;
}

class IncomingCallInvitation {
  const IncomingCallInvitation({
    required this.callId,
    required this.conversationId,
    required this.callerPubkey,
    required this.video,
    this.invitationCapability,
    this.sfuUrl,
  });

  factory IncomingCallInvitation.fromJson(Map<String, dynamic> json) =>
      IncomingCallInvitation(
        callId: json['call_id'] as String? ?? '',
        conversationId: json['conversation_id'] as String? ?? '',
        callerPubkey:
            (json['sender_pubkey'] ?? json['caller'] ?? '').toString(),
        video: json['video'] as bool? ?? false,
        invitationCapability: json['invitation_capability'] as String?,
        sfuUrl: json['sfu_url'] as String?,
      );

  final String callId;
  final String conversationId;
  final String callerPubkey;
  final bool video;
  final String? invitationCapability;
  final String? sfuUrl;
}

class OutboxFlushResult {
  const OutboxFlushResult({
    required this.flushed,
    required this.failed,
    required this.remaining,
  });

  factory OutboxFlushResult.fromJson(Map<String, dynamic> json) =>
      OutboxFlushResult(
        flushed: _nonNegativeInt(json['flushed'] as num?),
        failed: _nonNegativeInt(json['failed'] as num?),
        remaining: _nonNegativeInt(json['remaining'] as num?),
      );

  final int flushed;
  final int failed;
  final int remaining;

  Map<String, Object?> toJson() => {
        'flushed': flushed,
        'failed': failed,
        'remaining': remaining,
      };
}

class IdentityBindingSummary {
  const IdentityBindingSummary({
    required this.bindingId,
    required this.nostrPubkey,
    required this.meshFingerprint,
    required this.verifiedBy,
    required this.createdAtMs,
    this.expiresAtMs,
  });

  factory IdentityBindingSummary.fromJson(Map<String, dynamic> json) {
    final peerPlane = (json['peer_plane'] as String? ?? '').toLowerCase();
    final linkedPlane = (json['linked_plane'] as String? ?? '').toLowerCase();
    final peerExt = json['peer_external_id'] as String? ?? '';
    final peerFp = (json['peer_fingerprint'] as String?)?.trim() ?? '';
    final meshIdFromPeer = peerFp.isNotEmpty ? peerFp : peerExt;
    final linkedId = json['linked_identity'] as String? ?? '';
    final nostrPubkey = (json['nostr_pubkey'] as String?) ??
        (linkedPlane == 'nostr'
            ? linkedId
            : (peerPlane == 'nostr' ? peerExt : ''));
    final meshFingerprint = (json['mesh_fingerprint'] as String?) ??
        ((peerPlane == 'relaymesh' || peerPlane == 'bitchat')
            ? meshIdFromPeer
            : ((linkedPlane == 'relaymesh' || linkedPlane == 'bitchat')
                ? linkedId
                : ''));
    return IdentityBindingSummary(
      bindingId: json['binding_id'] as String? ?? '',
      nostrPubkey: nostrPubkey,
      meshFingerprint: meshFingerprint,
      verifiedBy: json['verified_by'] as String? ??
          json['proof_kind'] as String? ??
          'qr',
      createdAtMs: (json['created_at_ms'] as num?)?.toInt() ??
          (json['verified_at_ms'] as num?)?.toInt() ??
          (json['consented_at_ms'] as num?)?.toInt() ??
          0,
      expiresAtMs: (json['expires_at_ms'] as num?)?.toInt(),
    );
  }

  final String bindingId;
  final String nostrPubkey;
  final String meshFingerprint;
  final String verifiedBy;
  final int createdAtMs;
  final int? expiresAtMs;
}

/// Explicit opt-in offline coordinate card (`[RELAYCHAT_LOC:lat,lon,alt|label]`).
class OfflineLocationCard {
  const OfflineLocationCard({
    required this.latitude,
    required this.longitude,
    this.altitudeM,
    this.label = '',
  });

  final double latitude;
  final double longitude;
  final double? altitudeM;
  final String label;

  /// Great-circle distance and initial true bearing, not a walkable route.
  ({double meters, double? bearing}) from(double lat, double lon) {
    const rad = math.pi / 180;
    final a = lat * rad;
    final b = latitude * rad;
    final delta = (longitude - lon) * rad;
    final h = math.pow(math.sin((b - a) / 2), 2) +
        math.cos(a) * math.cos(b) * math.pow(math.sin(delta / 2), 2);
    final distance = 12742000 * math.asin(math.sqrt(h.clamp(0, 1)));
    final x =
        math.cos(a) * math.sin(b) - math.sin(a) * math.cos(b) * math.cos(delta);
    final y = math.sin(delta) * math.cos(b);
    return (
      meters: distance,
      bearing: x.abs() + y.abs() < 1e-12
          ? null
          : (math.atan2(y, x) / rad + 360) % 360
    );
  }

  String get formattedCoords =>
      '${latitude.toStringAsFixed(5)}, ${longitude.toStringAsFixed(5)}'
      '${altitudeM != null ? ' (${altitudeM!.toStringAsFixed(0)}m)' : ''}';

  String encode() {
    final cleanLabel = _sanitizeDisplayLabel(label).replaceAll(']', '');
    final altPart = altitudeM != null && altitudeM!.isFinite
        ? ',${altitudeM!.toStringAsFixed(0)}'
        : '';
    return '[RELAYCHAT_LOC:${latitude.toStringAsFixed(5)},${longitude.toStringAsFixed(5)}$altPart|$cleanLabel]';
  }

  static OfflineLocationCard? tryParse(String raw) {
    final t = raw.trim();
    if (!t.startsWith('[RELAYCHAT_LOC:') || !t.endsWith(']')) return null;
    final inner = t.substring(15, t.length - 1);
    final pipe = inner.indexOf('|');
    final coordPart = pipe == -1 ? inner : inner.substring(0, pipe);
    final labelPart =
        pipe == -1 ? '' : _sanitizeDisplayLabel(inner.substring(pipe + 1));
    final parts = coordPart.split(',');
    if (parts.length < 2) return null;
    final lat = double.tryParse(parts[0].trim());
    final lon = double.tryParse(parts[1].trim());
    if (lat == null ||
        lon == null ||
        !lat.isFinite ||
        !lon.isFinite ||
        lat < -90 ||
        lat > 90 ||
        lon < -180 ||
        lon > 180) {
      return null;
    }
    final alt = parts.length >= 3 ? double.tryParse(parts[2].trim()) : null;
    return OfflineLocationCard(
      latitude: lat,
      longitude: lon,
      altitudeM: (alt != null && alt.isFinite) ? alt : null,
      label: labelPart,
    );
  }
}

/// Signed multi-hop emergency SOS broadcast card (`[RELAYCHAT_SOS:lat,lon,±acc|note]`).
class SosBroadcastCard {
  const SosBroadcastCard({
    required this.note,
    this.latitude,
    this.longitude,
    this.accuracyTag = '',
  });

  final String note;
  final double? latitude;
  final double? longitude;
  final String accuracyTag;

  bool get hasCoords => latitude != null && longitude != null;

  String get formattedCoords => hasCoords
      ? '${latitude!.toStringAsFixed(5)}, ${longitude!.toStringAsFixed(5)}'
          '${accuracyTag.isNotEmpty ? ' ($accuracyTag)' : ''}'
      : '';

  static SosBroadcastCard? tryParse(String raw) {
    final t = raw.trim();
    if (!t.startsWith('[RELAYCHAT_SOS:') || !t.endsWith(']')) return null;
    final inner = t.substring(15, t.length - 1);
    final pipe = inner.indexOf('|');
    if (pipe == -1) return null;
    final coordPart = inner.substring(0, pipe).trim();
    final note = _sanitizeDisplayLabel(inner.substring(pipe + 1));
    if (coordPart == 'none' || coordPart.isEmpty) {
      return SosBroadcastCard(note: note);
    }
    final parts = coordPart.split(',');
    if (parts.length < 2) return SosBroadcastCard(note: note);
    final lat = double.tryParse(parts[0].trim());
    final lon = double.tryParse(parts[1].trim());
    if (lat == null ||
        lon == null ||
        !lat.isFinite ||
        !lon.isFinite ||
        lat < -90 ||
        lat > 90 ||
        lon < -180 ||
        lon > 180) {
      return SosBroadcastCard(note: note);
    }
    final acc = parts.length >= 3 ? _sanitizeDisplayLabel(parts[2]) : '';
    return SosBroadcastCard(
      note: note,
      latitude: lat,
      longitude: lon,
      accuracyTag: acc,
    );
  }
}

/// Structured Homelab / AI Agent interactive approval card (`[RELAYCHAT_ACTION_CARD:{...}]`).
/// UI must ONLY render interactive buttons when the sender is a verified/trusted contact.
class ApprovalActionCard {
  const ApprovalActionCard({
    required this.requestId,
    required this.title,
    required this.summary,
    this.approveLabel = 'Approve',
    this.rejectLabel = 'Reject',
  });

  final String requestId;
  final String title;
  final String summary;
  final String approveLabel;
  final String rejectLabel;

  static ApprovalActionCard? tryParse(String raw) {
    final t = raw.trim();
    if (!t.startsWith('[RELAYCHAT_ACTION_CARD:') || !t.endsWith(']')) {
      return null;
    }
    final jsonPart = t.substring(23, t.length - 1);
    if (jsonPart.length > 4096) return null;
    try {
      final decoded = jsonDecode(jsonPart);
      if (decoded is! Map<String, dynamic>) return null;
      final reqId =
          _sanitizeDisplayLabel((decoded['request_id'] ?? '').toString());
      final title = _sanitizeDisplayLabel((decoded['title'] ?? '').toString());
      final summary = (decoded['summary'] ?? '').toString().trim();
      if (reqId.isEmpty || title.isEmpty) return null;
      final app = _sanitizeDisplayLabel(
          (decoded['approve_label'] ?? 'Approve').toString());
      final rej = _sanitizeDisplayLabel(
          (decoded['reject_label'] ?? 'Reject').toString());
      return ApprovalActionCard(
        requestId: reqId,
        title: title,
        summary: summary.length > 800 ? summary.substring(0, 800) : summary,
        approveLabel: app.isEmpty ? 'Approve' : app,
        rejectLabel: rej.isEmpty ? 'Reject' : rej,
      );
    } catch (_) {
      return null;
    }
  }
}

class ProxyTestResult {
  const ProxyTestResult({
    this.configured = false,
    this.reachable = false,
    this.rttMs = 0,
    this.proxyUrl = '',
  });

  factory ProxyTestResult.fromJson(Map<String, dynamic> json) =>
      ProxyTestResult(
        configured: json['configured'] as bool? ?? false,
        reachable: json['reachable'] as bool? ?? false,
        rttMs: _nonNegativeInt(json['rtt_ms'] as num?),
        proxyUrl: json['proxy_url'] as String? ?? '',
      );

  final bool configured;
  final bool reachable;
  final int rttMs;
  final String proxyUrl;
}

class DiagnosticsReport {
  const DiagnosticsReport({
    required this.vaultOk,
    required this.hasPin,
    required this.hasDuressPin,
    required this.proxy,
    required this.relays,
    required this.blossomConfigured,
    required this.serviceConfigured,
    required this.callConfigured,
    required this.meshEnabled,
    required this.meshMode,
    required this.meshUdpBound,
    required this.meshNearbyPeers,
    required this.rawJson,
  });

  factory DiagnosticsReport.fromJson(Map<String, dynamic> json) {
    final proxyMap = json['proxy'] is Map<String, dynamic>
        ? json['proxy'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final meshMap = json['mesh'] is Map<String, dynamic>
        ? json['mesh'] as Map<String, dynamic>
        : const <String, dynamic>{};
    final relaysRaw = json['relays'] as List<dynamic>? ?? const [];
    return DiagnosticsReport(
      vaultOk: json['vault_ok'] as bool? ?? false,
      hasPin: json['has_pin'] as bool? ?? false,
      hasDuressPin: json['has_duress_pin'] as bool? ?? false,
      proxy: ProxyTestResult.fromJson(proxyMap),
      relays: relaysRaw
          .whereType<Map<String, dynamic>>()
          .map(Map<String, dynamic>.unmodifiable)
          .toList(growable: false),
      blossomConfigured: json['blossom_configured'] as bool? ?? false,
      serviceConfigured: json['service_configured'] as bool? ?? false,
      callConfigured: json['call_configured'] as bool? ?? false,
      meshEnabled: meshMap['enabled'] as bool? ?? false,
      meshMode: meshMap['mode'] as String? ?? 'off',
      meshUdpBound: meshMap['udp_bound'] as bool? ?? false,
      meshNearbyPeers: _nonNegativeInt(meshMap['nearby_peers'] as num?),
      rawJson: const JsonEncoder.withIndent('  ').convert(json),
    );
  }

  final bool vaultOk;
  final bool hasPin;
  final bool hasDuressPin;
  final ProxyTestResult proxy;
  final List<Map<String, dynamic>> relays;
  final bool blossomConfigured;
  final bool serviceConfigured;
  final bool callConfigured;
  final bool meshEnabled;
  final String meshMode;
  final bool meshUdpBound;
  final int meshNearbyPeers;
  final String rawJson;
}

/// Zero-server encrypted poll card (`[RELAYCHAT_POLL:{...}]`) compatible with
/// both online OpenMLS groups and offline RelayMesh chats (Issue #16).
class EncryptedPollCard {
  const EncryptedPollCard({
    required this.pollId,
    required this.question,
    required this.options,
    this.multiSelect = false,
    this.purpose = 'poll',
    this.deadlineMs,
  });

  final String pollId;
  final String question;
  final List<String> options;
  final bool multiSelect;
  final String purpose;
  final int? deadlineMs;
  bool get closed =>
      deadlineMs != null &&
      DateTime.now().millisecondsSinceEpoch >= deadlineMs!;

  String encode() => '[RELAYCHAT_POLL:${jsonEncode({
            'poll_id': pollId,
            'question': _sanitizeDisplayLabel(question),
            'options': options
                .map(_sanitizeDisplayLabel)
                .where((o) => o.isNotEmpty)
                .take(8)
                .toList(growable: false),
            'multi_select': multiSelect,
            if (purpose != 'poll') 'purpose': purpose,
            if (deadlineMs != null) 'deadline': deadlineMs,
          })}]';

  static EncryptedPollCard? tryParse(String raw) {
    final t = raw.trim();
    if (!t.startsWith('[RELAYCHAT_POLL:') || !t.endsWith(']')) return null;
    final jsonPart = t.substring(16, t.length - 1);
    if (jsonPart.length > 4096) return null;
    try {
      final decoded = jsonDecode(jsonPart);
      if (decoded is! Map<String, dynamic>) return null;
      final pollId =
          _sanitizeDisplayLabel((decoded['poll_id'] ?? '').toString());
      final question =
          _sanitizeDisplayLabel((decoded['question'] ?? '').toString());
      final rawOpts = decoded['options'];
      if (pollId.isEmpty || question.isEmpty || rawOpts is! List) return null;
      final options = rawOpts
          .map((e) => _sanitizeDisplayLabel(e.toString()))
          .where((e) => e.isNotEmpty)
          .take(8)
          .toList(growable: false);
      if (options.length < 2) return null;
      final deadline = decoded['deadline'] as int?;
      if (deadline != null && (deadline <= 0 || deadline > 8640000000000000)) {
        return null;
      }
      return EncryptedPollCard(
        deadlineMs: deadline,
        pollId: pollId,
        question: question,
        options: List.unmodifiable(options),
        multiSelect: decoded['multi_select'] == true,
        purpose: switch (decoded['purpose']) {
          'notice' => 'notice',
          'checkin' => 'checkin',
          _ => 'poll',
        },
      );
    } catch (_) {
      return null;
    }
  }
}

/// Encrypted poll vote payload (`[RELAYCHAT_POLL_VOTE:{...}]`).
class PollVotePayload {
  const PollVotePayload({
    required this.pollId,
    required this.selectedOptions,
  });

  final String pollId;
  final List<int> selectedOptions;

  String encode() => '[RELAYCHAT_POLL_VOTE:${jsonEncode({
            'poll_id': pollId,
            'options': selectedOptions,
          })}]';

  static PollVotePayload? tryParse(String raw) {
    final t = raw.trim();
    if (!t.startsWith('[RELAYCHAT_POLL_VOTE:') || !t.endsWith(']')) {
      return null;
    }
    final jsonPart = t.substring(21, t.length - 1);
    if (jsonPart.length > 1024) return null;
    try {
      final decoded = jsonDecode(jsonPart);
      if (decoded is! Map<String, dynamic>) return null;
      final pollId =
          _sanitizeDisplayLabel((decoded['poll_id'] ?? '').toString());
      final rawOpts = decoded['options'];
      if (pollId.isEmpty || rawOpts is! List) return null;
      final indices = rawOpts
          .whereType<num>()
          .map((n) => n.toInt())
          .where((i) => i >= 0 && i < 8)
          .toSet()
          .toList()
        ..sort();
      return PollVotePayload(
        pollId: pollId,
        selectedOptions: List.unmodifiable(indices),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Aggregated per-sender deduplicated vote tally for an [EncryptedPollCard].
class PollTally {
  const PollTally({
    required this.counts,
    required this.totalVoters,
    required this.mySelections,
    this.respondents = const {},
  });

  final List<int> counts;
  final int totalVoters;
  final Set<int> mySelections;
  final Map<String, int> respondents;
}

/// Time-bounded, revocable OpenMLS group invite QR token (Issue #16).
class GroupInviteToken {
  const GroupInviteToken({
    required this.conversationId,
    required this.groupTitle,
    required this.inviterPubkey,
    required this.nonce,
    required this.createdAtMs,
    required this.expiresAtMs,
    this.maxUses = 10,
  });

  final String conversationId;
  final String groupTitle;
  final String inviterPubkey;
  final String nonce;
  final int createdAtMs;
  final int expiresAtMs;
  final int maxUses;

  bool isExpiredAt(int nowMs) => nowMs >= expiresAtMs;

  String encode() => jsonEncode({
        'kind': 'relaychat.group.invite.v1',
        'conversation_id': conversationId,
        'group_title': _sanitizeDisplayLabel(groupTitle),
        'inviter_pubkey': inviterPubkey,
        'nonce': nonce,
        'created_at_ms': createdAtMs,
        'expires_at_ms': expiresAtMs,
        'max_uses': maxUses,
      });

  static GroupInviteToken? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > 2048) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['kind'] != 'relaychat.group.invite.v1') return null;
      final cid = (decoded['conversation_id'] ?? '').toString().trim();
      final title =
          _sanitizeDisplayLabel((decoded['group_title'] ?? '').toString());
      final inviter = (decoded['inviter_pubkey'] ?? '').toString().trim();
      final nonce = (decoded['nonce'] ?? '').toString().trim();
      final created = (decoded['created_at_ms'] as num?)?.toInt() ?? 0;
      final expires = (decoded['expires_at_ms'] as num?)?.toInt() ?? 0;
      final maxUses =
          ((decoded['max_uses'] as num?)?.toInt() ?? 10).clamp(1, 100);
      if (cid.isEmpty ||
          inviter.isEmpty ||
          nonce.isEmpty ||
          expires <= created) {
        return null;
      }
      return GroupInviteToken(
        conversationId: cid,
        groupTitle: title.isEmpty ? 'Encrypted Group' : title,
        inviterPubkey: inviter,
        nonce: nonce,
        createdAtMs: created,
        expiresAtMs: expires,
        maxUses: maxUses,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Compact ≤220-byte LoRa / Meshtastic bridge frame envelope (Issue #17).
class LoraEncodedFrame {
  const LoraEncodedFrame({
    required this.frameBase64,
    required this.bytes,
    this.maxBytes = 220,
  });

  factory LoraEncodedFrame.fromJson(Map<String, dynamic> json) =>
      LoraEncodedFrame(
        frameBase64: (json['frame_b64'] ?? '').toString(),
        bytes: _nonNegativeInt(json['bytes'] as num?),
        maxBytes: (json['max_bytes'] as num?)?.toInt() ?? 220,
      );

  final String frameBase64;
  final int bytes;
  final int maxBytes;
}
