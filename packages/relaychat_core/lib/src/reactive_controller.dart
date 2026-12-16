import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import '../relaychat_core.dart' show MessagingException, MessagingFailure;
import 'engine_gateway.dart';
import 'models.dart';

/// Bitmask of domain state slices updated by [RelayChatController].
///
/// Allows UI stores (such as `RelayChatStore`) to propagate changes only to
/// affected `ValueNotifier` slices instead of rebuilding the entire widget tree.
abstract final class ControllerChangeTopics {
  static const int account = 1 << 0;
  static const int conversations = 1 << 1;
  static const int timeline = 1 << 2;
  static const int calls = 1 << 3;
  static const int meshPeers = 1 << 4;
  static const int transfers = 1 << 5;
  static const int status = 1 << 6;
  static const int all = account |
      conversations |
      timeline |
      calls |
      meshPeers |
      transfers |
      status;
}

/// Pure-Dart unidirectional reactive state container for RelayChat.
///
/// Subscribes to [RelayChatEngineGateway.events] so UI layers reactively
/// re-render via in-memory delta patches without polling timers or redundant
/// full-snapshot refetches, while enforcing `sessionGeneration` isolation across
/// account switches and logouts.
class RelayChatController {
  RelayChatController(this.gateway) {
    _eventSub = gateway.events.listen(_handleBridgeEvent);
  }

  final RelayChatEngineGateway gateway;
  final _listeners = <void Function()>{};
  StreamSubscription<BridgeEvent>? _eventSub;

  bool _initialized = false;
  int _busyDepth = 0;
  int _inFlightSends = 0;
  final Set<String> _activeOperations = <String>{};
  bool _disposed = false;

  int _accountRev = 0;
  int _conversationsRev = 0;
  int _timelineRev = 0;
  int _callsRev = 0;
  int _meshPeersRev = 0;
  int _transfersRev = 0;
  int _statusRev = 0;

  final Set<String> _seenIncomingMessageIds = <String>{};
  static const int _maxSeenIncomingIds = 512;

  List<AccountSummary> _accounts = const [];
  AccountSummary? _activeAccount;
  EndpointConfig _endpoints = const EndpointConfig();
  List<CapabilitySet> _capabilities = const [];
  List<ConversationSummary> _conversations = const [];
  List<PeerSummary> _peers = const [];
  List<PeerSummary>? _indexedPeers;
  final _peersByAddress = <String, PeerSummary>{};

  PeerSummary? _peerByAddress(String id) {
    if (!identical(_indexedPeers, _peers)) {
      _indexedPeers = _peers;
      _peersByAddress.clear();
      for (final peer in _peers) {
        _peersByAddress.putIfAbsent(peer.externalId.toLowerCase(), () => peer);
        final fp = peer.fingerprint;
        if (fp != null && fp.isNotEmpty) {
          _peersByAddress.putIfAbsent(fp.toLowerCase(), () => peer);
        }
      }
    }
    return _peersByAddress[id.toLowerCase()];
  }

  MeshStatus _mesh = const MeshStatus();
  RelayHealth _relayHealth = const RelayHealth();
  List<CallSessionView> _calls = const [];

  String _planeFilter = 'all';
  bool _showArchived = false;
  String? _selectedConversationId;
  final Map<String, List<MessageItem>> _timelines = {};
  final Map<String, String?> _timelineCursors = {};
  final Map<String, bool> _timelineHasMore = {};
  final Map<String, List<ParticipantSummary>> _members = {};
  final List<String> _recentTimelineOrder = <String>[];

  // Derived selector caches keyed strictly on immutable source list identities
  // and filter scalars (never stale, >1000x faster on 1000-chat inboxes).
  List<PeerSummary>? _cachedPeerDerivedSrc;
  List<PeerSummary> _cachedQuarantinedPeers = const [];
  List<PeerSummary> _cachedBlockedPeers = const [];

  List<ConversationSummary>? _cachedConvCountsSrc;
  List<PeerSummary>? _cachedConvCountsPeersSrc;
  List<IdentityBindingSummary>? _cachedConvCountsBindingsSrc;
  String? _cachedConvCountsAcctId;
  String? _cachedConvCountsDmPolicy;
  bool? _cachedConvCountsUnified;
  int _cachedConvCountsBindingExpiryMs = 0;
  int _cachedTotalUnreadCount = 0;
  int _cachedUnreadConvCount = 0;
  int _cachedArchivedConvCount = 0;
  int _cachedMessageRequestsCount = 0;

  List<ConversationSummary>? _cachedFilteredSrc;
  List<PeerSummary>? _cachedFilteredPeersSrc;
  List<IdentityBindingSummary>? _cachedFilteredBindingsSrc;
  String? _cachedFilteredAcctId;
  String? _cachedFilteredFilter;
  bool? _cachedFilteredShowArchived;
  String? _cachedFilteredDmPolicy;
  bool? _cachedFilteredUnified;
  int _cachedFilteredBindingExpiryMs = 0;
  List<ConversationSummary> _cachedFilteredConversations = const [];

  int _pendingCoalescedTopics = 0;
  Timer? _coalescedNotifyTimer;

  void _touchRecentTimeline(String conversationId) {
    _recentTimelineOrder.remove(conversationId);
    _recentTimelineOrder.add(conversationId);
  }

  /// Evicts cached timelines/members for inactive conversations (keeping the
  /// selected conversation, its dual-plane counterpart, and up to [keepMax]
  /// most-recently-opened chats) to reclaim mobile Dart heap RAM on background
  /// or OS memory pressure. Tapping an evicted chat reloads from SQLite in <2ms.
  int evictInactiveTimelines({int keepMax = 4}) {
    final safeKeep = keepMax < 0 ? 0 : keepMax;
    final protected = <String>{};
    final selected = selectedConversation;
    if (selected != null) {
      protected.add(selected.conversationId);
      final linked = linkedCounterpartConversation(selected);
      if (linked != null) protected.add(linked.conversationId);
    }
    for (var i = _recentTimelineOrder.length - 1;
        i >= 0 && protected.length < safeKeep;
        i--) {
      final cid = _recentTimelineOrder[i];
      if (_timelines.containsKey(cid)) {
        protected.add(cid);
      }
    }
    var evicted = 0;
    for (final cid in _timelines.keys.toList(growable: false)) {
      if (protected.contains(cid)) continue;
      _timelines.remove(cid);
      _timelineCursors.remove(cid);
      _timelineHasMore.remove(cid);
      _members.remove(cid);
      evicted++;
    }
    _recentTimelineOrder.retainWhere(protected.contains);
    return evicted;
  }

  int _earliestBindingExpiryMs() {
    var minExp = 0;
    for (final b in _identityBindings) {
      final exp = b.expiresAtMs;
      if (exp != null && (minExp == 0 || exp < minExp)) {
        minExp = exp;
      }
    }
    return minExp;
  }

  void _ensurePeerDerivedCache() {
    if (identical(_cachedPeerDerivedSrc, _peers)) return;
    _cachedPeerDerivedSrc = _peers;
    _cachedQuarantinedPeers = List.unmodifiable(
      _peers.where((p) => p.isQuarantined),
    );
    _cachedBlockedPeers = List.unmodifiable(
      _peers.where((p) => p.trust == 'blocked'),
    );
  }

  void _ensureConvCountsCache() {
    final acctId = _activeAccount?.accountId;
    final nowMs = _cachedConvCountsBindingExpiryMs > 0
        ? DateTime.now().millisecondsSinceEpoch
        : 0;
    if (identical(_cachedConvCountsSrc, _conversations) &&
        identical(_cachedConvCountsPeersSrc, _peers) &&
        identical(_cachedConvCountsBindingsSrc, _identityBindings) &&
        _cachedConvCountsAcctId == acctId &&
        _cachedConvCountsDmPolicy == _dmPolicy &&
        _cachedConvCountsUnified == _unifiedDualPlaneEnabled &&
        (_cachedConvCountsBindingExpiryMs == 0 ||
            nowMs < _cachedConvCountsBindingExpiryMs)) {
      return;
    }
    var totalUnread = 0;
    var unreadConvs = 0;
    var archivedConvs = 0;
    var requests = 0;
    for (final c in _conversations) {
      if (c.archived) {
        archivedConvs++;
        continue;
      }
      final isReq = isConversationMessageRequest(c);
      if (isReq) {
        requests++;
      } else if (!c.muted) {
        totalUnread += c.unreadCount;
      }
      if (unifiedUnreadCountFor(c) > 0) {
        unreadConvs++;
      }
    }
    _cachedConvCountsSrc = _conversations;
    _cachedConvCountsPeersSrc = _peers;
    _cachedConvCountsBindingsSrc = _identityBindings;
    _cachedConvCountsAcctId = acctId;
    _cachedConvCountsDmPolicy = _dmPolicy;
    _cachedConvCountsUnified = _unifiedDualPlaneEnabled;
    _cachedConvCountsBindingExpiryMs = _earliestBindingExpiryMs();
    _cachedTotalUnreadCount = totalUnread;
    _cachedUnreadConvCount = unreadConvs;
    _cachedArchivedConvCount = archivedConvs;
    _cachedMessageRequestsCount = requests;
  }

  final Map<String, String> _lastMarkedReadMessageId = {};
  final Map<String, String> _drafts = {};
  final Map<String, String> _groupAnnouncements = {};
  final Map<String, String> _pinnedMessages = {};
  final _reminders = <String, ({String conversation, int due, int? expiry})>{};
  Timer? _reminderTimer;
  Timer? _safetyTimer;
  final _expeditions = <String, int>{};
  Timer? _expeditionTimer;
  int? expeditionDeadline(String id) => _expeditions[id];

  Future<GroupInviteToken?> startExpedition(
      String name, Duration lifetime) async {
    final acct = _activeAccount;
    if (acct == null ||
        acct.locked ||
        !acct.isNostr ||
        name.trim().isEmpty ||
        lifetime.inMilliseconds <= 0 ||
        lifetime > const Duration(days: 7)) {
      return null;
    }
    final chat = await createConversation(
        plane: 'marmot',
        cryptoSuite: 'marmot',
        kind: 'group',
        title: name.trim());
    if (chat == null || !_isCurrentSession(acct)) return null;
    final ticket =
        await createGroupInviteToken(chat.conversationId, ttl: lifetime);
    if (ticket == null || !_isCurrentSession(acct)) return null;
    _expeditions[chat.conversationId] = ticket.expiresAtMs;
    await saveLocalSetting('ui.expeditions', jsonEncode(_expeditions));
    if (!_isCurrentSession(acct)) return null;
    _armExpeditions();
    _notify(ControllerChangeTopics.conversations);
    return ticket;
  }

  void _armExpeditions() {
    _expeditionTimer?.cancel();
    final acct = _activeAccount;
    if (acct == null || acct.locked || _disposed || _expeditions.isEmpty) {
      return;
    }
    final next = _expeditions.values.reduce((a, b) => min(a, b));
    _expeditionTimer = Timer(
        DateTime.fromMillisecondsSinceEpoch(next).difference(DateTime.now()),
        () async {
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final id in _expeditions.keys.toList()) {
        if (!_isCurrentSession(acct) || isAccountLocked) return;
        if ((_expeditions[id] ?? 0) > now) continue;
        _expeditions.remove(id);
        if (_conversations.any(
            (c) => c.isMarmotGroup && c.conversationId == id && !c.archived)) {
          await archiveConversation(id, archived: true);
        }
      }
      if (!_isCurrentSession(acct) || isAccountLocked) return;
      await saveLocalSetting('ui.expeditions', jsonEncode(_expeditions));
      _armExpeditions();
    });
  }

  ({String cid, String peer, String clientId, int due, String alert})? _safety;
  int? safetyDeadline(String id) => _safety?.cid == id ? _safety?.due : null;
  String? get safetyConversationId => _safety?.cid;

  bool canScheduleCheckIn(ConversationSummary chat) =>
      chat.kind == 'direct' &&
      chat.encryptionEnabled &&
      !chat.archived &&
      _activeAccount?.ownsExternalId(chat.externalId) == false &&
      isTrustedSender(chat.externalId) &&
      !_peers.any((p) =>
          p.externalId == chat.externalId &&
          (p.trust == 'blocked' || p.isQuarantined));

  Future<void> scheduleCheckIn(
      ConversationSummary chat, Duration delay, String alert) async {
    final acct = _activeAccount;
    if (acct == null ||
        acct.locked ||
        !canScheduleCheckIn(chat) ||
        _safety != null ||
        delay.inMilliseconds <= 0 ||
        delay > const Duration(days: 1) ||
        alert.trim().isEmpty ||
        alert.length > 500) {
      return;
    }
    final plan = (
      cid: chat.conversationId,
      peer: chat.externalId,
      clientId: _generateClientId(),
      due: DateTime.now().add(delay).millisecondsSinceEpoch,
      alert: alert
    );
    _safety = plan;
    await _runScoped('schedule-check-in', () async {
      await gateway.putSetting(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          name: 'ui.safety',
          value: jsonEncode(
              [plan.cid, plan.peer, plan.clientId, plan.due, plan.alert]));
      if (_isCurrentSession(acct) && _safety == plan) _armCheckIn();
    }, onError: () {
      if (_safety == plan) _safety = null;
    });
  }

  Future<void> cancelCheckIn() async {
    _safetyTimer?.cancel();
    _safety = null;
    await saveLocalSetting('ui.safety', '');
    _notify(ControllerChangeTopics.status);
  }

  void _armCheckIn() {
    _safetyTimer?.cancel();
    final plan = _safety;
    final acct = _activeAccount;
    if (plan == null || acct == null || acct.locked) return;
    _safetyTimer = Timer(
        DateTime.fromMillisecondsSinceEpoch(plan.due)
            .difference(DateTime.now()), () async {
      if (_disposed ||
          !_isCurrentSession(acct) ||
          _safety != plan ||
          isAccountLocked) {
        return;
      }
      final chat = _conversations
          .where(
              (c) => c.conversationId == plan.cid && c.externalId == plan.peer)
          .firstOrNull;
      if (chat == null ||
          !canScheduleCheckIn(chat) ||
          DateTime.now().millisecondsSinceEpoch - plan.due >
              const Duration(minutes: 15).inMilliseconds) {
        _errorMessage = '签到提醒过期或联系人状态已改变，未发送消息';
        await cancelCheckIn();
        return;
      }
      _safety = null;
      await _runScoped('send-check-in', () async {
        final receipt = await gateway.sendTextMessage(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            conversationId: plan.cid,
            clientId: plan.clientId,
            text: plan.alert);
        if (_isCurrentSession(acct)) {
          _statusMessage = '签到提醒：${receipt.state}（请核实对方是否收到）';
        }
      });
      if (_isCurrentSession(acct) && _safety == null) {
        await saveLocalSetting('ui.safety', '');
      }
    });
  }

  final _reminderEvents = StreamController<String>.broadcast();
  final _due = <String, String>{};
  Map<String, String> get dueReminders => Map.unmodifiable(_due);
  List<({String messageId, String conversationId, int dueMs, int? expiresAtMs})>
      get scheduledReminders {
    final items = [
      for (final e in _reminders.entries)
        (
          messageId: e.key,
          conversationId: e.value.conversation,
          dueMs: e.value.due,
          expiresAtMs: e.value.expiry,
        ),
    ]..sort((a, b) => a.dueMs.compareTo(b.dueMs));
    return List.unmodifiable(items);
  }

  Future<void> cancelReminderById(String messageId) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final removed = _reminders.remove(messageId) != null;
    final removedDue = _due.remove(messageId) != null;
    if (!removed && !removedDue) return;
    _armReminders();
    _notify(ControllerChangeTopics.status | ControllerChangeTopics.timeline);
    await _saveReminders();
  }

  void dismissReminder(String id) {
    _due.remove(id);
    _notify(ControllerChangeTopics.status);
  }

  Stream<String> get reminderEvents => _reminderEvents.stream;
  bool hasReminder(String id) => _reminders.containsKey(id);

  Future<void> setReminder(MessageItem message, DateTime? due) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final time = due?.millisecondsSinceEpoch;
    if (time == null) {
      _reminders.remove(message.messageId);
    } else {
      if (message.isRedacted ||
          time <= DateTime.now().millisecondsSinceEpoch ||
          (message.expiresAtMs != null && time >= message.expiresAtMs!)) {
        throw ArgumentError('Reminder outside message lifetime');
      }
      _reminders[message.messageId] = (
        conversation: message.conversationId,
        due: time,
        expiry: message.expiresAtMs
      );
    }
    _armReminders();
    await _saveReminders();
  }

  Future<void> _saveReminders() => saveLocalSetting(
      'ui.reminders',
      jsonEncode({
        for (final e in _reminders.entries)
          e.key: [e.value.conversation, e.value.due, e.value.expiry],
      }));

  void _armReminders() {
    _reminderTimer?.cancel();
    if (_reminders.isEmpty || _disposed || isAccountLocked) return;
    final next =
        _reminders.values.map((r) => r.due).reduce((a, b) => a < b ? a : b);
    _reminderTimer = Timer(
        DateTime.fromMillisecondsSinceEpoch(next).difference(DateTime.now()),
        () {
      if (_disposed || isAccountLocked) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      _reminders.removeWhere((id, r) {
        if (now < r.due) return false;
        if ((r.expiry == null || now < r.expiry!) &&
            _conversations.any((c) => c.conversationId == r.conversation)) {
          _due[id] = r.conversation;
          _reminderEvents.add(id);
        }
        return true;
      });
      unawaited(_saveReminders());
      _notify(ControllerChangeTopics.status);
      _armReminders();
    });
  }

  bool _unifiedDualPlaneEnabled = true;
  bool? _mergeOverride;
  bool get showMergedChat => _mergeOverride ?? _unifiedDualPlaneEnabled;
  void setChatMerge(bool enabled) {
    _mergeOverride = enabled;
    _notify(ControllerChangeTopics.timeline);
  }

  final Map<String, Set<String>> _starredByConversation = {};
  final Map<String, String> _contactAliases = {};
  final Map<String, List<String>> _contactTags = {};
  final Set<String> _revokedGroupInviteNonces = <String>{};
  final Map<String, String> _voiceTranscripts = {};
  String _proxyUrl = '';
  String _dmPolicy = 'requests'; // 'requests' | 'everyone' | 'contacts_only'
  int _nip13MinPow = 0; // 0 | 8 | 12 | 16
  bool _hasDuressPin = false;
  ProxyTestResult? _lastProxyTest;
  DiagnosticsReport? _lastDiagnostics;
  final Map<String, String> _safetyNumbers = {};
  final Map<String, int> _attachmentProgressPercent = {};
  int? _activeUploadPercent;
  final _uploadIds = <String, String>{};
  bool get canCancelUpload => _uploadIds.containsValue(selectedConversationId);

  Future<bool> cancelCurrentUpload() async {
    final acct = _activeAccount;
    final id = _uploadIds.entries
        .where((e) => e.value == selectedConversationId)
        .firstOrNull
        ?.key;
    if (acct == null || acct.locked || id == null) return false;
    try {
      return await gateway.cancelUpload(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          clientId: id);
    } on Exception {
      return false;
    }
  }

  String _searchQuery = '';
  List<MessageItem> _searchResults = const [];

  MessageItem? _replyingTo;
  MessageItem? _editingMessage;
  int? _disappearingTtlMs;

  BackupExportBundle? _lastBackup;
  String? _lastMeshQr;
  String? _lastKeyPackageRef;
  bool _deviceSessionRegistered = false;

  IncomingCallInvitation? _incomingCall;
  int _receivedMeshCallFramesCount = 0;
  Map<String, dynamic>? _lastMeshCallFrame;
  ProfileMetadata? _currentProfile;
  Nip05Verification? _lastNip05Verification;
  List<RelayPolicyEntry> _nip65Relays = const [];
  List<PairedDeviceSummary> _localDevices = const [];
  List<PairedDeviceSummary> _serviceDevices = const [];
  List<IdentityBindingSummary> _identityBindings = const [];
  String? _lastDevicePairingToken;
  String? _lastDevicePairingCode;
  SyncedPreferences? _syncedPreferences;
  OutboxFlushResult? _lastOutboxFlush;
  final Set<String> _publicBroadcastConsentedConversations = <String>{};
  bool _eventRefreshRunning = false;
  bool _eventRefreshPending = false;

  String? _statusMessage;
  String? _errorMessage;
  bool _lastSendRemovedOptimistic = false;
  int _lastAutoFlushMs = 0;

  static const int _maxCachedTimelines = 32;

  static int _compareMessages(MessageItem a, MessageItem b) {
    final cmp = a.createdAtMs.compareTo(b.createdAtMs);
    return cmp != 0 ? cmp : a.messageId.compareTo(b.messageId);
  }

  void _touchTimelineCache(
    String conversationId,
    List<MessageItem> items,
  ) {
    // Re-insert so insertion order reflects most-recently-loaded LRU order.
    _timelines.remove(conversationId);
    _timelines[conversationId] = items;
    while (_timelines.length > _maxCachedTimelines) {
      String? victim;
      for (final key in _timelines.keys) {
        if (key != _selectedConversationId && key != conversationId) {
          victim = key;
          break;
        }
      }
      if (victim == null) break;
      _timelines.remove(victim);
      _timelineCursors.remove(victim);
      _timelineHasMore.remove(victim);
      _members.remove(victim);
      _lastMarkedReadMessageId.remove(victim);
    }
  }

  // === Read-only selectors ===
  bool get initialized => _initialized;

  /// True only during exclusive account/session/destructive operations
  /// (onboarding, unlock, restore, wipe, endpoint reconfigure, MLS commit).
  /// Non-blocking actions (sending text, reactions, attachments, sync, search)
  /// use [isSending], [isSyncing], and [isOperationActive] instead.
  bool get busy => _busyDepth > 0;
  bool get isAccountBusy => _busyDepth > 0;
  int get inFlightSends => _inFlightSends;
  bool get isSending => _inFlightSends > 0;
  bool get isSyncing =>
      _activeOperations.contains('sync') ||
      _activeOperations.contains('outbox');
  bool isOperationActive(String opKey) => _activeOperations.contains(opKey);
  Set<String> get activeOperations => Set.unmodifiable(_activeOperations);

  // Domain revision counters for O(1) fine-grained UI slice diffing.
  int get accountRev => _accountRev;
  int get conversationsRev => _conversationsRev;
  int get timelineRev => _timelineRev;
  int get callsRev => _callsRev;
  int get meshPeersRev => _meshPeersRev;
  int get transfersRev => _transfersRev;
  int get statusRev => _statusRev;
  List<AccountSummary> get accounts => _accounts;
  AccountSummary? get activeAccount => _activeAccount;
  bool get isAccountLocked => _activeAccount?.locked ?? false;
  EndpointConfig get endpoints => _endpoints;
  List<CapabilitySet> get capabilities => _capabilities;
  List<ConversationSummary> get allConversations => _conversations;
  List<PeerSummary> get peers => _peers;
  List<PeerSummary> get quarantinedPeers {
    _ensurePeerDerivedCache();
    return _cachedQuarantinedPeers;
  }

  MeshStatus get mesh => _mesh;
  RelayHealth get relayHealth => _relayHealth;
  List<CallSessionView> get calls => _calls;
  String get proxyUrl => _proxyUrl;
  String get dmPolicy => _dmPolicy;
  int get nip13MinPow => _nip13MinPow;
  bool get hasDuressPin => _hasDuressPin;
  ProxyTestResult? get lastProxyTest => _lastProxyTest;
  DiagnosticsReport? get lastDiagnostics => _lastDiagnostics;
  int? get activeUploadPercent => _activeUploadPercent;
  int? attachmentProgressFor(String attachmentId) =>
      _attachmentProgressPercent[attachmentId];

  String? cachedSafetyNumberFor(String peerKey, {String? plane}) =>
      _safetyNumbers[
          '${(plane ?? '').toLowerCase()}:${peerKey.trim().toLowerCase()}'];

  /// Returns `true` when [conv] is a direct conversation from an unknown/unaccepted
  /// sender (excluding Saved Messages / self-conversations) under `requests` or `contacts_only`.
  /// Fails closed (`true`) when no peer record exists yet (Round-3 #1).
  bool isConversationMessageRequest(ConversationSummary conv) {
    final acct = _activeAccount;
    if (acct == null || _dmPolicy == 'everyone') return false;
    if (conv.kind != 'direct' || acct.ownsExternalId(conv.externalId)) {
      return false;
    }
    final matchingPeer = _peerByAddress(conv.externalId);
    if (matchingPeer == null) return true;
    return matchingPeer.trust == 'unknown';
  }

  /// Returns `true` ONLY when [senderExternalId] is cryptographically verified (`verified`)
  /// or self — never treats TOFU `pinned` or accepted strangers as verified (Round-3 #1).
  bool isTrustedSender(String senderExternalId) {
    final acct = _activeAccount;
    if (acct == null) return false;
    if (acct.ownsExternalId(senderExternalId)) return true;
    final norm = senderExternalId.trim().toLowerCase();
    return _peers.any(
      (p) =>
          (p.externalId.toLowerCase() == norm ||
              (p.fingerprint != null &&
                  p.fingerprint!.toLowerCase() == norm)) &&
          p.trust == 'verified',
    );
  }

  /// Returns `true` when [senderExternalId] is self or an explicitly accepted (`pinned`)
  /// or verified (`verified`) contact — used to gate media/audio conveniences like
  /// Walkie-Talkie auto-play without weakening `isTrustedSender` (Round-3 #1).
  bool isAcceptedOrVerifiedSender(String senderExternalId) {
    final acct = _activeAccount;
    if (acct == null) return false;
    if (acct.ownsExternalId(senderExternalId)) return true;
    final norm = senderExternalId.trim().toLowerCase();
    return _peers.any(
      (p) =>
          (p.externalId.toLowerCase() == norm ||
              (p.fingerprint != null &&
                  p.fingerprint!.toLowerCase() == norm)) &&
          (p.trust == 'verified' || p.trust == 'pinned'),
    );
  }

  int get messageRequestsCount {
    _ensureConvCountsCache();
    return _cachedMessageRequestsCount;
  }

  String draftFor(String conversationId) => _drafts[conversationId] ?? '';

  String? groupAnnouncementFor(String conversationId) {
    final v = _groupAnnouncements[conversationId]?.trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  String? pinnedMessageIdFor(String conversationId) {
    final v = _pinnedMessages[conversationId]?.trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  MessageItem? pinnedMessageFor(String conversationId) {
    final id = pinnedMessageIdFor(conversationId);
    if (id == null) return null;
    final list = _timelines[conversationId];
    if (list == null) return null;
    for (final m in list) {
      if (m.messageId == id && !m.isRedacted) return m;
    }
    return null;
  }

  bool hasUnreadMention(String conversationId) {
    final conv = _conversations
        .where((c) => c.conversationId == conversationId)
        .firstOrNull;
    if (conv == null || conv.unreadCount <= 0) return false;
    final items = _timelines[conversationId];
    if (items == null || items.isEmpty) return false;
    final tail = items.length > conv.unreadCount
        ? items.sublist(items.length - conv.unreadCount)
        : items;
    return tail.any((m) => m.mentionsAccount(_activeAccount));
  }

  List<IdentityBindingSummary>? _indexedBindings;
  final _bindingsByAddress = <(String, String), IdentityBindingSummary>{};
  List<ConversationSummary>? _indexedConversations;
  final _directByAddress = <(String, String), ConversationSummary>{};
  final _byConversationId = <String, ConversationSummary>{};

  void _indexConversations() {
    if (identical(_indexedConversations, _conversations)) return;
    _indexedConversations = _conversations;
    _byConversationId.clear();
    _directByAddress.clear();
    for (final c in _conversations) {
      _byConversationId[c.conversationId] = c;
      if (c.kind == 'direct') {
        _directByAddress
            .putIfAbsent((c.plane, c.externalId.toLowerCase()), () => c);
      }
    }
  }

  IdentityBindingSummary? bindingForConversation(ConversationSummary conv) {
    if (conv.kind != 'direct') return null;
    if (!identical(_indexedBindings, _identityBindings)) {
      _indexedBindings = _identityBindings;
      _bindingsByAddress.clear();
      for (final b in _identityBindings) {
        _bindingsByAddress
            .putIfAbsent(('nostr', b.nostrPubkey.toLowerCase()), () => b);
        _bindingsByAddress.putIfAbsent(
            ('relaymesh', b.meshFingerprint.toLowerCase()), () => b);
      }
    }
    final binding = _bindingsByAddress[(
      conv.plane == 'bitchat' ? 'relaymesh' : conv.plane,
      conv.externalId.toLowerCase()
    )];
    final expiry = binding?.expiresAtMs;
    return expiry != null && expiry <= DateTime.now().millisecondsSinceEpoch
        ? null
        : binding;
  }

  ConversationSummary? linkedCounterpartConversation(ConversationSummary conv) {
    final binding = bindingForConversation(conv);
    if (binding == null) return null;
    final wantPlane = conv.plane == 'nostr' ? 'relaymesh' : 'nostr';
    final wantExternal =
        conv.plane == 'nostr' ? binding.meshFingerprint : binding.nostrPubkey;
    _indexConversations();
    return _directByAddress[(wantPlane, wantExternal.toLowerCase())];
  }

  bool get unifiedDualPlaneEnabled => _unifiedDualPlaneEnabled;

  void setUnifiedDualPlaneEnabled(bool enabled) {
    if (_unifiedDualPlaneEnabled == enabled) return;
    _unifiedDualPlaneEnabled = enabled;
    _mergeOverride = null;
    unawaited(saveLocalSetting('ui.unified_dual_plane', enabled ? '1' : '0'));
    _notify(
      ControllerChangeTopics.conversations | ControllerChangeTopics.timeline,
    );
  }

  /// Returns the effective timeline for [conversationId]: when dual-plane
  /// unification is enabled, seamlessly merges Nostr + bound RelayMesh messages.
  List<MessageItem> effectiveTimelineFor(String conversationId) =>
      _unifiedDualPlaneEnabled
          ? unifiedTimelineFor(conversationId)
          : timelineFor(conversationId);

  int unifiedUnreadCountFor(ConversationSummary conv) {
    if (!_unifiedDualPlaneEnabled) return conv.unreadCount;
    final linked = linkedCounterpartConversation(conv);
    return conv.unreadCount + (linked?.unreadCount ?? 0);
  }

  int unifiedLastActivityMsFor(ConversationSummary conv) {
    if (!_unifiedDualPlaneEnabled) return conv.lastActivityMs;
    final linked = linkedCounterpartConversation(conv);
    if (linked == null) return conv.lastActivityMs;
    return linked.lastActivityMs > conv.lastActivityMs
        ? linked.lastActivityMs
        : conv.lastActivityMs;
  }

  // === Issue #13: Starred / Bookmarked messages ===
  bool isMessageStarred(String messageId) {
    for (final set in _starredByConversation.values) {
      if (set.contains(messageId)) return true;
    }
    return false;
  }

  Set<String> get starredMessageIds => {
        for (final set in _starredByConversation.values) ...set,
      };

  List<MessageItem> starredMessagesFor([String? conversationId]) {
    final ids = conversationId == null
        ? starredMessageIds
        : (_starredByConversation[conversationId] ?? const <String>{});
    if (ids.isEmpty) return const [];
    final hits = <MessageItem>[];
    final seen = <String>{};
    final convIds =
        conversationId == null ? _timelines.keys : <String>[conversationId];
    for (final cid in convIds) {
      for (final m in (_timelines[cid] ?? const <MessageItem>[])) {
        if (ids.contains(m.messageId) &&
            !m.isRedacted &&
            seen.add(m.messageId)) {
          hits.add(m);
        }
      }
    }
    hits.sort(_compareMessages);
    return List.unmodifiable(hits);
  }

  // === Issue #15: Local private contact aliases & tags (never published) ===
  String? contactAliasFor(String externalId) {
    final v = _contactAliases[externalId.trim().toLowerCase()]?.trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  List<String> contactTagsFor(String externalId) => List.unmodifiable(
      _contactTags[externalId.trim().toLowerCase()] ?? const []);

  Set<String> get allContactTags => {
        for (final tags in _contactTags.values) ...tags,
      };

  /// Resolves a peer's display name preferring the local encrypted private
  /// alias (`#15`), then known contact name, then [fallback] / short ID.
  String displayNameForPeer(String externalId, {String? fallback}) {
    final alias = contactAliasFor(externalId);
    if (alias != null && alias.isNotEmpty) return alias;
    final name = _peerByAddress(externalId.trim())?.displayName.trim();
    if (name != null && name.isNotEmpty) return name;
    if (fallback != null && fallback.trim().isNotEmpty) {
      return fallback.trim();
    }
    return externalId.length <= 14
        ? externalId
        : '${externalId.substring(0, 6)}…${externalId.substring(externalId.length - 4)}';
  }

  /// Resolves a conversation's title, applying local private aliases for DMs (`#15`).
  String displayTitleForConversation(ConversationSummary conv) {
    if (conv.kind == 'direct' && conv.externalId.trim().isNotEmpty) {
      final alias = contactAliasFor(conv.externalId);
      if (alias != null && alias.isNotEmpty) return alias;
      final binding = bindingForConversation(conv);
      if (binding != null) {
        final counterpart = conv.plane == 'nostr'
            ? binding.meshFingerprint
            : binding.nostrPubkey;
        final linkedAlias = contactAliasFor(counterpart);
        if (linkedAlias != null && linkedAlias.isNotEmpty) return linkedAlias;
      }
    }
    return conv.displayTitle;
  }

  // === Issue #18: Encrypted local voice transcript cache ===
  String? transcriptForAttachment(String attachmentId) =>
      _voiceTranscripts[attachmentId];

  final _mergedPages = Expando<Expando<List<MessageItem>>>();
  final _votes = Expando<Map<String, List<(String, List<int>, int)>>>();

  List<MessageItem> unifiedTimelineFor(String conversationId) {
    final base = _timelines[conversationId] ?? const <MessageItem>[];
    _indexConversations();
    final conv = _byConversationId[conversationId];
    if (conv == null) return base;
    final linked = linkedCounterpartConversation(conv);
    if (linked == null) return base;
    final extra = _timelines[linked.conversationId];
    if (extra == null || extra.isEmpty) return base;
    if (base.isEmpty) return extra;
    // Immutable pages are replaced on every delta. Weak keys follow LRU eviction.
    final cache = _mergedPages[base] ??= Expando<List<MessageItem>>();
    final cached = cache[extra];
    if (cached != null) return cached;
    var i = 0, j = 0;
    final merged = <MessageItem>[];
    while (i < base.length && j < extra.length) {
      merged.add(
          _compareMessages(base[i], extra[j]) <= 0 ? base[i++] : extra[j++]);
    }
    merged.addAll(base.skip(i));
    merged.addAll(extra.skip(j));
    return cache[extra] =
        List<MessageItem>.unmodifiable(_collapseCopies(merged));
  }

  // A client id is scoped to a sender, not a globally trusted message id.
  // Collapse only equal text across a verified pair; never merge by text alone.
  List<MessageItem> _collapseCopies(List<MessageItem> items) {
    final positions = <(bool, String, String), int>{};
    final unique = <MessageItem>[];
    for (final m in items) {
      final id = m.clientId;
      if (id != null &&
          id.isNotEmpty &&
          !m.isRedacted &&
          m.attachments.isEmpty &&
          m.kind == 'text' &&
          m.replyToId == null) {
        final key = (
          _activeAccount?.ownsExternalId(m.senderExternalId) ?? false,
          id,
          m.displayText
        );
        final pos = positions.putIfAbsent(key, () => unique.length);
        if (pos < unique.length && unique[pos].plane != m.plane) {
          const order = [
            'failed',
            'uncertain',
            'queued',
            'sending',
            'accepted',
            'delivered',
            'read'
          ];
          if (order.indexOf(m.deliveryState) >
              order.indexOf(unique[pos].deliveryState)) {
            unique[pos] = m;
          }
          continue;
        }
      }
      unique.add(m);
    }
    if (unique.length != items.length) unique.sort(_compareMessages);
    return unique;
  }

  bool hasOlderInChat(ConversationSummary conv, {required bool merged}) {
    if (hasMoreTimelineFor(conv.conversationId)) return true;
    final linked = merged ? linkedCounterpartConversation(conv) : null;
    return linked != null && hasMoreTimelineFor(linked.conversationId);
  }

  Future<void> loadEarlierInChat(ConversationSummary conv,
      {required bool merged}) async {
    final linked = merged ? linkedCounterpartConversation(conv) : null;
    await Future.wait([
      loadOlderMessages(conv.conversationId),
      if (linked != null) loadOlderMessages(linked.conversationId),
    ]);
  }

  CallSessionView? get activeCall =>
      _calls.where((c) => c.isActive).firstOrNull;
  IncomingCallInvitation? get incomingCall => _incomingCall;
  ProfileMetadata? get currentProfile => _currentProfile;
  Nip05Verification? get lastNip05Verification => _lastNip05Verification;
  List<RelayPolicyEntry> get nip65Relays => _nip65Relays;
  List<PairedDeviceSummary> get localDevices => _localDevices;
  List<PairedDeviceSummary> get serviceDevices => _serviceDevices;
  List<IdentityBindingSummary> get identityBindings => _identityBindings;
  int get totalUnreadCount {
    _ensureConvCountsCache();
    return _cachedTotalUnreadCount;
  }

  String? get lastDevicePairingToken => _lastDevicePairingToken;
  String? get lastDevicePairingCode => _lastDevicePairingCode;

  /// Immediately clears exported device-pairing ciphertext & out-of-band code
  /// from Dart heap memory when leaving the pairing UI (Alert #8).
  void clearLastDevicePairingToken() {
    if (_lastDevicePairingToken == null && _lastDevicePairingCode == null) {
      return;
    }
    _lastDevicePairingToken = null;
    _lastDevicePairingCode = null;
    _notify(ControllerChangeTopics.status);
  }

  /// Immediately clears exported encrypted backup / `ncryptsec` from Dart heap
  /// memory when leaving Settings or dismissing backup output (Round-2 #1).
  void clearLastBackup() {
    if (_lastBackup == null) return;
    _lastBackup = null;
    _notify(ControllerChangeTopics.status);
  }

  SyncedPreferences? get syncedPreferences => _syncedPreferences;
  OutboxFlushResult? get lastOutboxFlush => _lastOutboxFlush;
  int get pendingOutboxCount {
    final acct = _activeAccount;
    if (acct == null) return 0;
    var count = 0;
    for (final list in _timelines.values) {
      for (final msg in list) {
        if (acct.ownsExternalId(msg.senderExternalId) &&
            (msg.deliveryState == 'queued' ||
                msg.deliveryState == 'uncertain' ||
                msg.deliveryState == 'failed')) {
          count++;
        }
      }
    }
    return count;
  }

  bool hasAcceptedPublicBroadcastConsentFor(String conversationId) =>
      _activeAccount != null &&
      conversationId.isNotEmpty &&
      _publicBroadcastConsentedConversations
          .contains('${_activeAccount!.accountId}:$conversationId');

  bool get hasAcceptedPublicBroadcastConsent =>
      hasAcceptedPublicBroadcastConsentFor(_selectedConversationId ?? '');

  String get planeFilter => _planeFilter;
  bool get showArchived => _showArchived;
  int get archivedConversationCount {
    _ensureConvCountsCache();
    return _cachedArchivedConvCount;
  }

  int get receivedMeshCallFramesCount => _receivedMeshCallFramesCount;
  Map<String, dynamic>? get lastMeshCallFrame => _lastMeshCallFrame;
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
  bool get lastSendRemovedOptimistic => _lastSendRemovedOptimistic;

  int get unreadConversationCount {
    _ensureConvCountsCache();
    return _cachedUnreadConvCount;
  }

  List<ConversationSummary> get filteredConversations {
    final acctId = _activeAccount?.accountId;
    final nowMs = _cachedFilteredBindingExpiryMs > 0
        ? DateTime.now().millisecondsSinceEpoch
        : 0;
    if (identical(_cachedFilteredSrc, _conversations) &&
        identical(_cachedFilteredPeersSrc, _peers) &&
        identical(_cachedFilteredBindingsSrc, _identityBindings) &&
        _cachedFilteredAcctId == acctId &&
        _cachedFilteredFilter == _planeFilter &&
        _cachedFilteredShowArchived == _showArchived &&
        _cachedFilteredDmPolicy == _dmPolicy &&
        _cachedFilteredUnified == _unifiedDualPlaneEnabled &&
        (_cachedFilteredBindingExpiryMs == 0 ||
            nowMs < _cachedFilteredBindingExpiryMs)) {
      return _cachedFilteredConversations;
    }
    final hiddenSecondaryMeshIds = <String>{};
    if (_unifiedDualPlaneEnabled &&
        (_planeFilter == 'all' || _planeFilter == 'unread')) {
      for (final c in _conversations) {
        if (c.plane == 'nostr' && c.kind == 'direct' && !c.archived) {
          final linked = linkedCounterpartConversation(c);
          if (linked != null && linked.plane == 'relaymesh') {
            hiddenSecondaryMeshIds.add(linked.conversationId);
          }
        }
      }
    }
    final items = _conversations.where((c) {
      if (!_showArchived && c.archived) return false;
      if (hiddenSecondaryMeshIds.contains(c.conversationId)) return false;
      if (_planeFilter == 'requests') {
        return isConversationMessageRequest(c);
      }
      if (_dmPolicy == 'contacts_only' && isConversationMessageRequest(c)) {
        return false;
      }
      if (_planeFilter == 'unread') {
        return unifiedUnreadCountFor(c) > 0;
      }
      if (_planeFilter != 'all' && c.plane != _planeFilter) return false;
      return true;
    }).toList();
    items.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      final cmp =
          unifiedLastActivityMsFor(b).compareTo(unifiedLastActivityMsFor(a));
      if (cmp != 0) return cmp;
      return a.conversationId.compareTo(b.conversationId);
    });
    final frozen = List<ConversationSummary>.unmodifiable(items);
    _cachedFilteredSrc = _conversations;
    _cachedFilteredPeersSrc = _peers;
    _cachedFilteredBindingsSrc = _identityBindings;
    _cachedFilteredAcctId = acctId;
    _cachedFilteredFilter = _planeFilter;
    _cachedFilteredShowArchived = _showArchived;
    _cachedFilteredDmPolicy = _dmPolicy;
    _cachedFilteredUnified = _unifiedDualPlaneEnabled;
    _cachedFilteredBindingExpiryMs = _earliestBindingExpiryMs();
    _cachedFilteredConversations = frozen;
    return frozen;
  }

  List<PeerSummary> get blockedPeers {
    _ensurePeerDerivedCache();
    return _cachedBlockedPeers;
  }

  bool hasMoreTimelineFor(String conversationId) =>
      _timelineHasMore[conversationId] ?? false;

  ConversationSummary? get selectedConversation {
    final id = _selectedConversationId;
    if (id == null) return null;
    _indexConversations();
    return _byConversationId[id];
  }

  List<MessageItem> timelineFor(String conversationId) =>
      _timelines[conversationId] ?? const [];

  List<ParticipantSummary> membersFor(String conversationId) =>
      _members[conversationId] ?? const [];

  void addListener(void Function() listener) => _listeners.add(listener);
  void removeListener(void Function() listener) => _listeners.remove(listener);

  /// Leading + trailing burst coalescing for inbound engine events:
  /// - First event in an idle window notifies immediately (0 ms latency).
  /// - Subsequent events arriving in the same microtask/IPC burst accumulate
  ///   their topic bitmask and flush once via `Timer(Duration.zero)`, collapsing
  ///   a 50-message reconnect burst from 50 rebuilds down to at most 2.
  void _notifyCoalesced(int topics) {
    if (_disposed || topics == 0) return;
    if (_coalescedNotifyTimer == null) {
      _notify(topics);
      _coalescedNotifyTimer = Timer(Duration.zero, () {
        _coalescedNotifyTimer = null;
        final pending = _pendingCoalescedTopics;
        _pendingCoalescedTopics = 0;
        if (pending != 0 && !_disposed) {
          _notify(pending);
        }
      });
    } else {
      _pendingCoalescedTopics |= topics;
    }
  }

  void _notify([int topics = ControllerChangeTopics.all]) {
    if (_disposed) return;
    _coalescedNotifyTimer?.cancel();
    _coalescedNotifyTimer = null;
    final merged = topics | _pendingCoalescedTopics;
    _pendingCoalescedTopics = 0;
    if ((merged & ControllerChangeTopics.account) != 0) _accountRev++;
    if ((merged & ControllerChangeTopics.conversations) != 0) {
      _conversationsRev++;
    }
    if ((merged & ControllerChangeTopics.timeline) != 0) _timelineRev++;
    if ((merged & ControllerChangeTopics.calls) != 0) _callsRev++;
    if ((merged & ControllerChangeTopics.meshPeers) != 0) _meshPeersRev++;
    if ((merged & ControllerChangeTopics.transfers) != 0) _transfersRev++;
    if ((merged & ControllerChangeTopics.status) != 0) _statusRev++;
    for (final listener in List<void Function()>.of(_listeners)) {
      if (!_listeners.contains(listener)) continue;
      try {
        listener();
      } catch (_) {
        // Isolate individual listener exceptions so remaining UI listeners still update.
      }
    }
  }

  void clearNotifications() {
    if (_statusMessage == null && _errorMessage == null) return;
    _statusMessage = null;
    _errorMessage = null;
    _notify(ControllerChangeTopics.status);
  }

  void setPlaneFilter(String filter) {
    if (_planeFilter == filter) return;
    _planeFilter = filter;
    _notify(ControllerChangeTopics.conversations);
  }

  void setReplyingTo(MessageItem? message) {
    _replyingTo = message;
    if (message != null) _editingMessage = null;
    _notify(ControllerChangeTopics.timeline);
  }

  void setEditingMessage(MessageItem? message) {
    _editingMessage = message;
    if (message != null) _replyingTo = null;
    _notify(ControllerChangeTopics.timeline);
  }

  void setDisappearingTtlMs(int? ttlMs) {
    if (_disappearingTtlMs == ttlMs) return;
    _disappearingTtlMs = ttlMs;
    _notify(ControllerChangeTopics.timeline);
  }

  Future<void> initialize() async {
    await _runGuarded(() async {
      _accounts = await gateway.listAccounts();
      if (_accounts.isNotEmpty) {
        final first = _accounts.first;
        if (first.locked) {
          _activeAccount = first;
        } else {
          final activated = await gateway.activateAccount(first.accountId);
          await _applyActivatedAccount(activated);
        }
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

  void _purgeSensitiveSessionState() {
    _conversations = const [];
    _peers = const [];
    _indexedPeers = null;
    _peersByAddress.clear();
    _calls = const [];
    _capabilities = const [];
    _mesh = const MeshStatus();
    _timelines.clear();
    _timelineCursors.clear();
    _timelineHasMore.clear();
    _members.clear();
    _recentTimelineOrder.clear();
    _lastMarkedReadMessageId.clear();
    _drafts.clear();
    _groupAnnouncements.clear();
    _pinnedMessages.clear();
    _reminderTimer?.cancel();
    _reminders.clear();
    _due.clear();
    _safetyTimer?.cancel();
    _safety = null;
    _expeditions.clear();
    _expeditionTimer?.cancel();
    _starredByConversation.clear();
    _contactAliases.clear();
    _contactTags.clear();
    _revokedGroupInviteNonces.clear();
    _voiceTranscripts.clear();
    _unifiedDualPlaneEnabled = true;
    _mergeOverride = null;
    _proxyUrl = '';
    _dmPolicy = 'requests';
    _nip13MinPow = 0;
    _hasDuressPin = false;
    _lastProxyTest = null;
    _lastDiagnostics = null;
    _safetyNumbers.clear();
    _attachmentProgressPercent.clear();
    _activeUploadPercent = null;
    _uploadIds.clear();
    _relayHealth = const RelayHealth();
    _selectedConversationId = null;
    _searchQuery = '';
    _searchResults = const [];
    _replyingTo = null;
    _editingMessage = null;
    _lastBackup = null;
    _lastMeshQr = null;
    _lastKeyPackageRef = null;
    _deviceSessionRegistered = false;
    _incomingCall = null;
    _receivedMeshCallFramesCount = 0;
    _lastMeshCallFrame = null;
    _seenIncomingMessageIds.clear();
    _activeOperations.clear();
    _inFlightSends = 0;
    _currentProfile = null;
    _lastNip05Verification = null;
    _nip65Relays = const [];
    _localDevices = const [];
    _serviceDevices = const [];
    _identityBindings = const [];
    _indexedBindings = null;
    _indexedConversations = null;
    _bindingsByAddress.clear();
    _directByAddress.clear();
    _byConversationId.clear();
    _lastDevicePairingToken = null;
    _lastDevicePairingCode = null;
    _syncedPreferences = null;
    _lastOutboxFlush = null;
    _lastSendRemovedOptimistic = false;
    _lastAutoFlushMs = 0;
  }

  Future<void> switchAccount(String accountId) async {
    await _runGuarded(() async {
      final target =
          _accounts.where((a) => a.accountId == accountId).firstOrNull;
      if (target != null && target.locked) {
        _purgeSensitiveSessionState();
        _activeAccount = target;
        return;
      }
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
      if (eraseLocalData) {
        final prefix = '${acct.accountId}:';
        _publicBroadcastConsentedConversations
            .removeWhere((k) => k.startsWith(prefix));
      }
      _purgeSensitiveSessionState();
      _accounts = await gateway.listAccounts();
      if (eraseLocalData && _accounts.isNotEmpty) {
        final first = _accounts.first;
        if (first.locked) {
          _activeAccount = first;
        } else {
          final next = await gateway.activateAccount(first.accountId);
          await _applyActivatedAccount(next);
        }
      } else {
        _activeAccount = null;
      }
      _statusMessage = eraseLocalData ? '已彻底擦除本地加密账户数据' : '已安全退出当前会话';
    });
  }

  Future<BackupExportBundle?> exportBackup(
    String passphrase, {
    String? currentPin,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    BackupExportBundle? bundle;
    await _runGuarded(() async {
      bundle = await gateway.exportBackup(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        passphrase: passphrase,
        currentPin: currentPin,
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
    final startAcct = _activeAccount;
    var discovered = <String>[];
    await _runGuarded(() async {
      discovered = await gateway.bootstrapRelays(serviceUrl);
      final sameSession = startAcct == null
          ? (_activeAccount == null && !_disposed)
          : _isCurrentSession(startAcct);
      if (discovered.isNotEmpty && sameSession) {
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
        _statusMessage = '已发布 OpenMLS KeyPackage (kind 30443)';
      }
    });
    return ref;
  }

  Future<void> selectConversation(String? conversationId) async {
    if (conversationId != _selectedConversationId) _mergeOverride = null;
    _selectedConversationId = conversationId;
    _replyingTo = null;
    _editingMessage = null;
    if (conversationId != null) {
      final idx =
          _conversations.indexWhere((c) => c.conversationId == conversationId);
      if (idx != -1 && _conversations[idx].unreadCount > 0) {
        final copy = List<ConversationSummary>.of(_conversations);
        copy[idx] = copy[idx].copyWith(unreadCount: 0);
        _conversations = List.unmodifiable(copy);
      }
    }
    _notify(
      ControllerChangeTopics.conversations | ControllerChangeTopics.timeline,
    );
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

  Future<void> setShowArchived(bool show) async {
    _showArchived = show;
    final acct = _activeAccount;
    if (acct != null && !acct.locked) {
      await _runGuarded(() async {
        await _refreshSnapshotFor(acct);
      });
    } else {
      _notify();
    }
  }

  Future<void> archiveConversation(
    String conversationId, {
    required bool archived,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    final prevConvs = _conversations;
    final prevSelected = _selectedConversationId;
    _patchConversation(conversationId, (c) => c.copyWith(archived: archived));
    if (archived &&
        !_showArchived &&
        _selectedConversationId == conversationId) {
      _selectedConversationId = null;
    }
    _notify(
      ControllerChangeTopics.conversations | ControllerChangeTopics.timeline,
    );
    await _runScoped(
      'conv:$conversationId',
      () async {
        final updated = await gateway.setConversationArchived(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: conversationId,
          archived: archived,
        );
        if (_isCurrentSession(acct)) {
          _upsertConversation(updated);
          _statusMessage = archived ? '已归档会话' : '已取消归档会话';
        }
      },
      onError: () {
        if (_isCurrentSession(acct)) {
          _conversations = prevConvs;
          _selectedConversationId = prevSelected;
        }
      },
      topics: ControllerChangeTopics.conversations |
          ControllerChangeTopics.timeline |
          ControllerChangeTopics.status,
    );
  }

  Future<void> deleteConversation(String conversationId) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.deleteConversation(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: conversationId,
      );
      if (_isCurrentSession(acct)) {
        _timelines.remove(conversationId);
        _timelineCursors.remove(conversationId);
        _timelineHasMore.remove(conversationId);
        _members.remove(conversationId);
        _lastMarkedReadMessageId.remove(conversationId);
        if (_selectedConversationId == conversationId) {
          _selectedConversationId = null;
        }
        await _refreshSnapshotFor(acct);
        if (_selectedConversationId == null &&
            filteredConversations.isNotEmpty) {
          _selectedConversationId = filteredConversations.first.conversationId;
          await _loadConversationDetails(acct, _selectedConversationId!);
        }
        _statusMessage = '已永久删除本地会话记录';
      }
    });
  }

  Future<void> pinConversation(
    String conversationId, {
    required bool pinned,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    final prevConvs = _conversations;
    _patchConversation(conversationId, (c) => c.copyWith(pinned: pinned));
    _notify(ControllerChangeTopics.conversations);
    await _runScoped(
      'conv:$conversationId',
      () async {
        final updated = await gateway.setConversationPinned(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: conversationId,
          pinned: pinned,
        );
        if (_isCurrentSession(acct)) {
          _upsertConversation(updated);
          _statusMessage = pinned ? '已置顶会话' : '已取消置顶会话';
        }
      },
      onError: () {
        if (_isCurrentSession(acct)) _conversations = prevConvs;
      },
      topics:
          ControllerChangeTopics.conversations | ControllerChangeTopics.status,
    );
  }

  Future<void> muteConversation(
    String conversationId, {
    required bool muted,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    final prevConvs = _conversations;
    _patchConversation(conversationId, (c) => c.copyWith(muted: muted));
    _notify(ControllerChangeTopics.conversations);
    await _runScoped(
      'conv:$conversationId',
      () async {
        final updated = await gateway.setConversationMuted(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: conversationId,
          muted: muted,
        );
        if (_isCurrentSession(acct)) {
          _upsertConversation(updated);
          _statusMessage = muted ? '已开启会话免打扰' : '已恢复会话通知';
        }
      },
      onError: () {
        if (_isCurrentSession(acct)) _conversations = prevConvs;
      },
      topics:
          ControllerChangeTopics.conversations | ControllerChangeTopics.status,
    );
  }

  /// Issue #34: Marks a conversation (and its bound dual-plane counterpart) as read
  /// without needing to open it first.
  Future<void> markConversationRead(String conversationId) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    _indexConversations();
    final conv = _byConversationId[conversationId];
    if (conv == null) return;
    final linked =
        _unifiedDualPlaneEnabled ? linkedCounterpartConversation(conv) : null;
    final targets = [conv, if (linked != null) linked];
    var changed = false;
    for (final c in targets) {
      if (c.unreadCount > 0) {
        _patchConversation(c.conversationId, (x) => x.copyWith(unreadCount: 0));
        changed = true;
      }
      final list = _timelines[c.conversationId];
      final latestPeer = list
          ?.where((m) =>
              !acct.ownsExternalId(m.senderExternalId) &&
              !m.messageId.startsWith('optimistic-'))
          .lastOrNull;
      if (latestPeer != null &&
          _lastMarkedReadMessageId[c.conversationId] != latestPeer.messageId) {
        _lastMarkedReadMessageId[c.conversationId] = latestPeer.messageId;
        unawaited(
          gateway
              .markRead(
                accountId: acct.accountId,
                sessionGeneration: acct.sessionGeneration,
                conversationId: c.conversationId,
                messageId: latestPeer.messageId,
              )
              .catchError((Object _) {}),
        );
      } else if (c.unreadCount > 0) {
        try {
          final page = await gateway.loadTimeline(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            conversationId: c.conversationId,
            limit: 20,
          );
          if (!_isCurrentSession(acct)) return;
          final hit = page.items
              .where((m) => !acct.ownsExternalId(m.senderExternalId))
              .firstOrNull;
          if (hit != null) {
            _lastMarkedReadMessageId[c.conversationId] = hit.messageId;
            await gateway.markRead(
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
              conversationId: c.conversationId,
              messageId: hit.messageId,
            );
          }
        } catch (_) {}
      }
    }
    if (changed) {
      _notify(ControllerChangeTopics.conversations);
    }
  }

  /// Issue #34: Marks all visible unread conversations as read in one tap.
  Future<void> markAllConversationsRead() async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final unreadIds = _conversations
        .where((c) => !c.archived && c.unreadCount > 0)
        .map((c) => c.conversationId)
        .toList(growable: false);
    if (unreadIds.isEmpty) return;
    for (final cid in unreadIds) {
      if (!_isCurrentSession(acct) || isAccountLocked) return;
      await markConversationRead(cid);
    }
    if (_isCurrentSession(acct)) {
      _statusMessage = '已将全部未读消息标记为已读';
      _notify(
        ControllerChangeTopics.conversations | ControllerChangeTopics.status,
      );
    }
  }

  /// Issue #35: Loads all starred messages across every conversation, including
  /// conversations whose timelines have not yet been opened after restart.
  Future<List<MessageItem>> loadAllStarredMessages() async {
    final acct = _activeAccount;
    if (acct == null || acct.locked || _starredByConversation.isEmpty) {
      return const [];
    }
    final hits = <MessageItem>[];
    final seen = <String>{};
    for (final entry in _starredByConversation.entries.toList()) {
      if (!_isCurrentSession(acct) || isAccountLocked) return const [];
      final cid = entry.key;
      final ids = entry.value;
      if (ids.isEmpty) continue;
      final cached = _timelines[cid];
      if (cached != null &&
          ids.every((id) => cached.any((m) => m.messageId == id))) {
        for (final m in cached) {
          if (ids.contains(m.messageId) &&
              !m.isRedacted &&
              seen.add(m.messageId)) {
            hits.add(m);
          }
        }
        continue;
      }
      try {
        final full = await readHistory(
          cid,
          cancelled: () => !_isCurrentSession(acct) || isAccountLocked,
        );
        for (final m in full) {
          if (ids.contains(m.messageId) &&
              !m.isRedacted &&
              seen.add(m.messageId)) {
            hits.add(m);
          }
        }
      } catch (_) {}
    }
    hits.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    return List.unmodifiable(hits);
  }

  /// Issue #35: Asynchronously computes downloaded media cache usage per conversation
  /// without blocking the UI isolate.
  Future<
      List<
          ({
            ConversationSummary conversation,
            int cachedBytes,
            int cachedCount,
            List<AttachmentSummary> attachments,
          })>> computeStorageBreakdown({
    required bool Function() cancelled,
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return const [];
    final convs = List<ConversationSummary>.of(_conversations);
    final rows = <({
      ConversationSummary conversation,
      int cachedBytes,
      int cachedCount,
      List<AttachmentSummary> attachments,
    })>[];
    for (final conv in convs) {
      if (cancelled() || !_isCurrentSession(acct) || isAccountLocked) {
        return const [];
      }
      try {
        final msgs = await readHistory(
          conv.conversationId,
          attachmentsOnly: true,
          cancelled: cancelled,
        );
        final byPath = <String, int>{};
        final downloaded = <AttachmentSummary>[];
        for (final m in msgs) {
          for (final a in m.attachments) {
            if (a.isDownloaded && a.localCachePath != null) {
              byPath[a.localCachePath!] = a.bytes;
              downloaded.add(a);
            }
          }
        }
        if (downloaded.isNotEmpty) {
          final bytes = byPath.values.fold<int>(0, (a, b) => a + b);
          rows.add((
            conversation: conv,
            cachedBytes: bytes,
            cachedCount: downloaded.length,
            attachments: List.unmodifiable(downloaded),
          ));
        }
      } catch (_) {}
    }
    rows.sort((a, b) => b.cachedBytes.compareTo(a.cachedBytes));
    return List.unmodifiable(rows);
  }

  /// Issue #35: Safely evicts all re-downloadable HTTP/HTTPS media cache files
  /// (either for a single [conversationId] or across all conversations).
  Future<int> clearEvictableMediaCache({
    String? conversationId,
    required bool Function() cancelled,
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return 0;
    final breakdown = await computeStorageBreakdown(cancelled: cancelled);
    var evictedCount = 0;
    for (final row in breakdown) {
      if (cancelled() || !_isCurrentSession(acct) || isAccountLocked) break;
      if (conversationId != null &&
          row.conversation.conversationId != conversationId) {
        continue;
      }
      for (final att in row.attachments) {
        if (cancelled() || !_isCurrentSession(acct) || isAccountLocked) break;
        final isHttp =
            att.url.startsWith('https://') || att.url.startsWith('http://');
        if (!isHttp) continue;
        if (await evictLocalAttachment(att)) {
          evictedCount++;
        }
      }
    }
    if (_isCurrentSession(acct) && evictedCount > 0) {
      _statusMessage = '已安全清理 $evictedCount 个本地媒体缓存';
      _notify(ControllerChangeTopics.status | ControllerChangeTopics.timeline);
    }
    return evictedCount;
  }

  Future<void> renameConversation(
    String conversationId,
    String newTitle,
  ) async {
    final acct = _activeAccount;
    final trimmed = newTitle.trim();
    if (acct == null || trimmed.isEmpty) return;
    final prevConvs = _conversations;
    _patchConversation(conversationId, (c) => c.copyWith(title: trimmed));
    _notify(ControllerChangeTopics.conversations);
    await _runScoped(
      'conv:$conversationId',
      () async {
        final updated = await gateway.renameConversation(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: conversationId,
          title: trimmed,
        );
        if (_isCurrentSession(acct)) {
          _upsertConversation(updated);
          _statusMessage = '已更新会话名称';
        }
      },
      onError: () {
        if (_isCurrentSession(acct)) _conversations = prevConvs;
      },
      topics:
          ControllerChangeTopics.conversations | ControllerChangeTopics.status,
    );
  }

  Future<void> saveGroupAnnouncement(
    String conversationId,
    String announcement,
  ) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final trimmed = announcement.trim();
    await _runScoped(
      'announcement:$conversationId',
      () async {
        await gateway.putSetting(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          name: 'group_announcement:$conversationId',
          value: trimmed,
        );
        if (_isCurrentSession(acct)) {
          if (trimmed.isEmpty) {
            _groupAnnouncements.remove(conversationId);
          } else {
            _groupAnnouncements[conversationId] = trimmed;
          }
          _statusMessage = trimmed.isEmpty ? '已清除群公告' : '群公告已保存';
        }
      },
      topics: ControllerChangeTopics.timeline | ControllerChangeTopics.status,
    );
  }

  Future<void> setPinnedMessage(
    String conversationId,
    String? messageId,
  ) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final trimmed = (messageId ?? '').trim();
    await _runGuarded(() async {
      await gateway.putSetting(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        name: 'pinned_msg:$conversationId',
        value: trimmed,
      );
      if (_isCurrentSession(acct)) {
        if (trimmed.isEmpty) {
          _pinnedMessages.remove(conversationId);
        } else {
          _pinnedMessages[conversationId] = trimmed;
        }
      }
    });
  }

  Future<ConversationSummary?> openSavedMessages({
    String title = '文件传输助手',
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    final existing = _conversations
        .where((c) => c.kind == 'direct' && acct.ownsExternalId(c.externalId))
        .firstOrNull;
    if (existing != null) {
      if (existing.archived) {
        await archiveConversation(existing.conversationId, archived: false);
      }
      await selectConversation(existing.conversationId);
      return existing;
    }
    final useNostr = acct.isNostr;
    final conv = await createConversation(
      plane: useNostr ? 'nostr' : 'relaymesh',
      cryptoSuite: useNostr ? 'nip17' : 'noise',
      kind: 'direct',
      title: title,
      invitees: [useNostr ? acct.primaryExternalId : acct.meshFingerprint],
    );
    if (conv != null && _isCurrentSession(acct)) {
      await pinConversation(conv.conversationId, pinned: true);
    }
    return conv;
  }

  static bool _isIpLiteralOrLocalhost(String host) {
    final clean = host.trim().toLowerCase().replaceAll(RegExp(r'^\[|\]$'), '');
    if (clean == 'localhost') return true;
    final v4 = clean.split('.');
    if (v4.length == 4) {
      return v4.every((seg) {
        final n = int.tryParse(seg);
        return n != null && n >= 0 && n <= 255;
      });
    }
    if (clean.contains(':')) {
      return RegExp(r'^[0-9a-f:.]+$').hasMatch(clean);
    }
    return false;
  }

  static bool isValidSocks5ProxyUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return true;
    if (trimmed.length > 256) return false;
    for (var i = 0; i < trimmed.length; i++) {
      final c = trimmed.codeUnitAt(i);
      if (c < 0x20 || c == 0x7F) return false;
    }
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        !(uri.path.isEmpty || uri.path == '/') ||
        uri.hasQuery ||
        uri.hasFragment ||
        !uri.hasPort ||
        uri.port <= 0 ||
        uri.port > 65535 ||
        !_isIpLiteralOrLocalhost(uri.host)) {
      return false;
    }
    return uri.scheme == 'socks5' || uri.scheme == 'socks5h';
  }

  Future<bool> saveProxyUrl(String raw) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return false;
    final trimmed = raw.trim();
    if (!isValidSocks5ProxyUrl(trimmed)) {
      _errorMessage = '代理地址须为 socks5://host:port 或 socks5h://host:port';
      _notify();
      return false;
    }
    var ok = false;
    await _runGuarded(() async {
      await gateway.putSetting(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        name: 'endpoint_proxy_url',
        value: trimmed,
      );
      if (_isCurrentSession(acct)) {
        _proxyUrl = trimmed;
        _statusMessage = trimmed.isEmpty ? '已关闭 SOCKS5 代理' : '已启用代理 $trimmed';
        ok = true;
      }
    });
    return ok;
  }

  Future<void> setDmPolicy(String policy) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    if (policy != 'requests' &&
        policy != 'everyone' &&
        policy != 'contacts_only') {
      return;
    }
    _dmPolicy = policy;
    _notify();
    await saveLocalSetting('privacy.dm_policy', policy);
  }

  Future<void> setNip13MinPow(int bits) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final clamped = bits.clamp(0, 24);
    _nip13MinPow = clamped;
    _notify();
    await saveLocalSetting('privacy.nip13_min_pow', clamped.toString());
  }

  Future<void> acceptMessageRequest(ConversationSummary conv) async {
    final peer = _peers
        .where(
          (p) =>
              p.externalId.toLowerCase() == conv.externalId.toLowerCase() ||
              (p.fingerprint != null &&
                  p.fingerprint!.toLowerCase() ==
                      conv.externalId.toLowerCase()),
        )
        .firstOrNull;
    if (peer != null) {
      await updatePeerTrust(peer.peerId, 'pinned');
    }
  }

  Future<void> blockMessageRequest(ConversationSummary conv) async {
    final peer = _peers
        .where(
          (p) =>
              p.externalId.toLowerCase() == conv.externalId.toLowerCase() ||
              (p.fingerprint != null &&
                  p.fingerprint!.toLowerCase() ==
                      conv.externalId.toLowerCase()),
        )
        .firstOrNull;
    if (peer != null) {
      await updatePeerTrust(peer.peerId, 'blocked');
    }
    await archiveConversation(conv.conversationId, archived: true);
  }

  Future<bool> setDuressPin({
    required String primaryPin,
    required String duressPin,
    String action = 'wipe',
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return false;
    var ok = false;
    await _runGuarded(() async {
      ok = await gateway.setDuressPin(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        primaryPin: primaryPin,
        duressPin: duressPin,
        action: action,
      );
      if (_isCurrentSession(acct) && ok) {
        _hasDuressPin = true;
        _statusMessage = '已启用应急密码保护';
      }
    });
    return ok;
  }

  Future<bool> clearDuressPin(String primaryPin) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return false;
    var ok = false;
    await _runGuarded(() async {
      ok = await gateway.clearDuressPin(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        primaryPin: primaryPin,
      );
      if (_isCurrentSession(acct) && ok) {
        _hasDuressPin = false;
        _statusMessage = '已清除应急密码';
      }
    });
    return ok;
  }

  Future<ProxyTestResult?> testSocks5Proxy([String? proxyUrlOverride]) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    ProxyTestResult? result;
    await _runGuarded(() async {
      result = await gateway.testSocks5Proxy(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        proxyUrl: proxyUrlOverride,
      );
      if (_isCurrentSession(acct)) {
        _lastProxyTest = result;
      }
    });
    return result;
  }

  Future<DiagnosticsReport?> runDiagnostics() async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    DiagnosticsReport? report;
    await _runGuarded(() async {
      report = await gateway.runDiagnostics(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      if (_isCurrentSession(acct)) {
        _lastDiagnostics = report;
      }
    });
    return report;
  }

  Future<String?> loadSafetyNumberForPeer(
    String peerKey, {
    String? plane,
  }) async {
    final acct = _activeAccount;
    final clean = peerKey.trim();
    if (acct == null || acct.locked || clean.isEmpty) return null;
    final cacheKey = '${(plane ?? '').toLowerCase()}:${clean.toLowerCase()}';
    if (_safetyNumbers.containsKey(cacheKey)) return _safetyNumbers[cacheKey];
    try {
      final sn = await gateway.computeSafetyNumber(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        peerKey: clean,
        plane: plane,
      );
      if (_isCurrentSession(acct) && sn.isNotEmpty) {
        _safetyNumbers[cacheKey] = sn;
        _notify();
      }
      return sn;
    } catch (_) {
      return null;
    }
  }

  Future<MessageItem?> sendMeshSos({
    String note = '',
    double? lat,
    double? lon,
    double? accuracyM,
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    MessageItem? sent;
    await _runGuarded(() async {
      sent = await gateway.sendMeshSos(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        note: note,
        lat: lat,
        lon: lon,
        accuracyM: accuracyM,
      );
      if (_isCurrentSession(acct) && sent != null) {
        await _refreshSnapshotFor(acct);
        await selectConversation(sent!.conversationId);
        _statusMessage = 'SOS 紧急求救广播已发出';
      }
    });
    return sent;
  }

  Future<void> sendOfflineLocationCard({
    required double lat,
    required double lon,
    double? altitudeM,
    String label = '',
  }) async {
    final card = OfflineLocationCard(
      latitude: lat,
      longitude: lon,
      altitudeM: altitudeM,
      label: label,
    );
    await sendComposerText(card.encode());
  }

  Future<void> respondToActionCard(
    ApprovalActionCard card, {
    required bool approved,
  }) async {
    final verdict = approved ? 'APPROVE' : 'REJECT';
    await sendComposerText('$verdict:${card.requestId} (${card.title})');
  }

  Future<void> saveDraft(String conversationId, String text) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    if (text.isEmpty) {
      _drafts.remove(conversationId);
    } else {
      _drafts[conversationId] = text;
    }
    try {
      await gateway.putSetting(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        name: 'draft:$conversationId',
        value: text,
      );
    } catch (_) {}
  }

  Future<void> saveLocalSetting(String name, String value) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    try {
      await gateway.putSetting(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        name: name,
        value: value,
      );
    } catch (_) {}
  }

  Future<String?> loadLocalSetting(String name) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    try {
      return await gateway.getSetting(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        name: name,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> switchOrCreateLinkedPlaneConversation(
    ConversationSummary conv,
  ) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final existing = linkedCounterpartConversation(conv);
    if (existing != null) {
      await selectConversation(existing.conversationId);
      return;
    }
    final binding = bindingForConversation(conv);
    if (binding == null) return;
    final toMesh = conv.plane == 'nostr';
    await createConversation(
      plane: toMesh ? 'relaymesh' : 'nostr',
      cryptoSuite: toMesh ? 'noise' : 'nip17',
      kind: 'direct',
      title: conv.displayTitle,
      invitees: [toMesh ? binding.meshFingerprint : binding.nostrPubkey],
    );
  }

  Future<void> batchRedactMessages(Iterable<String> messageIds) async {
    for (final id in messageIds) {
      await redactMessage(id);
    }
  }

  Future<void> batchForwardMessages(
    Iterable<String> messageIds,
    String targetConversationId, {
    required bool audienceConfirmed,
  }) async {
    for (final id in messageIds) {
      await shareMessageCrossPlane(
        sourceMessageId: id,
        targetConversationId: targetConversationId,
        audienceConfirmed: audienceConfirmed,
      );
    }
  }

  Future<bool> applyProvisioningUri(
    String rawUri, {
    String? currentPin,
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return false;
    final bundle = ProvisioningBundle.tryParse(rawUri);
    if (bundle == null) {
      _errorMessage = '无效的配置二维码或链接';
      _notify();
      return false;
    }
    if (acct.hasPin) {
      final cleanPin = currentPin?.trim() ?? '';
      if (cleanPin.isEmpty) {
        _errorMessage = '更改服务器配置前需要验证当前锁屏密码';
        _notify();
        return false;
      }
      var verified = false;
      await _runGuarded(() async {
        verified = await gateway.verifyAccountPin(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          pin: cleanPin,
        );
      });
      if (!verified || _errorMessage != null) return false;
    }
    await updateEndpoints(bundle.toEndpointConfig());
    if (_errorMessage == null) {
      _statusMessage =
          bundle.label.isNotEmpty ? '已应用服务器配置：${bundle.label}' : '已应用一键服务器配置';
      _notify();
      return true;
    }
    return false;
  }

  Future<void> refreshIdentityBindings() async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    await _runGuarded(() async {
      final list = await gateway.listIdentityBindings(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      if (_isCurrentSession(acct)) {
        _identityBindings = list;
      }
    });
  }

  Future<void> revokeIdentityBinding(String bindingId) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      final revoked = await gateway.revokeIdentityBinding(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        bindingId: bindingId,
      );
      if (_isCurrentSession(acct)) {
        _identityBindings = await gateway.listIdentityBindings(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
        );
        _statusMessage = revoked ? '已撤销跨平面身份绑定' : '未找到该身份绑定';
      }
    });
  }

  Future<void> shareMessageCrossPlane({
    required String sourceMessageId,
    required String targetConversationId,
    required bool audienceConfirmed,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.shareMessageCrossPlane(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        sourceMessageId: sourceMessageId,
        targetConversationId: targetConversationId,
        clientId: _generateClientId(),
        audienceConfirmed: audienceConfirmed,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        await _loadConversationDetails(acct, targetConversationId);
        _statusMessage = '已完成跨会话受控转发（已通过受众二次确认）';
      }
    });
  }

  Future<void> updateActiveCallParticipants({
    List<String> addParticipants = const [],
    List<String> removeParticipants = const [],
  }) async {
    final acct = _activeAccount;
    final call = activeCall;
    if (acct == null || call == null) return;
    await _runGuarded(() async {
      final updated = await gateway.updateCallMembership(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: call.callId,
        addParticipants: addParticipants,
        removeParticipants: removeParticipants,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        _statusMessage = '已完成通话成员变更与媒体密钥轮换 (Epoch ${updated.keyEpoch})';
      }
    });
  }

  /// Automatically locks the vault when the app transitions to background
  /// if the active account has a PIN configured.
  Future<void> handleAppBackgroundedAutoLock() async {
    final acct = _activeAccount;
    if (acct == null || acct.locked || !acct.hasPin) return;
    await lockCurrentAccount();
  }

  Future<void> loadOlderMessages([String? conversationId]) async {
    final acct = _activeAccount;
    final convId = conversationId ?? _selectedConversationId;
    if (acct == null || convId == null) return;
    if (!hasMoreTimelineFor(convId)) return;
    final cursor = _timelineCursors[convId];
    if (cursor == null || cursor.isEmpty) return;

    await _runScoped(
      'timeline_older:$convId',
      () async {
        final page = await gateway.loadTimeline(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: convId,
          cursor: cursor,
          limit: 50,
        );
        if (!_isCurrentSession(acct)) return;
        final byId = <String, MessageItem>{
          for (final m in (_timelines[convId] ?? const [])) m.messageId: m,
          for (final m in page.items) m.messageId: m,
        };
        final merged = byId.values.toList()..sort(_compareMessages);
        _touchTimelineCache(convId, List.unmodifiable(merged));
        _timelineCursors[convId] = page.nextCursor;
        _timelineHasMore[convId] = page.hasMore;
      },
      topics: ControllerChangeTopics.timeline,
    );
  }

  Future<void> modifyGroupMembership({
    required String conversationId,
    required String action,
    String peer = '',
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
        if (action == 'leave') {
          if (_selectedConversationId == conversationId) {
            _selectedConversationId = null;
          }
          _statusMessage = '已通过 OpenMLS 自移除提案安全退群';
        } else {
          await _loadConversationDetails(acct, conversationId);
          _statusMessage = switch (action) {
            'add' => '已添加成员并推进 OpenMLS Epoch',
            'self_update' => '已完成 OpenMLS 自身叶子密钥前向轮换 (Self-Update)',
            'promote' => '已将该成员设为群管理员',
            'demote' => '已取消该成员群管理员权限',
            _ => '已移除成员并完成前向安全密钥棘轮更新',
          };
        }
      }
    });
  }

  /// Issue #13: Toggles starred/bookmarked status on a message (persisted in local encrypted SQLite).
  Future<void> toggleStarMessage(
      String conversationId, String messageId) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final set =
        _starredByConversation.putIfAbsent(conversationId, () => <String>{});
    final starred =
        set.contains(messageId) ? !set.remove(messageId) : set.add(messageId);
    if (set.isEmpty) _starredByConversation.remove(conversationId);
    _statusMessage = starred ? '已收藏该消息' : '已取消收藏';
    _notify(ControllerChangeTopics.timeline | ControllerChangeTopics.status);
    final payload = jsonEncode({
      for (final e in _starredByConversation.entries)
        e.key: e.value.toList(growable: false),
    });
    await saveLocalSetting('starred_messages', payload);
  }

  Future<List<MessageItem>> readHistory(
    String conversationId, {
    required bool Function() cancelled,
    bool attachmentsOnly = false,
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) throw StateError('Locked');
    _indexConversations();
    final conv = _byConversationId[conversationId];
    if (conv == null) throw StateError('Conversation unavailable');
    final linked =
        _unifiedDualPlaneEnabled ? linkedCounterpartConversation(conv) : null;
    final messages = <(String, String), MessageItem>{};
    for (final id in [
      conversationId,
      if (linked != null) linked.conversationId
    ]) {
      String? cursor;
      final seen = <String>{};
      do {
        final page = await gateway.loadTimeline(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: id,
          limit: 200,
          cursor: cursor,
        );
        if (cancelled() ||
            !_isCurrentSession(acct) ||
            isAccountLocked ||
            (linked != null &&
                (!_unifiedDualPlaneEnabled ||
                    linkedCounterpartConversation(conv)?.conversationId !=
                        linked.conversationId))) {
          throw StateError('Export cancelled');
        }
        for (final m in page.items) {
          if (attachmentsOnly && (m.isRedacted || m.attachments.isEmpty)) {
            continue;
          }
          messages[(id, m.messageId)] = m;
        }
        if (!page.hasMore) break;
        cursor = page.nextCursor;
        if (cursor == null || cursor.isEmpty || !seen.add(cursor)) {
          throw StateError('Invalid history cursor');
        }
      } while (true);
    }
    final result = messages.values.toList();
    return linked == null ? result : _collapseCopies(result);
  }

  Future<String> exportFullHistory(
    String conversationId, {
    required String format,
    required bool Function() cancelled,
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) throw StateError('Locked');
    _indexConversations();
    final conv = _byConversationId[conversationId];
    if (conv == null) throw StateError('Conversation unavailable');
    final items = await readHistory(conversationId, cancelled: cancelled);
    final aliases = Map<String, String>.of(_contactAliases);
    final stars = starredMessageIds;
    final result = await _renderExport(
        conversationId, format, acct, conv, items, aliases, stars);
    if (cancelled() || !_isCurrentSession(acct) || isAccountLocked) {
      throw StateError('Export cancelled');
    }
    return result;
  }

  // A static boundary prevents capturing the gateway or UI listener closures.
  static Future<String> _renderExport(
      String id,
      String format,
      AccountSummary acct,
      ConversationSummary conv,
      List<MessageItem> items,
      Map<String, String> aliases,
      Set<String> stars) async {
    String render() => _formatHistory(
        id, format, acct, conv, items..sort(_compareMessages), aliases, stars);
    if (items.length <= 80) return render();
    return Isolate.run(render);
  }

  String exportConversationHistory(
    String conversationId, {
    String format = 'markdown',
  }) {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return '';
    _indexConversations();
    return _formatHistory(
        conversationId,
        format,
        acct,
        _byConversationId[conversationId],
        effectiveTimelineFor(conversationId),
        _contactAliases,
        starredMessageIds);
  }

  static String _formatHistory(
      String conversationId,
      String format,
      AccountSummary acct,
      ConversationSummary? conv,
      List<MessageItem> messages,
      Map<String, String> aliases,
      Set<String> stars) {
    String? contactAliasFor(String id) => aliases[id.trim().toLowerCase()];
    if (format == 'json') {
      return const JsonEncoder.withIndent('  ').convert({
        'conversation_id': conversationId,
        'title': conv?.displayTitle ?? conversationId,
        'plane': conv?.plane ?? 'nostr',
        'exported_at_ms': DateTime.now().millisecondsSinceEpoch,
        'messages': [
          for (final m in messages)
            {
              'message_id': m.messageId,
              'plane': m.plane,
              'sender':
                  contactAliasFor(m.senderExternalId) ?? m.senderExternalId,
              'created_at_ms': m.createdAtMs,
              'delivery_state': m.deliveryState,
              'starred': stars.contains(m.messageId),
              'body': m.displayText,
              if (m.attachments.isNotEmpty)
                'attachments': [for (final a in m.attachments) a.fileName],
            },
        ],
      });
    }
    final buf = StringBuffer()
      ..writeln('# ${conv?.displayTitle ?? conversationId}')
      ..writeln()
      ..writeln('- Plane: `${conv?.plane ?? "nostr"}`')
      ..writeln('- Messages: ${messages.length}')
      ..writeln();
    for (final m in messages) {
      final ts =
          DateTime.fromMillisecondsSinceEpoch(m.createdAtMs).toIso8601String();
      final who = acct.ownsExternalId(m.senderExternalId)
          ? (acct.title)
          : (contactAliasFor(m.senderExternalId) ?? m.senderExternalId);
      final star = stars.contains(m.messageId) ? ' ★' : '';
      final body = m.displayText.replaceAll('\n', '\n  ');
      buf.writeln('- **[$ts] $who**$star (`${m.plane}`): $body');
      for (final a in m.attachments) {
        buf.writeln('  - Attachment: `${a.fileName}` (${a.bytes} B)');
      }
    }
    return buf.toString();
  }

  /// Issue #15: Saves private local alias and tags for a contact (never published to relays).
  Future<void> setContactAliasAndTags(
    String externalId, {
    String? alias,
    List<String>? tags,
  }) async {
    final acct = _activeAccount;
    final key = externalId.trim().toLowerCase();
    if (acct == null || acct.locked || key.isEmpty) return;
    if (alias != null) {
      final clean = alias.trim();
      if (clean.isEmpty) {
        _contactAliases.remove(key);
      } else {
        _contactAliases[key] =
            clean.length > 64 ? clean.substring(0, 64) : clean;
      }
    }
    if (tags != null) {
      final cleanTags = tags
          .map((t) => t.trim())
          .where((t) => t.isNotEmpty)
          .map((t) => t.length > 24 ? t.substring(0, 24) : t)
          .toSet()
          .take(8)
          .toList(growable: false);
      if (cleanTags.isEmpty) {
        _contactTags.remove(key);
      } else {
        _contactTags[key] = cleanTags;
      }
    }
    _statusMessage = '已更新本地私密备注与标签（仅保存在本机）';
    _notify(
      ControllerChangeTopics.meshPeers |
          ControllerChangeTopics.conversations |
          ControllerChangeTopics.timeline |
          ControllerChangeTopics.status,
    );
    await Future.wait([
      saveLocalSetting('contact_aliases', jsonEncode(_contactAliases)),
      saveLocalSetting('contact_tags', jsonEncode(_contactTags)),
    ]);
  }

  /// Issue #16: Sends a zero-server encrypted poll into the active conversation.
  Future<void> sendEncryptedPoll({
    required String question,
    required List<String> options,
    bool multiSelect = false,
    String purpose = 'poll',
    Duration? lifetime,
  }) async {
    if (selectedConversation?.encryptionEnabled != true ||
        _editingMessage != null) {
      return;
    }
    final cleanQ = question.trim();
    final cleanOpts =
        options.map((o) => o.trim()).where((o) => o.isNotEmpty).toList();
    if (cleanQ.isEmpty || cleanOpts.length < 2) return;
    final poll = EncryptedPollCard(
      pollId: 'poll-${_generateClientId()}',
      question: cleanQ,
      options: cleanOpts,
      multiSelect: multiSelect,
      purpose: purpose,
      deadlineMs: lifetime == null
          ? null
          : DateTime.now().add(lifetime).millisecondsSinceEpoch,
    );
    await sendComposerText(poll.encode());
  }

  /// Issue #16: Submits an encrypted vote for [pollId] in the active conversation.
  Future<void> voteOnEncryptedPoll({
    required String pollId,
    required List<int> selectedOptions,
  }) async {
    if (pollId.trim().isEmpty ||
        selectedOptions.isEmpty ||
        selectedConversation?.encryptionEnabled != true ||
        _editingMessage != null) {
      return;
    }
    final poll = effectiveTimelineFor(_selectedConversationId!)
        .map((m) => EncryptedPollCard.tryParse(m.displayText))
        .whereType<EncryptedPollCard>()
        .where((p) => p.pollId == pollId)
        .firstOrNull;
    if (poll == null ||
        poll.closed ||
        selectedOptions.any((i) => i < 0 || i >= poll.options.length)) {
      return;
    }
    final vote = PollVotePayload(
      pollId: pollId.trim(),
      selectedOptions: selectedOptions,
    );
    await sendComposerText(vote.encode());
  }

  Future<bool> sendTeamStatus(MessageItem invitation, String text) async {
    final acct = _activeAccount;
    final chat = selectedConversation;
    if (acct == null ||
        acct.locked ||
        chat == null ||
        !chat.isMarmotGroup ||
        !chat.encryptionEnabled ||
        invitation.conversationId != chat.conversationId ||
        text.trim().isEmpty) {
      return false;
    }
    final original = timelineFor(chat.conversationId)
        .where((m) => m.messageId == invitation.messageId && !m.isRedacted)
        .firstOrNull;
    if (original == null) return false;
    final card = EncryptedPollCard.tryParse(original.displayText);
    if (card == null || card.purpose != 'checkin' || card.deadlineMs == null) {
      return false;
    }
    final remaining =
        min(card.deadlineMs!, original.expiresAtMs ?? card.deadlineMs!) -
            DateTime.now().millisecondsSinceEpoch;
    if (remaining < 1000) return false;
    var sent = false;
    await _runScoped('team-status:${original.messageId}', () async {
      final receipt = await gateway.sendTextMessage(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: chat.conversationId,
          clientId: _generateClientId(),
          text: text,
          replyTo: original.messageId,
          expiresInMs:
              min(remaining, const Duration(minutes: 15).inMilliseconds));
      sent = _isCurrentSession(acct) && receipt.state != 'failed';
    });
    return sent;
  }

  /// Issue #16: Aggregates deduplicated per-sender votes for [poll] (latest vote per sender wins).
  PollTally tallyPollVotes(String conversationId, EncryptedPollCard poll) {
    return _tally(effectiveTimelineFor(conversationId), poll);
  }

  Future<PollTally> allResponses(
      String conversationId, EncryptedPollCard poll) async {
    final items = await readHistory(conversationId,
        cancelled: () => selectedConversationId != conversationId);
    items.sort(_compareMessages);
    return _tally(items, poll);
  }

  PollTally _tally(List<MessageItem> timeline, EncryptedPollCard poll) {
    final latestBySender = <String, List<int>>{};
    var index = _votes[timeline];
    if (index == null) {
      index = {};
      for (final m in timeline) {
        if (m.isRedacted) continue;
        final vote = PollVotePayload.tryParse(m.displayText);
        if (vote != null) {
          (index[vote.pollId] ??= []).add((
            m.senderExternalId.toLowerCase(),
            vote.selectedOptions,
            m.createdAtMs
          ));
        }
      }
      _votes[timeline] = index;
    }
    for (final (sender, options, at)
        in index[poll.pollId] ?? const <(String, List<int>, int)>[]) {
      if (poll.deadlineMs != null && at >= poll.deadlineMs!) continue;
      final valid = options
          .toSet()
          .where((i) => i >= 0 && i < poll.options.length)
          .toList(growable: false);
      if (valid.isEmpty) continue;
      latestBySender[sender] = poll.multiSelect ? valid : <int>[valid.first];
    }
    final counts = List<int>.filled(poll.options.length, 0);
    final mySel = <int>{};
    for (final e in latestBySender.entries) {
      for (final idx in e.value) {
        counts[idx]++;
      }
      if (_activeAccount?.ownsExternalId(e.key) ?? false) {
        mySel.addAll(e.value);
      }
    }
    return PollTally(
      counts: List.unmodifiable(counts),
      totalVoters: latestBySender.length,
      mySelections: Set.unmodifiable(mySel),
      respondents: Map.unmodifiable(
          {for (final e in latestBySender.entries) e.key: e.value.first}),
    );
  }

  /// Issue #16: Generates a time-bounded, revocable Group Invite QR token.
  Future<GroupInviteToken?> createGroupInviteToken(
    String conversationId, {
    Duration ttl = const Duration(hours: 24),
    int maxUses = 10,
  }) async {
    final acct = _activeAccount;
    if (acct == null ||
        acct.locked ||
        !acct.isNostr ||
        maxUses < 1 ||
        maxUses > 100 ||
        ttl.inMilliseconds <= 0) {
      return null;
    }
    final conv = _conversations
        .where((c) => c.conversationId == conversationId)
        .firstOrNull;
    if (conv == null ||
        !conv.isMarmotGroup ||
        !_manages(acct, membersFor(conversationId))) {
      return null;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final expires = min(now + ttl.inMilliseconds,
        _expeditions[conversationId] ?? now + ttl.inMilliseconds);
    if (expires <= now) return null;
    final token = GroupInviteToken(
      conversationId: conv.conversationId,
      groupTitle: conv.displayTitle,
      inviterPubkey: acct.primaryExternalId,
      nonce: _generateClientId(),
      createdAtMs: now,
      expiresAtMs: expires,
      maxUses: maxUses,
    );
    await _runScoped('invite_issue', () async {
      await gateway.putSetting(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          name: 'invite:${token.nonce}',
          value: token.encode());
    });
    return _isCurrentSession(acct) && _errorMessage == null ? token : null;
  }

  bool _manages(AccountSummary account, List<ParticipantSummary> members) =>
      members.any((m) =>
          account.ownsExternalId(m.externalId) &&
          const {'join', 'active'}.contains(m.membership) &&
          const {'owner', 'moderator'}.contains(m.role));

  static final _joinPattern =
      RegExp(r'^\[RELAYCHAT_JOIN:(cid-[a-zA-Z0-9_-]{16})\]$');
  static String? joinNonce(MessageItem message) =>
      message.plane == 'nostr' && !message.isRedacted
          ? _joinPattern.firstMatch(message.displayText)?.group(1)
          : null;

  Future<GroupInviteToken?> issuedInvite(String nonce) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    final raw = await loadLocalSetting('invite:$nonce');
    if (!_isCurrentSession(acct) || raw == null) return null;
    final token = validateGroupInviteToken(raw);
    return token != null &&
            token.nonce == nonce &&
            acct.ownsExternalId(token.inviterPubkey)
        ? token
        : null;
  }

  Future<bool> approveGroupRequest(MessageItem request) async {
    final acct = _activeAccount;
    final nonce = joinNonce(request);
    final sender = request.senderExternalId;
    final dm = _conversations
        .where((c) => c.conversationId == request.conversationId)
        .firstOrNull;
    if (acct == null ||
        acct.locked ||
        nonce == null ||
        acct.ownsExternalId(sender) ||
        dm == null ||
        dm.kind != 'direct' ||
        dm.cryptoSuite != 'nip17' ||
        dm.externalId != sender ||
        isOperationActive('admit:$nonce')) {
      return false;
    }
    var admitted = false;
    await _runScoped('admit:$nonce', () async {
      final token = await issuedInvite(nonce);
      if (token == null || !_isCurrentSession(acct)) return;
      final members = await gateway.listMembers(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: token.conversationId);
      if (!_manages(acct, members)) return;
      final used = await gateway.getSetting(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          name: 'redeemed:$nonce');
      final peers = used == null
          ? <String>{}
          : (jsonDecode(used) as List).cast<String>().toSet();
      if (!_isCurrentSession(acct) ||
          validateGroupInviteToken(token.encode()) == null ||
          peers.contains(sender) ||
          peers.length >= token.maxUses ||
          _peers.any((p) =>
              p.externalId == sender &&
              (p.trust == 'blocked' || p.isQuarantined))) {
        return;
      }
      // Reserve before the MLS commit: an interrupted commit must never exceed quota.
      peers.add(sender);
      await gateway.putSetting(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          name: 'redeemed:$nonce',
          value: jsonEncode(peers.toList()));
      if (!_isCurrentSession(acct) ||
          validateGroupInviteToken(token.encode()) == null) {
        return;
      }
      await gateway.modifyMembership(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: token.conversationId,
          action: 'add',
          peer: sender);
      if (!_isCurrentSession(acct)) return;
      admitted = true;
      await _refreshSnapshotFor(acct);
    }, topics: ControllerChangeTopics.all);
    return admitted;
  }

  Future<void> revokeGroupInviteToken(String nonce) async {
    final clean = nonce.trim();
    if (clean.isEmpty) return;
    _revokedGroupInviteNonces.add(clean);
    await saveLocalSetting('invite:$clean', '');
    _statusMessage = '已撤销该群邀请二维码';
    _notify(ControllerChangeTopics.status);
    await saveLocalSetting(
      'revoked_group_invites',
      jsonEncode(_revokedGroupInviteNonces.toList(growable: false)),
    );
  }

  /// Validates a scanned/pasted group invite QR, deterministically rejecting
  /// malformed, expired, or revoked tokens.
  GroupInviteToken? validateGroupInviteToken(String rawJson, {int? nowMs}) {
    final token = GroupInviteToken.tryParse(rawJson);
    if (token == null) return null;
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (token.isExpiredAt(ts)) return null;
    if (_revokedGroupInviteNonces.contains(token.nonce)) return null;
    return token;
  }

  Future<bool> acceptGroupInviteToken(String rawJson) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return false;
    final token = validateGroupInviteToken(rawJson);
    if (token == null) {
      _errorMessage = '群邀请二维码无效、已过期或已被撤销';
      _notify(ControllerChangeTopics.status);
      return false;
    }
    if (acct.ownsExternalId(token.inviterPubkey) ||
        !acct.isNostr ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(token.inviterPubkey) ||
        !_joinPattern.hasMatch('[RELAYCHAT_JOIN:${token.nonce}]')) {
      return false;
    }
    if (await publishMlsKeyPackage() == null || !_isCurrentSession(acct)) {
      return false;
    }
    final dm = await createConversation(
        plane: 'nostr',
        cryptoSuite: 'nip17',
        kind: 'direct',
        invitees: [token.inviterPubkey]);
    if (dm == null || !_isCurrentSession(acct)) return false;
    var sent = false;
    await _runScoped('request:${token.nonce}', () async {
      final receipt = await gateway.sendTextMessage(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: dm.conversationId,
          clientId: _generateClientId(),
          text: '[RELAYCHAT_JOIN:${token.nonce}]');
      if (!_isCurrentSession(acct)) return;
      sent = receipt.state != 'failed';
      _statusMessage = '入群申请：${receipt.state}（等待管理员批准）';
    });
    return sent;
  }

  /// Issue #17: Encodes a ≤220-byte compact LoRa bridge frame.
  Future<LoraEncodedFrame?> encodeLoraMessage(
    String text, {
    int hopTtl = 3,
  }) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    LoraEncodedFrame? encoded;
    await _runScoped(
      'lora_encode',
      () async {
        encoded = await gateway.encodeLoraFrame(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          text: text,
          hopTtl: hopTtl,
        );
        if (_isCurrentSession(acct) && encoded != null) {
          _statusMessage =
              '已编码 LoRa 紧凑帧（${encoded!.bytes}/${encoded!.maxBytes} B）';
        }
      },
      topics: ControllerChangeTopics.meshPeers | ControllerChangeTopics.status,
    );
    return encoded;
  }

  /// Issue #17: Ingests a ≤220-byte LoRa bridge frame into the offline mesh timeline.
  Future<MessageItem?> ingestLoraFrame(String frameBase64) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    MessageItem? ingested;
    await _runScoped(
      'lora_ingest',
      () async {
        ingested = await gateway.ingestLoraFrame(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          frameBase64: frameBase64,
        );
        if (_isCurrentSession(acct) && ingested != null) {
          if (!_applyIncomingMessageDelta(acct, ingested!)) {
            await _refreshSnapshotFor(acct);
          }
          _statusMessage = '已接收并解码 LoRa 远距离线消息';
        }
      },
      topics: ControllerChangeTopics.timeline |
          ControllerChangeTopics.conversations |
          ControllerChangeTopics.meshPeers |
          ControllerChangeTopics.status,
    );
    return ingested;
  }

  /// Issue #18: Loads or caches on-device offline voice transcripts inside local encrypted SQLite.
  Future<String?> loadAttachmentTranscript(String attachmentId) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    if (_voiceTranscripts.containsKey(attachmentId)) {
      return _voiceTranscripts[attachmentId];
    }
    final saved = await loadLocalSetting('voice_transcript:$attachmentId');
    if (!_isCurrentSession(acct) || isAccountLocked) return null;
    if (saved != null && saved.trim().isNotEmpty) {
      _voiceTranscripts[attachmentId] = saved.trim();
      _notify(ControllerChangeTopics.timeline);
      return _voiceTranscripts[attachmentId];
    }
    return null;
  }

  Future<void> saveAttachmentTranscript(
    String attachmentId,
    String text,
  ) async {
    final acct = _activeAccount;
    final clean = text.trim();
    if (acct == null || acct.locked || clean.isEmpty) return;
    _voiceTranscripts[attachmentId] = clean;
    _notify(ControllerChangeTopics.timeline);
    await saveLocalSetting('voice_transcript:$attachmentId', clean);
  }

  String _senderExternalIdForPlane(AccountSummary acct, String plane) {
    if (plane == 'relaymesh' || plane == 'bitchat') {
      return acct.meshFingerprint;
    }
    return acct.nostrPublicKey ?? acct.meshFingerprint;
  }

  Future<void> sendComposerText(String text) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || acct.locked || convId == null || text.trim().isEmpty) {
      return;
    }

    final editing = _editingMessage;
    final replying = _replyingTo;
    final ttl = _disappearingTtlMs;
    _lastSendRemovedOptimistic = false;

    if (editing != null) {
      // Optimistically apply the edited body immediately without locking UI.
      final original = editing;
      _editingMessage = null;
      _patchMessageById(
        convId,
        original.messageId,
        (m) => m.copyWith(decryptedBody: text, edited: true),
      );
      _notify(ControllerChangeTopics.timeline);
      await _runScoped(
        'edit:${original.messageId}',
        () async {
          await gateway.editMessage(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            conversationId: convId,
            targetId: original.messageId,
            replacementText: text,
          );
        },
        onError: () {
          if (_isCurrentSession(acct)) {
            _patchMessageById(convId, original.messageId, (_) => original);
          }
        },
        topics: ControllerChangeTopics.timeline | ControllerChangeTopics.status,
      );
      return;
    }

    // Issue #12: Seamless Online ↔ Offline Auto-Failover for verified dual-plane peers.
    // When relays are offline and BLE/LAN mesh is active, transparently route over
    // RelayMesh Noise XX while enforcing cross-plane blocked/quarantined safety guards.
    var effectiveConvId = convId;
    var effectiveConv =
        _conversations.where((c) => c.conversationId == convId).firstOrNull;
    if (_unifiedDualPlaneEnabled &&
        effectiveConv != null &&
        effectiveConv.plane == 'nostr' &&
        effectiveConv.kind == 'direct' &&
        !_relayHealth.isConnected &&
        _mesh.enabled) {
      final binding = bindingForConversation(effectiveConv);
      if (binding != null) {
        final blockedOrQuarantined = _peers.any((p) {
          final ext = p.externalId.toLowerCase();
          final fp = (p.fingerprint ?? '').toLowerCase();
          final matches = ext == binding.nostrPubkey.toLowerCase() ||
              ext == binding.meshFingerprint.toLowerCase() ||
              fp == binding.meshFingerprint.toLowerCase();
          return matches && (p.trust == 'blocked' || p.isQuarantined);
        });
        final now = DateTime.now().millisecondsSinceEpoch;
        final recentlySeen = _peers.any((p) =>
            p.plane == 'relaymesh' &&
            p.trust == 'verified' &&
            p.lastSeenMs != null &&
            p.lastSeenMs! <= now &&
            now - p.lastSeenMs! <= 120000 &&
            (p.fingerprint ?? p.externalId).toLowerCase() ==
                binding.meshFingerprint.toLowerCase());
        if (!blockedOrQuarantined && recentlySeen && replying == null) {
          var meshConv = linkedCounterpartConversation(effectiveConv);
          if (meshConv == null) {
            try {
              meshConv = await gateway.createConversation(
                accountId: acct.accountId,
                sessionGeneration: acct.sessionGeneration,
                plane: 'relaymesh',
                cryptoSuite: 'noise',
                kind: 'direct',
                title: effectiveConv.displayTitle,
                invitees: [binding.meshFingerprint],
              );
              if (_isCurrentSession(acct)) {
                _upsertConversation(meshConv);
              }
            } catch (_) {
              meshConv = null;
            }
          }
          if (meshConv != null && _isCurrentSession(acct)) {
            effectiveConv = meshConv;
            effectiveConvId = meshConv.conversationId;
          }
        }
      }
    }

    // Optimistic insert: message appears immediately as `sending` while FFI
    // runs asynchronously on the command lane so the user can keep typing.
    final clientId = _generateClientId();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final plane = effectiveConv?.plane ?? 'nostr';
    final tempId = 'optimistic-$clientId';
    final optimistic = MessageItem(
      messageId: tempId,
      conversationId: effectiveConvId,
      plane: plane,
      clientId: clientId,
      senderExternalId: _senderExternalIdForPlane(acct, plane),
      kind: 'text',
      createdAtMs: nowMs,
      expiresAtMs: ttl != null ? nowMs + ttl : null,
      contentState: 'decrypted',
      deliveryState: 'sending',
      decryptedBody: text,
      replyToId: replying?.messageId,
    );
    _replyingTo = null;
    _errorMessage = null;
    _upsertTimelineMessage(effectiveConvId, optimistic);
    _patchConversation(
      effectiveConvId,
      (c) => c.copyWith(
        lastActivityMs: nowMs > c.lastActivityMs ? nowMs : c.lastActivityMs,
      ),
    );
    _inFlightSends++;
    _notify(
      ControllerChangeTopics.timeline |
          ControllerChangeTopics.conversations |
          ControllerChangeTopics.status,
    );

    try {
      final receipt = await gateway.sendTextMessage(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: effectiveConvId,
        clientId: clientId,
        text: text,
        replyTo: replying?.messageId,
        expiresInMs: ttl,
      );
      if (_isCurrentSession(acct)) {
        // Reconcile optimistic placeholder if `timelineChanged` hasn't already
        // replaced it with the canonical persisted MessageItem.
        _reconcileOptimisticReceipt(effectiveConvId, clientId, tempId, receipt);
      }
    } on MessagingException catch (error) {
      if (error.failure == MessagingFailure.accountLocked &&
          _isCurrentSession(acct)) {
        _markAccountLockedInMemory(acct);
      } else if (_isCurrentSession(acct)) {
        final permanentReject =
            error.failure == MessagingFailure.invalidRecipient ||
                error.failure == MessagingFailure.identityChanged ||
                error.failure == MessagingFailure.invalidRequest;
        if (permanentReject) {
          _lastSendRemovedOptimistic = true;
          _removeMessageByClientId(effectiveConvId, clientId);
        } else {
          // If Rust already emitted `timelineChanged` with the canonical
          // persisted `uncertain`/`queued` message, preserve that state
          // instead of overwriting it with an optimistic `'failed'` badge.
          _patchMessageByClientId(
            effectiveConvId,
            clientId,
            (m) => m.messageId.startsWith('optimistic-')
                ? m.copyWith(deliveryState: 'failed')
                : m,
          );
        }
      }
      _errorMessage = error.toString();
    } catch (error) {
      if (_isCurrentSession(acct)) {
        _patchMessageByClientId(
          effectiveConvId,
          clientId,
          (m) => m.messageId.startsWith('optimistic-')
              ? m.copyWith(deliveryState: 'failed')
              : m,
        );
      }
      _errorMessage = error.toString();
    } finally {
      if (_inFlightSends > 0) _inFlightSends--;
      _notify(
        ControllerChangeTopics.timeline |
            ControllerChangeTopics.conversations |
            ControllerChangeTopics.status,
      );
    }
  }

  /// Retries an optimistic local message whose initial send failed without
  /// blocking the composer or unrelated UI controls.
  Future<void> retryOptimisticMessage(MessageItem failedMsg) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    final body = failedMsg.decryptedBody;
    if (body == null || body.trim().isEmpty) return;
    final convId = failedMsg.conversationId;
    final clientId = failedMsg.clientId;
    if (clientId == null ||
        failedMsg.messageId != 'optimistic-$clientId' ||
        !timelineFor(convId).any((m) =>
            m.messageId == failedMsg.messageId &&
            m.deliveryState == 'failed')) {
      return;
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final ttl =
        failedMsg.expiresAtMs == null ? null : failedMsg.expiresAtMs! - nowMs;
    if (ttl != null && ttl < 1000) return;

    _patchMessageById(
      convId,
      failedMsg.messageId,
      (m) => m.copyWith(deliveryState: 'sending'),
    );
    _errorMessage = null;
    _inFlightSends++;
    _notify(ControllerChangeTopics.timeline | ControllerChangeTopics.status);

    try {
      final receipt = await gateway.sendTextMessage(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: convId,
        clientId: clientId,
        text: body,
        replyTo: failedMsg.replyToId,
        expiresInMs: ttl,
      );
      if (_isCurrentSession(acct)) {
        _reconcileOptimisticReceipt(
            convId, clientId, failedMsg.messageId, receipt);
      }
    } catch (error) {
      if (_isCurrentSession(acct)) {
        _patchMessageByClientId(
          convId,
          clientId,
          (m) => m.copyWith(deliveryState: 'failed'),
        );
        _errorMessage = error.toString();
      }
    } finally {
      if (_inFlightSends > 0) _inFlightSends--;
      _notify(ControllerChangeTopics.timeline | ControllerChangeTopics.status);
    }
  }

  Future<void> toggleReaction(String messageId, String emoji) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || acct.locked || convId == null) return;
    final prevList = _timelines[convId];
    final selfKey = _senderExternalIdForPlane(
      acct,
      selectedConversation?.plane ?? 'nostr',
    );
    _patchMessageById(convId, messageId, (m) {
      final updated = <String, List<String>>{
        for (final e in m.reactions.entries) e.key: List<String>.of(e.value),
      };
      final reactors = updated.putIfAbsent(emoji, () => <String>[]);
      if (reactors.any(acct.ownsExternalId)) {
        reactors.removeWhere(acct.ownsExternalId);
        if (reactors.isEmpty) updated.remove(emoji);
      } else {
        reactors.add(selfKey);
      }
      return m.copyWith(reactions: updated);
    });
    _notify(ControllerChangeTopics.timeline);

    await _runScoped(
      'react:$messageId',
      () async {
        await gateway.reactToMessage(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: convId,
          targetId: messageId,
          reaction: emoji,
        );
      },
      onError: () {
        if (_isCurrentSession(acct) && prevList != null) {
          _touchTimelineCache(convId, prevList);
        }
      },
      topics: ControllerChangeTopics.timeline | ControllerChangeTopics.status,
    );
  }

  Future<void> redactMessage(String messageId) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || acct.locked || convId == null) return;
    final prevList = _timelines[convId];
    final wasPinned = _pinnedMessages[convId] == messageId;
    _patchMessageById(
      convId,
      messageId,
      (m) => MessageItem(
        messageId: m.messageId,
        conversationId: m.conversationId,
        plane: m.plane,
        providerEventId: m.providerEventId,
        clientId: m.clientId,
        senderExternalId: m.senderExternalId,
        kind: m.kind,
        createdAtMs: m.createdAtMs,
        expiresAtMs: m.expiresAtMs,
        contentState: 'redacted',
        deliveryState: m.deliveryState,
        decryptedBody: null,
        replyToId: m.replyToId,
        reactions: m.reactions,
        edited: m.edited,
        attachments: const [],
      ),
    );
    if (wasPinned) {
      _pinnedMessages.remove(convId);
    }
    _notify(ControllerChangeTopics.timeline);

    await _runScoped(
      'redact:$messageId',
      () async {
        await gateway.redactMessage(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: convId,
          targetId: messageId,
        );
        if (_isCurrentSession(acct) && wasPinned) {
          unawaited(
            gateway
                .putSetting(
                  accountId: acct.accountId,
                  sessionGeneration: acct.sessionGeneration,
                  name: 'pinned_msg:$convId',
                  value: '',
                )
                .catchError((_) => 0),
          );
        }
      },
      onError: () {
        if (_isCurrentSession(acct)) {
          if (prevList != null) _touchTimelineCache(convId, prevList);
          if (wasPinned) _pinnedMessages[convId] = messageId;
        }
      },
      topics: ControllerChangeTopics.timeline | ControllerChangeTopics.status,
    );
  }

  Future<void> sendEncryptedAttachment({
    required String filePath,
    String? mimeType,
    String? thumbnailB64,
  }) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || acct.locked || convId == null) return;
    final ttl = _disappearingTtlMs;
    final uploadId = _generateClientId();
    _uploadIds[uploadId] = convId;
    _activeUploadPercent = 10;
    _notify(ControllerChangeTopics.transfers);
    try {
      await _runScoped(
        'upload:$convId',
        () async {
          final (receipt, _) = await gateway.sendAttachment(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            conversationId: convId,
            clientId: uploadId,
            filePath: filePath,
            mimeType: mimeType,
            expiresInMs: ttl,
            thumbnailB64: thumbnailB64,
          );
          if (_isCurrentSession(acct)) {
            final alreadyPresent = receipt.messageId != null &&
                (_timelines[convId] ?? const [])
                    .any((m) => m.messageId == receipt.messageId);
            if (!alreadyPresent) {
              await _loadConversationDetails(acct, convId);
            }
            _statusMessage =
                'Encrypted attachment uploaded & sent (AES-256-GCM)';
          }
        },
        topics: ControllerChangeTopics.timeline |
            ControllerChangeTopics.conversations |
            ControllerChangeTopics.transfers |
            ControllerChangeTopics.status,
      );
    } finally {
      _uploadIds.remove(uploadId);
      if (_uploadIds.isEmpty) _activeUploadPercent = null;
      _notify(ControllerChangeTopics.transfers);
    }
  }

  Future<AttachmentSummary?> downloadAttachment(String attachmentId) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || acct.locked) return null;
    AttachmentSummary? downloaded;
    await _runScoped(
      'download:$attachmentId',
      () async {
        downloaded = await gateway.downloadAttachment(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          attachmentId: attachmentId,
        );
        if (_isCurrentSession(acct) && downloaded != null) {
          final patched = _patchAttachmentInTimelines(downloaded!);
          if (!patched && convId != null) {
            await _loadConversationDetails(acct, convId);
          }
          _statusMessage = '已下载并校验 SHA-256 解密附件';
        }
      },
      topics: ControllerChangeTopics.timeline |
          ControllerChangeTopics.transfers |
          ControllerChangeTopics.status,
    );
    return downloaded;
  }

  Future<void> searchDecryptedMessages(String query) async {
    _searchQuery = query;
    final acct = _activeAccount;
    if (acct == null || query.trim().isEmpty) {
      _searchResults = const [];
      _notify(ControllerChangeTopics.timeline);
      return;
    }
    await _runScoped(
      'search',
      () async {
        final hits = await gateway.searchMessages(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          query: query.trim(),
        );
        if (_isCurrentSession(acct) && _searchQuery == query) {
          _searchResults = hits;
        }
      },
      topics: ControllerChangeTopics.timeline | ControllerChangeTopics.status,
    );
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
      if (acct.isNostr && _endpoints.serviceUrl.trim().isNotEmpty) {
        final myId = acct.primaryExternalId;
        final recipients = (_members[conversationId] ?? const [])
            .map((m) => m.externalId)
            .where((id) => id.length == 64 && id != myId)
            .toSet()
            .toList(growable: false);
        if (recipients.isNotEmpty) {
          unawaited(
            gateway
                .triggerWakePush(
                  accountId: acct.accountId,
                  sessionGeneration: acct.sessionGeneration,
                  recipients: recipients,
                  reason: 'call',
                )
                .catchError((Object _) => <String, dynamic>{}),
          );
        }
      }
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

  Future<void> toggleCallMute(CallSessionView call) =>
      setCallMuteExplicit(call.callId, !call.muted);

  Future<void> setCallMuteExplicit(String callId, bool muted) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.setCallMute(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: callId,
        muted: muted,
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
      if (_incomingCall?.callId == callId) {
        _incomingCall = null;
      }
      if (_isCurrentSession(acct)) await _refreshSnapshotFor(acct);
    });
  }

  // === v2 Reactive Controller Actions ===

  void acceptPublicBroadcastConsentFor(String conversationId) {
    final acct = _activeAccount;
    if (acct == null || conversationId.isEmpty) return;
    _publicBroadcastConsentedConversations
        .add('${acct.accountId}:$conversationId');
    _notify();
  }

  void acceptPublicBroadcastConsent() {
    acceptPublicBroadcastConsentFor(_selectedConversationId ?? '');
  }

  void dismissIncomingCall() {
    _incomingCall = null;
    _notify();
  }

  Future<void> connectNip46Bunker({
    required String bunkerUri,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    await _runGuarded(() async {
      final acct = await gateway.connectNip46Account(
        bunkerUri: bunkerUri,
        displayName: displayName,
        endpoints: endpoints,
      );
      _accounts = await gateway.listAccounts();
      await _applyActivatedAccount(acct);
      _statusMessage = '已连接 NIP-46 远程签名器 (bunker://) 并激活会话';
    });
  }

  Future<void> setPinCode(String pin, {String? currentPin}) async {
    final acct = _activeAccount;
    if (acct == null || pin.trim().isEmpty) return;
    await _runGuarded(() async {
      final updated = await gateway.setAccountPin(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        pin: pin.trim(),
        currentPin: currentPin?.trim(),
      );
      final all = await gateway.listAccounts();
      if (_disposed) return;
      _accounts = all;
      if (_activeAccount?.accountId == acct.accountId) {
        _activeAccount = updated;
        _statusMessage = '已启用 Argon2id 应用锁 PIN 保护';
      }
    });
  }

  Future<void> clearPinCode(String currentPin) async {
    final acct = _activeAccount;
    if (acct == null || currentPin.trim().isEmpty) return;
    await _runGuarded(() async {
      final updated = await gateway.clearAccountPin(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        currentPin: currentPin.trim(),
      );
      final all = await gateway.listAccounts();
      if (_disposed) return;
      _accounts = all;
      if (_activeAccount?.accountId == acct.accountId) {
        _activeAccount = updated;
        _statusMessage = '已解除应用锁 PIN';
      }
    });
  }

  Future<void> lockCurrentAccount() async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      final locked = await gateway.lockAccount(acct.accountId);
      final all = await gateway.listAccounts();
      if (_disposed) return;
      _accounts = all;
      if (_activeAccount?.accountId == acct.accountId) {
        _purgeSensitiveSessionState();
        _activeAccount = locked;
        _statusMessage = '加密保险箱已锁定';
      }
    });
  }

  Future<Uint8List?> readAttachmentBytes(String attachmentId) async {
    final acct = _activeAccount;
    if (acct == null || acct.locked || attachmentId.isEmpty) return null;
    try {
      return await gateway.readAttachmentBytes(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        attachmentId: attachmentId,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> unlockCurrentAccount(String pin) async {
    final acct = _activeAccount;
    if (acct == null || pin.trim().isEmpty) return;
    await _runGuarded(() async {
      final unlocked = await gateway.unlockAccount(
        accountId: acct.accountId,
        pin: pin.trim(),
      );
      if (_disposed || _activeAccount?.accountId != acct.accountId) return;
      final activated = await gateway.activateAccount(unlocked.accountId);
      _accounts = await gateway.listAccounts();
      if (_disposed) return;
      await _applyActivatedAccount(activated);
      _statusMessage = '应用锁验证通过，已解锁本地加密库';
    });
  }

  Future<void> publishProfileMetadata(ProfileMetadata profile) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.publishProfile(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        profile: profile,
      );
      if (_isCurrentSession(acct)) {
        _currentProfile = profile;
        await _refreshSnapshotFor(acct);
        _statusMessage = '已签名发布 NIP-00 (kind 0) 个人资料';
      }
    });
  }

  Future<ProfileMetadata?> fetchPeerProfile(String pubkey) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    ProfileMetadata? fetched;
    await _runGuarded(() async {
      fetched = await gateway.fetchProfile(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        pubkey: pubkey,
      );
      if (pubkey == acct.nostrPublicKey && _isCurrentSession(acct)) {
        _currentProfile = fetched;
      }
    });
    return fetched;
  }

  Future<void> publishNip02Contacts() async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.publishContacts(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      if (_isCurrentSession(acct)) {
        _statusMessage = '已发布 NIP-02 (kind 3) 联系人关注列表';
      }
    });
  }

  Future<void> syncNip02Contacts() async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.syncContacts(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        _statusMessage = '已从中继同步 NIP-02 (kind 3) 联系人';
      }
    });
  }

  Future<Nip05Verification?> verifyNip05Identifier(String identifier) async {
    if (identifier.trim().isEmpty) return null;
    final startAcct = _activeAccount;
    Nip05Verification? res;
    await _runGuarded(() async {
      res = await gateway.resolveNip05(identifier.trim());
      final sameSession = startAcct == null
          ? (_activeAccount == null && !_disposed)
          : _isCurrentSession(startAcct);
      if (!sameSession) {
        return;
      }
      _lastNip05Verification = res;
      final pkLabel = res!.pubkeyHex.length >= 12
          ? '${res!.pubkeyHex.substring(0, 12)}…'
          : res!.pubkeyHex;
      _statusMessage = res!.verified
          ? 'NIP-05 域名校验通过：${res!.identifier} -> $pkLabel'
          : 'NIP-05 未匹配有效公钥';
    });
    return res;
  }

  Future<void> publishNip65RelayPolicy(List<RelayPolicyEntry> relays) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.publishNip65Relays(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        relays: relays,
      );
      if (_isCurrentSession(acct)) {
        _nip65Relays = List.unmodifiable(relays);
        _statusMessage = '已发布 NIP-65 (kind 10002) 读写中继策略';
      }
    });
  }

  Future<List<RelayPolicyEntry>> fetchNip65RelayPolicy(String pubkey) async {
    final acct = _activeAccount;
    if (acct == null) return const [];
    var entries = <RelayPolicyEntry>[];
    await _runGuarded(() async {
      entries = await gateway.fetchNip65Relays(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        pubkey: pubkey,
      );
      if (_isCurrentSession(acct) && pubkey == acct.nostrPublicKey) {
        _nip65Relays = List.unmodifiable(entries);
      }
    });
    return entries;
  }

  Future<void> refreshPairedDevices() async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      final local = await gateway.listLocalDevices(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      List<PairedDeviceSummary> remote = const [];
      if (_endpoints.serviceUrl.trim().isNotEmpty && acct.isNostr) {
        try {
          remote = await gateway.listServiceDevices(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
          );
        } catch (_) {}
      }
      if (_isCurrentSession(acct)) {
        _localDevices = List.unmodifiable(local);
        _serviceDevices = List.unmodifiable(remote);
      }
    });
  }

  Future<String?> exportMlsDevicePairing({
    bool includeAccountKeys = true,
    String? currentPin,
    String? passphrase,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return null;
    String? token;
    await _runGuarded(() async {
      final exported = await gateway.exportDevicePairing(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        includeAccountKeys: includeAccountKeys,
        currentPin: currentPin?.trim(),
        passphrase: passphrase?.trim(),
      );
      token = exported.pairingToken;
      if (_isCurrentSession(acct)) {
        _lastDevicePairingToken = exported.pairingToken;
        _lastDevicePairingCode = exported.pairingCode;
        _statusMessage = '已生成 MLS 多设备配对加密二维码与独立配对码';
      }
    });
    return token;
  }

  Future<void> acceptMlsDevicePairing(
    String pairingToken, {
    String? passphrase,
  }) async {
    if (pairingToken.trim().isEmpty) return;
    await _runGuarded(() async {
      final res = await gateway.acceptDevicePairing(
        accountId: _activeAccount?.accountId,
        pairingToken: pairingToken.trim(),
        passphrase: passphrase?.trim(),
      );
      _accounts = await gateway.listAccounts();
      final targetId =
          res['account_id']?.toString() ?? _activeAccount?.accountId;
      if (targetId != null) {
        final matched =
            _accounts.where((a) => a.accountId == targetId).firstOrNull;
        if (matched != null && matched.locked) {
          _purgeSensitiveSessionState();
          _activeAccount = matched;
        } else {
          final activated = await gateway.activateAccount(targetId);
          await _applyActivatedAccount(activated);
          await refreshPairedDevices();
        }
      }
      _statusMessage = '已完成 MLS 跨设备安全配对与群组叶子注册';
    });
  }

  Future<void> sendVoiceNoteMessage({
    String? pcmBase64,
    String? pcmPath,
    int sampleRateHz = 16000,
    int durationMs = 1800,
  }) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null || acct.locked || convId == null) return;
    final ttl = _disappearingTtlMs;
    await _runScoped(
      'voice:$convId',
      () async {
        final (receipt, _) = await gateway.sendVoiceNote(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          conversationId: convId,
          clientId: _generateClientId(),
          pcmBase64: pcmBase64,
          pcmPath: pcmPath,
          sampleRateHz: sampleRateHz,
          durationMs: durationMs,
          expiresInMs: ttl,
        );
        if (_isCurrentSession(acct)) {
          final alreadyPresent = receipt.messageId != null &&
              (_timelines[convId] ?? const [])
                  .any((m) => m.messageId == receipt.messageId);
          if (!alreadyPresent) {
            await _loadConversationDetails(acct, convId);
          }
          _statusMessage = '已加密发送端到端语音消息';
        }
      },
      topics: ControllerChangeTopics.timeline |
          ControllerChangeTopics.conversations |
          ControllerChangeTopics.status,
    );
  }

  Future<void> revokeLocalPairedDevice(String deviceId) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.revokeLocalDevice(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        deviceId: deviceId,
      );
      await refreshPairedDevices();
      _statusMessage = '已吊销本地 MLS 配对设备';
    });
  }

  Future<int> sendMeshCallAudioFrame(
    String callId,
    String frameBase64,
  ) async {
    final acct = _activeAccount;
    if (acct == null) return 0;
    var sent = 0;
    await _runGuarded(() async {
      sent = await gateway.sendMeshCallFrame(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: callId,
        frameBase64: frameBase64,
      );
    });
    return sent;
  }

  Future<int> sweepExpiredMessages() async {
    final acct = _activeAccount;
    if (acct == null) return 0;
    var purged = 0;
    await _runGuarded(() async {
      purged = await gateway.maintenanceSweep(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        if (_selectedConversationId != null) {
          await _loadConversationDetails(acct, _selectedConversationId!);
        }
        if (purged > 0) {
          _statusMessage = '已清理 $purged 条到期阅后即焚消息与附件缓存';
        }
      }
    });
    return purged;
  }

  Future<bool> evictLocalAttachment(AttachmentSummary att) async {
    final acct = _activeAccount;
    if (acct == null ||
        acct.locked ||
        !att.isDownloaded ||
        att.isRelayMeshInline) {
      return false;
    }
    var evicted = false;
    await _runScoped('evict:${att.attachmentId}', () async {
      final ok = await gateway.evictAttachmentCache(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          attachmentId: att.attachmentId);
      if (ok && _isCurrentSession(acct)) {
        _patchAttachmentInTimelines(AttachmentSummary.fromJson(att.toJson()
          ..remove('local_cache_path')
          ..['state'] = 'pending'));
        evicted = true;
      }
    }, topics: ControllerChangeTopics.timeline | ControllerChangeTopics.status);
    return evicted;
  }

  Future<void> deleteRemoteAttachment(String attachmentId) async {
    final acct = _activeAccount;
    final convId = _selectedConversationId;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.deleteAttachment(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        attachmentId: attachmentId,
      );
      if (_isCurrentSession(acct) && convId != null) {
        await _loadConversationDetails(acct, convId);
        _statusMessage = '已通过 BUD-02 签名鉴权删除远端密文附件与本地缓存';
      }
    });
  }

  Future<void> setMeshCourierOptIn(bool optIn) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      final status = await gateway.setMeshCourierPolicy(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        optIn: optIn,
      );
      if (_isCurrentSession(acct)) {
        _mesh = status;
        _statusMessage =
            optIn ? '已开启近场离线信使存储转发 (Store-and-Forward)' : '已关闭离线信使中继存储';
      }
    });
  }

  Future<void> resolveQuarantinedPeer({
    required String peerId,
    required bool reverifyAndTrust,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await updatePeerTrust(peerId, reverifyAndTrust ? 'verified' : 'blocked');
    if (_isCurrentSession(acct) && _errorMessage == null) {
      _statusMessage =
          reverifyAndTrust ? '已确认对端新身份指纹并恢复加密通信' : '已屏蔽密钥异常变更的可疑节点';
      _notify();
    }
  }

  Future<void> acceptIncomingCall() async {
    final acct = _activeAccount;
    final invite = _incomingCall;
    if (acct == null || acct.locked || invite == null) return;
    _incomingCall = null;
    await selectConversation(invite.conversationId);
    if (!_isCurrentSession(acct)) return;
    await joinCall(
      callId: invite.callId,
      conversationId: invite.conversationId,
      invitationCapability: invite.invitationCapability,
    );
  }

  Future<void> declineIncomingCall({bool busy = false}) async {
    final acct = _activeAccount;
    final invite = _incomingCall;
    if (acct == null || invite == null) return;
    _incomingCall = null;
    await _runGuarded(() async {
      await gateway.rejectCall(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        callId: invite.callId,
        busy: busy,
      );
      if (_isCurrentSession(acct)) {
        await _refreshSnapshotFor(acct);
        _statusMessage = '已拒接来电';
      }
    });
  }

  Future<void> renameAuxiliaryDevice({
    required String deviceId,
    required String label,
    required int expectedRevision,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.renameServiceDevice(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        deviceId: deviceId,
        label: label,
        expectedRevision: expectedRevision,
      );
      await refreshPairedDevices();
      _statusMessage = '已重命名注册设备';
    });
  }

  Future<void> revokeAuxiliaryDevice(String deviceId) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.revokeServiceDevice(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        deviceId: deviceId,
      );
      await refreshPairedDevices();
      _statusMessage = '已吊销远端设备会话';
    });
  }

  Future<void> registerPushToken({
    required String deviceId,
    required String platform,
    required String token,
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.upsertPushRegistration(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        deviceId: deviceId,
        platform: platform,
        token: token,
      );
      _statusMessage = '已注册零明文唤醒推送令牌 ($platform)';
    });
  }

  Future<void> removePushToken(String deviceId) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.deletePushRegistration(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        deviceId: deviceId,
      );
      _statusMessage = '已移除推送令牌';
    });
  }

  Future<void> loadSyncedPreferences() async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      final prefs = await gateway.getServicePreferences(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      );
      if (_isCurrentSession(acct)) {
        _syncedPreferences = prefs;
      }
    });
  }

  Future<void> saveSyncedPreferences(Map<String, dynamic> preferences) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      final rev = _syncedPreferences?.revision ?? 1;
      final updated = await gateway.putServicePreferences(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        expectedRevision: rev,
        preferences: preferences,
      );
      if (_isCurrentSession(acct)) {
        _syncedPreferences = updated;
        _statusMessage =
            '已同步加密偏好设置 (Revision #${_syncedPreferences!.revision})';
      }
    });
  }

  Future<void> submitDiagnosticBundle({
    required String summary,
    List<String> entries = const [],
  }) async {
    final acct = _activeAccount;
    if (acct == null) return;
    await _runGuarded(() async {
      await gateway.submitDiagnostics(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        summary: summary,
        entries: entries,
      );
      _statusMessage = '已提交脱敏诊断摘要';
    });
  }

  Future<OutboxFlushResult?> flushPendingOutbox() async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return null;
    OutboxFlushResult? res;
    await _runScoped(
      'outbox',
      () async {
        res = await gateway.flushOutbox(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
        );
        if (_isCurrentSession(acct)) {
          _lastOutboxFlush = res;
          await _refreshSnapshotFor(acct);
          if (_selectedConversationId != null) {
            await _loadConversationDetails(acct, _selectedConversationId!);
          }
          _statusMessage =
              '已重发离线待发队列：成功 ${res!.flushed} 条，剩余 ${res!.remaining} 条';
        }
      },
      topics: ControllerChangeTopics.all,
    );
    return res;
  }

  Future<int> sendWakePush({
    required List<String> recipients,
    String? reason,
  }) async {
    final acct = _activeAccount;
    if (acct == null || recipients.isEmpty) return 0;
    var notified = 0;
    await _runScoped(
      'wake_push',
      () async {
        final res = await gateway.triggerWakePush(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          recipients: recipients,
          reason: reason,
        );
        final rawCount =
            res['dispatched'] ?? res['notified_devices'] ?? res['woken'];
        notified = rawCount is num ? rawCount.toInt() : 0;
        if (_isCurrentSession(acct)) {
          _statusMessage = '已发送零明文后台唤醒推送 ($notified 台设备)';
        }
      },
      topics: ControllerChangeTopics.status,
    );
    return notified;
  }

  Future<void> refreshAll() async {
    final acct = _activeAccount;
    if (acct == null || acct.locked) return;
    await _runScoped(
      'sync',
      () async {
        await _refreshSnapshotFor(acct);
        if (_selectedConversationId != null && _isCurrentSession(acct)) {
          await _loadConversationDetails(acct, _selectedConversationId!);
        }
      },
      topics: ControllerChangeTopics.all,
    );
  }

  Future<void> dispose() async {
    _disposed = true;
    _coalescedNotifyTimer?.cancel();
    _coalescedNotifyTimer = null;
    _expeditionTimer?.cancel();
    _reminderTimer?.cancel();
    _safetyTimer?.cancel();
    await _reminderEvents.close();
    await _eventSub?.cancel();
    _listeners.clear();
  }

  bool _isCurrentSession(AccountSummary expected) =>
      !_disposed &&
      _activeAccount?.accountId == expected.accountId &&
      _activeAccount?.sessionGeneration == expected.sessionGeneration;

  Future<void> _applyActivatedAccount(AccountSummary acct) async {
    _purgeSensitiveSessionState();
    _activeAccount = acct;
    await _refreshSnapshotFor(acct);
    if (!_isCurrentSession(acct) || acct.locked) return;
    final settings = await Future.wait([
      loadLocalSetting('ui.reminders'),
      loadLocalSetting('ui.expeditions'),
      loadLocalSetting('ui.safety')
    ]);
    final saved = settings.first;
    if (!_isCurrentSession(acct) || isAccountLocked) return;
    if (settings[1]?.isNotEmpty == true) {
      try {
        final teams = jsonDecode(settings[1]!);
        if (teams is Map<String, dynamic>) {
          for (final entry in teams.entries) {
            if (entry.value case int due
                when due > 0 && due <= 8640000000000000) {
              _expeditions[entry.key] = due;
            }
          }
          _armExpeditions();
        }
      } on FormatException {
        // Do not schedule archival from an incomplete record.
      }
    }
    if (settings.last?.isNotEmpty == true) {
      try {
        if (jsonDecode(settings.last!)
            case [
              String cid,
              String peer,
              String clientId,
              int due,
              String alert
            ]) {
          _safety = (
            cid: cid,
            peer: peer,
            clientId: clientId,
            due: due,
            alert: alert
          );
          _armCheckIn();
        }
      } on FormatException {
        // Do not dispatch incomplete plans.
      }
    }
    if (saved != null) {
      try {
        final decoded = jsonDecode(saved);
        if (decoded is Map<String, dynamic>) {
          for (final e in decoded.entries) {
            if (e.value case [String cid, int due, int? expiry]) {
              _reminders[e.key] = (conversation: cid, due: due, expiry: expiry);
            }
          }
        }
      } on FormatException {
        // An invalid preference must not stop account activation.
      }
      _armReminders();
    }
    if (_conversations.isNotEmpty) {
      _selectedConversationId = _conversations.first.conversationId;
      await _loadConversationDetails(acct, _selectedConversationId!);
    } else {
      _selectedConversationId = null;
    }
  }

  Future<void> _refreshSnapshotFor(AccountSummary acct) async {
    // Execute independent read-only FFI queries concurrently via Future.wait so
    // every parallel future has an error listener attached immediately.
    final results = await Future.wait<Object?>([
      gateway.loadSnapshot(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
      ),
      if (_showArchived)
        gateway.listConversations(
          accountId: acct.accountId,
          sessionGeneration: acct.sessionGeneration,
          includeArchived: true,
        )
      else
        Future<List<ConversationSummary>?>.value(null),
      gateway
          .listIdentityBindings(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
          )
          .catchError((Object _) => _identityBindings),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'endpoint_proxy_url',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'privacy.dm_policy',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'privacy.nip13_min_pow',
          )
          .catchError((Object _) => null),
      gateway
          .hasDuressPin(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
          )
          .catchError((Object _) => _hasDuressPin),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'starred_messages',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'contact_aliases',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'contact_tags',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'revoked_group_invites',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'ui.unified_dual_plane',
          )
          .catchError((Object _) => null),
    ]);

    final snap = results[0]! as EngineStateSnapshot;
    final archivedConvs = results[1] as List<ConversationSummary>?;
    final bindings = results[2]! as List<IdentityBindingSummary>;
    final savedProxy = results[3] as String?;
    final savedPolicy = results[4] as String?;
    final savedPow = results[5] as String?;
    final duress = results[6]! as bool;
    final savedStarred = results[7] as String?;
    final savedAliases = results[8] as String?;
    final savedTags = results[9] as String?;
    final savedRevokedInvites = results[10] as String?;
    final savedUnified = results[11] as String?;

    if (!_isCurrentSession(acct)) return;
    final wasConnected = _relayHealth.isConnected;
    final allConvs = archivedConvs ?? snap.conversations;
    _activeAccount = snap.account;
    _endpoints = snap.endpoints;
    _capabilities = snap.capabilities;
    _conversations = allConvs;
    _peers = snap.peers;
    _mesh = snap.mesh;
    _relayHealth = snap.relayHealth;
    _calls = snap.calls;
    _identityBindings = bindings;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (!wasConnected &&
        _relayHealth.isConnected &&
        pendingOutboxCount > 0 &&
        !isOperationActive('outbox') &&
        nowMs - _lastAutoFlushMs > 5000) {
      _lastAutoFlushMs = nowMs;
      unawaited(flushPendingOutbox());
    }
    if (savedProxy != null) {
      _proxyUrl = savedProxy.trim();
    }
    if (savedPolicy == 'requests' ||
        savedPolicy == 'everyone' ||
        savedPolicy == 'contacts_only') {
      _dmPolicy = savedPolicy!;
    }
    if (savedPow != null) {
      _nip13MinPow = (int.tryParse(savedPow.trim()) ?? 0).clamp(0, 24);
    }
    _hasDuressPin = duress;
    if (savedUnified == '0' || savedUnified == '1') {
      _unifiedDualPlaneEnabled = savedUnified == '1';
    }
    if (savedStarred != null && savedStarred.trim().isNotEmpty) {
      try {
        final m = jsonDecode(savedStarred);
        if (m is Map<String, dynamic>) {
          _starredByConversation.clear();
          for (final e in m.entries) {
            if (e.value is List) {
              final ids = (e.value as List).map((x) => x.toString()).toSet();
              if (ids.isNotEmpty) _starredByConversation[e.key] = ids;
            }
          }
        }
      } catch (_) {}
    }
    if (savedAliases != null && savedAliases.trim().isNotEmpty) {
      try {
        final m = jsonDecode(savedAliases);
        if (m is Map<String, dynamic>) {
          _contactAliases
            ..clear()
            ..addEntries(
              m.entries
                  .map((e) => MapEntry(e.key.toLowerCase(), e.value.toString()))
                  .where((e) => e.value.trim().isNotEmpty),
            );
        }
      } catch (_) {}
    }
    if (savedTags != null && savedTags.trim().isNotEmpty) {
      try {
        final m = jsonDecode(savedTags);
        if (m is Map<String, dynamic>) {
          _contactTags.clear();
          for (final e in m.entries) {
            if (e.value is List) {
              final list = (e.value as List)
                  .map((x) => x.toString().trim())
                  .where((x) => x.isNotEmpty)
                  .toList(growable: false);
              if (list.isNotEmpty) _contactTags[e.key.toLowerCase()] = list;
            }
          }
        }
      } catch (_) {}
    }
    if (savedRevokedInvites != null && savedRevokedInvites.trim().isNotEmpty) {
      try {
        final list = jsonDecode(savedRevokedInvites);
        if (list is List) {
          _revokedGroupInviteNonces
            ..clear()
            ..addAll(list.map((e) => e.toString()));
        }
      } catch (_) {}
    }

    final missingGroups = allConvs
        .where(
            (c) => c.kind == 'group' && !_members.containsKey(c.conversationId))
        .toList(growable: false);
    if (missingGroups.isNotEmpty) {
      await Future.wait(
        missingGroups.map((c) async {
          try {
            final groupMembers = await gateway.listMembers(
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
              conversationId: c.conversationId,
            );
            if (_isCurrentSession(acct)) {
              _members[c.conversationId] = List.unmodifiable(groupMembers);
            }
          } catch (_) {}
        }),
      );
    }
  }

  Future<void> _loadConversationDetails(
    AccountSummary acct,
    String conversationId,
  ) async {
    _touchRecentTimeline(conversationId);
    _indexConversations();
    final conv = _byConversationId[conversationId];
    final linked = conv == null ? null : linkedCounterpartConversation(conv);

    final results = await Future.wait<Object?>([
      gateway.loadTimeline(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: conversationId,
        limit: 80,
      ),
      gateway.listMembers(
        accountId: acct.accountId,
        sessionGeneration: acct.sessionGeneration,
        conversationId: conversationId,
      ),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'draft:$conversationId',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'group_announcement:$conversationId',
          )
          .catchError((Object _) => null),
      gateway
          .getSetting(
            accountId: acct.accountId,
            sessionGeneration: acct.sessionGeneration,
            name: 'pinned_msg:$conversationId',
          )
          .catchError((Object _) => null),
      if (linked != null && !_timelines.containsKey(linked.conversationId))
        gateway
            .loadTimeline(
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
              conversationId: linked.conversationId,
              limit: 60,
            )
            .then<TimelinePage?>((v) => v)
            .catchError((Object _) => null)
      else
        Future<TimelinePage?>.value(null),
    ]);

    final page = results[0]! as TimelinePage;
    final members = results[1]! as List<ParticipantSummary>;
    final savedDraft = results[2] as String?;
    final savedNotice = results[3] as String?;
    final savedPin = results[4] as String?;
    final linkedPage = results[5] as TimelinePage?;

    if (!_isCurrentSession(acct)) return;
    if (savedDraft != null && savedDraft.isNotEmpty) {
      _drafts[conversationId] = savedDraft;
    } else if (savedDraft == '') {
      _drafts.remove(conversationId);
    }
    if (savedNotice != null && savedNotice.trim().isNotEmpty) {
      _groupAnnouncements[conversationId] = savedNotice.trim();
    }
    if (savedPin != null && savedPin.trim().isNotEmpty) {
      _pinnedMessages[conversationId] = savedPin.trim();
    }
    if (linked != null && linkedPage != null) {
      final linkedSorted = linkedPage.items.toList()..sort(_compareMessages);
      _touchTimelineCache(
        linked.conversationId,
        List.unmodifiable(linkedSorted),
      );
      _timelineCursors[linked.conversationId] = linkedPage.nextCursor;
      _timelineHasMore[linked.conversationId] = linkedPage.hasMore;
    }

    // Preserve any local optimistic ('sending'/'failed') placeholders whose
    // clientId has not yet been persisted in the fetched SQLite page.
    final serverClientIds = <String>{
      for (final m in page.items)
        if (m.clientId != null && m.clientId!.isNotEmpty) m.clientId!,
    };
    final existing = _timelines[conversationId] ?? const <MessageItem>[];
    final pendingOptimistic = existing.where((m) {
      if (!m.messageId.startsWith('optimistic-')) return false;
      if (m.deliveryState != 'sending' && m.deliveryState != 'failed') {
        return false;
      }
      return m.clientId == null || !serverClientIds.contains(m.clientId);
    });

    final sorted = <MessageItem>[...page.items, ...pendingOptimistic]
      ..sort(_compareMessages);
    _touchTimelineCache(conversationId, List.unmodifiable(sorted));
    _timelineCursors[conversationId] = page.nextCursor;
    _timelineHasMore[conversationId] = page.hasMore;
    _members[conversationId] = List.unmodifiable(members);
    var convChanged = false;
    if (sorted.isNotEmpty) {
      final idx =
          _conversations.indexWhere((c) => c.conversationId == conversationId);
      final hadUnread = idx != -1 && _conversations[idx].unreadCount > 0;
      if (hadUnread) {
        final copy = List<ConversationSummary>.of(_conversations);
        copy[idx] = copy[idx].copyWith(unreadCount: 0);
        _conversations = List.unmodifiable(copy);
        convChanged = true;
      }
      final latest = sorted.last;
      if (_selectedConversationId == conversationId &&
          !acct.ownsExternalId(latest.senderExternalId) &&
          !latest.messageId.startsWith('optimistic-') &&
          (hadUnread ||
              _lastMarkedReadMessageId[conversationId] != latest.messageId)) {
        _lastMarkedReadMessageId[conversationId] = latest.messageId;
        unawaited(gateway
            .markRead(
              accountId: acct.accountId,
              sessionGeneration: acct.sessionGeneration,
              conversationId: conversationId,
              messageId: latest.messageId,
            )
            .catchError((Object _) {}));
      }
    }
    _notify(
      ControllerChangeTopics.timeline |
          (convChanged ? ControllerChangeTopics.conversations : 0),
    );
  }

  // === In-memory delta-patching helpers ===

  void _recordSeenMessageId(String messageId) {
    if (_seenIncomingMessageIds.contains(messageId)) return;
    _seenIncomingMessageIds.add(messageId);
    while (_seenIncomingMessageIds.length > _maxSeenIncomingIds) {
      _seenIncomingMessageIds.remove(_seenIncomingMessageIds.first);
    }
  }

  void _patchConversation(
    String conversationId,
    ConversationSummary Function(ConversationSummary) transform,
  ) {
    final idx =
        _conversations.indexWhere((c) => c.conversationId == conversationId);
    if (idx == -1) return;
    final copy = List<ConversationSummary>.of(_conversations);
    copy[idx] = transform(copy[idx]);
    _conversations = List.unmodifiable(copy);
  }

  void _upsertConversation(ConversationSummary updated) {
    final idx = _conversations
        .indexWhere((c) => c.conversationId == updated.conversationId);
    final copy = List<ConversationSummary>.of(_conversations);
    if (idx == -1) {
      copy.add(updated);
    } else {
      copy[idx] = updated;
    }
    _conversations = List.unmodifiable(copy);
  }

  /// Inserts or replaces [msg] in `_timelines[conversationId]`, matching either
  /// by `messageId` or by an optimistic placeholder's `clientId`.
  /// Returns `true` if the message was brand-new (not previously present).
  bool _upsertTimelineMessage(String conversationId, MessageItem msg) {
    final existing = _timelines[conversationId];
    if (existing == null) {
      _touchTimelineCache(conversationId, List.unmodifiable([msg]));
      return true;
    }
    final list = List<MessageItem>.of(existing);
    var idx = list.indexWhere((m) => m.messageId == msg.messageId);
    if (idx == -1 && msg.clientId != null && msg.clientId!.isNotEmpty) {
      idx = list.indexWhere((m) =>
          m.clientId == msg.clientId &&
          m.senderExternalId == msg.senderExternalId);
    }
    final isNew = idx == -1;
    final previous = isNew ? null : list[idx];
    if (!isNew) list.removeAt(idx);
    var lo = 0, hi = list.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (_compareMessages(list[mid], msg) < 0) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    list.insert(lo, msg);
    final updated = List<MessageItem>.unmodifiable(list);
    final index = _votes[existing];
    if (index != null &&
        (previous == null ||
            PollVotePayload.tryParse(previous.displayText) == null)) {
      final vote =
          msg.isRedacted ? null : PollVotePayload.tryParse(msg.displayText);
      if (vote == null) {
        _votes[updated] = index;
      } else if (lo == list.length - 1) {
        _votes[updated] = {
          ...index,
          vote.pollId: [
            ...?index[vote.pollId],
            (
              msg.senderExternalId.toLowerCase(),
              vote.selectedOptions,
              msg.createdAtMs
            ),
          ]
        };
      }
    }
    _touchTimelineCache(conversationId, updated);
    return isNew;
  }

  void _patchMessageById(
    String conversationId,
    String messageId,
    MessageItem Function(MessageItem) transform,
  ) {
    final existing = _timelines[conversationId];
    if (existing == null) return;
    final idx = existing.indexWhere((m) => m.messageId == messageId);
    if (idx == -1) return;
    final copy = List<MessageItem>.of(existing);
    copy[idx] = transform(copy[idx]);
    _touchTimelineCache(conversationId, List.unmodifiable(copy));
  }

  void _patchMessageByClientId(
    String conversationId,
    String clientId,
    MessageItem Function(MessageItem) transform,
  ) {
    final existing = _timelines[conversationId];
    if (existing == null) return;
    final idx = existing.indexWhere((m) => m.clientId == clientId);
    if (idx == -1) return;
    final copy = List<MessageItem>.of(existing);
    copy[idx] = transform(copy[idx]);
    _touchTimelineCache(conversationId, List.unmodifiable(copy));
  }

  void _removeMessageByClientId(String conversationId, String clientId) {
    final existing = _timelines[conversationId];
    if (existing == null) return;
    if (!existing.any((m) => m.clientId == clientId)) return;
    final copy =
        existing.where((m) => m.clientId != clientId).toList(growable: false);
    _touchTimelineCache(conversationId, List.unmodifiable(copy));
  }

  void _reconcileOptimisticReceipt(
    String conversationId,
    String clientId,
    String tempId,
    OperationReceipt receipt,
  ) {
    final existing = _timelines[conversationId];
    if (existing == null) return;
    // If a canonical message arrived via `timelineChanged` with the real id,
    // remove any leftover optimistic temp duplicate.
    if (receipt.messageId != null &&
        receipt.messageId!.isNotEmpty &&
        existing.any(
            (m) => m.messageId == receipt.messageId && m.messageId != tempId)) {
      if (existing.any((m) => m.messageId == tempId)) {
        final copy = existing
            .where((m) => m.messageId != tempId)
            .toList(growable: false);
        _touchTimelineCache(conversationId, List.unmodifiable(copy));
      }
      return;
    }
    final idx = existing.indexWhere(
      (m) => m.messageId == tempId || m.clientId == clientId,
    );
    if (idx == -1) return;
    final current = existing[idx];
    // Preserve terminal states already delivered via event stream (e.g. 'read').
    final nextState = (current.deliveryState == 'delivered' ||
            current.deliveryState == 'read')
        ? current.deliveryState
        : receipt.state;
    final copy = List<MessageItem>.of(existing);
    copy[idx] = current.copyWith(
      messageId: (receipt.messageId != null && receipt.messageId!.isNotEmpty)
          ? receipt.messageId
          : current.messageId,
      deliveryState: nextState,
    );
    copy.sort(_compareMessages);
    _touchTimelineCache(conversationId, List.unmodifiable(copy));
  }

  bool _patchMessageDeliveryState(String messageId, String state) {
    var patched = false;
    for (final entry in _timelines.entries.toList(growable: false)) {
      final list = entry.value;
      final idx = list.indexWhere((m) => m.messageId == messageId);
      if (idx == -1) continue;
      if (list[idx].deliveryState == state) {
        patched = true;
        continue;
      }
      final copy = List<MessageItem>.of(list);
      copy[idx] = copy[idx].copyWith(deliveryState: state);
      _touchTimelineCache(entry.key, List.unmodifiable(copy));
      patched = true;
    }
    return patched;
  }

  bool _patchAttachmentInTimelines(AttachmentSummary updated) {
    var patched = false;
    for (final entry in _timelines.entries.toList(growable: false)) {
      final list = entry.value;
      for (var i = 0; i < list.length; i++) {
        final msg = list[i];
        final attIdx = msg.attachments
            .indexWhere((a) => a.attachmentId == updated.attachmentId);
        if (attIdx == -1) continue;
        final nextAtts = List<AttachmentSummary>.of(msg.attachments);
        nextAtts[attIdx] = updated;
        final nextList = List<MessageItem>.of(list);
        nextList[i] = msg.copyWith(attachments: List.unmodifiable(nextAtts));
        _touchTimelineCache(entry.key, List.unmodifiable(nextList));
        patched = true;
        break;
      }
    }
    return patched;
  }

  bool _patchAttachmentLocalPath(
    String attachmentId,
    String state,
    String? localCachePath,
  ) {
    var patched = false;
    for (final entry in _timelines.entries.toList(growable: false)) {
      final list = entry.value;
      for (var i = 0; i < list.length; i++) {
        final msg = list[i];
        final attIdx =
            msg.attachments.indexWhere((a) => a.attachmentId == attachmentId);
        if (attIdx == -1) continue;
        final old = msg.attachments[attIdx];
        final nextAtt = AttachmentSummary(
          attachmentId: old.attachmentId,
          messageId: old.messageId,
          fileName: old.fileName,
          mimeType: old.mimeType,
          url: old.url,
          ciphertextSha256: old.ciphertextSha256,
          bytes: old.bytes,
          state: state,
          localCachePath: localCachePath ?? old.localCachePath,
          durationMs: old.durationMs,
          waveform: old.waveform,
          thumbnailB64: old.thumbnailB64,
        );
        final nextAtts = List<AttachmentSummary>.of(msg.attachments);
        nextAtts[attIdx] = nextAtt;
        final nextList = List<MessageItem>.of(list);
        nextList[i] = msg.copyWith(attachments: List.unmodifiable(nextAtts));
        _touchTimelineCache(entry.key, List.unmodifiable(nextList));
        patched = true;
        break;
      }
    }
    return patched;
  }

  void _upsertCall(CallSessionView view) {
    final idx = _calls.indexWhere((c) => c.callId == view.callId);
    final copy = List<CallSessionView>.of(_calls);
    if (idx == -1) {
      copy.add(view);
    } else {
      copy[idx] = view;
    }
    _calls = List.unmodifiable(copy);
  }

  void _upsertPeer(PeerSummary peer) {
    final idx = _peers.indexWhere((p) => p.peerId == peer.peerId);
    final copy = List<PeerSummary>.of(_peers);
    if (idx == -1) {
      copy.add(peer);
    } else {
      copy[idx] = peer;
    }
    _peers = List.unmodifiable(copy);
  }

  /// Applies an inline `timelineChanged` message delta directly to cached state.
  /// Returns `true` if handled completely without needing a snapshot refetch.
  bool _applyIncomingMessageDelta(AccountSummary acct, MessageItem msg) {
    final convId = msg.conversationId;
    final convIdx =
        _conversations.indexWhere((c) => c.conversationId == convId);
    if (convIdx == -1) {
      // Brand-new conversation not yet in our conversation list -> fall back to
      // coalesced snapshot refresh so we pick up its ConversationSummary.
      return false;
    }
    final timelineLoaded = _timelines.containsKey(convId);
    var isNewMessage = !_seenIncomingMessageIds.contains(msg.messageId);
    if (timelineLoaded) {
      final wasNewInTimeline = _upsertTimelineMessage(convId, msg);
      isNewMessage = isNewMessage && wasNewInTimeline;
    }
    _recordSeenMessageId(msg.messageId);

    final conv = _conversations[convIdx];
    final nextLastActivity = msg.createdAtMs > conv.lastActivityMs
        ? msg.createdAtMs
        : conv.lastActivityMs;
    final isSelf = acct.ownsExternalId(msg.senderExternalId);
    final isSelected = _selectedConversationId == convId ||
        (showMergedChat &&
            _selectedConversationId != null &&
            linkedCounterpartConversation(conv)?.conversationId ==
                _selectedConversationId);
    var nextUnread = conv.unreadCount;
    if (isSelected) {
      nextUnread = 0;
      if (!isSelf && _lastMarkedReadMessageId[convId] != msg.messageId) {
        _lastMarkedReadMessageId[convId] = msg.messageId;
        unawaited(
          gateway
              .markRead(
                accountId: acct.accountId,
                sessionGeneration: acct.sessionGeneration,
                conversationId: convId,
                messageId: msg.messageId,
              )
              .catchError((Object _) {}),
        );
      }
    } else if (isNewMessage && !isSelf && !msg.isRedacted && !msg.edited) {
      nextUnread = conv.unreadCount + 1;
    }

    var convChanged = false;
    if (nextLastActivity != conv.lastActivityMs ||
        nextUnread != conv.unreadCount) {
      _patchConversation(
        convId,
        (c) => c.copyWith(
          lastActivityMs: nextLastActivity,
          unreadCount: nextUnread,
        ),
      );
      convChanged = true;
    }
    _notifyCoalesced(
      ControllerChangeTopics.timeline |
          (convChanged ? ControllerChangeTopics.conversations : 0),
    );
    return true;
  }

  void _markAccountLockedInMemory(AccountSummary acct) {
    final lockedAcct = acct.copyWith(locked: true);
    _accounts = _accounts
        .map(
            (a) => a.accountId == acct.accountId ? a.copyWith(locked: true) : a)
        .toList(growable: false);
    _purgeSensitiveSessionState();
    _activeAccount = lockedAcct;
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
    if (event.type == 'accountLocked' ||
        (event.type == 'accountState' && event.payload['state'] == 'locked')) {
      _markAccountLockedInMemory(acct);
      _notify(ControllerChangeTopics.all);
      return;
    }
    if (acct.locked) {
      return;
    }

    switch (event.type) {
      case 'resyncRequired':
        final keep = _selectedConversationId;
        _timelines.removeWhere((k, _) => k != keep);
        _timelineCursors.removeWhere((k, _) => k != keep);
        _timelineHasMore.removeWhere((k, _) => k != keep);
        _members.removeWhere((k, _) => k != keep);
        _scheduleCoalescedEventRefresh();
        return;

      case 'attachmentProgress':
        final dir = event.payload['direction']?.toString();
        final state = event.payload['state']?.toString();
        final pct = (event.payload['percent'] as num?)?.toInt();
        final aid = event.payload['attachment_id']?.toString();
        final terminal =
            state == 'available' || state == 'failed' || state == 'deleted';
        if (dir == 'upload') {
          _activeUploadPercent =
              (!terminal && pct != null && pct < 100) ? pct : null;
        } else if (aid != null && aid.isNotEmpty) {
          if (!terminal && pct != null && pct < 100) {
            _attachmentProgressPercent[aid] = pct;
          } else {
            _attachmentProgressPercent.remove(aid);
          }
        }
        if (!terminal) {
          _notifyCoalesced(ControllerChangeTopics.transfers);
          return;
        }
        final localPath = event.payload['local_cache_path']?.toString();
        if (aid != null &&
            aid.isNotEmpty &&
            state != null &&
            _patchAttachmentLocalPath(aid, state, localPath)) {
          _notify(
            ControllerChangeTopics.transfers | ControllerChangeTopics.timeline,
          );
          return;
        }
        _notify(ControllerChangeTopics.transfers);
        // Rust already emits a paired `timelineChanged` with the persisted
        // message for completed uploads/downloads; only refresh the selected
        // timeline if this was a standalone terminal download without path.
        if (dir != 'upload' && _selectedConversationId != null) {
          unawaited(
            _loadConversationDetails(acct, _selectedConversationId!)
                .catchError((Object _) {}),
          );
        }
        return;

      case 'syncApplied':
        unawaited(refreshAll());
        return;

      case 'callMediaFrame':
        _receivedMeshCallFramesCount++;
        _lastMeshCallFrame = event.payload;
        _notify(ControllerChangeTopics.calls);
        return;

      case 'callInviteReceived':
      case 'incomingCall':
        _incomingCall = IncomingCallInvitation.fromJson(event.payload);
        final nestedCall = event.payload['call'];
        if (nestedCall is Map<String, dynamic> &&
            nestedCall['call_id'] != null) {
          _upsertCall(CallSessionView.fromJson(nestedCall));
        }
        _notify(ControllerChangeTopics.calls);
        return;

      case 'callDismissed':
        final cid = event.payload['call_id']?.toString();
        if (cid == null || _incomingCall?.callId == cid) {
          _incomingCall = null;
          if (event.payload['reason'] == 'answered_elsewhere') {
            _statusMessage = '来电已在您的其他设备上处理';
          }
          _notify(
            ControllerChangeTopics.calls | ControllerChangeTopics.status,
          );
        }
        return;

      case 'callUpdated':
      case 'callStateChanged':
      case 'callState':
        final nested = event.payload['call'];
        final callMap = nested is Map<String, dynamic> ? nested : event.payload;
        final cid = callMap['call_id']?.toString();
        final state = callMap['state']?.toString();
        final action = event.payload['action']?.toString();
        final sender = (event.payload['sender'] ??
                event.payload['sender_pubkey'] ??
                callMap['sender_pubkey'] ??
                '')
            .toString();
        var topics = ControllerChangeTopics.calls;
        if (action == 'invite' &&
            state == 'ringing' &&
            cid != null &&
            cid.isNotEmpty &&
            (sender.isEmpty || !acct.ownsExternalId(sender))) {
          _incomingCall = IncomingCallInvitation(
            callId: cid,
            conversationId: callMap['conversation_id']?.toString() ?? '',
            callerPubkey: sender,
            video:
                callMap['camera_enabled'] == true || callMap['video'] == true,
            invitationCapability: callMap['invitation_capability']?.toString(),
            sfuUrl: callMap['sfu_url']?.toString(),
          );
        } else if (action == 'answered_elsewhere') {
          if (cid == null || _incomingCall?.callId == cid) {
            _incomingCall = null;
            _statusMessage = '来电已在您的其他设备上处理';
            topics |= ControllerChangeTopics.status;
          }
        } else if (cid != null &&
            _incomingCall?.callId == cid &&
            (state == 'ended' ||
                state == 'connected' ||
                state == 'failed' ||
                state == 'rejected' ||
                state == 'busy')) {
          _incomingCall = null;
        }
        if (cid != null &&
            cid.isNotEmpty &&
            state != null &&
            state.isNotEmpty) {
          _upsertCall(CallSessionView.fromJson(callMap));
          _notify(topics);
          return;
        }
        _notify(topics);
        _scheduleCoalescedEventRefresh();
        return;

      case 'operationChanged':
      case 'deliveryUpdated':
        final mid = event.payload['message_id']?.toString();
        final state = event.payload['state']?.toString();
        if (mid != null &&
            mid.isNotEmpty &&
            state != null &&
            state.isNotEmpty) {
          if (_patchMessageDeliveryState(mid, state)) {
            _notifyCoalesced(ControllerChangeTopics.timeline);
          }
          return;
        }
        _scheduleCoalescedEventRefresh();
        return;

      case 'timelineChanged':
        final msgMap = event.payload['message'];
        if (msgMap is Map<String, dynamic>) {
          final msg = MessageItem.fromJson(msgMap);
          if (_applyIncomingMessageDelta(acct, msg)) {
            return;
          }
          _scheduleCoalescedEventRefresh();
          return;
        }
        final convId = event.payload['conversation_id']?.toString();
        final reason = event.payload['reason']?.toString();
        if (convId != null && convId.isNotEmpty) {
          final deliveryState = event.payload['delivery_state']?.toString();
          final mid = event.payload['message_id']?.toString();
          if (mid != null &&
              mid.isNotEmpty &&
              deliveryState != null &&
              deliveryState.isNotEmpty &&
              _patchMessageDeliveryState(mid, deliveryState)) {
            _notifyCoalesced(ControllerChangeTopics.timeline);
            return;
          }
          if (reason == 'nip28_channel_metadata_updated') {
            final newTitle = event.payload['title']?.toString();
            if (newTitle != null &&
                _conversations.any((c) => c.conversationId == convId)) {
              _patchConversation(convId, (c) => c.copyWith(title: newTitle));
              _notify(ControllerChangeTopics.conversations);
              return;
            }
          }
          final epoch = (event.payload['epoch'] as num?)?.toInt();
          if (epoch != null &&
              reason != 'marmot_left' &&
              reason != 'marmot_removed_from_group' &&
              _conversations.any((c) => c.conversationId == convId)) {
            _patchConversation(convId, (c) => c.copyWith(mlsEpoch: epoch));
            _notify(ControllerChangeTopics.conversations);
            if (_selectedConversationId == convId) {
              unawaited(
                gateway
                    .listMembers(
                  accountId: acct.accountId,
                  sessionGeneration: acct.sessionGeneration,
                  conversationId: convId,
                )
                    .then((members) {
                  if (_isCurrentSession(acct)) {
                    _members[convId] = List.unmodifiable(members);
                    _notify(ControllerChangeTopics.timeline);
                  }
                }).catchError((Object _) {}),
              );
            }
            return;
          }
        }
        _scheduleCoalescedEventRefresh();
        return;

      case 'peerChanged':
      case 'peersChanged':
      case 'peerDiscovered':
      case 'identityChanged':
        var topics = ControllerChangeTopics.meshPeers;
        if (event.type == 'identityChanged') {
          _statusMessage = '安全告警：检测到近场节点身份密钥变更，已自动隔离，请重新扫码核验！';
          topics |= ControllerChangeTopics.status;
        }
        final peerMap = event.payload['peer'];
        if (peerMap is Map<String, dynamic> && peerMap['peer_id'] != null) {
          _upsertPeer(PeerSummary.fromJson(peerMap));
          _notifyCoalesced(topics);
          return;
        }
        if (event.payload['handshake'] == 'progress') {
          if (topics != ControllerChangeTopics.meshPeers) {
            _notify(topics);
          }
          return;
        }
        _scheduleCoalescedEventRefresh();
        return;

      default:
        _scheduleCoalescedEventRefresh();
        return;
    }
  }

  void _scheduleCoalescedEventRefresh() {
    if (_eventRefreshRunning) {
      _eventRefreshPending = true;
      return;
    }
    _eventRefreshRunning = true;
    unawaited(() async {
      AccountSummary? current;
      try {
        do {
          _eventRefreshPending = false;
          current = _activeAccount;
          if (current == null || _disposed || current.locked) break;
          await _refreshSnapshotFor(current);
          final selected = _selectedConversationId;
          if (selected != null && _isCurrentSession(current)) {
            await _loadConversationDetails(current, selected);
          }
          _notify(ControllerChangeTopics.all);
        } while (_eventRefreshPending && !_disposed);
      } on MessagingException catch (error) {
        if (error.failure == MessagingFailure.accountLocked &&
            current != null &&
            _isCurrentSession(current)) {
          _markAccountLockedInMemory(current);
          _notify(ControllerChangeTopics.all);
        }
      } catch (_) {
        // Ignore transient races if session closed concurrently.
      } finally {
        _eventRefreshRunning = false;
      }
    }());
  }

  Future<void> _runScoped(
    String opKey,
    Future<void> Function() action, {
    void Function()? onError,
    int topics = ControllerChangeTopics.status,
  }) async {
    if (_disposed) return;
    _activeOperations.add(opKey);
    _errorMessage = null;
    _notify(ControllerChangeTopics.status);
    try {
      await action();
    } on MessagingException catch (error) {
      onError?.call();
      if (error.failure == MessagingFailure.uploadCancelled) {
        _statusMessage = '上传已停止，重新选择同一文件可续传';
        return;
      }
      if (error.failure == MessagingFailure.accountLocked &&
          _activeAccount != null) {
        _markAccountLockedInMemory(_activeAccount!);
      }
      _errorMessage = error.toString();
    } catch (error) {
      onError?.call();
      _errorMessage = error.toString();
    } finally {
      _activeOperations.remove(opKey);
      _notify(topics | ControllerChangeTopics.status);
    }
  }

  Future<void> _runGuarded(Future<void> Function() action) async {
    if (_disposed) return;
    _busyDepth++;
    if (_busyDepth == 1) {
      _errorMessage = null;
    }
    _notify(ControllerChangeTopics.status);
    try {
      await action();
    } on MessagingException catch (error) {
      if (error.failure == MessagingFailure.accountLocked &&
          _activeAccount != null) {
        _markAccountLockedInMemory(_activeAccount!);
      }
      _errorMessage = error.toString();
    } catch (error) {
      _errorMessage = error.toString();
    } finally {
      if (_busyDepth > 0) _busyDepth--;
      _notify(ControllerChangeTopics.all);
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
  final _pins = <String, String>{};
  final _profiles = <String, ProfileMetadata>{};
  final _nip65 = <String, List<RelayPolicyEntry>>{};
  final _localDevices = <String, List<PairedDeviceSummary>>{};
  final _serviceDevices = <String, List<PairedDeviceSummary>>{};
  final _identityBindings = <String, List<IdentityBindingSummary>>{};
  final _pushTokens = <String, Map<String, String>>{};
  SyncedPreferences _syncedPrefs =
      const SyncedPreferences(revision: 1, preferences: {});
  MeshStatus _meshStatus = const MeshStatus();
  final _calls = <String, CallSessionView>{};
  final List<List<String>> wakePushLog = <List<String>>[];
  bool simulateOfflineQueue = false;
  int _seq = 1;
  int _msgSeq = 0;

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
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
    if (acct.locked) {
      throw const MessagingException(MessagingFailure.accountLocked);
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
    if (acct == null) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
    return acct;
  }

  @override
  Future<void> logoutAccount(String accountId,
      {bool eraseLocalData = false}) async {
    final acct = _accounts[accountId];
    if (acct == null) return;
    if (eraseLocalData) {
      final ownedConvIds = (_conversations.remove(accountId) ?? const [])
          .map((c) => c.conversationId)
          .toSet();
      for (final cid in ownedConvIds) {
        _messages.remove(cid);
        _members.remove(cid);
        _calls.removeWhere((_, call) => call.conversationId == cid);
      }
      _accounts.remove(accountId);
      _endpoints.remove(accountId);
      _peers.remove(accountId);
      _pins.remove(accountId);
      _localDevices.remove(accountId);
      _serviceDevices.remove(accountId);
      _identityBindings.remove(accountId);
      _settings.removeWhere((k, _) => k.startsWith('$accountId:'));
      _pushTokens.removeWhere((k, _) => k.startsWith('$accountId:'));
    } else {
      _accounts[accountId] =
          acct.copyWith(sessionGeneration: acct.sessionGeneration + 1);
    }
  }

  @override
  Future<BackupExportBundle> exportBackup({
    required String accountId,
    required int sessionGeneration,
    required String passphrase,
    String? currentPin,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final configuredPin = _pins[accountId];
    if (configuredPin != null && currentPin != configuredPin) {
      throw const MessagingException(
        MessagingFailure.cryptoFailure,
        'Invalid PIN for backup export',
      );
    }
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
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'invalid_backup',
      );
    }
    final Map<String, dynamic> decoded;
    try {
      final raw = utf8.decode(base64Decode(encryptedBundle.substring(9)));
      decoded = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      throw const MessagingException(
        MessagingFailure.cryptoFailure,
        'invalid_backup_ciphertext',
      );
    }
    final acct = AccountSummary.fromJson(decoded);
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
      conversations: List.unmodifiable(
        (_conversations[accountId] ?? const [])
            .where((c) => !c.archived)
            .toList(growable: false),
      ),
      peers: List.unmodifiable(_peers[accountId] ?? const []),
      mesh: _meshStatus,
      calls: _calls.values
          .where((call) => (_conversations[accountId] ?? const [])
              .any((c) => c.conversationId == call.conversationId))
          .toList(growable: false),
      sequence: _seq,
      relayHealth: simulateOfflineQueue
          ? const RelayHealth(connected: 0, total: 1, status: 'offline')
          : const RelayHealth(connected: 1, total: 1, status: 'connected'),
    );
  }

  @override
  Future<List<ConversationSummary>> listConversations({
    required String accountId,
    required int sessionGeneration,
    bool includeArchived = false,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final all = _conversations[accountId] ?? const [];
    if (includeArchived) return List.unmodifiable(all);
    return List.unmodifiable(all.where((c) => !c.archived));
  }

  @override
  Future<ConversationSummary> setConversationArchived({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool archived,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _conversations[accountId] ?? [];
    final idx = list.indexWhere((c) => c.conversationId == conversationId);
    if (idx == -1) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'conversation_not_found',
      );
    }
    final updated = list[idx].copyWith(archived: archived);
    list[idx] = updated;
    return updated;
  }

  @override
  Future<void> deleteConversation({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _conversations[accountId]
        ?.removeWhere((c) => c.conversationId == conversationId);
    _messages.remove(conversationId);
    _members.remove(conversationId);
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
    // Mark user-initiated direct chat counterparties as accepted (`pinned`) when no peer
    // row exists yet so fail-closed Message Request checks only sandbox unsolicited strangers.
    if (kind == 'direct' && invitees.isNotEmpty) {
      final peerId = invitees.first;
      final peerList = _peers.putIfAbsent(accountId, () => []);
      final idx = peerList.indexWhere(
        (p) => p.plane == plane && p.externalId == peerId,
      );
      if (idx == -1) {
        peerList.add(
          PeerSummary(
            peerId: 'peer-$peerId',
            plane: plane,
            externalId: peerId,
            name: title.isEmpty ? null : title,
            trust: 'pinned',
          ),
        );
      } else if (peerList[idx].trust == 'unknown') {
        final cur = peerList[idx];
        peerList[idx] = PeerSummary(
          peerId: cur.peerId,
          plane: cur.plane,
          externalId: cur.externalId,
          fingerprint: cur.fingerprint,
          name: cur.name,
          trust: 'pinned',
          lastSeenMs: cur.lastSeenMs,
        );
      }
    }
    _members[conv.conversationId] = [
      ParticipantSummary(
        peerId: 'self',
        externalId: acct.primaryExternalId,
        membership: 'active',
        role: 'owner',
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
    String peer = '',
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final list = _conversations[accountId] ?? [];
    final idx = list.indexWhere((c) => c.conversationId == conversationId);
    if (action == 'leave') {
      if (idx != -1) {
        list[idx] = list[idx].copyWith(archived: true);
      }
      _members[conversationId]
          ?.removeWhere((m) => m.externalId == acct.primaryExternalId);
      return const OperationReceipt(
        operationId: 'op-mls-leave',
        clientId: 'cid-mls-leave',
        state: 'accepted',
      );
    }
    if (idx == -1) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'conversation_not_found',
      );
    }
    final old = list[idx];
    final updated = old.copyWith(
      lastActivityMs: DateTime.now().millisecondsSinceEpoch,
      mlsEpoch: (old.mlsEpoch ?? 1) + 1,
    );
    list[idx] = updated;
    final members = (_members[conversationId] ?? const []).toList();
    bool isPrivileged(String role) =>
        role == 'owner' || role == 'moderator' || role == 'admin';
    if (action == 'remove' || action == 'promote' || action == 'demote') {
      final hasExplicitAdmin = members.any((m) => isPrivileged(m.role));
      if (hasExplicitAdmin &&
          !members.any((m) =>
              acct.ownsExternalId(m.externalId) && isPrivileged(m.role))) {
        throw const MessagingException(
          MessagingFailure.permissionRequired,
          'admin_role_required',
        );
      }
    }
    if (action == 'add' && peer.isNotEmpty) {
      members.add(ParticipantSummary(
        peerId: 'peer-$peer',
        externalId: peer,
        membership: 'join',
        role: 'member',
        trust: 'unverified',
      ));
    } else if (action == 'remove') {
      members.removeWhere((m) => m.externalId == peer);
    } else if (action == 'promote' || action == 'demote') {
      final idxMember = members.indexWhere((m) => m.externalId == peer);
      if (idxMember != -1) {
        final cur = members[idxMember];
        if (action == 'demote' && cur.role == 'owner') {
          throw const MessagingException(
            MessagingFailure.permissionRequired,
            'cannot_demote_owner',
          );
        }
        members[idxMember] = ParticipantSummary(
          peerId: cur.peerId,
          externalId: cur.externalId,
          membership: cur.membership,
          role: action == 'promote' ? 'moderator' : 'member',
          trust: cur.trust,
        );
      }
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
    final now = DateTime.now().millisecondsSinceEpoch;
    final all = (_messages[conversationId] ?? const [])
        .where((m) => m.expiresAtMs == null || m.expiresAtMs! > now)
        .toList();
    all.sort((a, b) {
      final cmp = b.createdAtMs.compareTo(a.createdAtMs);
      return cmp != 0 ? cmp : b.messageId.compareTo(a.messageId);
    });
    var startIdx = 0;
    if (cursor != null && cursor.isNotEmpty) {
      final found = all.indexWhere((m) => m.messageId == cursor);
      if (found != -1) startIdx = found + 1;
    }
    final slice = all.skip(startIdx).take(limit).toList(growable: false);
    final hasMore = startIdx + slice.length < all.length;
    return TimelinePage(
      items: List.unmodifiable(slice),
      hasMore: hasMore,
      nextCursor: hasMore && slice.isNotEmpty ? slice.last.messageId : null,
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
    final list = _messages.putIfAbsent(conversationId, () => []);
    for (final existing in list) {
      if (existing.clientId == clientId && clientId.isNotEmpty) {
        if (existing.decryptedBody == text && existing.replyToId == replyTo) {
          return OperationReceipt(
            operationId: 'op-${existing.messageId}',
            clientId: clientId,
            state: existing.deliveryState,
            messageId: existing.messageId,
          );
        }
        throw const MessagingException(MessagingFailure.idempotencyConflict);
      }
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final conv = (_conversations[accountId] ?? const [])
        .where((c) => c.conversationId == conversationId)
        .firstOrNull;
    if (conv != null && conv.kind == 'direct') {
      final peer = (_peers[accountId] ?? const [])
          .where((p) => p.externalId == conv.externalId)
          .firstOrNull;
      if (peer != null) {
        if (peer.trust == 'blocked') {
          throw const MessagingException(MessagingFailure.invalidRecipient);
        }
        if (peer.trust == 'quarantined' || peer.trust == 'changed') {
          throw const MessagingException(MessagingFailure.identityChanged);
        }
      }
    }
    final state = simulateOfflineQueue ? 'queued' : 'accepted';
    final msgNum = ++_msgSeq;
    final msg = MessageItem(
      messageId: 'msg-$msgNum',
      conversationId: conversationId,
      plane: conv?.plane ?? 'nostr',
      providerEventId: 'evt-$msgNum',
      clientId: clientId,
      senderExternalId: acct.primaryExternalId,
      kind: 'text',
      createdAtMs: now,
      expiresAtMs: expiresInMs != null ? now + expiresInMs : null,
      contentState: 'decrypted',
      deliveryState: state,
      decryptedBody: text,
      replyToId: replyTo,
    );
    list.add(msg);
    _emit(acct, 'timelineChanged', {
      'conversation_id': conversationId,
      'message': msg.toJson(),
    });
    return OperationReceipt(
      operationId: 'op-${msg.messageId}',
      clientId: clientId,
      state: state,
      messageId: msg.messageId,
    );
  }

  void simulatePeerReadReceipt({
    required String accountId,
    required String conversationId,
    required String messageId,
  }) {
    final acct = _accounts[accountId];
    if (acct == null) return;
    final list = _messages[conversationId];
    if (list == null) return;
    final idx = list.indexWhere((m) => m.messageId == messageId);
    if (idx == -1) return;
    final old = list[idx];
    final updated = old.copyWith(deliveryState: 'read');
    list[idx] = updated;
    _emit(acct, 'deliveryUpdated', {
      'message_id': messageId,
      'state': 'read',
    });
    _emit(acct, 'timelineChanged', {
      'conversation_id': conversationId,
      'message_id': messageId,
      'delivery_state': 'read',
      'message': updated.toJson(),
    });
  }

  Future<MessageItem?> simulateIncomingMessage({
    required String accountId,
    required String conversationId,
    required String senderExternalId,
    required String text,
  }) async {
    final acct = _accounts[accountId];
    if (acct == null) return null;
    final list = _messages.putIfAbsent(conversationId, () => <MessageItem>[]);
    final conv = (_conversations[accountId] ?? const [])
        .where((c) => c.conversationId == conversationId)
        .firstOrNull;
    final now = DateTime.now().millisecondsSinceEpoch;
    final msgNum = ++_msgSeq;
    final msg = MessageItem(
      messageId: 'msg-$msgNum',
      conversationId: conversationId,
      plane: conv?.plane ?? 'nostr',
      providerEventId: 'evt-peer-$msgNum',
      clientId: 'cid-peer-${list.length + 1}',
      senderExternalId: senderExternalId,
      kind: 'text',
      createdAtMs: now,
      contentState: 'decrypted',
      deliveryState: 'delivered',
      decryptedBody: text,
    );
    list.add(msg);
    final convs = _conversations[accountId];
    if (convs != null) {
      final idx = convs.indexWhere((c) => c.conversationId == conversationId);
      if (idx != -1) {
        convs[idx] = convs[idx].copyWith(
          unreadCount: convs[idx].unreadCount + 1,
          lastActivityMs: now,
        );
      }
    }
    _emit(acct, 'timelineChanged', {
      'conversation_id': conversationId,
      'message_id': msg.messageId,
      'message': msg.toJson(),
    });
    return msg;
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
    final list = _conversations[accountId];
    if (list != null) {
      final idx = list.indexWhere((c) => c.conversationId == conversationId);
      if (idx != -1 && list[idx].unreadCount > 0) {
        list[idx] = list[idx].copyWith(unreadCount: 0);
      }
    }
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
    final now = DateTime.now().millisecondsSinceEpoch;
    final ownedConvIds = (_conversations[accountId] ?? const [])
        .map((c) => c.conversationId)
        .toSet();
    return ownedConvIds
        .expand((cid) => _messages[cid] ?? const <MessageItem>[])
        .where((m) =>
            !m.isRedacted &&
            (m.expiresAtMs == null || m.expiresAtMs! > now) &&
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
    int? expiresInMs,
    String? thumbnailB64,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final now = DateTime.now().millisecondsSinceEpoch;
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
      createdAtMs: now,
      expiresAtMs: expiresInMs != null ? now + expiresInMs : null,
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
    throw const MessagingException(
      MessagingFailure.invalidRequest,
      'attachment_not_found',
    );
  }

  @override
  Future<Uint8List?> readAttachmentBytes({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return null;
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
    final nostrPub =
        (decoded['nostr_public_key'] ?? decoded['nostr_pubkey']) as String?;
    if (consentNostrBinding && nostrPub != null && nostrPub.isNotEmpty) {
      final bindings = _identityBindings.putIfAbsent(accountId, () => []);
      final bindingId = 'bind-$nostrPub-$fp';
      bindings.removeWhere((b) => b.bindingId == bindingId);
      bindings.add(IdentityBindingSummary(
        bindingId: bindingId,
        nostrPubkey: nostrPub,
        meshFingerprint: fp,
        verifiedBy: 'qr',
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    return peer;
  }

  @override
  Future<void> ingestGattFrame({
    required String accountId,
    required String sourceTag,
    required String frameBase64,
  }) async {}

  final Set<String> _seenLoraIds = <String>{};

  @override
  Future<List<String>> drainGattFrames() async => const [];

  @override
  Future<LoraEncodedFrame> encodeLoraFrame({
    required String accountId,
    required int sessionGeneration,
    required String text,
    int hopTtl = 3,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final clean = text.trim();
    if (clean.isEmpty) {
      throw const MessagingException(MessagingFailure.emptyMessage);
    }
    final body = utf8.encode(clean);
    if (20 + body.length > 220) {
      throw const MessagingException(
        MessagingFailure.payloadTooLarge,
        'LoRa frame exceeds 220-byte MTU',
      );
    }
    final pktId = List<int>.generate(
      8,
      (i) => (DateTime.now().microsecondsSinceEpoch + i * 31) & 0xff,
    );
    final fpHex = acct.meshFingerprint.padRight(16, '0').substring(0, 16);
    final fpBytes = <int>[
      for (var i = 0; i < 16; i += 2)
        int.tryParse(fpHex.substring(i, i + 2), radix: 16) ?? 0,
    ];
    final frame = <int>[
      0x52, // 'R'
      0x4C, // 'L'
      1, // version
      hopTtl.clamp(1, 7),
      ...pktId,
      ...fpBytes,
      ...body,
    ];
    return LoraEncodedFrame(
      frameBase64: base64Encode(frame),
      bytes: frame.length,
      maxBytes: 220,
    );
  }

  @override
  Future<MessageItem?> ingestLoraFrame({
    required String accountId,
    required int sessionGeneration,
    required String frameBase64,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final raw = base64Decode(frameBase64.trim());
    if (raw.length <= 20) {
      throw const MessagingException(MessagingFailure.invalidRequest);
    }
    if (raw.length > 220) {
      throw const MessagingException(MessagingFailure.payloadTooLarge);
    }
    if (raw[0] != 0x52 || raw[1] != 0x4C || raw[2] != 1) {
      throw const MessagingException(MessagingFailure.invalidRequest);
    }
    final pktId = raw
        .sublist(4, 12)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    if (!_seenLoraIds.add('$accountId:$pktId')) return null;
    final senderShort = raw
        .sublist(12, 20)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final senderFp = senderShort.padRight(64, '0');
    final text = utf8.decode(raw.sublist(20));
    final convs =
        _conversations.putIfAbsent(accountId, () => <ConversationSummary>[]);
    var conv = convs
        .where((c) => c.plane == 'relaymesh' && c.kind == 'channel')
        .firstOrNull;
    conv ??= await createConversation(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
      plane: 'relaymesh',
      cryptoSuite: 'public',
      kind: 'channel',
      title: '附近大家聊',
    );
    final list =
        _messages.putIfAbsent(conv.conversationId, () => <MessageItem>[]);
    final msg = MessageItem(
      messageId: 'lora-${list.length + 1}',
      conversationId: conv.conversationId,
      plane: 'relaymesh',
      providerEventId: pktId,
      clientId: pktId,
      senderExternalId: senderFp,
      kind: 'text',
      createdAtMs: DateTime.now().millisecondsSinceEpoch,
      contentState: 'decrypted',
      deliveryState: 'delivered',
      decryptedBody: text,
    );
    list.add(msg);
    _emit(acct, 'timelineChanged', {
      'conversation_id': conv.conversationId,
      'message': msg.toJson(),
    });
    return msg;
  }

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
    if (!const {
      'unknown',
      'pinned',
      'verified',
      'changed',
      'blocked',
      'quarantined',
    }.contains(trust)) {
      throw const MessagingException(MessagingFailure.invalidRequest);
    }
    final list = _peers[accountId] ?? [];
    final idx = list.indexWhere((p) => p.peerId == peerId);
    if (idx == -1) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'peer_not_found',
      );
    }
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
    final acct = _requireAccount(accountId, sessionGeneration);
    final members = (_members[conversationId] ?? const [])
        .map((m) => m.externalId)
        .toList();
    if (!members.contains(acct.primaryExternalId)) {
      members.insert(0, acct.primaryExternalId);
    }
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
      participants: List.unmodifiable(members),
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

  CallSessionView _requireCall(String callId) {
    final call = _calls[callId];
    if (call == null) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'call_not_found',
      );
    }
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
    final old = _requireCall(callId);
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
    final old = _requireCall(callId);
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
      participants: old.participants,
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
    final old = _requireCall(callId);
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
      participants: old.participants,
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
    final old = _requireCall(callId);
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
      participants: old.participants,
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
  Future<String> decryptCallFrame({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String ciphertextBase64,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final raw = utf8.decode(base64Decode(ciphertextBase64));
    return raw.startsWith('enc:') ? raw.substring(4) : raw;
  }

  @override
  Future<AccountSummary> connectNip46Account({
    required String bunkerUri,
    String? displayName,
    EndpointConfig endpoints = const EndpointConfig(),
  }) async {
    if (!bunkerUri.startsWith('bunker://')) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'invalid_bunker_uri',
      );
    }
    final idx = _seq++;
    final id = 'acct-nip46-$idx';
    final pubkey = bunkerUri
        .substring('bunker://'.length)
        .split('?')
        .first
        .padRight(64, 'a')
        .substring(0, 64);
    final hexByte = idx.toRadixString(16).padLeft(2, '0');
    final acct = AccountSummary(
      accountId: id,
      kind: 'nostr',
      sessionGeneration: 1,
      meshFingerprint: hexByte * 32,
      nostrPublicKey: pubkey,
      npub: 'npub1nip46$idx',
      displayName: displayName ?? 'NIP-46 Bunker #$idx',
      signerMode: 'nip46',
    );
    _accounts[id] = acct;
    _endpoints[id] = endpoints;
    _conversations[id] = <ConversationSummary>[];
    _peers[id] = <PeerSummary>[];
    return acct;
  }

  @override
  Future<AccountSummary> setAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String pin,
    String? currentPin,
  }) async {
    final old = _requireAccount(accountId, sessionGeneration);
    final existingPin = _pins[accountId];
    if (existingPin != null && existingPin != currentPin) {
      throw const MessagingException(
        MessagingFailure.cryptoFailure,
        'Engine error: invalid_pin',
      );
    }
    _pins[accountId] = pin;
    final updated = old.copyWith(locked: false, hasPin: true);
    _accounts[accountId] = updated;
    return updated;
  }

  @override
  Future<AccountSummary> clearAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String currentPin,
  }) async {
    final old = _requireAccount(accountId, sessionGeneration);
    if (_pins[accountId] != currentPin) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'Engine error: invalid_pin',
      );
    }
    _pins.remove(accountId);
    final updated = old.copyWith(locked: false, hasPin: false);
    _accounts[accountId] = updated;
    return updated;
  }

  @override
  Future<bool> verifyAccountPin({
    required String accountId,
    required int sessionGeneration,
    required String pin,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final configured = _pins[accountId];
    if (configured != null && configured != pin) {
      throw const MessagingException(
        MessagingFailure.cryptoFailure,
        'Engine error: invalid_pin',
      );
    }
    return true;
  }

  @override
  Future<AccountSummary> lockAccount(String accountId) async {
    final old = _accounts[accountId];
    if (old == null) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
    final updated = old.copyWith(
      locked: true,
      hasPin: _pins.containsKey(accountId) || old.hasPin,
    );
    _accounts[accountId] = updated;
    return updated;
  }

  @override
  Future<AccountSummary> unlockAccount({
    required String accountId,
    required String pin,
  }) async {
    final old = _accounts[accountId];
    if (old == null) {
      throw const MessagingException(MessagingFailure.sessionChanged);
    }
    final expected = _pins[accountId];
    if (expected != null && expected != pin) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'Engine error: invalid_pin',
      );
    }
    final updated = old.copyWith(
      sessionGeneration: old.sessionGeneration + 1,
      locked: false,
      hasPin: _pins.containsKey(accountId) || old.hasPin,
    );
    _accounts[accountId] = updated;
    return updated;
  }

  @override
  Future<Map<String, dynamic>> publishProfile({
    required String accountId,
    required int sessionGeneration,
    required ProfileMetadata profile,
  }) async {
    final old = _requireAccount(accountId, sessionGeneration);
    if (old.nostrPublicKey != null) {
      _profiles[old.nostrPublicKey!] = profile;
    }
    final updated = old.copyWith(
      displayName: profile.displayName ?? profile.name ?? old.displayName,
      nip05: profile.nip05 ?? old.nip05,
    );
    _accounts[accountId] = updated;
    return {'event_id': 'evt-kind0-${_seq++}', 'accepted': 1};
  }

  @override
  Future<ProfileMetadata> fetchProfile({
    required String accountId,
    required int sessionGeneration,
    required String pubkey,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _profiles[pubkey] ??
        ProfileMetadata(
          name: 'nostr-${pubkey.substring(0, 6)}',
          displayName: 'Nostr User ${pubkey.substring(0, 6)}',
          about: 'Sovereign RelayChat peer',
        );
  }

  @override
  Future<Map<String, dynamic>> publishContacts({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final count = (_peers[accountId] ?? const []).length;
    return {'event_id': 'evt-kind3-${_seq++}', 'contacts': count};
  }

  @override
  Future<List<PeerSummary>> syncContacts({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return List.unmodifiable(_peers[accountId] ?? const []);
  }

  @override
  Future<Nip05Verification> resolveNip05(String identifier) async {
    if (!identifier.contains('@')) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'invalid_nip05_identifier',
      );
    }
    return Nip05Verification(
      identifier: identifier,
      pubkeyHex: 'a1b2c3d4' * 8,
      relays: const ['wss://relay.damus.io'],
      verified: true,
    );
  }

  @override
  Future<Map<String, dynamic>> publishNip65Relays({
    required String accountId,
    required int sessionGeneration,
    required List<RelayPolicyEntry> relays,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    if (acct.nostrPublicKey != null) {
      _nip65[acct.nostrPublicKey!] = List.unmodifiable(relays);
    }
    return {'event_id': 'evt-kind10002-${_seq++}', 'count': relays.length};
  }

  @override
  Future<List<RelayPolicyEntry>> fetchNip65Relays({
    required String accountId,
    required int sessionGeneration,
    required String pubkey,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _nip65[pubkey] ??
        const [
          RelayPolicyEntry(
              url: 'wss://relay.damus.io', read: true, write: true),
        ];
  }

  @override
  Future<List<PairedDeviceSummary>> listLocalDevices({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _localDevices.putIfAbsent(
      accountId,
      () => [
        PairedDeviceSummary(
          deviceId: 'dev-primary-$accountId',
          label: 'Primary Workstation',
          platform: 'linux',
          publicKey: 'ab' * 16,
          verified: true,
          current: true,
        ),
      ],
    );
  }

  @override
  Future<PairedDeviceSummary> revokeLocalDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = await listLocalDevices(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
    );
    final idx = list.indexWhere((d) => d.deviceId == deviceId);
    if (idx == -1) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'device_not_found',
      );
    }
    final old = list[idx];
    final revoked = PairedDeviceSummary(
      deviceId: old.deviceId,
      label: old.label,
      platform: old.platform,
      publicKey: old.publicKey,
      verified: old.verified,
      revoked: true,
      current: old.current,
      revision: old.revision + 1,
    );
    _localDevices[accountId]![idx] = revoked;
    return revoked;
  }

  final Map<String, String> _pairingPassphrases = {};

  @override
  Future<({String pairingToken, String pairingCode})> exportDevicePairing({
    required String accountId,
    required int sessionGeneration,
    bool includeAccountKeys = true,
    String? currentPin,
    String? passphrase,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    if (includeAccountKeys &&
        _pins.containsKey(accountId) &&
        _pins[accountId] != currentPin) {
      throw const MessagingException(
        MessagingFailure.cryptoFailure,
        'Engine error: invalid_pin',
      );
    }
    final code = (passphrase != null && passphrase.trim().length >= 8)
        ? passphrase.trim()
        : 'PAIR-${(_seq + 1000).toString().padLeft(4, '0')}-9A7C-2F4E';
    final token = 'relaychat-pair-v2:${base64Encode(utf8.encode(jsonEncode({
          'version': 'relaychat.device.pair.v2',
          'account_id': acct.accountId,
          'nostr_public_key': acct.nostrPublicKey,
          'mesh_fingerprint': acct.meshFingerprint,
          'include_keys': includeAccountKeys,
          'seq': _seq++,
        })))}';
    _pairingPassphrases[token] = code;
    return (pairingToken: token, pairingCode: code);
  }

  @override
  Future<Map<String, dynamic>> acceptDevicePairing({
    String? accountId,
    required String pairingToken,
    String? passphrase,
  }) async {
    final trimmed = pairingToken.trim();
    final Map<String, dynamic> decoded;
    if (trimmed.startsWith('relaychat-pair-v2:')) {
      final expected = _pairingPassphrases[trimmed];
      if (expected != null &&
          passphrase != null &&
          passphrase.trim().isNotEmpty &&
          passphrase.trim() != expected) {
        throw const MessagingException(
          MessagingFailure.cryptoFailure,
          'Engine error: crypto_failure',
        );
      }
      final payloadJson = utf8.decode(
        base64Decode(trimmed.substring('relaychat-pair-v2:'.length)),
      );
      decoded = jsonDecode(payloadJson) as Map<String, dynamic>;
    } else {
      decoded = jsonDecode(trimmed) as Map<String, dynamic>;
    }
    final targetId =
        accountId ?? decoded['account_id']?.toString() ?? _accounts.keys.first;
    final devices = _localDevices.putIfAbsent(
      targetId,
      () => [
        PairedDeviceSummary(
          deviceId: 'dev-primary-$targetId',
          label: 'Primary Workstation',
          platform: 'linux',
          publicKey: 'ab' * 16,
          verified: true,
          current: true,
        ),
      ],
    );
    devices.add(PairedDeviceSummary(
      deviceId: 'dev-paired-${_seq++}',
      label: 'Paired Mobile Leaf',
      platform: 'mobile-mls',
      publicKey: 'cd' * 16,
      verified: true,
    ));
    return {'account_id': targetId, 'paired': true};
  }

  @override
  Future<bool> cancelUpload({
    required String accountId,
    required int sessionGeneration,
    required String clientId,
  }) async =>
      false;

  @override
  Future<bool> evictAttachmentCache({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    // In-memory attachments refer to the original file, never a disposable copy.
    return false;
  }

  @override
  Future<Map<String, dynamic>> deleteAttachment({
    required String accountId,
    required int sessionGeneration,
    required String attachmentId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    for (final entry in _messages.entries) {
      final list = entry.value;
      for (var i = 0; i < list.length; i++) {
        final msg = list[i];
        if (msg.attachments.any((a) => a.attachmentId == attachmentId)) {
          list[i] = MessageItem(
            messageId: msg.messageId,
            conversationId: msg.conversationId,
            plane: msg.plane,
            senderExternalId: msg.senderExternalId,
            kind: msg.kind,
            createdAtMs: msg.createdAtMs,
            contentState: msg.contentState,
            deliveryState: msg.deliveryState,
            decryptedBody: '🗑️ 远端密文附件已销毁',
            attachments: const [],
          );
        }
      }
    }
    return {'deleted': true, 'attachment_id': attachmentId};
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
    final acct = _requireAccount(accountId, sessionGeneration);
    final now = DateTime.now().millisecondsSinceEpoch;
    final list = _messages.putIfAbsent(conversationId, () => []);
    final msgId = 'msg-vn-${list.length + 1}';
    final att = AttachmentSummary(
      attachmentId: 'att-vn-${list.length + 1}',
      messageId: msgId,
      fileName: 'voice_${list.length + 1}.wav',
      mimeType: 'audio/wav',
      url: conversationId.contains('mesh')
          ? 'relaymesh://inline/att-vn-${list.length + 1}'
          : 'https://blossom.local/att-vn-${list.length + 1}',
      ciphertextSha256: 'ab' * 32,
      bytes: (sampleRateHz * 2 * durationMs) ~/ 1000,
      state: 'decrypted',
      localCachePath: pcmPath ?? '/tmp/voice_${list.length + 1}.wav',
      durationMs: durationMs,
      waveform: const [18, 44, 76, 92, 61, 35, 80, 95, 52, 29, 67, 40],
    );
    list.add(MessageItem(
      messageId: msgId,
      conversationId: conversationId,
      plane: conversationId.contains('mesh') ? 'relaymesh' : 'nostr',
      senderExternalId: acct.primaryExternalId,
      kind: 'voice_note',
      createdAtMs: now,
      expiresAtMs: expiresInMs != null ? now + expiresInMs : null,
      contentState: 'decrypted',
      deliveryState: 'accepted',
      decryptedBody: '🎙️ 语音消息 (${(durationMs / 1000).toStringAsFixed(1)}s)',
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
  Future<MeshStatus> setMeshCourierPolicy({
    required String accountId,
    required int sessionGeneration,
    required bool optIn,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _meshStatus = MeshStatus(
      enabled: _meshStatus.enabled,
      mode: _meshStatus.mode,
      bluetoothState: _meshStatus.bluetoothState,
      nearbyPeerCount: _meshStatus.nearbyPeerCount,
      courierQueueLen: _meshStatus.courierQueueLen,
      courierEnabled: optIn,
      localUdpAddr: _meshStatus.localUdpAddr,
    );
    return _meshStatus;
  }

  @override
  Future<CallSessionView> rejectCall({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    bool busy = false,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final ended = CallSessionView(
      callId: callId,
      conversationId: _calls[callId]?.conversationId ?? 'conv-dm-1',
      state: 'ended',
      mediaE2ee: true,
      muted: true,
      cameraEnabled: false,
      revision: 2,
      keyEpoch: 1,
      keyFingerprint: 'rejected-call',
    );
    _calls[callId] = ended;
    return ended;
  }

  @override
  Future<CallSessionView> updateCallMembership({
    required String accountId,
    required int sessionGeneration,
    required String callId,
    List<String> addParticipants = const [],
    List<String> removeParticipants = const [],
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final old = _requireCall(callId);
    final updatedMembers = <String>[
      for (final p in old.participants)
        if (!removeParticipants.contains(p)) p,
      for (final p in addParticipants)
        if (!old.participants.contains(p)) p,
    ];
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
      participants: List.unmodifiable(updatedMembers),
      invitationCapability: old.invitationCapability,
      sfuUrl: old.sfuUrl,
    );
    _calls[callId] = next;
    return next;
  }

  @override
  Future<Map<String, dynamic>> refreshDeviceSession({
    required String accountId,
    required int sessionGeneration,
    String? refreshToken,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return {'session_token': 'refreshed-${_seq++}'};
  }

  @override
  Future<Map<String, dynamic>> revokeCurrentDeviceSession({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return {'revoked': true};
  }

  @override
  Future<List<PairedDeviceSummary>> listServiceDevices({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _serviceDevices.putIfAbsent(
      accountId,
      () => [
        const PairedDeviceSummary(
          deviceId: 'srv-dev-1',
          label: 'Linux Desktop',
          platform: 'linux',
          verified: true,
          current: true,
          revision: 1,
        ),
      ],
    );
  }

  @override
  Future<Map<String, dynamic>> renameServiceDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
    required String label,
    required int expectedRevision,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _serviceDevices[accountId] ?? [];
    final idx = list.indexWhere((d) => d.deviceId == deviceId);
    if (idx >= 0) {
      final old = list[idx];
      list[idx] = PairedDeviceSummary(
        deviceId: old.deviceId,
        label: label,
        platform: old.platform,
        publicKey: old.publicKey,
        verified: old.verified,
        revoked: old.revoked,
        current: old.current,
        revision: old.revision + 1,
      );
    }
    return {'device_id': deviceId, 'label': label};
  }

  @override
  Future<Map<String, dynamic>> revokeServiceDevice({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _serviceDevices[accountId]?.removeWhere((d) => d.deviceId == deviceId);
    return {'revoked': true};
  }

  @override
  Future<Map<String, dynamic>> upsertPushRegistration({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
    required String platform,
    required String token,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _pushTokens['$accountId:$deviceId'] = {
      'platform': platform,
      'token': token
    };
    return {'registered': true};
  }

  @override
  Future<Map<String, dynamic>> deletePushRegistration({
    required String accountId,
    required int sessionGeneration,
    required String deviceId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _pushTokens.remove('$accountId:$deviceId');
    return {'deleted': true};
  }

  @override
  Future<SyncedPreferences> getServicePreferences({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _syncedPrefs;
  }

  @override
  Future<SyncedPreferences> putServicePreferences({
    required String accountId,
    required int sessionGeneration,
    required int expectedRevision,
    required Map<String, dynamic> preferences,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _syncedPrefs = SyncedPreferences(
      revision: expectedRevision + 1,
      preferences: Map.unmodifiable(preferences),
    );
    return _syncedPrefs;
  }

  @override
  Future<Map<String, dynamic>> submitDiagnostics({
    required String accountId,
    required int sessionGeneration,
    required String summary,
    List<String> entries = const [],
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return {'accepted': true, 'bundle_id': 'diag-${_seq++}'};
  }

  @override
  Future<OutboxFlushResult> flushOutbox({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    if (simulateOfflineQueue) {
      var rem = 0;
      for (final list in _messages.values) {
        rem += list
            .where((m) =>
                m.deliveryState == 'queued' ||
                m.deliveryState == 'uncertain' ||
                m.deliveryState == 'failed')
            .length;
      }
      return OutboxFlushResult(flushed: 0, failed: rem, remaining: rem);
    }
    var flushed = 0;
    for (final entry in _messages.entries) {
      final list = entry.value;
      var touched = false;
      for (var i = 0; i < list.length; i++) {
        final m = list[i];
        if (m.deliveryState == 'queued' ||
            m.deliveryState == 'uncertain' ||
            m.deliveryState == 'failed') {
          list[i] = MessageItem(
            messageId: m.messageId,
            conversationId: m.conversationId,
            plane: m.plane,
            providerEventId: m.providerEventId,
            clientId: m.clientId,
            senderExternalId: m.senderExternalId,
            kind: m.kind,
            createdAtMs: m.createdAtMs,
            expiresAtMs: m.expiresAtMs,
            contentState: m.contentState,
            deliveryState: 'accepted',
            decryptedBody: m.decryptedBody,
            replyToId: m.replyToId,
            reactions: m.reactions,
            edited: m.edited,
            attachments: m.attachments,
          );
          flushed++;
          touched = true;
        }
      }
      if (touched) {
        _emit(acct, 'timelineChanged', {'conversation_id': entry.key});
      }
    }
    return OutboxFlushResult(flushed: flushed, failed: 0, remaining: 0);
  }

  @override
  Future<Map<String, dynamic>> triggerWakePush({
    required String accountId,
    required int sessionGeneration,
    required List<String> recipients,
    String? reason,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    wakePushLog.add(List<String>.unmodifiable(recipients));
    return {
      'notified_devices': recipients.length,
      if (reason != null) 'reason': reason,
    };
  }

  @override
  Future<int> sendMeshCallFrame({
    bool pcm16 = false,
    required String accountId,
    required int sessionGeneration,
    required String callId,
    required String frameBase64,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _requireCall(callId);
    return 1;
  }

  @override
  Future<int> maintenanceSweep({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final now = DateTime.now().millisecondsSinceEpoch;
    var purged = 0;
    for (final list in _messages.values) {
      final before = list.length;
      list.removeWhere((m) => m.expiresAtMs != null && m.expiresAtMs! <= now);
      purged += before - list.length;
    }
    return purged;
  }

  @override
  Future<ConversationSummary> setConversationPinned({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool pinned,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _conversations[accountId] ?? [];
    final idx = list.indexWhere((c) => c.conversationId == conversationId);
    if (idx == -1) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'conversation_not_found',
      );
    }
    final updated = list[idx].copyWith(pinned: pinned);
    list[idx] = updated;
    list.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return b.lastActivityMs.compareTo(a.lastActivityMs);
    });
    return updated;
  }

  @override
  Future<ConversationSummary> setConversationMuted({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required bool muted,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _conversations[accountId] ?? [];
    final idx = list.indexWhere((c) => c.conversationId == conversationId);
    if (idx == -1) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'conversation_not_found',
      );
    }
    final updated = list[idx].copyWith(muted: muted);
    list[idx] = updated;
    return updated;
  }

  @override
  Future<ConversationSummary> renameConversation({
    required String accountId,
    required int sessionGeneration,
    required String conversationId,
    required String title,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final trimmed = title.trim();
    if (trimmed.isEmpty) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'empty_title',
      );
    }
    final list = _conversations[accountId] ?? [];
    final idx = list.indexWhere((c) => c.conversationId == conversationId);
    if (idx == -1) {
      throw const MessagingException(
        MessagingFailure.invalidRequest,
        'conversation_not_found',
      );
    }
    final updated = list[idx].copyWith(title: trimmed);
    list[idx] = updated;
    return updated;
  }

  @override
  Future<List<IdentityBindingSummary>> listIdentityBindings({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return List.unmodifiable(_identityBindings[accountId] ?? const []);
  }

  @override
  Future<bool> revokeIdentityBinding({
    required String accountId,
    required int sessionGeneration,
    required String bindingId,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final list = _identityBindings[accountId];
    if (list == null) return false;
    final before = list.length;
    list.removeWhere((b) => b.bindingId == bindingId);
    return list.length < before;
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
    final acct = _requireAccount(accountId, sessionGeneration);
    MessageItem? src;
    for (final list in _messages.values) {
      for (final m in list) {
        if (m.messageId == sourceMessageId) {
          src = m;
          break;
        }
      }
      if (src != null) break;
    }
    if (src == null || src.isRedacted || (src.decryptedBody ?? '').isEmpty) {
      throw const MessagingException(MessagingFailure.emptyMessage);
    }
    final targetConv = (_conversations[accountId] ?? const [])
        .where((c) => c.conversationId == targetConversationId)
        .firstOrNull;
    if (targetConv == null) {
      throw const MessagingException(MessagingFailure.invalidRecipient);
    }
    final crossesBoundary = src.conversationId != targetConversationId ||
        src.plane != targetConv.plane;
    if (crossesBoundary && !audienceConfirmed) {
      throw const MessagingException(MessagingFailure.permissionRequired);
    }
    final body = '[转发自 ${src.plane}] ${src.decryptedBody!}';
    final msgId = 'msg-fwd-${_seq++}';
    final now = DateTime.now().millisecondsSinceEpoch;
    final item = MessageItem(
      messageId: msgId,
      conversationId: targetConversationId,
      plane: targetConv.plane,
      clientId: clientId,
      senderExternalId: acct.primaryExternalId,
      kind: 'text',
      createdAtMs: now,
      contentState: 'decrypted',
      deliveryState: simulateOfflineQueue ? 'queued' : 'accepted',
      decryptedBody: body,
    );
    _messages.putIfAbsent(targetConversationId, () => []).add(item);
    final convList = _conversations[accountId]!;
    final cIdx =
        convList.indexWhere((c) => c.conversationId == targetConversationId);
    if (cIdx != -1) {
      convList[cIdx] = convList[cIdx].copyWith(lastActivityMs: now);
    }
    return OperationReceipt(
      operationId: 'op-$clientId',
      clientId: clientId,
      state: simulateOfflineQueue ? 'queued' : 'accepted',
      messageId: msgId,
    );
  }

  final Map<String, (String, String)> _duressPins = {};

  @override
  Future<bool> setDuressPin({
    required String accountId,
    required int sessionGeneration,
    required String primaryPin,
    required String duressPin,
    String action = 'wipe',
  }) async {
    _requireAccount(accountId, sessionGeneration);
    if (primaryPin.trim() == duressPin.trim() || duressPin.trim().length < 4) {
      throw const MessagingException(MessagingFailure.invalidRequest);
    }
    _duressPins[accountId] = (duressPin.trim(), action);
    return true;
  }

  @override
  Future<bool> clearDuressPin({
    required String accountId,
    required int sessionGeneration,
    required String primaryPin,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    _duressPins.remove(accountId);
    return true;
  }

  @override
  Future<bool> hasDuressPin({
    required String accountId,
    required int sessionGeneration,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    return _duressPins.containsKey(accountId);
  }

  @override
  Future<ProxyTestResult> testSocks5Proxy({
    required String accountId,
    required int sessionGeneration,
    String? proxyUrl,
  }) async {
    _requireAccount(accountId, sessionGeneration);
    final url =
        (proxyUrl ?? _settings['$accountId:endpoint_proxy_url'] ?? '').trim();
    if (url.isEmpty) return const ProxyTestResult();
    return ProxyTestResult(
      configured: true,
      reachable: true,
      rttMs: 12,
      proxyUrl: url,
    );
  }

  @override
  Future<DiagnosticsReport> runDiagnostics({
    required String accountId,
    required int sessionGeneration,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final ep = _endpoints[accountId] ?? const EndpointConfig();
    final mesh = _meshStatus;
    final proxyUrl = (_settings['$accountId:endpoint_proxy_url'] ?? '').trim();
    return DiagnosticsReport.fromJson({
      'vault_ok': true,
      'account_kind': acct.kind,
      'has_pin': acct.hasPin,
      'has_duress_pin': _duressPins.containsKey(accountId),
      'proxy': {
        'configured': proxyUrl.isNotEmpty,
        'reachable': proxyUrl.isNotEmpty,
        'rtt_ms': proxyUrl.isNotEmpty ? 12 : 0,
        'proxy_url': proxyUrl,
      },
      'relays': [
        for (final r in ep.relays)
          {'url': r, 'status': 'Connected', 'connected': true},
      ],
      'blossom_configured': ep.blossomUrl.isNotEmpty,
      'service_configured': ep.serviceUrl.isNotEmpty,
      'call_configured': ep.callUrl.isNotEmpty,
      'mesh': {
        'enabled': mesh.enabled,
        'mode': mesh.mode,
        'udp_bound': mesh.enabled,
        'nearby_peers': mesh.nearbyPeerCount,
      },
    });
  }

  @override
  Future<String> computeSafetyNumber({
    required String accountId,
    required int sessionGeneration,
    required String peerKey,
    String? plane,
  }) async {
    final acct = _requireAccount(accountId, sessionGeneration);
    final isMesh = plane == 'relaymesh' || plane == 'bitchat';
    final localKey = isMesh ? acct.meshFingerprint : acct.primaryExternalId;
    final pair = [localKey.toLowerCase(), peerKey.trim().toLowerCase()]..sort();
    var h = 0x811c9dc5;
    for (final b in utf8.encode('${pair[0]}:${pair[1]}')) {
      h ^= b;
      h = (h * 0x01000193) & 0x7fffffff;
    }
    final groups = <String>[];
    for (var i = 0; i < 12; i++) {
      h = ((h * 1103515245) + 12345) & 0x7fffffff;
      groups.add((h % 100000).toString().padLeft(5, '0'));
    }
    return groups.join(' ');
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
    final acct = _requireAccount(accountId, sessionGeneration);
    final conv = await createConversation(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
      plane: 'relaymesh',
      cryptoSuite: 'public',
      kind: 'channel',
      title: '附近广播频道',
    );
    final coords = (lat != null && lon != null)
        ? '${lat.toStringAsFixed(5)},${lon.toStringAsFixed(5)}'
        : 'none';
    final desc =
        note.trim().isEmpty ? 'Emergency assistance requested' : note.trim();
    final body = '[RELAYCHAT_SOS:$coords|$desc]';
    final msgId = 'msg-sos-${_seq++}';
    final now = DateTime.now().millisecondsSinceEpoch;
    final item = MessageItem(
      messageId: msgId,
      conversationId: conv.conversationId,
      plane: 'relaymesh',
      senderExternalId: acct.meshFingerprint,
      kind: 'text',
      createdAtMs: now,
      contentState: 'decrypted',
      deliveryState: 'delivered',
      decryptedBody: body,
    );
    _messages.putIfAbsent(conv.conversationId, () => []).add(item);
    return item;
  }

  bool _engineBackgroundSuspended = false;
  bool get isEngineBackgroundSuspended => _engineBackgroundSuspended;

  @override
  void setAppBackgrounded(bool backgrounded) {}

  @override
  Future<void> setEnginePowerState({required bool backgrounded}) async {
    _engineBackgroundSuspended = backgrounded;
  }

  @override
  Future<void> close() async {
    await _events.close();
  }
}
