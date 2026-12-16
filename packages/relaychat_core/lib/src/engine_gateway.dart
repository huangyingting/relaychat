import 'dart:async';
import 'dart:typed_data';

import 'models.dart';

/// Pure-Dart multi-plane engine contract implemented by both the persistent
/// Worker Isolate FFI gateway (`WorkerIsolateEngineGateway`) and deterministic
/// in-memory test/preview doubles (`InMemoryMultiPlaneGateway`).
abstract interface class RelayChatEngineGateway {
  /// Reactive stream of engine-pushed events (`messageUpserted`,
  /// `conversationUpdated`, `meshPeerUpdated`, `callStateChanged`, etc.).
  Stream<BridgeEvent> get events;

  // === Accounts & Vault ===
  Future<List<AccountSummary>> listAccounts();

  Future<AccountSummary> createNostrAccount({
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  });

  Future<AccountSummary> importNostrAccount({
    required String secretInput,
    String? password,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  });

  Future<AccountSummary> createLocalMeshAccount({String? displayName});

  Future<AccountSummary> activateAccount(String accountId);

  Future<void> logoutAccount(
    String accountId, {
    bool eraseLocalData = false,
  });

  Future<BackupExportBundle> exportBackup({
    required String accountId,
    required int sessionGeneration,
    required String passphrase,
    String? currentPin,
  });

  Future<AccountSummary> restoreBackup({
    required String passphrase,
    required String encryptedBundle,
  });

  // === Endpoints, Auxiliary Services & Settings ===
  Future<OperationReceipt> configureEndpoints({
    required String accountId,
    required int sessionGeneration,
    required EndpointConfig endpoints,
  });

  Future<List<String>> bootstrapRelays(String serviceUrl);

  Future<Map<String, dynamic>> registerDeviceSession({
    required String accountId,
    required int sessionGeneration,
    required String platform,
  });

  Future<void> putSetting({
    required String accountId,
    required int sessionGeneration,
    required String name,
    required String value,
  });

  Future<String?> getSetting({
    required String accountId,
    required int sessionGeneration,
    required String name,
  });

  // === State & Conversations ===
  Future<EngineStateSnapshot> loadSnapshot({
    required String accountId,
    required int sessionGeneration,
  });

  Future<List<ConversationSummary>> listConversations({
    required String accountId,
    required int sessionGeneration,
    bool includeArchived = false,
  });

  Future<ConversationSummary> createConversation({
    required String accountId,
    required int sessionGeneration,
    required String plane,
    required String cryptoSuite,
    required String kind,
    String title = '',
    List<String> invitees = const [],
  });

  Future<ConversationSummary> setConversationArchived({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool archived,
  });

  Future<void> deleteConversation({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
  });

  Future<List<ParticipantSummary>> listMembers({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
  });

  Future<OperationReceipt> modifyMembership({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String action, // 'add' | 'remove' | 'self_update' | 'leave'
    String peer = '',
  });

  Future<String> publishMlsKeyPackage({
    required String accountId,
    required int sessionGeneration,
  });

  // === Rich Timeline, Search & Encrypted Blossom Media ===
  Future<TimelinePage> loadTimeline({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    String? cursor,
    int limit = 50,
  });

  Future<OperationReceipt> sendTextMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String clientId,
    required String text,
    String? replyTo,
    int? expiresInMs,
  });

  Future<OperationReceipt> reactToMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
    required String reaction,
  });

  Future<OperationReceipt> editMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
    required String replacementText,
  });

  Future<OperationReceipt> redactMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
  });

  Future<void> markRead({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String messageId,
  });

  Future<List<MessageItem>> searchMessages({
    required String accountId,
    required int sessionGeneration,
    required String query,
    int limit = 50,
  });

  Future<(OperationReceipt, AttachmentSummary)> sendAttachment({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String clientId,
    required String filePath,
    String? mimeType,
    int? expiresInMs,
    String? thumbnailB64,
  });

  Future<AttachmentSummary> downloadAttachment({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  });

  /// Decrypts an at-rest encrypted (`RCAT1`) cached attachment into RAM without
  /// writing plaintext to flash storage (Alert #4).
  Future<Uint8List?> readAttachmentBytes({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  });

  // === RelayMesh v1 & BitChat Offline Mesh ===
  Future<MeshStatus> startMesh({
    required String accountId,
    required int sessionGeneration,
    String mode = 'balanced',
    List<String> peerUdpAddrs = const [],
  });

  Future<MeshStatus> stopMesh({
    required String accountId,
    required int sessionGeneration,
  });

  Future<MeshStatus> getMeshStatus({
    required String accountId,
    required int sessionGeneration,
  });

  Future<String> generateMeshQr({
    required String accountId,
    required int sessionGeneration,
    bool includeNostrBinding = true,
  });

  Future<PeerSummary> verifyMeshQr({
    required String accountId,
    required int sessionGeneration,
    required String qrJson,
    bool consentNostrBinding = true,
  });

  Future<void> ingestGattFrame({
    required String accountId,
    required String sourceTag,
    required String frameBase64,
  });

  Future<List<String>> drainGattFrames();

  Future<LoraEncodedFrame> encodeLoraFrame({
    required String accountId,
    required int sessionGeneration,
    required String text,
    int hopTtl = 3,
  });

  Future<MessageItem?> ingestLoraFrame({
    required String accountId,
    required int sessionGeneration,
    required String frameBase64,
  });

  // === Contacts & Trust ===
  Future<List<PeerSummary>> listPeers({
    required String accountId,
    required int sessionGeneration,
    String? plane,
  });

  Future<PeerSummary> upsertPeer({
    required String accountId,
    required int sessionGeneration,
    required String plane,
    required String externalId,
    String? name,
  });

  Future<PeerSummary> setPeerTrust({
    required String accountId,
    required int sessionGeneration,
    required String peerId,
    required String trust,
  });

  // === E2EE Calls ===
  Future<CallSessionView> startCall({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    bool video = false,
  });

  Future<CallSessionView> joinCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String conversationId,
    String? invitationCapability,
  });

  Future<CallSessionView> endCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    bool endForAll = false,
  });

  Future<CallSessionView> setCallMute({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required bool muted,
  });

  Future<CallSessionView> setCallCamera({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required bool cameraEnabled,
  });

  Future<CallSessionView> rotateCallKeys({
    required String accountId,
    required int sessionGeneration,
    required String callId,
  });

  Future<String> encryptCallFrame({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String frameBase64,
  });

  // === v2 Capabilities: PIN Lock, NIP-00/02/05/46/65, Device Pairing, Voice/Delete, Courier, Call Reject/SFU, Aux Services ===
  Future<AccountSummary> connectNip46Account({
    required String bunkerUri,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  });

  Future<AccountSummary> setAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String pin,
    String? currentPin,
  });

  Future<AccountSummary> clearAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String currentPin,
  });

  Future<bool> verifyAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String pin,
  });

  Future<AccountSummary> lockAccount(String accountId);

  Future<AccountSummary> unlockAccount({
    required String accountId,
    required String pin,
  });

  Future<Map<String, dynamic>> publishProfile({
    required String accountId,
    required int sessionGeneration,
    required ProfileMetadata profile,
  });

  Future<ProfileMetadata> fetchProfile({
    required String accountId,
    required int sessionGeneration,
    required String pubkey,
  });

  Future<Map<String, dynamic>> publishContacts({
    required String accountId,
    required int sessionGeneration,
  });

  Future<List<PeerSummary>> syncContacts({
    required String accountId,
    required int sessionGeneration,
  });

  Future<Nip05Verification> resolveNip05(String identifier);

  Future<Map<String, dynamic>> publishNip65Relays({
    required String accountId,
    required int sessionGeneration,
    required List<RelayPolicyEntry> relays,
  });

  Future<List<RelayPolicyEntry>> fetchNip65Relays({
    required String accountId,
    required int sessionGeneration,
    required String pubkey,
  });

  Future<List<PairedDeviceSummary>> listLocalDevices({
    required String accountId,
    required int sessionGeneration,
  });

  Future<PairedDeviceSummary> revokeLocalDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  });

  Future<({String pairingToken, String pairingCode})> exportDevicePairing({
    required String accountId,
    required int sessionGeneration,
    bool includeAccountKeys = true,
    String? currentPin,
    String? passphrase,
  });

  Future<Map<String, dynamic>> acceptDevicePairing({
    String? accountId,
    required String pairingToken,
    String? passphrase,
  });

  Future<bool> cancelUpload({
    required String accountId,
    required int sessionGeneration,
    required String clientId,
  });

  Future<bool> evictAttachmentCache({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  });

  Future<void> deleteAttachment({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  });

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
  });

  Future<MeshStatus> setMeshCourierPolicy({
    required String accountId,
    required int sessionGeneration,
    required bool optIn,
  });

  Future<CallSessionView> rejectCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    bool busy = false,
  });

  Future<CallSessionView> updateCallMembership({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    List<String> addParticipants = const [],
    List<String> removeParticipants = const [],
  });

  Future<String> decryptCallFrame({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String ciphertextBase64,
  });

  Future<int> sendMeshCallFrame({
    bool pcm16 = false,
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String frameBase64,
  });

  Future<int> maintenanceSweep({
    required String accountId,
    required int sessionGeneration,
  });

  Future<Map<String, dynamic>> refreshDeviceSession({
    required String accountId,
    required int sessionGeneration,
  });

  Future<void> revokeCurrentDeviceSession({
    required String accountId,
    required int sessionGeneration,
  });

  Future<List<PairedDeviceSummary>> listServiceDevices({
    required String accountId,
    required int sessionGeneration,
  });

  Future<Map<String, dynamic>> renameServiceDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
    required String label,
    required int expectedRevision,
  });

  Future<void> revokeServiceDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  });

  Future<Map<String, dynamic>> upsertPushRegistration({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
    required String platform,
    required String token,
  });

  Future<void> deletePushRegistration({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  });

  Future<SyncedPreferences> getServicePreferences({
    required String accountId,
    required int sessionGeneration,
  });

  Future<SyncedPreferences> putServicePreferences({
    required String accountId,
    required int sessionGeneration,
    required int expectedRevision,
    required Map<String, dynamic> preferences,
  });

  Future<Map<String, dynamic>> submitDiagnostics({
    required String accountId,
    required int sessionGeneration,
    required String summary,
    List<String> entries = const [],
  });

  Future<OutboxFlushResult> flushOutbox({
    required String accountId,
    required int sessionGeneration,
  });

  Future<Map<String, dynamic>> triggerWakePush({
    required String accountId,
    required int sessionGeneration,
    required List<String> recipients,
    String? reason,
  });

  // === v5 Capabilities: Pin/Mute, Identity Binding Revocation & Cross-Plane Share Guard ===
  Future<ConversationSummary> setConversationPinned({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool pinned,
  });

  Future<ConversationSummary> setConversationMuted({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool muted,
  });

  Future<ConversationSummary> renameConversation({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String title,
  });

  Future<List<IdentityBindingSummary>> listIdentityBindings({
    required String accountId,
    required int sessionGeneration,
  });

  Future<bool> revokeIdentityBinding({
    required String accountId,
    required int sessionGeneration,
    required String bindingId,
  });

  Future<OperationReceipt> shareMessageCrossPlane({
    required String accountId,
    required int sessionGeneration,
    required String sourceMessageId,
    required String targetConversationId,
    required String clientId,
    required bool audienceConfirmed,
  });

  // === v0.5+ Capabilities: Duress PIN, Proxy Self-Test, Diagnostics, Safety Numbers & SOS ===
  Future<bool> setDuressPin({
    required String accountId,
    required int sessionGeneration,
    required String primaryPin,
    required String duressPin,
    String action = 'wipe',
  });

  Future<bool> clearDuressPin({
    required String accountId,
    required int sessionGeneration,
    required String primaryPin,
  });

  Future<bool> hasDuressPin({
    required String accountId,
    required int sessionGeneration,
  });

  Future<ProxyTestResult> testSocks5Proxy({
    required String accountId,
    required int sessionGeneration,
    String? proxyUrl,
  });

  Future<DiagnosticsReport> runDiagnostics({
    required String accountId,
    required int sessionGeneration,
  });

  Future<String> computeSafetyNumber({
    required String accountId,
    required int sessionGeneration,
    required String peerKey,
    String? plane,
  });

  Future<MessageItem> sendMeshSos({
    required String accountId,
    required int sessionGeneration,
    String note = '',
    double? lat,
    double? lon,
    double? accuracyM,
  });

  /// Hints whether the host app is currently backgrounded so native event
  /// pumps can elongate idle sleep intervals for mobile battery savings (#56).
  void setAppBackgrounded(bool backgrounded);

  /// Suspends or resumes persistent Nostr relay WebSockets so mobile cellular
  /// modems can enter deep sleep in background (Signal/WhatsApp architecture, #56).
  Future<void> setEnginePowerState({required bool backgrounded});

  Future<void> close();
}
