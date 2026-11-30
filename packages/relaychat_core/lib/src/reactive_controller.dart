import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'engine_gateway.dart';
import 'models.dart';

/// Pure-Dart unidirectional reactive state container for RelayChat.
///
/// Subscribes to [RelayChatEngineGateway.events] so UI layers reactively
/// re-render without polling timers, while enforcing `sessionGeneration`
/// isolation across account switches and logouts.
class RelayChatController {
  RelayChatController(this.gateway) {
    _eventSub = gateway.events.listen(_handleBridgeEvent);
  }

  final RelayChatEngineGateway gateway;
  final _listeners = <void Function()>{};
  StreamSubscription<BridgeEvent>? _eventSub;

  bool _initialized = false;
  bool _busy = false;
  bool _disposed = false;

  List<AccountSummary> _accounts = const [];
  AccountSummary? _activeAccount;
  EndpointConfig _endpoints = const EndpointConfig();
  List<CapabilitySet> _capabilities = const [];
  List<ConversationSummary> _conversations = const [];
  List<PeerSummary> _peers = const [];
  MeshStatus _mesh = const MeshStatus();
  List<CallSessionView> _calls = const [];

  String _planeFilter = 'all';
  String? _selectedConversationId;
  final Map<String, List<MessageItem>> _timelines = {};
  final Map<String, List<ParticipantSummary>> _members = {};

  String _searchQuery = '';
  List<MessageItem> _searchResults = const [];

  MessageItem? _replyingTo;
  MessageItem? _editingMessage;
  int? _disappearingTtlMs;

  BackupExportBundle? _lastBackup;
  String? _lastMeshQr;
  String? _lastKeyPackageRef;
  bool _deviceSessionRegistered = false;

  String? _statusMessage;
  String? _errorMessage;

  // === Read-only selectors ===
  bool get initialized => _initialized;
  bool get busy => _busy;
  List<AccountSummary> get accounts => _accounts;
  AccountSummary? get activeAccount => _activeAccount;
  EndpointConfig get endpoints => _endpoints;
  List<CapabilitySet> get capabilities => _capabilities;
  List<ConversationSummary> get allConversations => _conversations;
  List<PeerSummary> get peers => _peers;
  MeshStatus get mesh => _mesh;
  List<CallSessionView> get calls => _calls;
  CallSessionView? get activeCall =>
      _calls.where((c) => c.isActive).firstOrNull;

  String get planeFilter => _planeFilter;
  String? get selectedConversationId => _selectedConversationId;
  String get searchQuery => _searchQuery;
  List<MessageItem> get searchResults => _searchResults;
  MessageItem? get replyingTo => _replyingTo;
  MessageItem? get editingMessage => _editingMessage;
  int? get disappearingTtlMs => _disappearingTtlMs;
  BackupExportBundle? get lastBackup => _lastBackup;
  String? get lastMeshQr => _lastMeshQr;
  String? get lastKeyPackageRef => _lastKeyPackageRef;
  bool get deviceSessionRegistered => _deviceSessionRegistered;
  String? get statusMessage => _statusMessage;
  String? get errorMessage => _errorMessage;

  List<ConversationSummary> get filteredConversations {
    if (_planeFilter == 'all') return _conversations;
    return _conversations
        .where((c) => c.plane == _planeFilter)
        .toList(growable: false);
  }

  ConversationSummary? get selectedConversation {
    final id = _selectedConversationId;
    if (id == null) return null;
    for (final c in _conversations) {
      if (c.conversationId == id) return c;
    }
    return null;
  }

  List<MessageItem> timelineFor(String conversationId) =>
      _timelines[conversationId] ?? const [];

  List<ParticipantSummary> membersFor(String conversationId) =>
      _members[conversationId] ?? const [];

  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);

  void _notify() {
    if (_disposed) return;
    for (final listener in List<void Function()>.of(_listeners)) {
      listener();
    }
  }

  void clearNotifications() {
    _statusMessage = null;
    _errorMessage = null;
    _notify();
  }

  void setPlaneFilter(String filter) {
    _planeFilter = filter;
    _notify();
  }

  void setReplyingTo(MessageItem? message) {
    _replyingTo = message;
    if (message != null) _editingMessage = null;
    _notify();
  }

  void setEditingMessage(MessageItem? message) {
    _editingMessage = message;
    if (message != null) _replyingTo = null;
    _notify();
  }

  void setDisappearingTtlMs(int? ttlMs) {
    _disappearingTtlMs = ttlMs;
    _notify();
  }

  Future<void> initialize() async {
    await _runGuarded(() async {
      _accounts = await gateway.listAccounts();
      if (_accounts.isNotEmpty) {
        final activated =
            await gateway.activateAccount(_accounts.first.accountId);
        await _applyActivatedAccount(activated);
      }
      _initialized = true;
    });
  }

  Future<void> createNostrAccount({
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    await _runGuarded(() async {
      final acct = await gateway.createNostrAccount(
        displayName: displayName,
        endpoints: endpoints,
      );
      _accounts = await gateway.listAccounts();
      await _applyActivatedAccount(acct);
      _statusMessage = '已创建 Nostr + RelayMesh 双栈加密账户';
    });
  }

  Future<void> importNostrAccount({
    required String secretInput,
    String? password,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    await _runGuarded(() async {
      final acct = await gateway.importNostrAccount(
        secretInput: secretInput,
        password: password,
        displayName: displayName,
        endpoints: endpoints,
      );
      _accounts = await gateway.listAccounts();
      await _applyActivatedAccount(acct);
      _statusMessage = '已安全导入私钥并激活加密存储库';
    });
  }

  Future<void> createLocalMeshAccount({String? displayName}) async {
    await _runGuarded(() async {
      final acct =
          await gateway.createLocalMeshAccount(displayName: displayName);
      _accounts = await gateway.listAccounts();
      await _applyActivatedAccount(acct);
      _statusMessage = '已创建纯离线近场 Mesh 账户（Noise XX + Ed25519）';
    });
  }

  Future<void> restoreBackup({
    required String passphrase,
    required String encryptedBundle,
  }) async {
    await _runGuarded(() async {
      final acct = await gateway.restoreBackup(
        passphrase: passphrase,
        encryptedBundle: encryptedBundle,
      );
      _accounts = await gateway.listAccounts();
      await _applyActivatedAccount(acct);
      _statusMessage = '已从 Argon2id 加密备份包恢复账户';
    });
  }

  Future<void> switchAccount(String accountId) async {
    await _runGuarded(() async {
      final acct = await gateway.activateAccount(accountId);
      await _applyActivatedAccount(acct);
    });
  }

  Future<void> logoutCurrentAccount({bool eraseLocalData = false}) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.logoutAccount(
        acct.accountId,
        eraseLocalData: eraseLocalData,
      );
      _timelines.clear();
      _members.clear();
      _selectedConversationId = null;
      _lastBackup = null;
      _lastMeshQr = null;
      _deviceSessionRegistered = false;
      _accounts = await gateway.listAccounts();
      if (eraseLocalData && _accounts.isNotEmpty) {
        final next = await gateway.activateAccount(_accounts.first.accountId);
        await _applyActivatedAccount(next);
      } else {
        _activeAccount = null;
        _conversations = const [];
        _peers = const [];
        _calls = const [];
        _mesh = const MeshStatus();
      }
      _statusMessage = eraseLocalData ? '已彻底擦除本地加密账户数据' : '已安全退出当前会话';
    });
  }

  Future<BackupExportBundle?> exportBackup(String passphrase) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    BackupExportBundle? bundle;
    await _runGuarded(() async {
      bundle = await gateway.exportBackup(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        passphrase: passphrase,
      );
      if (_isCurrentSession(acct)) {
        _lastBackup = bundle;
        _statusMessage = '已生成 Argon2id 加密备份与 NIP-49 ncryptsec';
      }
    });
    return bundle;
  }

  Future<void> updateEndpoints(EndpointConfig endpoints) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.configureEndpoints(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        endpoints: endpoints,
      );
      await _refreshSnapshotFor(acct);
      _statusMessage = '已更新中继、Blossom 与通话服务端点';
    });
  }

  Future<List<String>> discoverBootstrapRelays(String serviceUrl) async {
    var discovered = <String>[];
    await _runGuarded(() async {
      discovered = await gateway.bootstrapRelays(serviceUrl);
      if (discovered.isNotEmpty) {
        _endpoints = _endpoints.copyWith(
          relays: discovered,
          dmRelays:
              _endpoints.dmRelays.isEmpty ? discovered : _endpoints.dmRelays,
          serviceUrl: serviceUrl,
          blossomUrl: _endpoints.blossomUrl.isEmpty
              ? serviceUrl
              : _endpoints.blossomUrl,
          callUrl: _endpoints.callUrl.isEmpty ? serviceUrl : _endpoints.callUrl,
        );
        _statusMessage = '已从引导服务发现 ${discovered.length} 个推荐中继';
      }
    });
    return discovered;
  }

  Future<void> registerDeviceSession({String platform = 'desktop'}) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.registerDeviceSession(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        platform: platform,
      );
      if (_isCurrentSession(acct)) {
        _deviceSessionRegistered = true;
        _statusMessage = '已完成 NIP-98 + Ed25519 JWS 设备会话注册';
      }
    });
  }

  Future<String?> publishMlsKeyPackage() async {
    final acct = _activeAccount;
    if (acct == null) return null;
    String? ref;
    await _runGuarded(() async {
      ref = await gateway.publishMlsKeyPackage(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      if (_isCurrentSession(acct)) {
        _lastKeyPackageRef = ref;
        _statusMessage = '已发布 OpenMLS KeyPackage (kind 443)';
      }
    });
    return ref;
  }

  Future<void> selectConversation(String? conversationId) async {
    _selectedConversationId = conversationId;
    _replyingTo = null;
    _editingMessage = null;
    _notify();
    if (conversationId == null) return;
    final acct = _activeAccount;
    if (acct == null) return;
    await _loadConversationDetails(acct, conversationId);
  }

  Future<ConversationSummary?> createConversation({
    required String plane,
    required String cryptoSuite,
    required String kind,
    String title = '',
    List<String> invitees = const [],
  }) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    ConversationSummary? created;
    await _runGuarded(() async {
      created = await gateway.createConversation(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        plane: plane,
        cryptoSuite: cryptoSuite,
        kind: kind,
        title: title,
        invitees: invitees,
      );
      if (_isCurrentSession(acct) && created != null) {
        _selectedConversationId = created!.conversationId;
        await _refreshSnapshotFor(acct);
        await _loadConversationDetails(acct, created!.conversationId);
      }
    });
    return created;
  }

  Future<void> modifyGroupMembership({
    required String conversationId,
    required String action,
    required String peer,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.modifyMembership(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: conversationId,
        action: action,
        peer: peer,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        await _loadConversationDetails(acct, conversationId);
        _statusMessage =
            action == 'add' ? '已添加成员并推进 OpenMLS Epoch' : '已移除成员并完成前向安全密钥棘轮更新';
      }
    });
  }

  Future<void> sendComposerText(String text) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || convId == null || text.trim().isEmpty) return;

    final editing = _editingMessage;
    final replying = _replyingTo;
    final ttl = _disappearingTtlMs;

    await _runGuarded(() async {
      if (editing != null) {
        await gateway.editMessage(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: convId,
          targetId: editing.messageId,
          replacementText: text,
        );
      } else {
        await gateway.sendTextMessage(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: convId,
          clientId: _generateClientId(),
          text: text,
          replyTo: replying?.messageId,
          expiresInMs: ttl,
        );
      }
      if (_isCurrentSession(acct)) {
        _editingMessage = null;
        _replyingTo = null;
        await _loadConversationDetails(acct, convId);
        await _refreshSnapshotFor(acct);
      }
    });
  }

  Future<void> toggleReaction(String messageId, String emoji) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || convId == null) return;
    await _runGuarded(() async {
      await gateway.reactToMessage(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: convId,
        targetId: messageId,
        reaction: emoji,
      );
      if (_isCurrentSession(acct)) {
        await _loadConversationDetails(acct, convId);
      }
    });
  }

  Future<void> redactMessage(String messageId) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || convId == null) return;
    await _runGuarded(() async {
      await gateway.redactMessage(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: convId,
        targetId: messageId,
      );
      if (_isCurrentSession(acct)) {
        await _loadConversationDetails(acct, convId);
      }
    });
  }

  Future<void> sendEncryptedAttachment({
    required String filePath,
    String? mimeType,
  }) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || convId == null) return;
    await _runGuarded(() async {
      await gateway.sendAttachment(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: convId,
        clientId: _generateClientId(),
        filePath: filePath,
        mimeType: mimeType,
      );
      if (_isCurrentSession(acct)) {
        await _loadConversationDetails(acct, convId);
        await _refreshSnapshotFor(acct);
        _statusMessage = '已完成 AES-256-GCM 端到端加密附件上传与发送';
      }
    });
  }

  Future<AttachmentSummary?> downloadAttachment(String attachmentId) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null) return null;
    AttachmentSummary? downloaded;
    await _runGuarded(() async {
      downloaded = await gateway.downloadAttachment(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        attachmentId: attachmentId,
      );
      if (_isCurrentSession(acct) && convId != null) {
        await _loadConversationDetails(acct, convId);
        _statusMessage = '已下载并校验 SHA-256 解密附件';
      }
    });
    return downloaded;
  }

  Future<void> searchDecryptedMessages(String query) async {
    _searchQuery = query;
    final acct = _activeAccount;
    if (acct == null || query.trim().isEmpty) {
      _searchResults = const [];
      _notify();
      return;
    }
    await _runGuarded(() async {
      final hits = await gateway.searchMessages(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        query: query.trim(),
      );
      if (_isCurrentSession(acct)) {
        _searchResults = hits;
      }
    });
  }

  Future<void> configureMesh({
    required String mode,
    List<String> peerUdpAddrs = const [],
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      final status = mode == 'off'
          ? await gateway.stopMesh(
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
            )
          : await gateway.startMesh(
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
              mode: mode,
              peerUdpAddrs: peerUdpAddrs,
            );
      if (_isCurrentSession(acct)) {
        _mesh = status;
        await _refreshSnapshotFor(acct);
        _statusMessage =
            mode == 'off' ? '离线近场 Mesh 已关闭' : '离线近场 Mesh 已启动（模式：$mode）';
      }
    });
  }

  Future<String?> generateMeshIdentityQr({
    bool includeNostrBinding = true,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    String? qr;
    await _runGuarded(() async {
      qr = await gateway.generateMeshQr(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        includeNostrBinding: includeNostrBinding,
      );
      if (_isCurrentSession(acct)) {
        _lastMeshQr = qr;
      }
    });
    return qr;
  }

  Future<PeerSummary?> verifyPeerMeshQr(
    String qrJson, {
    bool consentNostrBinding = true,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    PeerSummary? verified;
    await _runGuarded(() async {
      verified = await gateway.verifyMeshQr(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        qrJson: qrJson,
        consentNostrBinding: consentNostrBinding,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        _statusMessage = '二维码签名校验通过，已固定 Noise XX 静态密钥并标记为已验证';
      }
    });
    return verified;
  }

  Future<void> addOrUpdateContact({
    required String plane,
    required String externalId,
    String? name,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.upsertPeer(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        plane: plane,
        externalId: externalId,
        name: name,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        _statusMessage = '已保存联系人';
      }
    });
  }

  Future<void> updatePeerTrust(String peerId, String trust) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.setPeerTrust(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        peerId: peerId,
        trust: trust,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
      }
    });
  }

  Future<CallSessionView?> startCall({
    required String conversationId,
    bool video = false,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    CallSessionView? session;
    await _runGuarded(() async {
      session = await gateway.startCall(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: conversationId,
        video: video,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
      }
    });
    return session;
  }

  Future<CallSessionView?> joinCall({
    required String callId,
    required String conversationId,
    String? invitationCapability,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    CallSessionView? session;
    await _runGuarded(() async {
      session = await gateway.joinCall(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: callId,
        conversationId: conversationId,
        invitationCapability: invitationCapability,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
      }
    });
    return session;
  }

  Future<void> toggleCallMute(CallSessionView call) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.setCallMute(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: call.callId,
        muted: !call.muted,
      );
      if (_isCurrentSession(acct)) await _refreshSnapshotFor(acct);
    });
  }

  Future<void> toggleCallCamera(CallSessionView call) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.setCallCamera(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: call.callId,
        cameraEnabled: !call.cameraEnabled,
      );
      if (_isCurrentSession(acct)) await _refreshSnapshotFor(acct);
    });
  }

  Future<void> rotateCallMediaKeys(String callId) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.rotateCallKeys(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: callId,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        _statusMessage = '已轮换通话 E2EE 媒体帧密钥';
      }
    });
  }

  Future<void> endCall(String callId, {bool endForAll = true}) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.endCall(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: callId,
        endForAll: endForAll,
      );
      if (_isCurrentSession(acct)) await _refreshSnapshotFor(acct);
    });
  }

  Future<void> refreshAll() async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await _refreshSnapshotFor(acct);
      if (_selectedConversationId != null) {
        await _loadConversationDetails(acct, _selectedConversationId!);
      }
    });
  }

  Future<void> dispose() async {
    _disposed = true;
    await _eventSub?.cancel();
    _listeners.clear();
  }

  bool _isCurrentSession(AccountSummary expected) =>
      !_disposed &&
      _activeAccount?.accountId == expected.accountId &&
      _activeAccount?.sessionGeneration == expected.sessionGeneration;

  Future<void> _applyActivatedAccount(AccountSummary acct) async {
    _activeAccount = acct;
    _timelines.clear();
    _members.clear();
    _searchResults = const [];
    _searchQuery = '';
    _replyingTo = null;
    _editingMessage = null;
    await _refreshSnapshotFor(acct);
    if (_conversations.isNotEmpty) {
      _selectedConversationId = _conversations.first.conversationId;
      await _loadConversationDetails(acct, _selectedConversationId!);
    } else {
      _selectedConversationId = null;
    }
  }

  Future<void> _refreshSnapshotFor(AccountSummary acct) async {
    final snap = await gateway.loadSnapshot(
      accountId: acct.accountId,
      sessionGeneration: acct.sessionGeneration,
    );
    if (!_isCurrentSession(acct)) return;
    _activeAccount = snap.account;
    _endpoints = snap.endpoints;
    _capabilities = snap.capabilities;
    _conversations = snap.conversations;
    _peers = snap.peers;
    _mesh = snap.mesh;
    _calls = snap.calls;
  }

  Future<void> _loadConversationDetails(
    AccountSummary acct,
    String conversationId,
  ) async {
    final page = await gateway.loadTimeline(
      accountId: acct.accountId,
      sessionGeneration: acct.sessionGeneration,
      conversationId: conversationId,
      limit: 80,
    );
    final members = await gateway.listMembers(
      accountId: acct.accountId,
      sessionGeneration: acct.sessionGeneration,
      conversationId: conversationId,
    );
    if (!_isCurrentSession(acct)) return;
    // Timeline items from SQLite are descending or ascending; normalize oldest->newest.
    final sorted = page.items.toList()
      ..sort((a, b) => a.createdAtMs.compareTo(b.createdAtMs));
    _timelines[conversationId] = List.unmodifiable(sorted);
    _members[conversationId] = List.unmodifiable(members);
    if (sorted.isNotEmpty) {
      unawaited(gateway
          .markRead(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            conversationId: conversationId,
            messageId: sorted.last.messageId,
          )
          .catchError((Object _) {}));
    }
  }

  void _handleBridgeEvent(BridgeEvent event) {
    final acct = _activeAccount;
    if (acct == null || _disposed) return;
    if (event.accountId.isNotEmpty && event.accountId != acct.accountId) {
      return;
    }
    if (event.sessionGeneration != 0 &&
        event.sessionGeneration != acct.sessionGeneration) {
      return;
    }
    unawaited(() async {
      try {
        await _refreshSnapshotFor(acct);
        final selected = _selectedConversationId;
        if (selected != null) {
          await _loadConversationDetails(acct, selected);
        }
        _notify();
      } catch (_) {
        // Ignore transient races if session closed concurrently.
      }
    }());
  }

  Future<void> _runGuarded(Future<void> Function() action) async {
    _busy = true;
    _errorMessage = null;
    _notify();
    try {
      await action();
    } catch (error) {
      _errorMessage = error.toString();
    } finally {
      _busy = false;
      _notify();
    }
  }

  static final Random _rng = Random.secure();

  static String _generateClientId() {
    final bytes = List<int>.generate(12, (_) => _rng.nextInt(256));
    return 'cid-${base64UrlEncode(bytes).replaceAll('=', '')}';
  }
}

/// Deterministic in-memory multi-plane gateway for fast widget tests and offline UI previews.
class InMemoryMultiPlaneGateway implements RelayChatEngineGateway {
  final _events = StreamController<BridgeEvent>.broadcast();
  final _accounts = <String, AccountSummary>{};
  final _endpoints = <String, EndpointConfig>{};
  final _conversations = <String, List<ConversationSummary>>{};
  final _messages = <String, List<MessageItem>>{};
  final _peers = <String, List<PeerSummary>>{};
  final _members = <String, List<ParticipantSummary>>{};
  final _settings = <String, String>{};
  MeshStatus _meshStatus = const MeshStatus();
  final _calls = <String, CallSessionView>{};
  int _seq = 1;

  @override
  Stream<BridgeEvent> get events => _events.stream;

  void emitTestEvent(BridgeEvent event) => _events.add(event);

  void _emit(AccountSummary acct, String type, Map<String, dynamic> payload) {
    if (_events.isClosed) return;
    _events.add(BridgeEvent(
      accountId: acct.accountId,
      sessionGeneration: acct.sessionGeneration,
      sequence: _seq++,
      type: type,
      payload: payload,
    ));
  }

  AccountSummary _requireAccount(String accountId, int sessionGeneration) {
    final acct = _accounts[accountId];
    if (acct == null || acct.sessionGeneration != sessionGeneration) {
      throw StateError('session_closed');
    }
    return acct;
  }

  @override
  Future<List<AccountSummary>> listAccounts() async =>
      _accounts.values.toList(growable: false);

  @override
  Future<AccountSummary> createNostrAccount({
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    final idx = _accounts.length + 1;
    final pubHex = idx.toRadixString(16).padLeft(64, 'a');
    final meshFp = idx.toRadixString(16).padLeft(64, 'f');
    final acct = AccountSummary(
      accountId: 'acct-$idx',
      kind: 'nostr',
      sessionGeneration: 1,
      nostrPublicKey: pubHex,
      npub: 'npub1${pubHex.substring(0, 52)}',
      displayName: displayName,
      meshFingerprint: meshFp,
    );
    _accounts[acct.accountId] = acct;
    _endpoints[acct.accountId] = endpoints;
    _conversations[acct.accountId] = [];
    _peers[acct.accountId] = [];
    return acct;
  }

  @override
  Future<AccountSummary> importNostrAccount({
    required String secretInput,
    String? password,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) =>
      createNostrAccount(
          displayName: displayName ?? 'Imported', endpoints: endpoints);

  @override
  Future<AccountSummary> createLocalMeshAccount({String? displayName}) async {
    final idx = _accounts.length + 1;
    final meshFp = idx.toRadixString(16).padLeft(64, 'b');
    final acct = AccountSummary(
      accountId: 'local-$idx',
      kind: 'local',
      sessionGeneration: 1,
      displayName: displayName ?? 'Mesh Local',
      meshFingerprint: meshFp,
    );
    _accounts[acct.accountId] = acct;
    _endpoints[acct.accountId] = const EndpointConfig();
    _conversations[acct.accountId] = [];
    _peers[acct.accountId] = [];
    return acct;
  }

  @override
  Future<AccountSummary> activateAccount(String accountId) async {
    final acct = _accounts[accountId];
    if (acct == null) throw StateError('session_closed');
    return acct;
  }

  @override
  Future<void> logoutAccount(String accountId,
      {bool eraseLocalData = false}) async {
    final acct = _accounts[accountId];
    if (acct == null) return;
    if (eraseLocalData) {
      _accounts.remove(accountId);
      _conversations.remove(accountId);
      _peers.remove(accountId);
    } else {
      _accounts[accountId] = AccountSummary(
        accountId: acct.accountId,
        kind: acct.kind,
        sessionGeneration: acct.sessionGeneration + 1,
        meshFingerprint: acct.meshFingerprint,
        nostrPublicKey: acct.nostrPublicKey,
        npub: acct.npub,
        displayName: acct.displayName,
      );
    }
  }

  @override
  Future<BackupExportBundle> exportBackup({
    required String accountId,
    required int sessionGeneration,
    required String passphrase,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final payload = base64Encode(utf8.encode(jsonEncode(acct.toJson())));
    return BackupExportBundle(
      encryptedBundle: 'RCHATBK1:$payload',
      ncryptsec: acct.isNostr ? 'ncryptsec1previewbundle' : null,
    );
  }

  @override
  Future<AccountSummary> restoreBackup({
    required String passphrase,
    required String encryptedBundle,
  }) async {
    if (!encryptedBundle.startsWith('RCHATBK1:')) {
      throw StateError('invalid_backup');
    }
    final raw = utf8.decode(base64Decode(encryptedBundle.substring(9)));
    final acct =
        AccountSummary.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    _accounts[acct.accountId] = acct;
    _endpoints.putIfAbsent(acct.accountId, EndpointConfig.new);
    _conversations.putIfAbsent(acct.accountId, () => []);
    _peers.putIfAbsent(acct.accountId, () => []);
    return acct;
  }

  @override
  Future<OperationReceipt> configureEndpoints({
    required String accountId,
    required int sessionGeneration,
    required EndpointConfig endpoints,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _endpoints[accountId] = endpoints;
    return const OperationReceipt(
      operationId: 'op-endpoints',
      clientId: 'cid-endpoints',
      state: 'accepted',
    );
  }

  @override
  Future<List<String>> bootstrapRelays(String serviceUrl) async =>
      const ['wss://relay.damus.io', 'wss://nos.lol'];

  @override
  Future<Map<String, dynamic>> registerDeviceSession({
    required String accountId,
    required int sessionGeneration,
    required String platform,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return {'token_type': 'Bearer', 'access_token': 'preview-token'};
  }

  @override
  Future<void> putSetting({
    required String accountId,
    required int sessionGeneration,
    required String name,
    required String value,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _settings['$accountId:$name'] = value;
  }

  @override
  Future<String?> getSetting({
    required String accountId,
    required int sessionGeneration,
    required String name,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _settings['$accountId:$name'];
  }

  @override
  Future<EngineStateSnapshot> loadSnapshot({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    return EngineStateSnapshot(
      account: acct,
      endpoints: _endpoints[accountId] ?? const EndpointConfig(),
      capabilities: [
        CapabilitySet(
          plane: 'nostr',
          authenticated: acct.isNostr,
          features: const [
            'nip17_dm',
            'nip28_public_channel',
            'blossom_e2ee_attachments'
          ],
          maxTextUtf8Bytes: 16384,
          maxAttachmentBytes: 26214400,
        ),
        CapabilitySet(
          plane: 'marmot',
          authenticated: acct.isNostr,
          features: const ['openmls_rfc9420'],
          maxTextUtf8Bytes: 16384,
          maxAttachmentBytes: 26214400,
        ),
        const CapabilitySet(
          plane: 'relaymesh',
          authenticated: true,
          features: ['noise_xx_direct', 'qr_verification'],
          maxTextUtf8Bytes: 4096,
          maxAttachmentBytes: 0,
        ),
        const CapabilitySet(
          plane: 'bitchat',
          authenticated: true,
          features: ['public_255b_compat'],
          maxTextUtf8Bytes: 138,
          maxAttachmentBytes: 0,
        ),
      ],
      conversations: List.unmodifiable(_conversations[accountId] ?? const []),
      peers: List.unmodifiable(_peers[accountId] ?? const []),
      mesh: _meshStatus,
      calls: _calls.values.toList(growable: false),
      sequence: _seq,
    );
  }

  @override
  Future<List<ConversationSummary>> listConversations({
    required String accountId,
    required int sessionGeneration,
    bool includeArchived = false,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return List.unmodifiable(_conversations[accountId] ?? const []);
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
    final acct = _requireAccount(accountId, sessionGeneration);
    final list = _conversations.putIfAbsent(accountId, () => []);
    final conv = ConversationSummary(
      conversationId: 'conv-${list.length + 1}',
      plane: plane,
      externalId:
          invitees.isNotEmpty ? invitees.first : 'channel-${list.length + 1}',
      cryptoSuite: cryptoSuite,
      kind: kind,
      privacy: cryptoSuite.contains('public') ? 'public' : 'encrypted',
      encryptionEnabled: !cryptoSuite.contains('public'),
      title: title.isEmpty ? (invitees.firstOrNull ?? '新会话') : title,
      archived: false,
      lastActivityMs: DateTime.now().millisecondsSinceEpoch,
      mlsEpoch: plane == 'marmot' ? 1 : null,
    );
    list.insert(0, conv);
    _members[conv.conversationId] = [
      ParticipantSummary(
        peerId: 'self',
        externalId: acct.primaryExternalId,
        membership: 'active',
        role: 'admin',
        trust: 'verified',
      ),
      for (final inv in invitees)
        ParticipantSummary(
          peerId: 'peer-$inv',
          externalId: inv,
          membership: 'active',
          role: 'member',
          trust: 'unverified',
        ),
    ];
    return conv;
  }

  @override
  Future<List<ParticipantSummary>> listMembers({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return List.unmodifiable(_members[conversationId] ?? const []);
  }

  @override
  Future<OperationReceipt> modifyMembership({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String action,
    required String peer,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _conversations[accountId]!;
    final idx = list.indexWhere((c) => c.conversationId == conversationId);
    final old = list[idx];
    final updated = ConversationSummary(
      conversationId: old.conversationId,
      plane: old.plane,
      externalId: old.externalId,
      cryptoSuite: old.cryptoSuite,
      kind: old.kind,
      privacy: old.privacy,
      encryptionEnabled: old.encryptionEnabled,
      title: old.title,
      archived: old.archived,
      lastActivityMs: DateTime.now().millisecondsSinceEpoch,
      mlsEpoch: (old.mlsEpoch ?? 1) + 1,
    );
    list[idx] = updated;
    final members = (_members[conversationId] ?? const []).toList();
    if (action == 'add') {
      members.add(ParticipantSummary(
        peerId: 'peer-$peer',
        externalId: peer,
        membership: 'active',
        role: 'member',
        trust: 'unverified',
      ));
    } else {
      members.removeWhere((m) => m.externalId == peer);
    }
    _members[conversationId] = members;
    return OperationReceipt(
      operationId: 'op-mls-$action',
      clientId: 'cid-mls-$action',
      state: 'accepted',
    );
  }

  @override
  Future<String> publishMlsKeyPackage({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return 'kpref-openmls-rfc9420';
  }

  @override
  Future<TimelinePage> loadTimeline({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    String? cursor,
    int limit = 50,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return TimelinePage(
      items: List.unmodifiable(_messages[conversationId] ?? const []),
      hasMore: false,
    );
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
    final acct = _requireAccount(accountId, sessionGeneration);
    final now = DateTime.now().millisecondsSinceEpoch;
    final list = _messages.putIfAbsent(conversationId, () => []);
    final msg = MessageItem(
      messageId: 'msg-${list.length + 1}',
      conversationId: conversationId,
      plane: 'nostr',
      clientId: clientId,
      senderExternalId: acct.primaryExternalId,
      kind: 'text',
      createdAtMs: now,
      expiresAtMs: expiresInMs != null ? now + expiresInMs : null,
      contentState: 'decrypted',
      deliveryState: 'accepted',
      decryptedBody: text,
      replyToId: replyTo,
    );
    list.add(msg);
    _emit(acct, 'messageUpserted', {'conversation_id': conversationId});
    return OperationReceipt(
      operationId: 'op-${msg.messageId}',
      clientId: clientId,
      state: 'accepted',
      messageId: msg.messageId,
    );
  }

  @override
  Future<OperationReceipt> reactToMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
    required String reaction,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final list = _messages[conversationId] ?? [];
    final idx = list.indexWhere((m) => m.messageId == targetId);
    if (idx != -1) {
      final old = list[idx];
      final updatedReactions = <String, List<String>>{
        for (final e in old.reactions.entries) e.key: List<String>.of(e.value),
      };
      final senders = updatedReactions.putIfAbsent(reaction, () => []);
      if (!senders.contains(acct.primaryExternalId)) {
        senders.add(acct.primaryExternalId);
      }
      list[idx] = MessageItem(
        messageId: old.messageId,
        conversationId: old.conversationId,
        plane: old.plane,
        senderExternalId: old.senderExternalId,
        kind: old.kind,
        createdAtMs: old.createdAtMs,
        expiresAtMs: old.expiresAtMs,
        contentState: old.contentState,
        deliveryState: old.deliveryState,
        decryptedBody: old.decryptedBody,
        replyToId: old.replyToId,
        reactions: updatedReactions,
        edited: old.edited,
        attachments: old.attachments,
      );
    }
    return OperationReceipt(
      operationId: 'op-react',
      clientId: 'cid-react',
      state: 'accepted',
      messageId: targetId,
    );
  }

  @override
  Future<OperationReceipt> editMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
    required String replacementText,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _messages[conversationId] ?? [];
    final idx = list.indexWhere((m) => m.messageId == targetId);
    if (idx != -1) {
      final old = list[idx];
      list[idx] = MessageItem(
        messageId: old.messageId,
        conversationId: old.conversationId,
        plane: old.plane,
        senderExternalId: old.senderExternalId,
        kind: old.kind,
        createdAtMs: old.createdAtMs,
        expiresAtMs: old.expiresAtMs,
        contentState: old.contentState,
        deliveryState: old.deliveryState,
        decryptedBody: replacementText,
        replyToId: old.replyToId,
        reactions: old.reactions,
        edited: true,
        attachments: old.attachments,
      );
    }
    return OperationReceipt(
      operationId: 'op-edit',
      clientId: 'cid-edit',
      state: 'accepted',
      messageId: targetId,
    );
  }

  @override
  Future<OperationReceipt> redactMessage({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String targetId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _messages[conversationId] ?? [];
    final idx = list.indexWhere((m) => m.messageId == targetId);
    if (idx != -1) {
      final old = list[idx];
      list[idx] = MessageItem(
        messageId: old.messageId,
        conversationId: old.conversationId,
        plane: old.plane,
        senderExternalId: old.senderExternalId,
        kind: old.kind,
        createdAtMs: old.createdAtMs,
        contentState: 'redacted',
        deliveryState: old.deliveryState,
      );
    }
    return OperationReceipt(
      operationId: 'op-redact',
      clientId: 'cid-redact',
      state: 'accepted',
      messageId: targetId,
    );
  }

  @override
  Future<void> markRead({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String messageId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
  }

  @override
  Future<List<MessageItem>> searchMessages({
    required String accountId,
    required int sessionGeneration,
    required String query,
    int limit = 50,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final q = query.toLowerCase();
    return _messages.values
        .expand((list) => list)
        .where((m) =>
            !m.isRedacted &&
            (m.decryptedBody?.toLowerCase().contains(q) ?? false))
        .take(limit)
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
    final acct = _requireAccount(accountId, sessionGeneration);
    final list = _messages.putIfAbsent(conversationId, () => []);
    final msgId = 'msg-att-${list.length + 1}';
    final att = AttachmentSummary(
      attachmentId: 'att-${list.length + 1}',
      messageId: msgId,
      fileName: filePath.split('/').last,
      mimeType: mimeType ?? 'application/octet-stream',
      url: 'https://blossom.local/${list.length + 1}',
      ciphertextSha256:
          'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      bytes: 1024,
      state: 'uploaded',
      localCachePath: filePath,
    );
    list.add(MessageItem(
      messageId: msgId,
      conversationId: conversationId,
      plane: 'nostr',
      senderExternalId: acct.primaryExternalId,
      kind: 'attachment',
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      contentState: 'decrypted',
      deliveryState: 'accepted',
      decryptedBody: '📎 ${att.fileName}',
      attachments: [att],
    ));
    return (
      OperationReceipt(
        operationId: 'op-$msgId',
        clientId: clientId,
        state: 'accepted',
        messageId: msgId,
      ),
      att,
    );
  }

  @override
  Future<AttachmentSummary> downloadAttachment({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    for (final list in _messages.values) {
      for (final msg in list) {
        for (final att in msg.attachments) {
          if (att.attachmentId == attachmentId) return att;
        }
      }
    }
    throw StateError('attachment_not_found');
  }

  @override
  Future<MeshStatus> startMesh({
    required String accountId,
    required int sessionGeneration,
    String mode = 'balanced',
    List<String> peerUdpAddrs = const [],
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _meshStatus = MeshStatus(
      enabled: true,
      mode: mode,
      bluetoothState: 'ready',
      nearbyPeerCount: peerUdpAddrs.length,
      courierQueueLen: 0,
      localUdpAddr: '127.0.0.1:49152',
    );
    return _meshStatus;
  }

  @override
  Future<MeshStatus> stopMesh({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _meshStatus = const MeshStatus(enabled: false, mode: 'off');
    return _meshStatus;
  }

  @override
  Future<MeshStatus> getMeshStatus({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _meshStatus;
  }

  @override
  Future<String> generateMeshQr({
    required String accountId,
    required int sessionGeneration,
    bool includeNostrBinding = true,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    return jsonEncode({
      'version': 'relaychat.mesh.id.v1',
      'mesh_fingerprint': acct.meshFingerprint,
      'nostr_public_key': includeNostrBinding ? acct.nostrPublicKey : null,
      'signature_b64': 'preview-sig',
    });
  }

  @override
  Future<PeerSummary> verifyMeshQr({
    required String accountId,
    required int sessionGeneration,
    required String qrJson,
    bool consentNostrBinding = true,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final decoded = jsonDecode(qrJson) as Map<String, dynamic>;
    final fp = decoded['mesh_fingerprint'] as String? ?? ('d' * 64);
    final peer = PeerSummary(
      peerId: 'peer-$fp',
      plane: 'relaymesh',
      externalId: fp,
      fingerprint: fp,
      name: 'Verified Nearby Peer',
      trust: 'verified',
      lastSeenMs: DateTime.now().millisecondsSinceEpoch,
    );
    final list = _peers.putIfAbsent(accountId, () => []);
    list.removeWhere((p) => p.externalId == fp);
    list.add(peer);
    return peer;
  }

  @override
  Future<void> ingestGattFrame({
    required String accountId,
    required String sourceTag,
    required String frameBase64,
  }) async {}

  @override
  Future<List<String>> drainGattFrames() async => const [];

  @override
  Future<List<PeerSummary>> listPeers({
    required String accountId,
    required int sessionGeneration,
    String? plane,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final all = _peers[accountId] ?? const [];
    if (plane == null) return List.unmodifiable(all);
    return all.where((p) => p.plane == plane).toList(growable: false);
  }

  @override
  Future<PeerSummary> upsertPeer({
    required String accountId,
    required int sessionGeneration,
    required String plane,
    required String externalId,
    String? name,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _peers.putIfAbsent(accountId, () => []);
    list.removeWhere((p) => p.plane == plane && p.externalId == externalId);
    final peer = PeerSummary(
      peerId: 'peer-${list.length + 1}',
      plane: plane,
      externalId: externalId,
      name: name,
      trust: 'unverified',
      lastSeenMs: DateTime.now().millisecondsSinceEpoch,
    );
    list.add(peer);
    return peer;
  }

  @override
  Future<PeerSummary> setPeerTrust({
    required String accountId,
    required int sessionGeneration,
    required String peerId,
    required String trust,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _peers[accountId] ?? [];
    final idx = list.indexWhere((p) => p.peerId == peerId);
    final old = list[idx];
    final updated = PeerSummary(
      peerId: old.peerId,
      plane: old.plane,
      externalId: old.externalId,
      fingerprint: old.fingerprint,
      name: old.name,
      trust: trust,
      lastSeenMs: old.lastSeenMs,
    );
    list[idx] = updated;
    return updated;
  }

  @override
  Future<CallSessionView> startCall({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    bool video = false,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final call = CallSessionView(
      callId: 'call-${_calls.length + 1}',
      conversationId: conversationId,
      state: 'connected',
      mediaE2ee: true,
      muted: false,
      cameraEnabled: video,
      revision: 1,
      keyEpoch: 1,
      keyFingerprint: '9f86d081884c7d659a2feaa0c55ad015',
      invitationCapability: 'cap-preview-token',
      sfuUrl: 'wss://sfu.relaychat.local',
    );
    _calls[call.callId] = call;
    return call;
  }

  @override
  Future<CallSessionView> joinCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String conversationId,
    String? invitationCapability,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final call = CallSessionView(
      callId: callId,
      conversationId: conversationId,
      state: 'connected',
      mediaE2ee: true,
      muted: false,
      cameraEnabled: false,
      revision: 2,
      keyEpoch: 1,
      keyFingerprint: '9f86d081884c7d659a2feaa0c55ad015',
      invitationCapability: invitationCapability,
      sfuUrl: 'wss://sfu.relaychat.local',
    );
    _calls[callId] = call;
    return call;
  }

  @override
  Future<CallSessionView> endCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    bool endForAll = false,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final old = _calls[callId]!;
    final ended = CallSessionView(
      callId: old.callId,
      conversationId: old.conversationId,
      state: 'ended',
      mediaE2ee: old.mediaE2ee,
      muted: old.muted,
      cameraEnabled: false,
      revision: old.revision + 1,
      keyEpoch: old.keyEpoch,
      keyFingerprint: old.keyFingerprint,
    );
    _calls[callId] = ended;
    return ended;
  }

  @override
  Future<CallSessionView> setCallMute({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required bool muted,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final old = _calls[callId]!;
    final next = CallSessionView(
      callId: old.callId,
      conversationId: old.conversationId,
      state: old.state,
      mediaE2ee: old.mediaE2ee,
      muted: muted,
      cameraEnabled: old.cameraEnabled,
      revision: old.revision,
      keyEpoch: old.keyEpoch,
      keyFingerprint: old.keyFingerprint,
      invitationCapability: old.invitationCapability,
      sfuUrl: old.sfuUrl,
    );
    _calls[callId] = next;
    return next;
  }

  @override
  Future<CallSessionView> setCallCamera({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required bool cameraEnabled,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final old = _calls[callId]!;
    final next = CallSessionView(
      callId: old.callId,
      conversationId: old.conversationId,
      state: old.state,
      mediaE2ee: old.mediaE2ee,
      muted: old.muted,
      cameraEnabled: cameraEnabled,
      revision: old.revision,
      keyEpoch: old.keyEpoch,
      keyFingerprint: old.keyFingerprint,
      invitationCapability: old.invitationCapability,
      sfuUrl: old.sfuUrl,
    );
    _calls[callId] = next;
    return next;
  }

  @override
  Future<CallSessionView> rotateCallKeys({
    required String accountId,
    required int sessionGeneration,
    required String callId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final old = _calls[callId]!;
    final next = CallSessionView(
      callId: old.callId,
      conversationId: old.conversationId,
      state: old.state,
      mediaE2ee: true,
      muted: old.muted,
      cameraEnabled: old.cameraEnabled,
      revision: old.revision + 1,
      keyEpoch: old.keyEpoch + 1,
      keyFingerprint: 'ratcheted-epoch-${old.keyEpoch + 1}',
      invitationCapability: old.invitationCapability,
      sfuUrl: old.sfuUrl,
    );
    _calls[callId] = next;
    return next;
  }

  @override
  Future<String> encryptCallFrame({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String frameBase64,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return base64Encode(utf8.encode('enc:$frameBase64'));
  }

  @override
  Future<void> close() async {
    await _events.close();
  }
}
