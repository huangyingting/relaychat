import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart' as lk;
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'cohere_transcribe_nano.dart';
import 'l10n.dart';
import 'offline_gpx.dart';
import 'offline_map.dart';
import 'qr_code_view.dart';
import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

/// WeChat-style `消息` (Chats) inbox, adaptive conversation canvas, outgoing/incoming
/// speech bubbles, hold-to-talk voice notes, image lightbox, multi-select,
/// desktop drag-and-drop & shortcuts, dual-plane switching, and E2EE calls.
class ChatsView extends StatefulWidget {
  const ChatsView({super.key, required this.store});

  final RelayChatStore store;

  @override
  State<ChatsView> createState() => _ChatsViewState();
}

class _ChatsViewState extends State<ChatsView> {
  final _searchCtrl = TextEditingController();
  final _searchFocus = FocusNode();
  final _inChatSearchCtrl = TextEditingController();
  final _composerCtrl = TextEditingController();
  final _composerFocus = FocusNode();
  final _timelineScrollCtrl = ScrollController();
  final _groupAddPeerCtrl = TextEditingController();
  final _groupAddPeerFocus = FocusNode();
  final _groupRenameCtrl = TextEditingController();
  final _groupAnnouncementCtrl = TextEditingController();
  StreamSubscription<String>? _droppedFilesSub;
  StreamSubscription<bool>? _pttSub;
  Timer? _draftSaveTimer;
  String _appliedDraft = '';
  void _restoreDraft(String text) {
    _draftSaveTimer?.cancel();
    _appliedDraft = text;
    _composerCtrl.removeListener(_onComposerChanged);
    _composerCtrl.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _composerCtrl.addListener(_onComposerChanged);
  }

  Timer? _searchTimer;
  Timer? _holdRecordTimer;
  Timer? _voicePlaybackTimer;
  Timer? _ttlCountdownTimer;
  bool _hasExpiringMessages = false;
  final _ttlTick = ValueNotifier(0);
  final _recordTick = ValueNotifier(0);
  final _playbackTick = ValueNotifier(0);
  Timer? _highlightTimer;
  String? _highlightedMessageId;
  String? _anchorId;
  int _navigation = 0;
  bool _showScrollToBottomPill = false;
  int _unreadWhileScrolledUp = 0;
  int _inChatSearchMatchIndex = 0;
  GroupInviteToken? _activeGroupInviteToken;
  String? _lastAccountId;
  String? _lastSelectedConversationId;
  int _lastTimelineCount = 0;
  String? _composerEditingMessageBody;
  bool _showEmojiPanel = false;
  bool _showPlusPanel = false;
  bool _showGroupDrawer = false;
  bool _showGroupAdvancedSecurity = false;
  bool _showInChatSearch = false;
  bool _multiSelectMode = false;
  final Set<String> _selectedMessageIds = <String>{};
  bool _holdRecording = false;
  bool _holdGestureActive = false;
  bool _holdRecordCancelling = false;
  int _holdRecordElapsedMs = 0;
  final List<double> _holdRecordLevels = <double>[
    0.2,
    0.35,
    0.5,
    0.4,
    0.6,
    0.45,
    0.3,
    0.5,
  ];
  String? _playingAttachmentId;
  double _voicePlaybackProgress = 0.0;
  double _voicePlaybackSpeed = 1.0;
  bool _callStageExpanded = false;
  String _callAudioRoute = 'speaker'; // 'speaker' | 'earpiece' | 'bluetooth'
  String? _dismissedAnnouncementForConv;

  // Memoized timeline projection cache eliminating per-frame O(N) poll-vote
  // JSON parsing, expiry scans, and reply-quote Map rebuilds on unaffected ticks.
  String? _memoConvId;
  List<MessageItem>? _memoRawAll;
  String _memoQuery = '';
  List<MessageItem> _memoFiltered = const <MessageItem>[];
  Map<String, MessageItem> _memoByRef = const <String, MessageItem>{};
  bool _memoHasExpiring = false;

  void _invalidateTimelineMemo() {
    _memoConvId = null;
    _memoRawAll = null;
    _memoQuery = '';
    _memoFiltered = const <MessageItem>[];
    _memoByRef = const <String, MessageItem>{};
    _memoHasExpiring = false;
  }

  ({
    List<MessageItem> messages,
    Map<String, MessageItem> byRef,
    bool hasExpiring,
  })
  _resolveTimelineProjection(
    RelayChatController ctrl,
    String convId,
    List<MessageItem> rawAllMessages,
    String inChatQuery,
  ) {
    if (_memoConvId == convId &&
        identical(_memoRawAll, rawAllMessages) &&
        _memoQuery == inChatQuery) {
      return (
        messages: _memoFiltered,
        byRef: _memoByRef,
        hasExpiring: _memoHasExpiring,
      );
    }
    // Hide raw poll-vote JSON envelopes from timeline clutter; their tallies
    // aggregate live into each EncryptedPollCard bubble.
    final rawMessages = rawAllMessages
        .where((m) => PollVotePayload.tryParse(m.displayText) == null)
        .toList(growable: false);
    final hasExpiring = rawMessages.any((m) => m.expiresAtMs != null);
    final messages = inChatQuery.isEmpty
        ? rawMessages
        : rawMessages
              .where(
                (m) =>
                    m.displayText.toLowerCase().contains(inChatQuery) ||
                    ctrl
                        .displayNameForPeer(m.senderExternalId)
                        .toLowerCase()
                        .contains(inChatQuery) ||
                    DateTime.fromMillisecondsSinceEpoch(m.createdAtMs)
                        .toIso8601String()
                        .split('T')
                        .first
                        .contains(inChatQuery) ||
                    m.attachments.any(
                      (a) =>
                          a.fileName.toLowerCase().contains(inChatQuery) ||
                          (ctrl
                                  .transcriptForAttachment(a.attachmentId)
                                  ?.toLowerCase()
                                  .contains(inChatQuery) ??
                              false),
                    ),
              )
              .toList(growable: false);
    final byRef = <String, MessageItem>{};
    for (final m in messages) {
      byRef[m.messageId] = m;
      if (m.providerEventId != null && m.providerEventId!.isNotEmpty) {
        byRef[m.providerEventId!] = m;
      }
    }
    _memoConvId = convId;
    _memoRawAll = rawAllMessages;
    _memoQuery = inChatQuery;
    _memoFiltered = messages;
    _memoByRef = byRef;
    _memoHasExpiring = hasExpiring;
    return (messages: messages, byRef: byRef, hasExpiring: hasExpiring);
  }

  static const List<String> _commonWeChatEmojis = <String>[
    '😀',
    '😄',
    '😂',
    '🥹',
    '🥰',
    '😎',
    '🤔',
    '😅',
    '👍',
    '👏',
    '🙏',
    '🤝',
    '🎉',
    '❤️',
    '🔥',
    '✅',
    '🌟',
    '☕',
    '🍀',
    '💪',
    '🙌',
    '🥳',
    '🫡',
    '👌',
  ];

  @override
  void initState() {
    super.initState();
    _lastAccountId = widget.store.controller.activeAccount?.accountId;
    _lastSelectedConversationId =
        widget.store.controller.selectedConversationId;
    _composerCtrl.addListener(_onComposerChanged);
    _timelineScrollCtrl.addListener(_onTimelineScroll);
    if (_lastSelectedConversationId != null) {
      _restoreDraft(
        widget.store.controller.draftFor(_lastSelectedConversationId!),
      );
    }
    widget.store.addListener(_onStoreChanged);
    widget.store.appBackgroundedListenable.addListener(
      _onAppBackgroundedChanged,
    );
    _droppedFilesSub = widget.store.mediaBridge.droppedFiles.listen(
      _handleDroppedFile,
    );
    _pttSub = widget.store.mediaBridge.pttState.listen(_handleHardwarePtt);
  }

  void _onTimelineScroll() {
    if (!mounted || !_timelineScrollCtrl.hasClients) return;
    final pos = _timelineScrollCtrl.position;
    final farFromBottom = (pos.maxScrollExtent - pos.pixels) > 220;
    if (farFromBottom != _showScrollToBottomPill) {
      setState(() {
        _showScrollToBottomPill = farFromBottom;
        if (!farFromBottom) _unreadWhileScrolledUp = 0;
      });
    }
  }

  Future<void> _jumpToMessage(String messageId) async {
    final ctrl = widget.store.controller;
    final chat = ctrl.selectedConversation;
    if (chat == null) return;
    final id = chat.conversationId;
    final merged = ctrl.showMergedChat;
    List<MessageItem> rows() =>
        merged ? ctrl.unifiedTimelineFor(id) : ctrl.timelineFor(id);
    final ticket = ++_navigation;
    bool current() =>
        mounted &&
        ticket == _navigation &&
        ctrl.selectedConversationId == id &&
        !ctrl.isAccountLocked;
    while (current() &&
        !rows().any((m) => m.messageId == messageId) &&
        ctrl.hasOlderInChat(chat, merged: merged)) {
      final before = rows().length;
      await ctrl.loadEarlierInChat(chat, merged: merged);
      if (before == rows().length) break;
    }
    if (!mounted || !current()) return;
    if (!rows().any((m) => m.messageId == messageId)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            widget.store.strings.t('消息已不可用', 'Message unavailable'),
          ),
        ),
      );
      return;
    }
    _highlightTimer?.cancel();
    setState(() {
      _anchorId = messageId;
      _highlightedMessageId = messageId;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!current() || !_timelineScrollCtrl.hasClients) return;
      _timelineScrollCtrl.jumpTo(0);
    });
    _highlightTimer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted && _highlightedMessageId == messageId) {
        setState(() => _highlightedMessageId = null);
      }
    });
  }

  Future<void> _scheduleCheckIn(ConversationSummary conv) async {
    final ctrl = widget.store.controller;
    final s = widget.store.strings;
    final acct = ctrl.activeAccount;
    final alert = s.t(
      '我没有按时签到，请尝试联系我。这是自动提醒，并不表示我遇到了危险。',
      'I missed my check-in. Please try to reach me. This automatic message does not necessarily mean I am in danger.',
    );
    final delay = await showDialog<int>(
      context: context,
      builder: (ctx) => WeChatDialog(
        title: s.t('设置安全签到', 'Schedule check-in'),
        icon: Icons.alarm,
        content: Text(
          s.t(
            '若没有按时取消，将向 ${ctrl.displayTitleForConversation(conv)} 自动发送：\n\n$alert\n\n仅在应用运行且已解锁时尝试发送，逾期超过 15 分钟不再发送。排队不代表送达，不能替代紧急求助。',
            'Unless cancelled, send this to ${ctrl.displayTitleForConversation(conv)}:\n\n$alert\n\nRequires a running, unlocked app. Skipped if over 15 minutes late. Queuing is not delivery. Not an emergency service.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('取消', 'Cancel')),
          ),
          for (final minutes in [30, 60, 180])
            TextButton(
              onPressed: () => Navigator.pop(ctx, minutes),
              child: Text(s.t('$minutes 分钟后', 'In $minutes min')),
            ),
        ],
      ),
    );
    if (mounted &&
        delay != null &&
        ctrl.activeAccount?.accountId == acct?.accountId &&
        ctrl.selectedConversationId == conv.conversationId) {
      await ctrl.scheduleCheckIn(conv, Duration(minutes: delay), alert);
    }
  }

  Future<void> _remind(MessageItem msg) async {
    final ctrl = widget.store.controller;
    final account = ctrl.activeAccount;
    final s = widget.store.strings;
    final delay = await showDialog<Duration>(
      context: context,
      builder: (ctx) => WeChatDialog(
        title: s.t('稍后提醒', 'Remind me'),
        icon: Icons.alarm,
        content: Text(
          s.t(
            '应用关闭或锁定时，提醒将在下次解锁后补发。',
            'When closed or locked, reminders resume after unlock.',
          ),
        ),
        actions: [
          for (final min in [15, 60, 1440])
            TextButton(
              onPressed: () => Navigator.pop(ctx, Duration(minutes: min)),
              child: Text(
                min == 15
                    ? s.t('15 分钟', '15 min')
                    : min == 60
                    ? s.t('1 小时', '1 hour')
                    : s.t('1 天', '1 day'),
              ),
            ),
          if (ctrl.hasReminder(msg.messageId))
            TextButton(
              onPressed: () => Navigator.pop(ctx, Duration.zero),
              child: Text(s.t('取消提醒', 'Remove reminder')),
            ),
        ],
      ),
    );
    if (!mounted ||
        delay == null ||
        ctrl.activeAccount?.accountId != account?.accountId ||
        ctrl.isAccountLocked) {
      return;
    }
    try {
      await ctrl.setReminder(
        msg,
        delay == Duration.zero ? null : DateTime.now().add(delay),
      );
      if (mounted &&
          ctrl.activeAccount?.accountId == account?.accountId &&
          !ctrl.isAccountLocked) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              delay == Duration.zero
                  ? s.t('已取消提醒', 'Reminder removed')
                  : s.t('已设置提醒', 'Reminder scheduled'),
            ),
          ),
        );
      }
    } on ArgumentError {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t('提醒时间超过消息有效期', 'Message expires before reminder'),
            ),
          ),
        );
      }
    }
  }

  Future<void> _shareTeamStatus(
    MessageItem message,
    EncryptedPollCard poll,
  ) async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    final chat = ctrl.selectedConversation;
    if (chat == null || poll.deadlineMs == null || poll.closed) return;
    bool current() =>
        mounted &&
        !ctrl.isAccountLocked &&
        acct?.accountId == ctrl.activeAccount?.accountId &&
        acct?.sessionGeneration == ctrl.activeAccount?.sessionGeneration &&
        ctrl.selectedConversationId == chat.conversationId &&
        chat.mlsEpoch == ctrl.selectedConversation?.mlsEpoch &&
        !poll.closed;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => WeChatDialog(
        title: s.t(
          '分享到 ${chat.displayTitle}',
          'Share with ${chat.displayTitle}',
        ),
        icon: Icons.share_location,
        content: Text(
          s.t(
            '仅发送一次，最多保留 15 分钟。群成员仍可复制内容。',
            'One update only, expires within 15 minutes. Members can still copy it.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('取消', 'Cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'battery'),
            child: Text(s.t('电量', 'Battery')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'gps'),
            child: Text(s.t('位置', 'Position')),
          ),
        ],
      ),
    );
    if (choice == null || !current()) return;
    String? text;
    String? preview;
    if (choice == 'battery') {
      final battery = await widget.store.mediaBridge.batteryPercent();
      if (battery != null) {
        text = preview = '${s.t("电量", "Battery")}: $battery%';
      }
    } else {
      final fix = await widget.store.mediaBridge.getOfflineLocation();
      if (fix != null && fix.ageSeconds != null && fix.ageSeconds! <= 600) {
        final stamp = DateTime.now()
            .subtract(Duration(seconds: fix.ageSeconds!))
            .toUtc()
            .toIso8601String();
        final point = OfflineLocationCard(
          latitude: fix.lat,
          longitude: fix.lon,
          label: 'GPS $stamp',
        );
        text = point.encode();
        preview = '${point.formattedCoords} · ${point.label}';
      }
    }
    if (!mounted || !current()) return;
    if (text == null || preview == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('数据不可用，未发送', 'Unavailable. Nothing sent.'))),
      );
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => WeChatDialog(
        title: s.t(
          '发送至 ${chat.displayTitle}？',
          'Send to ${chat.displayTitle}?',
        ),
        icon: Icons.groups_outlined,
        content: Text(preview!),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('确认发送', 'Send once')),
          ),
        ],
      ),
    );
    if (ok == true && current()) await ctrl.sendTeamStatus(message, text);
  }

  Future<void> _openCreatePollDialog() async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final target = ctrl.selectedConversation;
    final account = ctrl.activeAccount;
    var purpose = 'poll';
    var hours = 2;
    final result = await showDialog<(String, List<String>, bool)?>(
      context: context,
      builder: (ctx) =>
          DialogResourceScope<
            (
              TextEditingController,
              TextEditingController,
              TextEditingController,
              TextEditingController,
            )
          >(
            create: () => (
              TextEditingController(),
              TextEditingController(),
              TextEditingController(),
              TextEditingController(),
            ),
            dispose: (r) {
              r.$1.dispose();
              r.$2.dispose();
              r.$3.dispose();
              r.$4.dispose();
            },
            builder: (ctx, ctrls) {
              final (questionCtrl, opt1Ctrl, opt2Ctrl, opt3Ctrl) = ctrls;
              var multiSelect = false;
              return StatefulBuilder(
                builder: (ctx, setModalState) => WeChatDialog(
                  key: const Key('create-poll-dialog'),
                  title: s.t('发起加密投票', 'New Encrypted Poll'),
                  icon: Icons.poll_outlined,
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (target?.isMarmotGroup == true)
                        WeChatSegmentedControl<String>(
                          key: const Key('poll-purpose'),
                          selected: purpose,
                          options: [
                            WeChatSegmentOption(
                              value: 'poll',
                              label: s.t('投票', 'Poll'),
                            ),
                            WeChatSegmentOption(
                              value: 'notice',
                              label: s.t('通知', 'Notice'),
                            ),
                            WeChatSegmentOption(
                              value: 'checkin',
                              label: s.t('签到', 'Check-in'),
                            ),
                          ],
                          onChanged: (v) => setModalState(() => purpose = v),
                        ),
                      if (purpose == 'checkin')
                        WeChatSegmentedControl<int>(
                          options: [
                            for (final h in [1, 2, 6, 24])
                              WeChatSegmentOption(value: h, label: '$h h'),
                          ],
                          selected: hours,
                          onChanged: (v) => setModalState(() => hours = v),
                        ),
                      TextField(
                        key: const Key('poll-question-input'),
                        controller: questionCtrl,
                        decoration: InputDecoration(
                          labelText: switch (purpose) {
                            'notice' => s.t('需要确认的通知', 'Notice to acknowledge'),
                            'checkin' => s.t(
                              '集合点与签到时间',
                              'Rally point and time',
                            ),
                            _ => s.t('投票主题', 'Question'),
                          },
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (purpose == 'poll') ...[
                        TextField(
                          key: const Key('poll-option-1-input'),
                          controller: opt1Ctrl,
                          decoration: InputDecoration(
                            labelText: s.t('选项 1', 'Option 1'),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          key: const Key('poll-option-2-input'),
                          controller: opt2Ctrl,
                          decoration: InputDecoration(
                            labelText: s.t('选项 2', 'Option 2'),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 6),
                        TextField(
                          key: const Key('poll-option-3-input'),
                          controller: opt3Ctrl,
                          decoration: InputDecoration(
                            labelText: s.t('选项 3（可选）', 'Option 3 (optional)'),
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 8),
                        WeChatSwitchRow(
                          value: multiSelect,
                          title: s.t('允许多选', 'Allow multiple choices'),
                          onChanged: (v) =>
                              setModalState(() => multiSelect = v),
                        ),
                      ] else
                        Text(
                          s.t(
                            '回应将实名显示在本群，不代表消息已送达。',
                            'Responses are named and visible to the group, not delivery receipts.',
                          ),
                        ),
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(s.t('取消', 'Cancel')),
                    ),
                    FilledButton(
                      key: const Key('poll-confirm-send-btn'),
                      onPressed: () {
                        final q = questionCtrl.text.trim();
                        if (purpose != 'poll' && q.isNotEmpty) {
                          final choices = purpose == 'notice'
                              ? [
                                  s.t('已确认', 'Acknowledged'),
                                  s.t('有疑问', 'Need clarification'),
                                ]
                              : [
                                  s.t('已到达', 'Arrived'),
                                  s.t('安全，在路上', 'Safe, on my way'),
                                  s.t('需要帮助', 'Need help'),
                                ];
                          Navigator.pop(ctx, (q, choices, false));
                          return;
                        }
                        final opts =
                            [opt1Ctrl.text, opt2Ctrl.text, opt3Ctrl.text]
                                .map((e) => e.trim())
                                .where((e) => e.isNotEmpty)
                                .toList(growable: false);
                        if (q.isEmpty || opts.length < 2) return;
                        Navigator.pop(ctx, (q, opts, multiSelect));
                      },
                      child: Text(
                        purpose == 'poll'
                            ? s.t('发布投票', 'Create Poll')
                            : s.t('发布', 'Post'),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
    );
    if (result != null &&
        mounted &&
        ctrl.selectedConversationId == target?.conversationId &&
        ctrl.activeAccount?.accountId == account?.accountId) {
      await ctrl.sendEncryptedPoll(
        purpose: purpose,
        lifetime: purpose == 'checkin' ? Duration(hours: hours) : null,
        question: result.$1,
        options: result.$2,
        multiSelect: result.$3,
      );
      _scheduleScrollToBottom();
    }
  }

  Future<void> _openStarredMessagesDialog(ConversationSummary conv) async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final starred = ctrl.starredMessagesFor(conv.conversationId);
    final chosen = await showDialog<MessageItem?>(
      context: context,
      builder: (ctx) {
        final pal = WeChatColors.of(ctx);
        return WeChatDialog(
          key: const Key('starred-messages-dialog'),
          title: s.t(
            '本会话收藏消息 (${starred.length})',
            'Starred (${starred.length})',
          ),
          icon: Icons.star_rounded,
          content: starred.isEmpty
              ? Text(s.t('还没有收藏的消息，可在消息菜单中点击「收藏」。', 'No starred messages yet.'))
              : SizedBox(
                  height: math.min(
                    320.0,
                    math.max(96.0, starred.length * 76.0),
                  ),
                  width: 420,
                  child: ListView.separated(
                    addAutomaticKeepAlives: false,
                    scrollCacheExtent: const ScrollCacheExtent.pixels(200),
                    itemCount: starred.length,
                    separatorBuilder: (_, _) =>
                        Divider(height: 1, color: pal.divider),
                    itemBuilder: (ctx, i) {
                      final m = starred[i];
                      return InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: () => Navigator.pop(ctx, m),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 9,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                m.displayText,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  color: pal.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                WeChatFormatters.formatChatTimestamp(
                                  m.createdAtMs,
                                  isEnglish: s.isEnglish,
                                ),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: pal.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(s.t('关闭', 'Close')),
            ),
          ],
        );
      },
    );
    if (chosen != null && mounted) {
      _jumpToMessage(chosen.messageId);
    }
  }

  Future<void> _openJoinGroupInviteDialog() async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final raw = await showDialog<String?>(
      context: context,
      builder: (ctx) => DialogResourceScope<TextEditingController>(
        create: TextEditingController.new,
        dispose: (c) => c.dispose(),
        builder: (ctx, tokenCtrl) {
          String? validationError;
          return StatefulBuilder(
            builder: (ctx, setModalState) => WeChatDialog(
              key: const Key('group-invite-join-dialog'),
              title: s.t('通过邀请码加入群聊', 'Join Group via Invite Code'),
              icon: Icons.qr_code_scanner_rounded,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TextField(
                    key: const Key('group-invite-token-input'),
                    controller: tokenCtrl,
                    minLines: 2,
                    maxLines: 4,
                    decoration: InputDecoration(
                      labelText: s.t(
                        '粘贴限时邀请码，由管理员核准',
                        'Paste Group Invite Token JSON',
                      ),
                      isDense: true,
                    ),
                  ),
                  TextButton.icon(
                    icon: const Icon(Icons.qr_code_scanner),
                    label: Text(s.t('扫描入群码', 'Scan invite')),
                    onPressed: () async {
                      final scanned = await widget.store.mediaBridge
                          .scanQrCode();
                      if (ctx.mounted && scanned != null) {
                        tokenCtrl.text = scanned;
                      }
                    },
                  ),
                  if (validationError != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      validationError!,
                      key: const Key('group-invite-validation-error'),
                      style: const TextStyle(
                        fontSize: 12,
                        color: WeChatColors.unreadRed,
                      ),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(s.t('取消', 'Cancel')),
                ),
                FilledButton(
                  key: const Key('group-invite-join-confirm-btn'),
                  onPressed: () {
                    final txt = tokenCtrl.text.trim();
                    final valid = ctrl.validateGroupInviteToken(txt);
                    if (valid == null) {
                      setModalState(
                        () => validationError = s.t(
                          '邀请码无效、已过期或已被管理员撤销',
                          'Invite code is invalid, expired, or revoked',
                        ),
                      );
                      return;
                    }
                    Navigator.pop(ctx, txt);
                  },
                  child: Text(s.t('申请入群', 'Request admission')),
                ),
              ],
            ),
          );
        },
      ),
    );
    if (raw != null && mounted) {
      final sent = await ctrl.acceptGroupInviteToken(raw);
      if (!sent && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t(
                '未发送申请，请确认邀请码来自其他账号',
                'Request not sent. Check that another account issued the invite.',
              ),
            ),
          ),
        );
      }
    }
  }

  Future<void> _openExportHistoryDialog(ConversationSummary conv) async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    var format = 'markdown';
    String? savedFeedback;
    var exporting = false;
    final account = ctrl.activeAccount;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          bool cancelled() =>
              !mounted ||
              !ctx.mounted ||
              ModalRoute.of(ctx)?.isCurrent != true ||
              ctrl.isAccountLocked ||
              account?.accountId != ctrl.activeAccount?.accountId ||
              account?.sessionGeneration !=
                  ctrl.activeAccount?.sessionGeneration;
          Future<void> export({required bool copy}) async {
            if (exporting || cancelled()) return;
            setModalState(() => exporting = true);
            final bridge = widget.store.mediaBridge;
            Directory? staging;
            try {
              final text = await ctrl.exportFullHistory(
                conv.conversationId,
                format: format,
                cancelled: cancelled,
              );
              if (cancelled()) return;
              if (copy) {
                await bridge.copySensitiveToClipboard(text);
                if (ctx.mounted && !cancelled()) Navigator.pop(ctx);
                return;
              }
              final vault = await bridge.getVaultDirectory();
              if (vault == null) throw StateError('No export directory');
              staging = await Directory(vault).createTemp('export-');
              final name =
                  'relaychat_${DateTime.now().microsecondsSinceEpoch}.${format == 'json' ? 'json' : 'md'}';
              final file = File('${staging.path}/$name');
              await file.writeAsString(text, flush: true);
              if (cancelled()) return;
              final dest = await bridge.exportFileToDownloads(file.path, name);
              if (dest == null || dest.isEmpty) {
                throw StateError('Export failed');
              }
              savedFeedback = s.t('已保存到：$dest', 'Saved to: $dest');
            } catch (_) {
              savedFeedback = s.t(
                '导出失败，请检查存储权限或复制内容',
                'Export failed. Check storage access or copy instead.',
              );
            } finally {
              try {
                await staging?.delete(recursive: true);
              } on FileSystemException {
                savedFeedback = s.t(
                  '临时文件清理失败',
                  'Temporary file cleanup failed',
                );
              }
              if (ctx.mounted) setModalState(() => exporting = false);
            }
          }

          final exported = ctrl.exportConversationHistory(
            conv.conversationId,
            format: format,
          );
          return WeChatDialog(
            key: const Key('export-history-dialog'),
            title: s.t('导出本地聊天记录', 'Export Local Chat History'),
            icon: Icons.download_outlined,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                WeChatSegmentedControl<String>(
                  key: const Key('export-format-segmented'),
                  options: const [
                    WeChatSegmentOption(value: 'markdown', label: 'Markdown'),
                    WeChatSegmentOption(value: 'json', label: 'JSON'),
                  ],
                  selected: format,
                  onChanged: (v) => setModalState(() {
                    if (exporting) return;
                    format = v;
                    savedFeedback = null;
                  }),
                ),
                const SizedBox(height: 10),
                ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxHeight: 220,
                    maxWidth: 440,
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      exported,
                      key: const Key('export-history-preview'),
                      style: WeChatTypography.mono(
                        fontSize: 11.5,
                        color: WeChatColors.of(ctx).textSecondary,
                      ),
                    ),
                  ),
                ),
                Text(
                  s.t(
                    '仅预览已加载的消息，导出包含全部本地记录（明文）',
                    'Preview: loaded messages. Export: all local history in plain text.',
                  ),
                ),
                if (exporting) const LinearProgressIndicator(),
                if (savedFeedback != null) ...[
                  const SizedBox(height: 6),
                  Text(
                    savedFeedback!,
                    key: const Key('export-history-saved-feedback'),
                    style: TextStyle(
                      fontSize: 12,
                      color: WeChatColors.of(ctx).accent,
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(s.t('关闭', 'Close')),
              ),
              OutlinedButton.icon(
                key: const Key('export-history-save-btn'),
                onPressed: exporting ? null : () => export(copy: false),
                icon: const Icon(Icons.save_alt_rounded, size: 16),
                label: Text(s.t('保存为文件', 'Save File')),
              ),
              FilledButton.icon(
                key: const Key('export-history-copy-btn'),
                onPressed: exporting ? null : () => export(copy: true),
                icon: const Icon(Icons.copy_rounded, size: 16),
                label: Text(s.t('复制导出内容', 'Copy Export')),
              ),
            ],
          );
        },
      ),
    );
  }

  void _handleHardwarePtt(bool pressed) {
    if (!mounted || !widget.store.walkieTalkieEnabled) return;
    if (widget.store.controller.activeCall != null) {
      widget.store.holdMeshPtt(pressed);
      return;
    }
    if (pressed) {
      unawaited(_startHoldToTalk());
    } else {
      unawaited(_finishHoldToTalk(cancel: false));
    }
  }

  @override
  void didUpdateWidget(covariant ChatsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChanged);
      widget.store.appBackgroundedListenable.removeListener(
        _onAppBackgroundedChanged,
      );
      unawaited(_droppedFilesSub?.cancel() ?? Future<void>.value());
      unawaited(_pttSub?.cancel() ?? Future<void>.value());
      _lastAccountId = widget.store.controller.activeAccount?.accountId;
      _lastSelectedConversationId =
          widget.store.controller.selectedConversationId;
      widget.store.addListener(_onStoreChanged);
      _droppedFilesSub = widget.store.mediaBridge.droppedFiles.listen(
        _handleDroppedFile,
      );
      _pttSub = widget.store.mediaBridge.pttState.listen(_handleHardwarePtt);
    }
  }

  Future<void> _handleDroppedFile(String filePath) async {
    if (!mounted) return;
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    final conv = ctrl.selectedConversation;
    if (targetAccountId == null ||
        conv == null ||
        !conv.supportsAttachments ||
        ctrl.busy) {
      return;
    }
    final targetConvId = conv.conversationId;
    final consented = await _ensurePublicBroadcastConsent(conv);
    if (!consented ||
        !mounted ||
        ctrl.activeAccount?.accountId != targetAccountId ||
        ctrl.isAccountLocked ||
        ctrl.selectedConversationId != targetConvId) {
      return;
    }
    final lowerPicked = filePath.toLowerCase();
    final isPickedImage =
        lowerPicked.endsWith('.jpg') ||
        lowerPicked.endsWith('.jpeg') ||
        lowerPicked.endsWith('.png') ||
        lowerPicked.endsWith('.webp') ||
        lowerPicked.endsWith('.gif');
    String? caption;
    if (isPickedImage) {
      final preview = await _showImageSendPreviewDialog(filePath);
      if (preview == null ||
          !mounted ||
          ctrl.activeAccount?.accountId != targetAccountId ||
          ctrl.isAccountLocked ||
          ctrl.selectedConversationId != targetConvId) {
        return;
      }
      caption = preview.caption;
      await _compressAndSendAttachment(
        filePath: filePath,
        targetAccountId: targetAccountId,
        targetConvId: targetConvId,
        qualityOverride: preview.quality,
      );
      if (caption.isNotEmpty &&
          mounted &&
          ctrl.activeAccount?.accountId == targetAccountId &&
          !ctrl.isAccountLocked &&
          ctrl.selectedConversationId == targetConvId) {
        await ctrl.sendComposerText(caption);
      }
      return;
    }
    await _compressAndSendAttachment(
      filePath: filePath,
      targetAccountId: targetAccountId,
      targetConvId: targetConvId,
    );
  }

  /// Issue #44: Lightweight floating bottom toast with optional Undo action.
  void _showToast(String message, {String? undoLabel, VoidCallback? onUndo}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        duration: Duration(seconds: onUndo != null ? 3 : 2),
        content: Text(message),
        action: undoLabel != null && onUndo != null
            ? SnackBarAction(
                key: const Key('toast-undo-action'),
                label: undoLabel,
                onPressed: onUndo,
              )
            : null,
      ),
    );
  }

  /// Issue #44: Image pre-send confirmation preview with Standard/Original
  /// quality toggle and optional caption before encrypting & uploading.
  Future<({String quality, String caption})?> _showImageSendPreviewDialog(
    String filePath,
  ) => showDialog<({String quality, String caption})>(
    context: context,
    builder: (_) => _ImageSendPreviewDialog(
      filePath: filePath,
      initialQuality: widget.store.imageQuality,
      strings: widget.store.strings,
    ),
  );

  Future<void> _compressAndSendAttachment({
    required String filePath,
    required String targetAccountId,
    required String targetConvId,
    String? fallbackMime,
    String? qualityOverride,
  }) async {
    final ctrl = widget.store.controller;
    final lower = filePath.toLowerCase();
    final isCompressibleImage =
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png');
    String effectivePath = filePath;
    String? tempCompressedPath;
    final effectiveQuality = qualityOverride ?? widget.store.imageQuality;
    if (isCompressibleImage && effectiveQuality == 'standard') {
      // Adaptive cellular/low-battery/thermal compression cuts high-power
      // 4G/5G radio TX energy by ~40% on standard photo uploads.
      var maxDim = 1600;
      var jpegQuality = 82;
      if (widget.store.isLowBatteryMode ||
          widget.store.isThermalThrottled ||
          (WeChatPlatform.isMobile() &&
              await widget.store.mediaBridge.getNetworkTransport() ==
                  'cellular')) {
        maxDim = 1280;
        jpegQuality = 75;
      }
      final opt = await widget.store.mediaBridge.compressImageIfNeeded(
        filePath,
        maxDim: maxDim,
        quality: jpegQuality,
      );
      if (opt != null && opt.isNotEmpty) {
        effectivePath = opt;
        tempCompressedPath = opt;
      }
    }
    final effLower = effectivePath.toLowerCase();
    final mime = effLower.endsWith('.png')
        ? 'image/png'
        : (effLower.endsWith('.jpg') || effLower.endsWith('.jpeg'))
        ? 'image/jpeg'
        : effLower.endsWith('.webp')
        ? 'image/webp'
        : effLower.endsWith('.pdf')
        ? 'application/pdf'
        : (fallbackMime ?? 'application/octet-stream');
    String? thumbB64;
    if (mime.startsWith('image/')) {
      thumbB64 = await widget.store.mediaBridge.makeImageThumbnail(
        effectivePath,
      );
    }
    try {
      // Re-verify account & conversation after async compression/thumbnailing so
      // switching chats mid-processing can never send a file to the wrong recipient.
      if (!mounted ||
          ctrl.activeAccount?.accountId != targetAccountId ||
          ctrl.isAccountLocked ||
          ctrl.selectedConversationId != targetConvId) {
        return;
      }
      await ctrl.sendEncryptedAttachment(
        filePath: effectivePath,
        mimeType: mime,
        thumbnailB64: thumbB64,
      );
    } finally {
      if (tempCompressedPath != null) {
        // Await zero-overwrite scrub BEFORE fallback delete to avoid unlink race (Round-3 #8).
        await widget.store.mediaBridge.scrubTempFile(tempCompressedPath);
        try {
          final f = File(tempCompressedPath);
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
      // Immediately zero-overwrite & unlink Android/iOS `relaychat_pick_*` plaintext originals.
      if (filePath.contains('relaychat_pick_')) {
        await widget.store.mediaBridge.scrubTempFile(filePath);
      }
    }
  }

  Future<void> _tryPasteClipboardImage() async {
    final ctrl = widget.store.controller;
    final conv = ctrl.selectedConversation;
    if (conv == null || !conv.supportsAttachments || ctrl.busy) return;
    final pastedPath = await widget.store.mediaBridge.pasteClipboardImageFile();
    if (pastedPath != null) {
      try {
        if (mounted) {
          await _handleDroppedFile(pastedPath);
        }
      } finally {
        unawaited(widget.store.mediaBridge.scrubTempFile(pastedPath));
      }
    }
  }

  void _onStoreChanged() {
    final activeAcctId = widget.store.controller.activeAccount?.accountId;
    final selectedId = widget.store.controller.selectedConversationId;
    if (activeAcctId != _lastAccountId) {
      _lastAccountId = activeAcctId;
      _navigation++;
      _anchorId = null;
      _activeGroupInviteToken = null;
      _lastSelectedConversationId = selectedId;
      _composerEditingMessageBody = null;
      _showEmojiPanel = false;
      _showPlusPanel = false;
      _showGroupDrawer = false;
      _showGroupAdvancedSecurity = false;
      _multiSelectMode = false;
      _selectedMessageIds.clear();
      _playingAttachmentId = null;
      _voicePlaybackTimer?.cancel();
      _ttlCountdownTimer?.cancel();
      _ttlCountdownTimer = null;
      _showInChatSearch = false;
      _inChatSearchCtrl.clear();
      _inChatSearchMatchIndex = 0;
      _unreadWhileScrolledUp = 0;
      _searchCtrl.clear();
      _composerCtrl.clear();
      _groupAddPeerCtrl.clear();
      _groupRenameCtrl.clear();
      _groupAnnouncementCtrl.clear();
      _invalidateTimelineMemo();
      return;
    }
    if (selectedId != _lastSelectedConversationId) {
      if (_playingAttachmentId != null) {
        _stopVoicePlayback();
      }
      _navigation++;
      _anchorId = null;
      final prevId = _lastSelectedConversationId;
      final shouldClearEdit =
          _composerEditingMessageBody != null &&
          _composerCtrl.text == _composerEditingMessageBody;
      if (prevId != null &&
          !shouldClearEdit &&
          _composerCtrl.text != _appliedDraft) {
        unawaited(
          widget.store.controller.saveDraft(prevId, _composerCtrl.text),
        );
      }
      _composerEditingMessageBody = null;
      _lastSelectedConversationId = selectedId;
      _lastTimelineCount = selectedId == null
          ? 0
          : widget.store.controller.effectiveTimelineFor(selectedId).length;
      _showEmojiPanel = false;
      _showPlusPanel = false;
      _showGroupDrawer = false;
      _showGroupAdvancedSecurity = false;
      _showInChatSearch = false;
      _inChatSearchCtrl.clear();
      _multiSelectMode = false;
      _selectedMessageIds.clear();
      _dismissedAnnouncementForConv = null;
      _unreadWhileScrolledUp = 0;
      _showScrollToBottomPill = false;
      _inChatSearchMatchIndex = 0;
      final restoredDraft = selectedId == null
          ? ''
          : widget.store.controller.draftFor(selectedId);
      _restoreDraft(restoredDraft);
      _scheduleScrollToBottom(jump: true);
      return;
    }
    if (selectedId != null) {
      final draft = widget.store.controller.draftFor(selectedId);
      if (draft != _appliedDraft &&
          _composerCtrl.text == _appliedDraft &&
          widget.store.controller.editingMessage == null &&
          !(_draftSaveTimer?.isActive ?? false)) {
        _restoreDraft(draft);
      }
      final timeline = widget.store.controller.effectiveTimelineFor(selectedId);
      final count = timeline.length;
      if (count > _lastTimelineCount) {
        final delta = count - _lastTimelineCount;
        _lastTimelineCount = count;
        if (widget.store.controller.isOperationActive(
          'timeline_older:$selectedId',
        )) {
          return;
        }
        if (_showScrollToBottomPill) {
          final incoming = timeline
              .skip(count - delta)
              .where(
                (m) =>
                    !(widget.store.controller.activeAccount?.ownsExternalId(
                          m.senderExternalId,
                        ) ??
                        true) &&
                    PollVotePayload.tryParse(m.displayText) == null,
              )
              .length;
          if (incoming > 0) setState(() => _unreadWhileScrolledUp += incoming);
        } else {
          _scheduleScrollToBottom();
        }
        // Walkie-Talkie Auto-Play (#3): only auto-play incoming voice notes from
        // accepted/verified contacts — never auto-play unverified stranger audio (Round-3 #1).
        if (widget.store.walkieTalkieEnabled && timeline.isNotEmpty) {
          final latest = timeline.last;
          final ctrl = widget.store.controller;
          final conv = ctrl.selectedConversation;
          final acct = ctrl.activeAccount;
          final incoming =
              acct != null && !acct.ownsExternalId(latest.senderExternalId);
          final allowedSender =
              conv != null &&
              !ctrl.isConversationMessageRequest(conv) &&
              ctrl.isAcceptedOrVerifiedSender(latest.senderExternalId);
          final audioAtt = latest.attachments
              .where((a) => a.isAudio && a.isDownloaded)
              .firstOrNull;
          if (incoming &&
              allowedSender &&
              audioAtt != null &&
              _playingAttachmentId != audioAtt.attachmentId) {
            unawaited(widget.store.mediaBridge.setAudioRoute('speaker'));
            _startVoicePlayback(audioAtt);
          }
        }
      } else {
        _lastTimelineCount = count;
      }
    }
  }

  void _scheduleScrollToBottom({bool jump = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_timelineScrollCtrl.hasClients) return;
      final target = _timelineScrollCtrl.position.maxScrollExtent;
      if (jump) {
        _timelineScrollCtrl.jumpTo(target);
      } else {
        _timelineScrollCtrl.animateTo(
          target,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  void _onComposerChanged() {
    final convId = widget.store.controller.selectedConversationId;
    if (convId != null && widget.store.controller.editingMessage == null) {
      _draftSaveTimer?.cancel();
      final text = _composerCtrl.text;
      _draftSaveTimer = Timer(const Duration(milliseconds: 350), () {
        if (mounted &&
            widget.store.controller.selectedConversationId == convId) {
          _appliedDraft = text;
          unawaited(widget.store.controller.saveDraft(convId, text));
        }
      });
    }
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    widget.store.appBackgroundedListenable.removeListener(
      _onAppBackgroundedChanged,
    );
    _invalidateTimelineMemo();
    if (widget.store.transmitting) widget.store.holdMeshPtt(false);
    unawaited(_droppedFilesSub?.cancel() ?? Future<void>.value());
    unawaited(_pttSub?.cancel() ?? Future<void>.value());
    _draftSaveTimer?.cancel();
    _searchTimer?.cancel();
    _holdRecordTimer?.cancel();
    if (_holdRecording) {
      _holdRecording = false;
      unawaited(
        widget.store.mediaBridge.stopInteractiveVoiceRecording(cancel: true),
      );
    }
    _voicePlaybackTimer?.cancel();
    _ttlCountdownTimer?.cancel();
    _highlightTimer?.cancel();
    _timelineScrollCtrl.removeListener(_onTimelineScroll);
    _ttlTick.dispose();
    _recordTick.dispose();
    _playbackTick.dispose();
    _composerCtrl.removeListener(_onComposerChanged);
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _inChatSearchCtrl.dispose();
    _composerCtrl.dispose();
    _composerFocus.dispose();
    _timelineScrollCtrl.dispose();
    _groupAddPeerCtrl.dispose();
    _groupAddPeerFocus.dispose();
    _groupRenameCtrl.dispose();
    _groupAnnouncementCtrl.dispose();
    super.dispose();
  }

  Future<void> _openCreateDialog() async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    if (targetAccountId == null) return;
    final hasNostr = ctrl.activeAccount?.isNostr ?? false;
    var preset = hasNostr ? 'nip17_dm' : 'mesh_dm';
    var showCompatModes = false;

    final submitted = await showDialog<(String, List<String>, String)?>(
      context: context,
      builder: (ctx) =>
          DialogResourceScope<(TextEditingController, TextEditingController)>(
            create: () => (TextEditingController(), TextEditingController()),
            dispose: (r) {
              r.$1.dispose();
              r.$2.dispose();
            },
            builder: (ctx, ctrls) {
              final (titleCtrl, targetCtrl) = ctrls;
              return StatefulBuilder(
                builder: (ctx, setModalState) => WeChatDialog(
                  title: '发起聊天',
                  subtitle: '选择聊天方式并填写好友或群聊信息',
                  icon: Icons.maps_ugc_rounded,
                  iconColor: WeChatColors.brandGreen,
                  maxWidth: 456,
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      WeChatSelectField<String>(
                        key: const Key('new-conv-preset-dropdown'),
                        label: '聊天方式',
                        value: preset,
                        options: [
                          if (hasNostr) ...const [
                            WeChatSelectOption(
                              value: 'nip17_dm',
                              label: '发起私聊（好友一对一）',
                              subtitle: '端到端加密好友私聊',
                              icon: Icons.chat_bubble_outline_rounded,
                              iconColor: WeChatColors.brandGreen,
                            ),
                            WeChatSelectOption(
                              value: 'marmot_group',
                              label: '发起群聊（多人安全群）',
                              subtitle: '多人端到端加密安全群组',
                              icon: Icons.groups_rounded,
                              iconColor: WeChatColors.blueAccent,
                            ),
                            WeChatSelectOption(
                              value: 'nip28_channel',
                              label: '公共频道（公开讨论区）',
                              subtitle: '公开可见的主题讨论广场',
                              icon: Icons.tag_rounded,
                              iconColor: WeChatColors.indigoAccent,
                            ),
                            WeChatSelectOption(
                              value: 'expedition',
                              label: '户外临时小队',
                              subtitle: '24 小时入群码，到期后本机归档，不解散群聊',
                              icon: Icons.hiking,
                              iconColor: WeChatColors.orangeAccent,
                            ),
                          ],
                          const WeChatSelectOption(
                            value: 'mesh_dm',
                            label: '附近面对面私聊（无网可用）',
                            subtitle: '无需网络，蓝牙 / 局域网直连加密',
                            icon: Icons.wifi_tethering_rounded,
                            iconColor: WeChatColors.orangeAccent,
                          ),
                          const WeChatSelectOption(
                            value: 'mesh_channel',
                            label: '附近广播群聊（无网群聊）',
                            subtitle: '与身边打开微联的朋友群聊',
                            icon: Icons.podcasts_rounded,
                            iconColor: WeChatColors.orangeAccent,
                          ),
                          if (showCompatModes ||
                              preset == 'bitchat_dm' ||
                              preset == 'bitchat_channel') ...const [
                            WeChatSelectOption(
                              value: 'bitchat_dm',
                              label: '极简蓝牙私聊（兼容模式）',
                              subtitle: '轻量蓝牙兼容协议点对点私聊',
                              icon: Icons.bluetooth_connected_rounded,
                              iconColor: WeChatColors.linkBlue,
                            ),
                            WeChatSelectOption(
                              value: 'bitchat_channel',
                              label: '极简蓝牙广播（兼容模式）',
                              subtitle: '轻量蓝牙兼容协议附近广播',
                              icon: Icons.bluetooth_searching_rounded,
                              iconColor: WeChatColors.linkBlue,
                            ),
                          ],
                        ],
                        onChanged: (v) => setModalState(() => preset = v),
                      ),
                      const SizedBox(height: 14),
                      TextField(
                        key: const Key('new-conv-title'),
                        controller: titleCtrl,
                        decoration: InputDecoration(
                          labelText: switch (preset) {
                            'nip17_dm' ||
                            'mesh_dm' ||
                            'bitchat_dm' => '好友备注名称（选填）',
                            'mesh_channel' => '附近群聊名称（如 户外小队）',
                            _ => '群聊 / 频道名称',
                          },
                        ),
                      ),
                      if (preset == 'nip17_dm' ||
                          preset == 'marmot_group' ||
                          preset == 'nip28_channel' ||
                          preset == 'mesh_dm' ||
                          preset == 'bitchat_dm') ...[
                        const SizedBox(height: 12),
                        TextField(
                          key: const Key('new-conv-invitees'),
                          controller: targetCtrl,
                          minLines: 1,
                          maxLines: 3,
                          decoration: InputDecoration(
                            labelText: switch (preset) {
                              'nip17_dm' => '对方微联号（可从通讯录复制）',
                              'marmot_group' => '邀请好友微联号（多个用逗号分隔，也可先建群后拉人）',
                              'nip28_channel' => '已有频道号（留空则创建新频道）',
                              _ => '附近好友识别码（在「发现 → 附近无网畅聊」获取）',
                            },
                          ),
                        ),
                      ],
                      if (!showCompatModes)
                        Align(
                          alignment: Alignment.centerRight,
                          child: TextButton(
                            key: const Key('new-conv-more-modes-btn'),
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              foregroundColor: WeChatColors.textSecondary,
                            ),
                            onPressed: () =>
                                setModalState(() => showCompatModes = true),
                            child: Text(
                              widget.store.strings.t(
                                '更多兼容模式',
                                'More Compat Modes',
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  actions: [
                    TextButton.icon(
                      key: const Key('join-group-invite-btn'),
                      onPressed: () {
                        Navigator.pop(ctx);
                        unawaited(_openJoinGroupInviteDialog());
                      },
                      icon: const Icon(Icons.qr_code_scanner_rounded, size: 16),
                      label: Text(
                        widget.store.strings.t('邀请码入群', 'Join by Invite Code'),
                      ),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(widget.store.strings.t('取消', 'Cancel')),
                    ),
                    FilledButton(
                      key: const Key('new-conv-confirm'),
                      onPressed: () => Navigator.pop(ctx, (
                        titleCtrl.text.trim(),
                        targetCtrl.text
                            .split(RegExp(r'[\s,]+'))
                            .map((s) => s.trim())
                            .where((s) => s.isNotEmpty)
                            .toList(growable: false),
                        preset,
                      )),
                      child: Text(widget.store.strings.t('确定', 'OK')),
                    ),
                  ],
                ),
              );
            },
          ),
    );

    if (submitted == null ||
        !mounted ||
        ctrl.activeAccount?.accountId != targetAccountId ||
        ctrl.isAccountLocked) {
      return;
    }
    final (title, invitees, selectedPreset) = submitted;
    if (selectedPreset == 'expedition') {
      final ticket = await ctrl.startExpedition(
        title.isEmpty ? '户外小队' : title,
        const Duration(hours: 24),
      );
      if (ticket == null ||
          !mounted ||
          ctrl.activeAccount?.accountId != targetAccountId) {
        return;
      }
      setState(() => _activeGroupInviteToken = ticket);
      await showDialog<void>(
        context: context,
        builder: (ctx) => WeChatDialog(
          title: ticket.groupTitle,
          icon: Icons.hiking,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              QrCodeView(data: ticket.encode(), size: 222),
              Text(
                widget.store.strings.t(
                  '扫码申请入队 · 24 小时有效。点击聊天中的「+ → 加密投票 → 签到」设置集合点与签到截止时间。',
                  'Scan to join team (valid 24h). Use "+ → Poll → Check-in" in chat to set a rally point and deadline.',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => widget.store.mediaBridge
                  .copySensitiveToClipboard(ticket.encode()),
              child: Text(widget.store.strings.t('复制邀请码', 'Copy Invite Code')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(widget.store.strings.t('完成', 'Done')),
            ),
          ],
        ),
      );
      return;
    }
    final (plane, suite, kind) = switch (selectedPreset) {
      'nip17_dm' => ('nostr', 'nip17', 'direct'),
      'marmot_group' => ('marmot', 'marmot', 'group'),
      'nip28_channel' => ('nostr', 'public', 'channel'),
      'mesh_dm' => ('relaymesh', 'noise', 'direct'),
      'bitchat_dm' => ('bitchat', 'bitchat', 'direct'),
      'mesh_channel' => ('relaymesh', 'public', 'channel'),
      _ => ('bitchat', 'public', 'channel'),
    };
    await ctrl.createConversation(
      plane: plane,
      cryptoSuite: suite,
      kind: kind,
      title: title,
      invitees: invitees,
    );
  }

  Future<void> _openSendAttachmentDialog() async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    final conv = ctrl.selectedConversation;
    if (targetAccountId == null || conv == null) return;
    final consented = await _ensurePublicBroadcastConsent(conv);
    if (!consented ||
        !mounted ||
        ctrl.activeAccount?.accountId != targetAccountId ||
        ctrl.selectedConversationId != conv.conversationId) {
      return;
    }
    var detectedMime = 'application/octet-stream';

    void inferMime(String p) {
      final lower = p.toLowerCase();
      if (lower.endsWith('.png')) {
        detectedMime = 'image/png';
      } else if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) {
        detectedMime = 'image/jpeg';
      } else if (lower.endsWith('.webp')) {
        detectedMime = 'image/webp';
      } else if (lower.endsWith('.gif')) {
        detectedMime = 'image/gif';
      } else if (lower.endsWith('.wav')) {
        detectedMime = 'audio/wav';
      } else if (lower.endsWith('.ogg') || lower.endsWith('.opus')) {
        detectedMime = 'audio/ogg';
      } else if (lower.endsWith('.m4a')) {
        detectedMime = 'audio/mp4';
      } else if (lower.endsWith('.mp4')) {
        detectedMime = 'video/mp4';
      } else if (lower.endsWith('.pdf')) {
        detectedMime = 'application/pdf';
      }
    }

    final pickedTempPaths = <String>{};
    final filePath = await showDialog<String?>(
      context: context,
      builder: (ctx) => DialogResourceScope<TextEditingController>(
        create: TextEditingController.new,
        dispose: (c) => c.dispose(),
        builder: (ctx, pathCtrl) => WeChatDialog(
          title: '发送图片或文件',
          subtitle: '照片和文件将自动端到端加密后发送',
          icon: Icons.attach_file_rounded,
          iconColor: WeChatColors.blueAccent,
          maxWidth: 430,
          content: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('attachment-file-path'),
                  controller: pathCtrl,
                  onChanged: inferMime,
                  decoration: InputDecoration(
                    labelText: widget.store.strings.t('选择文件', 'Select File'),
                    hintText: widget.store.strings.t(
                      '点击右侧选择照片或文档',
                      'Tap Choose to pick a photo or document',
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () async {
                  final picked = await widget.store.mediaBridge
                      .pickAttachmentFile();
                  if (picked != null && picked.contains('relaychat_pick_')) {
                    pickedTempPaths.add(picked);
                  }
                  if (ctx.mounted && picked != null) {
                    pathCtrl.text = picked;
                    inferMime(picked);
                  }
                },
                icon: const Icon(Icons.folder_open_outlined, size: 17),
                label: Text(widget.store.strings.t('选择', 'Choose')),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(widget.store.strings.t('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, pathCtrl.text.trim()),
              child: Text(widget.store.strings.t('发送', 'Send')),
            ),
          ],
        ),
      ),
    );
    var handedToSend = false;
    try {
      if (filePath != null &&
          filePath.isNotEmpty &&
          mounted &&
          ctrl.activeAccount?.accountId == targetAccountId &&
          !ctrl.isAccountLocked &&
          ctrl.selectedConversationId == conv.conversationId) {
        inferMime(filePath);
        final lowerPicked = filePath.toLowerCase();
        final isImg =
            lowerPicked.endsWith('.jpg') ||
            lowerPicked.endsWith('.jpeg') ||
            lowerPicked.endsWith('.png') ||
            lowerPicked.endsWith('.webp') ||
            lowerPicked.endsWith('.gif');
        if (isImg) {
          final preview = await _showImageSendPreviewDialog(filePath);
          if (preview == null ||
              !mounted ||
              ctrl.activeAccount?.accountId != targetAccountId ||
              ctrl.isAccountLocked ||
              ctrl.selectedConversationId != conv.conversationId) {
            return;
          }
          handedToSend = true;
          await _compressAndSendAttachment(
            filePath: filePath,
            targetAccountId: targetAccountId,
            targetConvId: conv.conversationId,
            fallbackMime: detectedMime,
            qualityOverride: preview.quality,
          );
          if (preview.caption.isNotEmpty &&
              mounted &&
              ctrl.activeAccount?.accountId == targetAccountId &&
              !ctrl.isAccountLocked &&
              ctrl.selectedConversationId == conv.conversationId) {
            await ctrl.sendComposerText(preview.caption);
          }
        } else {
          handedToSend = true;
          await _compressAndSendAttachment(
            filePath: filePath,
            targetAccountId: targetAccountId,
            targetConvId: conv.conversationId,
            fallbackMime: detectedMime,
          );
        }
      }
    } finally {
      for (final p in pickedTempPaths) {
        if (!handedToSend || p != filePath) {
          unawaited(widget.store.mediaBridge.scrubTempFile(p));
        }
      }
    }
  }

  Future<void> _recordAndSendVoiceNote() async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    final conv = ctrl.selectedConversation;
    if (targetAccountId == null || conv == null) return;
    final granted = await widget.store.mediaBridge.requestPermissions(
      'microphone',
    );
    if (!granted || !mounted) return;
    final consented = await _ensurePublicBroadcastConsent(conv);
    if (!consented ||
        !mounted ||
        ctrl.activeAccount?.accountId != targetAccountId ||
        ctrl.selectedConversationId != conv.conversationId) {
      return;
    }
    final captured = await widget.store.mediaBridge.captureVoiceNotePcm(
      durationMs: 1800,
    );
    if (!mounted ||
        ctrl.activeAccount?.accountId != targetAccountId ||
        ctrl.isAccountLocked ||
        ctrl.selectedConversationId != conv.conversationId) {
      return;
    }
    await ctrl.sendVoiceNoteMessage(
      pcmBase64: captured.pcmBase64,
      sampleRateHz: 16000,
      durationMs: captured.durationMs,
    );
  }

  Future<void> _startHoldToTalk() async {
    if (_holdRecording) return;
    final ctrl = widget.store.controller;
    final conv = ctrl.selectedConversation;
    if (conv == null || !conv.supportsAttachments || ctrl.busy) return;
    _holdGestureActive = true;
    final granted = await widget.store.mediaBridge.requestPermissions(
      'microphone',
    );
    if (!granted || !mounted || !_holdGestureActive || _holdRecording) return;
    WeChatPlatform.lightImpactHaptic();
    setState(() {
      _holdRecording = true;
      _holdRecordCancelling = false;
      _holdRecordElapsedMs = 0;
    });
    await widget.store.mediaBridge.startInteractiveVoiceRecording();
    _holdRecordTimer?.cancel();
    final recordStepMs = WeChatPlatform.isMobile() ? 150 : 120;
    _holdRecordTimer = Timer.periodic(Duration(milliseconds: recordStepMs), (
      _,
    ) async {
      if (!mounted || !_holdRecording) return;
      final level = await widget.store.mediaBridge.pollVoiceRecordingLevel();
      if (!mounted || !_holdRecording) return;
      _holdRecordElapsedMs = (_holdRecordElapsedMs + recordStepMs).clamp(
        0,
        60000,
      );
      _holdRecordLevels
        ..removeAt(0)
        ..add(level.clamp(0.12, 1.0));
      _recordTick.value++;
    });
  }

  Future<void> _finishHoldToTalk({required bool cancel}) async {
    _holdGestureActive = false;
    if (!_holdRecording) return;
    _holdRecordTimer?.cancel();
    _holdRecordTimer = null;
    final shouldCancel = cancel || _holdRecordCancelling;
    setState(() {
      _holdRecording = false;
      _holdRecordCancelling = false;
    });
    final captured = await widget.store.mediaBridge
        .stopInteractiveVoiceRecording(cancel: shouldCancel);
    if (shouldCancel || captured == null || !mounted) return;
    final ctrl = widget.store.controller;
    final conv = ctrl.selectedConversation;
    if (conv == null || ctrl.isAccountLocked) return;
    final consented = await _ensurePublicBroadcastConsent(conv);
    if (!consented || !mounted) return;
    await ctrl.sendVoiceNoteMessage(
      pcmBase64: captured.pcmBase64,
      sampleRateHz: 16000,
      durationMs: captured.durationMs,
    );
  }

  void _onAppBackgroundedChanged() {
    if (!mounted) return;
    if (widget.store.isAppBackgrounded) {
      // Issue #56: Halt periodic UI timers immediately while backgrounded so
      // mobile CPUs stay in deep sleep instead of waking every 80ms / 1s.
      _ttlCountdownTimer?.cancel();
      _ttlCountdownTimer = null;
      if (_voicePlaybackTimer != null) {
        _voicePlaybackTimer?.cancel();
        _voicePlaybackTimer = null;
        _playingAttachmentId = null;
        _playbackTick.value++;
      }
    } else if (_hasExpiringMessages) {
      _syncTtlCountdownTimer(true);
    }
  }

  void _syncTtlCountdownTimer(bool hasExpiringMessages) {
    _hasExpiringMessages = hasExpiringMessages;
    if (hasExpiringMessages && !widget.store.isAppBackgrounded) {
      _ttlCountdownTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) _ttlTick.value++;
      });
    } else {
      _ttlCountdownTimer?.cancel();
      _ttlCountdownTimer = null;
    }
  }

  void _startVoicePlayback(
    AttachmentSummary att, {
    double startFraction = 0.0,
  }) {
    final path = att.localCachePath;
    if (path == null) return;
    final totalMs = (att.durationMs ?? 1800).clamp(400, 60000);
    final startPosMs = (totalMs * startFraction.clamp(0.0, 0.95)).round();
    final needsPlay = _playingAttachmentId != att.attachmentId;
    final targetSpeed = _voicePlaybackSpeed;
    unawaited(() async {
      final exists = await File(path).exists();
      if (!exists) {
        widget.store.assetCache.markFileMissing(path);
        if (mounted) {
          _stopVoicePlayback();
          unawaited(
            widget.store.controller.downloadAttachment(att.attachmentId),
          );
        }
        return;
      }
      if (needsPlay) {
        // Decrypt `RCAT1` encrypted attachment directly into RAM for playback (Alert #4).
        final decrypted = await widget.store.controller.readAttachmentBytes(
          att.attachmentId,
        );
        if (decrypted != null && decrypted.isNotEmpty) {
          await widget.store.mediaBridge.playAudioBytes(decrypted);
        } else {
          await widget.store.mediaBridge.playAudioFile(path);
        }
      }
      if (startPosMs > 0) {
        await widget.store.mediaBridge.seekAudio(startPosMs);
      }
      if (targetSpeed != 1.0) {
        await widget.store.mediaBridge.setPlaybackSpeed(targetSpeed);
      }
    }());
    _voicePlaybackTimer?.cancel();
    var posMs = startPosMs.toDouble();
    var lastTickAt = DateTime.now();
    setState(() {
      _playingAttachmentId = att.attachmentId;
      _voicePlaybackProgress = startFraction.clamp(0.05, 1.0);
    });
    final playbackStepMs = WeChatPlatform.isMobile() ? 120 : 80;
    _voicePlaybackTimer = Timer.periodic(
      Duration(milliseconds: playbackStepMs),
      (timer) {
        if (!mounted || _playingAttachmentId != att.attachmentId) {
          timer.cancel();
          return;
        }
        final now = DateTime.now();
        final elapsedMs = now.difference(lastTickAt).inMilliseconds;
        lastTickAt = now;
        posMs += elapsedMs * _voicePlaybackSpeed;
        if (posMs >= totalMs) {
          timer.cancel();
          setState(() {
            _playingAttachmentId = null;
            _voicePlaybackProgress = 0.0;
          });
        } else {
          _voicePlaybackProgress = (posMs / totalMs).clamp(0.0, 1.0);
          _playbackTick.value++;
        }
      },
    );
  }

  void _cycleVoicePlaybackSpeed() {
    final next = _voicePlaybackSpeed < 1.25
        ? 1.5
        : _voicePlaybackSpeed < 1.75
        ? 2.0
        : 1.0;
    setState(() => _voicePlaybackSpeed = next);
    unawaited(widget.store.mediaBridge.setPlaybackSpeed(next));
  }

  Future<void> _openMediaGalleryDialog(ConversationSummary conv) async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    bool cancelled() =>
        !mounted ||
        ctrl.isAccountLocked ||
        ctrl.selectedConversationId != conv.conversationId;
    final List<MessageItem> messages;
    try {
      messages = await ctrl.readHistory(
        conv.conversationId,
        attachmentsOnly: true,
        cancelled: cancelled,
      );
    } catch (_) {
      if (mounted && !cancelled()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(s.t('无法读取媒体记录', 'Unable to load media history')),
          ),
        );
      }
      return;
    }
    if (!mounted || cancelled()) return;
    messages.sort((a, b) => b.createdAtMs.compareTo(a.createdAtMs));
    final allAtts = <AttachmentSummary>[
      for (final m in messages)
        if (!m.isRedacted) ...m.attachments,
    ];
    final localBytes = {
      for (final a in allAtts)
        if (a.isDownloaded) a.localCachePath: a.bytes,
    }.values.fold<int>(0, (a, b) => a + b);
    var query = '';
    var tab = 'images';
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final pal = WeChatColors.of(ctx);
          final results = allAtts.where(
            (a) => a.fileName.toLowerCase().contains(query),
          );
          final images = results.where((a) => a.isImage).toList();
          final audios = results.where((a) => a.isAudio).toList();
          final videos = results
              .where((a) => a.mimeType.startsWith('video/'))
              .toList();
          final files = results
              .where(
                (a) =>
                    !a.isImage &&
                    !a.isAudio &&
                    !a.mimeType.startsWith('video/'),
              )
              .toList();
          final activeList = switch (tab) {
            'audio' => audios,
            'video' => videos,
            'files' => files,
            _ => images,
          };
          return WeChatDialog(
            key: const Key('chat-media-gallery-dialog'),
            title: s.t('媒体与文件', 'Media & Files'),
            subtitle:
                '${ctrl.displayTitleForConversation(conv)} · ${s.t('已下载约', 'Downloaded ~')} ${WeChatFormatters.formatBytes(localBytes)}',
            icon: Icons.photo_library_outlined,
            iconColor: WeChatColors.blueAccent,
            maxWidth: 480,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const Key('gallery-filter'),
                  decoration: InputDecoration(
                    hintText: s.t('按文件名筛选', 'Filter by filename'),
                    isDense: true,
                  ),
                  onChanged: (v) =>
                      setModalState(() => query = v.trim().toLowerCase()),
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: WeChatSegmentedControl<String>(
                    options: [
                      WeChatSegmentOption(
                        value: 'video',
                        label: s.t(
                          '视频 (${videos.length})',
                          'Video (${videos.length})',
                        ),
                      ),
                      WeChatSegmentOption(
                        value: 'images',
                        label: s.t(
                          '图片 (${images.length})',
                          'Photos (${images.length})',
                        ),
                      ),
                      WeChatSegmentOption(
                        value: 'audio',
                        label: s.t(
                          '语音 (${audios.length})',
                          'Voice (${audios.length})',
                        ),
                      ),
                      WeChatSegmentOption(
                        value: 'files',
                        label: s.t(
                          '文件 (${files.length})',
                          'Files (${files.length})',
                        ),
                      ),
                    ],
                    selected: tab,
                    onChanged: (v) => setModalState(() => tab = v),
                  ),
                ),
                const SizedBox(height: 14),
                if (activeList.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    child: Center(
                      child: Text(
                        s.t(
                          '当前分类暂无加密媒体记录',
                          'No encrypted media in this category',
                        ),
                        style: TextStyle(color: pal.textSecondary),
                      ),
                    ),
                  )
                else
                  SizedBox(
                    height: math.min(
                      320.0,
                      math.max(72.0, activeList.length * 64.0),
                    ),
                    child: ListView.builder(
                      addAutomaticKeepAlives: false,
                      scrollCacheExtent: const ScrollCacheExtent.pixels(200),
                      itemCount: activeList.length,
                      itemBuilder: (ctx, i) {
                        final att = activeList[i];
                        return Material(
                          color: Colors.transparent,
                          child: ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            leading: WeChatFileTypeBadge(
                              fileName: att.fileName,
                              isImage: att.isImage,
                              size: 36,
                            ),
                            title: Text(
                              att.fileName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              WeChatFormatters.formatBytes(att.bytes),
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (att.isDownloaded &&
                                    (att.url.startsWith('https://') ||
                                        att.url.startsWith('http://')))
                                  IconButton(
                                    key: Key('evict-${att.attachmentId}'),
                                    tooltip: s.t(
                                      '仅清理本地缓存',
                                      'Remove local cache only',
                                    ),
                                    icon: const Icon(
                                      Icons.cleaning_services_outlined,
                                      size: 17,
                                    ),
                                    onPressed: () async {
                                      final confirmed = await showDialog<bool>(
                                        context: ctx,
                                        builder: (dialog) => WeChatDialog(
                                          title: s.t(
                                            '清理本地副本？',
                                            'Remove cached copy?',
                                          ),
                                          icon:
                                              Icons.cleaning_services_outlined,
                                          content: Text(
                                            s.t(
                                              '不删除聊天记录或服务器文件。若服务器文件已经失效，可能无法再次下载。',
                                              'Keeps messages and remote files. If the server copy has expired, downloading again may fail.',
                                            ),
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () =>
                                                  Navigator.pop(dialog),
                                              child: Text(s.t('取消', 'Cancel')),
                                            ),
                                            FilledButton(
                                              onPressed: () =>
                                                  Navigator.pop(dialog, true),
                                              child: Text(
                                                s.t('清理缓存', 'Remove cache'),
                                              ),
                                            ),
                                          ],
                                        ),
                                      );
                                      if (!ctx.mounted ||
                                          confirmed != true ||
                                          cancelled()) {
                                        return;
                                      }
                                      final removed = await ctrl
                                          .evictLocalAttachment(att);
                                      if (!ctx.mounted || cancelled()) return;
                                      if (removed) {
                                        widget.store.assetCache.markFileMissing(
                                          att.localCachePath,
                                        );
                                        Navigator.pop(ctx);
                                      } else {
                                        ScaffoldMessenger.of(ctx).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              s.t(
                                                '文件仍在使用或无法清理',
                                                'File in use or unavailable',
                                              ),
                                            ),
                                          ),
                                        );
                                      }
                                    },
                                  ),
                                if (att.isDownloaded &&
                                    att.localCachePath != null)
                                  IconButton(
                                    key: Key('export-att-${att.attachmentId}'),
                                    tooltip: s.t('保存到下载', 'Save to Downloads'),
                                    icon: const Icon(
                                      Icons.save_alt_rounded,
                                      size: 18,
                                    ),
                                    onPressed: () async {
                                      final out = await widget.store.mediaBridge
                                          .exportFileToDownloads(
                                            att.localCachePath!,
                                            att.fileName,
                                          );
                                      if (ctx.mounted && out != null) {
                                        ScaffoldMessenger.of(ctx).showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              s.t('已导出：$out', 'Saved: $out'),
                                            ),
                                          ),
                                        );
                                      }
                                    },
                                  ),
                                if (att.isImage && att.isDownloaded)
                                  OutlinedButton(
                                    onPressed: () {
                                      Navigator.pop(ctx);
                                      unawaited(_openImageLightbox(att));
                                    },
                                    child: Text(s.t('查看', 'View')),
                                  )
                                else if (att.isAudio && att.isDownloaded)
                                  OutlinedButton(
                                    onPressed: () => _startVoicePlayback(att),
                                    child: Text(s.t('播放', 'Play')),
                                  ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(s.t('关闭', 'Close')),
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _confirmExternalLink(String url) async {
    final s = widget.store.strings;
    final cleanUrl = url.replaceAll(_bidiRunesRe, '').trim();
    final parsed = Uri.tryParse(cleanUrl);
    if (parsed == null ||
        parsed.scheme != 'https' ||
        parsed.host.isEmpty ||
        parsed.userInfo.isNotEmpty) {
      return;
    }
    final host = parsed.host;
    final hasIdnOrConfusable =
        host.toLowerCase().contains('xn--') ||
        host.codeUnits.any((c) => c > 127);
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final pal = WeChatColors.of(ctx);
        return WeChatDialog(
          key: const Key('external-link-dialog'),
          title: s.t('外部链接安全提示', 'External Link Safety Check'),
          icon: hasIdnOrConfusable
              ? Icons.warning_amber_rounded
              : Icons.open_in_new_rounded,
          iconColor: hasIdnOrConfusable
              ? WeChatColors.unreadRed
              : WeChatColors.orangeAccent,
          maxWidth: 440,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t(
                  '为防止钓鱼风险，微联不会自动跳转外部网址。请先核对下方真实目标域名：',
                  'For phishing safety, RelayChat does not auto-open links. Verify the actual destination domain below:',
                ),
                style: TextStyle(
                  fontSize: 13,
                  color: pal.textSecondary,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: hasIdnOrConfusable
                      ? pal.bannerWarnBg
                      : pal.surfaceSubtle,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: hasIdnOrConfusable
                        ? WeChatColors.unreadRed
                        : pal.cardBorder,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('真实目标域名（ASCII/Punycode）：', 'Destination Host:'),
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: pal.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    SelectableText(
                      host,
                      key: const Key('external-link-host'),
                      style: WeChatTypography.mono(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: hasIdnOrConfusable
                            ? WeChatColors.unreadRed
                            : pal.textPrimary,
                      ),
                    ),
                    if (hasIdnOrConfusable) ...[
                      const SizedBox(height: 6),
                      Text(
                        s.t(
                          '⚠️ 警告：该域名包含非 ASCII 或 Punycode (xn--) 字符，可能是视觉同形异义钓鱼仿冒域名！',
                          '⚠️ WARNING: Non-ASCII / Punycode (xn--) domain detected — possible visual homoglyph phishing!',
                        ),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: WeChatColors.unreadRed,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: pal.surfaceSubtle,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: SelectableText(
                  cleanUrl,
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: WeChatColors.linkBlue,
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(s.t('取消', 'Cancel')),
            ),
            FilledButton.icon(
              onPressed: () {
                unawaited(
                  widget.store.mediaBridge.copySensitiveToClipboard(cleanUrl),
                );
                Navigator.pop(ctx);
              },
              icon: const Icon(Icons.copy_rounded, size: 15),
              label: Text(s.t('复制链接', 'Copy URL')),
            ),
          ],
        );
      },
    );
  }

  static final RegExp _richTokenRe = RegExp(
    r'(https://[^\s<>\u0000-\u001F]+|`[^`\n]+`|\*\*[^*\n]+\*\*)',
  );
  // Strip BiDi overrides, isolates, marks (LRM/RLM/ALM), and zero-width spoofing chars (Round-3 #4).
  static final RegExp _bidiRunesRe = RegExp(
    r'[\u200B-\u200F\u061C\u202A-\u202E\u2066-\u2069\uFEFF]',
  );
  static final RegExp _trailingUrlPunctRe = RegExp(r'''[.,)!?;:'"》）】]+$''');

  Future<OfflineLocationCard?> _pickGpx() async {
    final s = widget.store.strings;
    final path = await widget.store.mediaBridge.pickAttachmentFile();
    if (path == null) return null;
    try {
      if (!mounted) return null;
      final points = await OfflineGpx.read(path);
      if (!mounted || widget.store.controller.isAccountLocked) return null;
      return await showDialog<OfflineLocationCard>(
        context: context,
        builder: (ctx) => WeChatDialog(
          title: s.t('选择轨迹点', 'Select GPX point'),
          icon: Icons.route_outlined,
          content: SizedBox(
            width: 380,
            height: 300,
            child: ListView.builder(
              itemCount: points.length,
              itemBuilder: (_, i) {
                final p = points[i];
                return TextButton(
                  onPressed: () => Navigator.pop(ctx, p),
                  child: Text('${i + 1}. ${p.label} ${p.formattedCoords}'),
                );
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(s.t('取消', 'Cancel')),
            ),
          ],
        ),
      );
    } on Exception {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t(
                '无法读取 GPX（最多 4 MiB，2 万个点）',
                'Invalid GPX (max 4 MiB, 20,000 points)',
              ),
            ),
          ),
        );
      }
      return null;
    } finally {
      if (path.contains('relaychat_pick_')) {
        unawaited(widget.store.mediaBridge.scrubTempFile(path));
      }
    }
  }

  Future<void> _openSendLocationDialog() async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final target = ctrl.selectedConversation;
    final account = ctrl.activeAccount;
    if (target == null ||
        !await _ensurePublicBroadcastConsent(target) ||
        !mounted) {
      return;
    }
    final payload = await showDialog<(double, double, String)?>(
      context: context,
      builder: (ctx) =>
          DialogResourceScope<
            (
              TextEditingController,
              TextEditingController,
              TextEditingController,
            )
          >(
            create: () => (
              TextEditingController(),
              TextEditingController(),
              TextEditingController(),
            ),
            dispose: (r) {
              r.$1.dispose();
              r.$2.dispose();
              r.$3.dispose();
            },
            builder: (ctx, ctrls) {
              final (latCtrl, lonCtrl, labelCtrl) = ctrls;
              return WeChatDialog(
                key: const Key('send-location-dialog'),
                title: s.t('发送离线位置坐标', 'Send Offline Coordinates'),
                icon: Icons.location_on_outlined,
                iconColor: WeChatColors.brandGreen,
                maxWidth: 420,
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      s.t(
                        '平时照片默认抹除 GPS，如需在户外/应急时主动分享坐标，请手动确认发送（零地图联网追踪）：',
                        'Photos strip GPS by default. Explicitly share offline coordinates here with zero external map API calls:',
                      ),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: WeChatColors.of(ctx).textSecondary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('location-lat-input'),
                            controller: latCtrl,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                              signed: true,
                            ),
                            decoration: InputDecoration(
                              labelText: s.t('纬度', 'Latitude'),
                              hintText: '37.77490',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            key: const Key('location-lon-input'),
                            controller: lonCtrl,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                              signed: true,
                            ),
                            decoration: InputDecoration(
                              labelText: s.t('经度', 'Longitude'),
                              hintText: '-122.41940',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    TextButton.icon(
                      key: const Key('location-offline-map'),
                      onPressed: () async {
                        final point = await showOfflineMap(ctx, widget.store);
                        if (!ctx.mounted || point == null) return;
                        latCtrl.text = point.latitude.toString();
                        lonCtrl.text = point.longitude.toString();
                        labelCtrl.text = point.label;
                      },
                      icon: const Icon(Icons.map_outlined, size: 16),
                      label: Text(s.t('在离线地图选择', 'Choose on offline map')),
                    ),
                    TextButton.icon(
                      key: const Key('location-gpx-import'),
                      onPressed: () async {
                        final point = await _pickGpx();
                        if (point == null || !ctx.mounted) return;
                        latCtrl.text = point.latitude.toString();
                        lonCtrl.text = point.longitude.toString();
                        labelCtrl.text = point.label;
                      },
                      icon: const Icon(Icons.route_outlined, size: 16),
                      label: Text(s.t('从 GPX 选择坐标', 'Choose from GPX')),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        key: const Key('location-gps-btn'),
                        icon: const Icon(Icons.my_location_rounded, size: 16),
                        label: Text(
                          s.t('获取离线 GPS 坐标', 'Fill Offline GPS'),
                          style: const TextStyle(fontSize: 12.5),
                        ),
                        onPressed: () async {
                          final loc = await widget.store.mediaBridge
                              .getOfflineLocation();
                          if (!ctx.mounted) return;
                          if (loc != null) {
                            latCtrl.text = loc.lat.toStringAsFixed(5);
                            lonCtrl.text = loc.lon.toStringAsFixed(5);
                          } else {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(
                                content: Text(
                                  s.t(
                                    '无法获取 GPS 定位，可手动填写坐标',
                                    'Offline GPS unavailable; enter coordinates manually',
                                  ),
                                ),
                              ),
                            );
                          }
                        },
                      ),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      key: const Key('location-label-input'),
                      controller: labelCtrl,
                      decoration: InputDecoration(
                        labelText: s.t('地点备注（可选）', 'Label (optional)'),
                        hintText: s.t('例如：大本营 / 集合点', 'e.g. Base Camp'),
                        isDense: true,
                      ),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(s.t('取消', 'Cancel')),
                  ),
                  FilledButton(
                    key: const Key('location-confirm-send-btn'),
                    onPressed: () {
                      final lat = double.tryParse(latCtrl.text.trim());
                      final lon = double.tryParse(lonCtrl.text.trim());
                      if (lat == null ||
                          lon == null ||
                          !lat.isFinite ||
                          !lon.isFinite ||
                          lat < -90 ||
                          lat > 90 ||
                          lon < -180 ||
                          lon > 180) {
                        Navigator.pop(ctx);
                        return;
                      }
                      Navigator.pop(ctx, (lat, lon, labelCtrl.text.trim()));
                    },
                    child: Text(s.t('发送坐标卡', 'Send Coordinates')),
                  ),
                ],
              );
            },
          ),
    );
    if (payload == null ||
        !mounted ||
        ctrl.isAccountLocked ||
        ctrl.activeAccount?.accountId != account?.accountId ||
        ctrl.selectedConversationId != target.conversationId) {
      return;
    }
    await ctrl.sendOfflineLocationCard(
      lat: payload.$1,
      lon: payload.$2,
      label: payload.$3,
    );
  }

  Widget _buildStructuredOrRichMessageBody(
    BuildContext context,
    MessageItem msg, {
    required Color textColor,
    required bool outgoing,
  }) {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final pal = WeChatColors.of(context);
    final raw = msg.displayText;

    if (!msg.isRedacted) {
      final nonce = RelayChatController.joinNonce(msg);
      if (nonce != null && ctrl.selectedConversation?.cryptoSuite == 'nip17') {
        return TextButton.icon(
          icon: const Icon(Icons.group_add_outlined),
          label: Text(
            outgoing
                ? s.t('入群申请', 'Admission request')
                : s.t('审核入群申请', 'Review admission request'),
          ),
          onPressed: outgoing
              ? null
              : () async {
                  final token = await ctrl.issuedInvite(nonce);
                  if (!context.mounted) return;
                  if (token == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(s.t('邀请码已失效', 'Invite unavailable')),
                      ),
                    );
                    return;
                  }
                  final approved = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => WeChatDialog(
                      title: s.t(
                        '批准加入 ${token.groupTitle}？',
                        'Admit to ${token.groupTitle}?',
                      ),
                      icon: Icons.group_add_outlined,
                      content: SelectableText(msg.senderExternalId),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: Text(s.t('取消', 'Cancel')),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: Text(s.t('批准', 'Approve')),
                        ),
                      ],
                    ),
                  );
                  if (approved != true || !context.mounted) return;
                  final ok = await ctrl.approveGroupRequest(msg);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          ok
                              ? s.t('已添加成员', 'Member added')
                              : s.t(
                                  '未添加，请检查权限和剩余名额',
                                  'Not added. Check permissions and quota.',
                                ),
                        ),
                      ),
                    );
                  }
                },
        );
      }
      final poll = EncryptedPollCard.tryParse(raw);
      if (poll != null &&
          ctrl.selectedConversation?.encryptionEnabled == true) {
        final tally = ctrl.tallyPollVotes(msg.conversationId, poll);
        final myVotes = tally.mySelections;
        return Container(
          key: Key('poll-card-${poll.pollId}'),
          width: 268,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: pal.surface,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: pal.cardBorder, width: 0.8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.poll_outlined, size: 16, color: pal.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      poll.question,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: pal.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < poll.options.length; i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: InkWell(
                    key: Key('poll-opt-${poll.pollId}-$i'),
                    borderRadius: BorderRadius.circular(6),
                    onTap: poll.closed
                        ? null
                        : () {
                            final next = poll.multiSelect
                                ? (myVotes.contains(i)
                                      ? myVotes.where((v) => v != i).toList()
                                      : [...myVotes, i])
                                : <int>[i];
                            if (next.isEmpty) return;
                            unawaited(
                              ctrl.voteOnEncryptedPoll(
                                pollId: poll.pollId,
                                selectedOptions: next,
                              ),
                            );
                          },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: myVotes.contains(i)
                            ? pal.chipSelectedBg
                            : pal.surfaceSubtle,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: myVotes.contains(i)
                              ? pal.accent
                              : pal.cardBorder,
                          width: 0.7,
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            myVotes.contains(i)
                                ? Icons.check_circle_rounded
                                : Icons.radio_button_unchecked,
                            size: 15,
                            color: myVotes.contains(i)
                                ? pal.accent
                                : pal.textHint,
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              poll.options[i],
                              style: TextStyle(
                                fontSize: 13,
                                color: pal.textPrimary,
                              ),
                            ),
                          ),
                          Text(
                            '${tally.counts[i]}',
                            key: Key('poll-count-${poll.pollId}-$i'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: pal.textSecondary,
                              fontFeatures: WeChatTypography.tabular,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (poll.deadlineMs != null)
                Text(
                  poll.closed
                      ? s.t('签到已结束', 'Check-in closed')
                      : '${s.t("截止", "Until")} ${DateTime.fromMillisecondsSinceEpoch(poll.deadlineMs!).toString().substring(0, 16)}',
                ),
              if (poll.purpose == 'checkin' &&
                  !poll.closed &&
                  ctrl.selectedConversation?.isMarmotGroup == true)
                TextButton.icon(
                  key: Key('team-status-${poll.pollId}'),
                  icon: const Icon(Icons.share_location, size: 16),
                  label: Text(s.t('分享位置或电量', 'Share position or battery')),
                  onPressed: () => _shareTeamStatus(msg, poll),
                ),
              if (poll.purpose != 'poll')
                for (final entry in tally.respondents.entries)
                  Text(
                    '${ctrl.displayNameForPeer(entry.key)} · ${poll.options[entry.value]}',
                    style: TextStyle(fontSize: 12, color: pal.textSecondary),
                  ),
              if (poll.purpose != 'poll')
                TextButton(
                  child: Text(s.t('查看完整回应名单', 'Review all responses')),
                  onPressed: () async {
                    final cid = msg.conversationId;
                    final all = await ctrl.allResponses(cid, poll);
                    if (!context.mounted ||
                        ctrl.selectedConversationId != cid ||
                        ctrl.isAccountLocked) {
                      return;
                    }
                    final members = ctrl
                        .membersFor(cid)
                        .where(
                          (m) =>
                              const {'join', 'active'}.contains(m.membership),
                        );
                    final names = [
                      for (final m in members)
                        '${ctrl.displayNameForPeer(m.externalId)} · ${switch (all.respondents[m.externalId.toLowerCase()]) {
                          final int index => poll.options[index],
                          null => s.t("未回应", "No response"),
                        }}',
                    ];
                    await showDialog<void>(
                      context: context,
                      builder: (ctx) => WeChatDialog(
                        title: poll.question,
                        icon: Icons.checklist,
                        content: SizedBox(
                          width: 380,
                          height: 260,
                          child: ListView.builder(
                            itemCount: names.length,
                            itemBuilder: (_, i) => Padding(
                              padding: const EdgeInsets.all(6),
                              child: Text(names[i]),
                            ),
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx),
                            child: Text(s.t('关闭', 'Close')),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              Text(
                poll.purpose != 'poll'
                    ? s.t(
                        '当前记录中 ${tally.totalVoters} 人回应',
                        '${tally.totalVoters} responses in loaded history',
                      )
                    : s.t(
                        '${tally.totalVoters} 人已投票 · ${poll.multiSelect ? "多选" : "单选"} · E2EE',
                        '${tally.totalVoters} voter(s) · ${poll.multiSelect ? "Multi" : "Single"} · E2EE',
                      ),
                style: TextStyle(fontSize: 11, color: pal.textHint),
              ),
            ],
          ),
        );
      }

      final sos = SosBroadcastCard.tryParse(raw);
      if (sos != null) {
        return Container(
          key: Key('sos-card-${msg.messageId}'),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: WeChatColors.unreadRed.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: WeChatColors.unreadRed.withValues(alpha: 0.55),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.sos_rounded,
                    size: 18,
                    color: WeChatColors.unreadRed,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    s.t('紧急 SOS 求救广播', 'EMERGENCY SOS BROADCAST'),
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: WeChatColors.unreadRed,
                    ),
                  ),
                ],
              ),
              if (sos.note.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  sos.note,
                  style: TextStyle(fontSize: 14, color: textColor),
                ),
              ],
              if (sos.hasCoords) ...[
                const SizedBox(height: 6),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.my_location_rounded,
                      size: 14,
                      color: WeChatColors.unreadRed,
                    ),
                    const SizedBox(width: 4),
                    Flexible(
                      child: SelectableText(
                        sos.formattedCoords,
                        style: WeChatTypography.mono(
                          fontSize: 12,
                          color: textColor,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: () => unawaited(
                        widget.store.mediaBridge.copySensitiveToClipboard(
                          sos.formattedCoords,
                        ),
                      ),
                      child: Icon(
                        Icons.copy_rounded,
                        size: 14,
                        color: textColor,
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        );
      }

      final loc = OfflineLocationCard.tryParse(raw);
      if (loc != null) {
        return Container(
          key: Key('loc-card-${msg.messageId}'),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: pal.isDark ? 0.22 : 0.05),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.location_on_rounded,
                    size: 16,
                    color: WeChatColors.brandGreen,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      loc.label.isNotEmpty
                          ? loc.label
                          : s.t('离线位置坐标', 'Offline Coordinates'),
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: textColor,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: SelectableText(
                      loc.formattedCoords,
                      style: WeChatTypography.mono(
                        fontSize: 12,
                        color: textColor,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  InkWell(
                    onTap: () => unawaited(
                      widget.store.mediaBridge.copySensitiveToClipboard(
                        loc.formattedCoords,
                      ),
                    ),
                    child: Icon(Icons.copy_rounded, size: 14, color: textColor),
                  ),
                  TextButton(
                    onPressed: () => widget.store.mediaBridge
                        .copySensitiveToClipboard(OfflineGpx.waypoint(loc)),
                    child: Text(s.t('复制 GPX', 'Copy GPX')),
                  ),
                ],
              ),
              TextButton.icon(
                onPressed: () =>
                    showOfflineMap(context, widget.store, initial: loc),
                icon: const Icon(Icons.map_outlined, size: 16),
                label: Text(s.t('查看离线地图', 'View offline map')),
              ),
              TextButton.icon(
                key: Key('bearing-${msg.messageId}'),
                icon: const Icon(Icons.explore_outlined, size: 16),
                label: Text(s.t('离线测距与方位', 'Distance and bearing')),
                onPressed: () async {
                  final fix = await widget.store.mediaBridge
                      .getOfflineLocation();
                  if (!context.mounted || ctrl.isAccountLocked) return;
                  final vector = fix == null
                      ? null
                      : loc.from(fix.lat, fix.lon);
                  final direction = vector?.bearing?.toStringAsFixed(0);
                  final accuracy = fix?.accuracyM?.toStringAsFixed(0);
                  await showDialog<void>(
                    context: context,
                    builder: (ctx) => WeChatDialog(
                      title: s.t('直线距离 · 非导航路线', 'Straight line, not a route'),
                      icon: Icons.explore_outlined,
                      content: Text(
                        vector == null
                            ? s.t(
                                '无法获取定位，请检查权限和 GPS',
                                'Check location permission and GPS',
                              )
                            : '${vector.meters.round()} m${direction == null ? "" : " · $direction° ${s.t("真北", "true")}"}${accuracy == null ? "" : " (±$accuracy m)"}',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: Text(s.t('关闭', 'Close')),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ),
        );
      }

      final card = ApprovalActionCard.tryParse(raw);
      if (card != null) {
        final trusted = ctrl.isTrustedSender(msg.senderExternalId);
        return Container(
          key: Key('action-card-${msg.messageId}'),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: pal.isDark ? 0.24 : 0.05),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: WeChatColors.blueAccent.withValues(alpha: 0.4),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.bolt_rounded,
                    size: 16,
                    color: WeChatColors.blueAccent,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      card.title,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: textColor,
                      ),
                    ),
                  ),
                ],
              ),
              if (card.summary.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  card.summary,
                  style: TextStyle(fontSize: 13, color: textColor),
                ),
              ],
              const SizedBox(height: 8),
              if (trusted)
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    FilledButton(
                      key: Key('action-card-approve-${card.requestId}'),
                      onPressed: ctrl.busy
                          ? null
                          : () => unawaited(
                              _confirmActionCardResponse(card, approved: true),
                            ),
                      // Prefix fixed semantic verb so remote labels cannot disguise APPROVE as Cancel (Round-3 #1).
                      child: Text(
                        s.t(
                          '批准 (${card.approveLabel})',
                          'APPROVE (${card.approveLabel})',
                        ),
                      ),
                    ),
                    OutlinedButton(
                      key: Key('action-card-reject-${card.requestId}'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: pal.textPrimary,
                        backgroundColor: pal.surface,
                        side: BorderSide(color: pal.cardBorder),
                      ),
                      onPressed: ctrl.busy
                          ? null
                          : () => unawaited(
                              _confirmActionCardResponse(card, approved: false),
                            ),
                      child: Text(
                        s.t(
                          '拒绝 (${card.rejectLabel})',
                          'REJECT (${card.rejectLabel})',
                        ),
                      ),
                    ),
                  ],
                )
              else
                Text(
                  s.t(
                    '（仅当面扫码/安全码验真联系人可启用审批按钮，当前已禁用防钓鱼）',
                    '(Only cryptographically verified contacts can trigger approval actions — disabled)',
                  ),
                  style: TextStyle(fontSize: 11.5, color: pal.textSecondary),
                ),
            ],
          ),
        );
      }
    }

    return _buildRichMessageText(
      context,
      raw,
      textColor: textColor,
      outgoing: outgoing,
    );
  }

  Future<void> _confirmActionCardResponse(
    ApprovalActionCard card, {
    required bool approved,
  }) async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final exactPayload =
        '${approved ? "APPROVE" : "REJECT"}:${card.requestId} (${card.title})';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final pal = WeChatColors.of(ctx);
        return WeChatDialog(
          key: const Key('action-card-confirm-dialog'),
          title: approved
              ? s.t('二次确认：发送批准指令', 'Confirm Approval Command')
              : s.t('二次确认：发送拒绝指令', 'Confirm Rejection Command'),
          icon: approved ? Icons.verified_outlined : Icons.block_outlined,
          iconColor: approved
              ? WeChatColors.orangeAccent
              : WeChatColors.unreadRed,
          maxWidth: 420,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t(
                  '请核对即将以您的身份签名发送的精确指令原文：',
                  'Verify the exact signed command that will be sent:',
                ),
                style: TextStyle(fontSize: 13, color: pal.textSecondary),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: pal.surfaceSubtle,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  exactPayload,
                  style: WeChatTypography.mono(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: pal.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(s.t('取消', 'Cancel')),
            ),
            FilledButton(
              key: const Key('action-card-confirm-send-btn'),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                approved
                    ? s.t('确认发送批准', 'Confirm APPROVE')
                    : s.t('确认发送拒绝', 'Confirm REJECT'),
              ),
            ),
          ],
        );
      },
    );
    if (confirmed == true && mounted && !ctrl.isAccountLocked) {
      await ctrl.respondToActionCard(card, approved: approved);
    }
  }

  Widget _buildRichMessageText(
    BuildContext context,
    String text, {
    required Color textColor,
    required bool outgoing,
  }) {
    final ctrl = widget.store.controller;
    final conv = ctrl.selectedConversation;
    final disableLinks =
        conv != null && ctrl.isConversationMessageRequest(conv);
    final matches = _richTokenRe.allMatches(text);
    if (matches.isEmpty) {
      final platform = Theme.of(context).platform;
      final isWideDesktop =
          MediaQuery.sizeOf(context).width >=
              WeChatLayout.desktopSplitBreakpoint &&
          platform != TargetPlatform.android &&
          platform != TargetPlatform.iOS;
      final style = TextStyle(fontSize: 15, height: 1.4, color: textColor);
      if (isWideDesktop) {
        return SelectableText(text, style: style);
      }
      return Text(text, style: style);
    }
    final pal = WeChatColors.of(context);
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final m in matches) {
      if (m.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, m.start)));
      }
      final tok = m.group(0)!;
      if (tok.startsWith('https://')) {
        final trailingMatch = _trailingUrlPunctRe.firstMatch(tok);
        final rawUrl = trailingMatch == null
            ? tok
            : tok.substring(0, trailingMatch.start);
        final trailingPunct = trailingMatch?.group(0) ?? '';
        final safeUrl = rawUrl.replaceAll(_bidiRunesRe, '');
        final parsedUri = Uri.tryParse(safeUrl);
        // Never make URLs clickable in unaccepted Message Requests or when userInfo@ spoofing is present (Round-3 #4).
        if (!disableLinks &&
            parsedUri != null &&
            parsedUri.scheme == 'https' &&
            parsedUri.host.isNotEmpty &&
            parsedUri.userInfo.isEmpty) {
          spans.add(
            WidgetSpan(
              alignment: PlaceholderAlignment.baseline,
              baseline: TextBaseline.alphabetic,
              child: GestureDetector(
                onTap: () => unawaited(_confirmExternalLink(safeUrl)),
                child: Text(
                  safeUrl,
                  style: TextStyle(
                    fontSize: 15,
                    height: 1.4,
                    color: outgoing && pal.isDark
                        ? const Color(0xFFD6F9E5)
                        : WeChatColors.linkBlue,
                    decoration: TextDecoration.underline,
                  ),
                ),
              ),
            ),
          );
        } else {
          spans.add(TextSpan(text: rawUrl));
        }
        if (trailingPunct.isNotEmpty) {
          spans.add(TextSpan(text: trailingPunct));
        }
      } else if (tok.startsWith('`') && tok.endsWith('`') && tok.length > 2) {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: pal.isDark ? 0.28 : 0.08),
                borderRadius: BorderRadius.circular(5),
              ),
              child: Text(
                tok.substring(1, tok.length - 1),
                style: WeChatTypography.mono(fontSize: 13.5, color: textColor),
              ),
            ),
          ),
        );
      } else if (tok.startsWith('**') && tok.endsWith('**') && tok.length > 4) {
        spans.add(
          TextSpan(
            text: tok.substring(2, tok.length - 2),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
        );
      } else {
        spans.add(TextSpan(text: tok));
      }
      cursor = m.end;
    }
    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }
    return Text.rich(
      TextSpan(
        style: TextStyle(fontSize: 15, height: 1.4, color: textColor),
        children: spans,
      ),
    );
  }

  /// Issue #39: One-tap in-chat setup sheet when the user taps "Transcribe" on
  /// a voice note before downloading an offline voice pack.
  Future<void> _showVoicePackSetupSheet(
    BuildContext context,
    AttachmentSummary att,
  ) async {
    final s = widget.store.strings;
    final pal = WeChatColors.of(context);
    var selectedModel = widget.store.offlineAsrModel;
    final confirmed = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: pal.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final isLight = selectedModel == SenseVoiceSmallSpec.modelId;
          final sizeLabel = isLight
              ? SenseVoiceSmallSpec.sizeLabel
              : CohereTranscribeNanoSpec.sizeLabel;
          return SafeArea(
            child: Padding(
              key: const Key('voice-pack-setup-sheet'),
              padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.graphic_eq_rounded,
                        size: 20,
                        color: pal.accent,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t('开启离线语音转文字', 'Enable Offline Voice-to-Text'),
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: pal.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    s.t(
                      '首次使用需下载离线语音包。下载后完全在本机识别，断网可用，语音永不上传云端。',
                      'Download an offline voice pack once. Runs 100% locally with zero cloud uploads, even offline.',
                    ),
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.4,
                      color: pal.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: WeChatSegmentedControl<String>(
                      key: const Key('voice-pack-sheet-model-segmented'),
                      selected: selectedModel,
                      onChanged: (v) => setSheetState(() => selectedModel = v),
                      options: [
                        WeChatSegmentOption(
                          value: SenseVoiceSmallSpec.modelId,
                          label: s.t('轻量极速 (228M)', 'Fast (228M)'),
                        ),
                        WeChatSegmentOption(
                          value: CohereTranscribeNanoSpec.modelId,
                          label: s.t('高清多语 (339M)', 'HQ (339M)'),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    isLight
                        ? s.t(
                            '推荐手机 · 识别快、省电，支持中文 / 粤语 / 英语 / 日韩',
                            'Recommended for mobile · Fast & battery-friendly (ZH/YUE/EN/JA/KO)',
                          )
                        : s.t(
                            '推荐电脑 · 识别更准，支持 14 种常用语言',
                            'Recommended for desktop · Higher accuracy across 14 languages',
                          ),
                    style: TextStyle(fontSize: 12, color: pal.textSecondary),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: Text(s.t('稍后再说', 'Later')),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        flex: 2,
                        child: FilledButton.icon(
                          key: const Key('voice-pack-download-transcribe-btn'),
                          onPressed: () => Navigator.pop(ctx, selectedModel),
                          icon: const Icon(Icons.download_rounded, size: 17),
                          label: Text(
                            s.t(
                              '下载 ($sizeLabel) 并转写',
                              'Download ($sizeLabel) & Transcribe',
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (confirmed != null && mounted) {
      final transport = await widget.store.mediaBridge.getNetworkTransport();
      if (transport == 'cellular' && context.mounted) {
        final sizeLabel = confirmed == SenseVoiceSmallSpec.modelId
            ? SenseVoiceSmallSpec.sizeLabel
            : CohereTranscribeNanoSpec.sizeLabel;
        final okCell = await showDialog<bool>(
          context: context,
          builder: (ctx) => WeChatDialog(
            key: const Key('cellular-download-confirm-dialog'),
            title: s.t('当前使用移动数据网络', 'Using Cellular Data'),
            icon: Icons.signal_cellular_alt_rounded,
            content: Text(
              s.t(
                '下载离线语音包约需消耗 $sizeLabel 移动流量，建议连接 Wi-Fi 后下载。仍要继续吗？',
                'Downloading this offline voice pack uses about $sizeLabel of cellular data. Continue anyway?',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(s.t('连接 Wi-Fi 再下', 'Wait for Wi-Fi')),
              ),
              FilledButton(
                key: const Key('cellular-download-confirm-btn'),
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(s.t('继续下载', 'Download Anyway')),
              ),
            ],
          ),
        );
        if (okCell != true || !mounted) return;
      }
      unawaited(
        widget.store.downloadModelAndTranscribe(att, modelId: confirmed),
      );
    }
  }

  /// Issue #49: Keyboard-driven Ctrl/Cmd+K quick conversation switcher palette.
  Future<void> _openQuickChatSwitcher() async {
    if (!mounted) return;
    final ctrl = widget.store.controller;
    final chosenId = await showDialog<String>(
      context: context,
      builder: (_) => _QuickChatSwitcherDialog(
        controller: ctrl,
        strings: widget.store.strings,
      ),
    );
    if (chosenId != null && mounted) {
      await ctrl.selectConversation(chosenId);
    }
  }

  void _stopVoicePlayback() {
    _voicePlaybackTimer?.cancel();
    _voicePlaybackTimer = null;
    unawaited(widget.store.mediaBridge.stopAudioPlayback());
    if (_playingAttachmentId != null && mounted) {
      setState(() {
        _playingAttachmentId = null;
        _voicePlaybackProgress = 0.0;
      });
    }
  }

  static const List<String> _quickReactionEmojis = <String>[
    '👍',
    '❤️',
    '😂',
    '🔥',
    '🙏',
    '✅',
  ];

  Future<void> _openMessageActionSheet(
    BuildContext context,
    ConversationSummary conv,
    MessageItem msg, {
    required bool outgoing,
  }) async {
    if (msg.isRedacted) return;
    final ctrl = widget.store.controller;
    final s = widget.store.strings;
    final pal = WeChatColors.of(context);
    WeChatPlatform.selectionHaptic();
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: pal.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          key: Key('msg-action-sheet-${msg.messageId}'),
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: [
                  for (final emoji in _quickReactionEmojis)
                    InkWell(
                      key: Key('quick-react-${msg.messageId}-$emoji'),
                      borderRadius: BorderRadius.circular(20),
                      onTap: () => Navigator.pop(ctx, 'react:$emoji'),
                      child: Container(
                        width: 42,
                        height: 42,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: pal.surfaceSubtle,
                          shape: BoxShape.circle,
                        ),
                        child: Text(
                          emoji,
                          style: const TextStyle(fontSize: 20),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Divider(height: 1, thickness: 0.6, color: pal.divider),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _buildSheetActionChip(
                    ctx,
                    pal,
                    key: Key('sheet-reply-${msg.messageId}'),
                    icon: Icons.reply_rounded,
                    label: s.t('引用', 'Reply'),
                    value: 'reply',
                  ),
                  if (msg.displayText.isNotEmpty)
                    _buildSheetActionChip(
                      ctx,
                      pal,
                      key: Key('sheet-copy-${msg.messageId}'),
                      icon: Icons.copy_rounded,
                      label: s.t('复制', 'Copy'),
                      value: 'copy',
                    ),
                  _buildSheetActionChip(
                    ctx,
                    pal,
                    key: Key('sheet-share-${msg.messageId}'),
                    icon: Icons.forward_to_inbox_outlined,
                    label: s.t('转发', 'Forward'),
                    value: 'share',
                  ),
                  _buildSheetActionChip(
                    ctx,
                    pal,
                    key: Key('sheet-star-${msg.messageId}'),
                    icon: ctrl.isMessageStarred(msg.messageId)
                        ? Icons.star_rounded
                        : Icons.star_outline_rounded,
                    label: ctrl.isMessageStarred(msg.messageId)
                        ? s.t('取消收藏', 'Unstar')
                        : s.t('收藏', 'Star'),
                    value: 'star_message',
                  ),
                  _buildSheetActionChip(
                    ctx,
                    pal,
                    key: Key('sheet-pin-${msg.messageId}'),
                    icon: Icons.push_pin_outlined,
                    label: s.t('置顶', 'Pin'),
                    value: 'pin_message',
                  ),
                  _buildSheetActionChip(
                    ctx,
                    pal,
                    key: Key('sheet-remind-${msg.messageId}'),
                    icon: ctrl.hasReminder(msg.messageId)
                        ? Icons.alarm_on
                        : Icons.alarm_add,
                    label: s.t('提醒', 'Remind'),
                    value: 'remind',
                  ),
                  _buildSheetActionChip(
                    ctx,
                    pal,
                    key: Key('sheet-select-${msg.messageId}'),
                    icon: Icons.checklist_rounded,
                    label: s.t('多选', 'Select'),
                    value: 'multi_select',
                  ),
                  if (outgoing) ...[
                    _buildSheetActionChip(
                      ctx,
                      pal,
                      key: Key('sheet-edit-${msg.messageId}'),
                      icon: Icons.edit_outlined,
                      label: s.t('编辑', 'Edit'),
                      value: 'edit',
                    ),
                    _buildSheetActionChip(
                      ctx,
                      pal,
                      key: Key('sheet-redact-${msg.messageId}'),
                      icon: Icons.undo_rounded,
                      label: s.t('撤回', 'Recall'),
                      value: 'redact',
                      destructive: true,
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    _dispatchMessageAction(conv, msg, action);
  }

  Widget _buildSheetActionChip(
    BuildContext ctx,
    WeChatSurfaceColors pal, {
    Key? key,
    required IconData icon,
    required String label,
    required String value,
    bool destructive = false,
  }) {
    final fg = destructive ? WeChatColors.unreadRed : pal.textPrimary;
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(8),
      onTap: () => Navigator.pop(ctx, value),
      child: Container(
        width: 72,
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        decoration: BoxDecoration(
          color: pal.surfaceSubtle,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 20, color: fg),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: fg),
            ),
          ],
        ),
      ),
    );
  }

  void _dispatchMessageAction(
    ConversationSummary conv,
    MessageItem msg,
    String action,
  ) {
    final ctrl = widget.store.controller;
    final s = widget.store.strings;
    if (action.startsWith('react:')) {
      ctrl.toggleReaction(msg.messageId, action.substring(6));
      return;
    }
    switch (action) {
      case 'reply':
        ctrl.setReplyingTo(msg);
        _composerFocus.requestFocus();
      case 'copy':
        unawaited(
          widget.store.mediaBridge.copySensitiveToClipboard(msg.displayText),
        );
        _showToast(
          s.t('已复制消息文本（45秒后自动清除）', 'Message copied (auto-clears in 45s)'),
        );
      case 'react_fire':
        ctrl.toggleReaction(msg.messageId, '🔥');
      case 'react_like':
        ctrl.toggleReaction(msg.messageId, '👍');
      case 'pin_message':
        unawaited(ctrl.setPinnedMessage(conv.conversationId, msg.messageId));
        _showToast(s.t('已置顶该消息', 'Message pinned'));
      case 'star_message':
        final wasStarred = ctrl.isMessageStarred(msg.messageId);
        unawaited(ctrl.toggleStarMessage(conv.conversationId, msg.messageId));
        _showToast(
          wasStarred
              ? s.t('已取消收藏', 'Removed from Favorites')
              : s.t('已加入收藏', 'Saved to Favorites'),
        );
      case 'remind':
        unawaited(_remind(msg));
      case 'multi_select':
        setState(() {
          _multiSelectMode = true;
          _selectedMessageIds.add(msg.messageId);
        });
      case 'edit':
        ctrl.setEditingMessage(msg);
        final body = msg.decryptedBody ?? '';
        _composerEditingMessageBody = body;
        _composerCtrl.text = body;
      case 'share':
        unawaited(_openShareCrossPlaneDialog(msg));
      case 'redact':
        ctrl.redactMessage(msg.messageId);
    }
  }

  Future<void> _openConversationContextMenu(
    BuildContext context,
    ConversationSummary conv, {
    required int unifiedUnread,
    Offset? globalPos,
  }) async {
    final ctrl = widget.store.controller;
    final s = widget.store.strings;
    WeChatPlatform.selectionHaptic();
    String? action;
    if (globalPos != null) {
      action = await showMenu<String>(
        context: context,
        position: RelativeRect.fromLTRB(
          globalPos.dx,
          globalPos.dy,
          globalPos.dx,
          globalPos.dy,
        ),
        items: [
          if (unifiedUnread > 0)
            PopupMenuItem(
              key: Key('conv-ctx-mark-read-${conv.conversationId}'),
              value: 'mark_read',
              child: Text(s.t('标记为已读', 'Mark as Read')),
            ),
          PopupMenuItem(
            key: Key('conv-ctx-pin-${conv.conversationId}'),
            value: 'pin',
            child: Text(
              conv.pinned ? s.t('取消置顶', 'Unpin') : s.t('置顶聊天', 'Pin Chat'),
            ),
          ),
          PopupMenuItem(
            key: Key('conv-ctx-mute-${conv.conversationId}'),
            value: 'mute',
            child: Text(
              conv.muted ? s.t('关闭免打扰', 'Unmute') : s.t('消息免打扰', 'Mute'),
            ),
          ),
          PopupMenuItem(
            key: Key('conv-ctx-archive-${conv.conversationId}'),
            value: 'archive',
            child: Text(
              conv.archived
                  ? s.t('移出折叠聊天', 'Unarchive')
                  : s.t('折叠该聊天', 'Archive Chat'),
            ),
          ),
          PopupMenuItem(
            key: Key('conv-ctx-delete-${conv.conversationId}'),
            value: 'delete',
            child: Text(
              s.t('删除该聊天', 'Delete Chat'),
              style: const TextStyle(color: WeChatColors.unreadRed),
            ),
          ),
        ],
      );
    } else {
      final pal = WeChatColors.of(context);
      action = await showModalBottomSheet<String>(
        context: context,
        backgroundColor: pal.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
        ),
        builder: (ctx) => SafeArea(
          child: Column(
            key: Key('conv-action-sheet-${conv.conversationId}'),
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
                child: Text(
                  ctrl.displayTitleForConversation(conv),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: pal.textSecondary,
                  ),
                ),
              ),
              if (unifiedUnread > 0)
                ListTile(
                  key: Key('conv-ctx-mark-read-${conv.conversationId}'),
                  leading: const Icon(Icons.mark_chat_read_outlined),
                  title: Text(s.t('标记为已读', 'Mark as Read')),
                  onTap: () => Navigator.pop(ctx, 'mark_read'),
                ),
              ListTile(
                key: Key('conv-ctx-pin-${conv.conversationId}'),
                leading: const Icon(Icons.push_pin_outlined),
                title: Text(
                  conv.pinned ? s.t('取消置顶', 'Unpin') : s.t('置顶聊天', 'Pin Chat'),
                ),
                onTap: () => Navigator.pop(ctx, 'pin'),
              ),
              ListTile(
                key: Key('conv-ctx-mute-${conv.conversationId}'),
                leading: Icon(
                  conv.muted
                      ? Icons.notifications_active_outlined
                      : Icons.notifications_off_outlined,
                ),
                title: Text(
                  conv.muted ? s.t('关闭免打扰', 'Unmute') : s.t('消息免打扰', 'Mute'),
                ),
                onTap: () => Navigator.pop(ctx, 'mute'),
              ),
              ListTile(
                key: Key('conv-ctx-archive-${conv.conversationId}'),
                leading: const Icon(Icons.inventory_2_outlined),
                title: Text(
                  conv.archived
                      ? s.t('移出折叠聊天', 'Unarchive')
                      : s.t('折叠该聊天', 'Archive Chat'),
                ),
                onTap: () => Navigator.pop(ctx, 'archive'),
              ),
              ListTile(
                key: Key('conv-ctx-delete-${conv.conversationId}'),
                leading: const Icon(
                  Icons.delete_outline_rounded,
                  color: WeChatColors.unreadRed,
                ),
                title: Text(
                  s.t('删除该聊天', 'Delete Chat'),
                  style: const TextStyle(color: WeChatColors.unreadRed),
                ),
                onTap: () => Navigator.pop(ctx, 'delete'),
              ),
            ],
          ),
        ),
      );
    }
    if (!mounted || action == null) return;
    switch (action) {
      case 'mark_read':
        await ctrl.markConversationRead(conv.conversationId);
        _showToast(s.t('已标记为已读', 'Marked as read'));
      case 'pin':
        final nextPin = !conv.pinned;
        await ctrl.pinConversation(conv.conversationId, pinned: nextPin);
        _showToast(
          nextPin
              ? s.t('已置顶该聊天', 'Chat pinned')
              : s.t('已取消置顶', 'Chat unpinned'),
        );
      case 'mute':
        final nextMute = !conv.muted;
        await ctrl.muteConversation(conv.conversationId, muted: nextMute);
        _showToast(
          nextMute
              ? s.t('已开启消息免打扰', 'Chat muted')
              : s.t('已恢复消息提醒', 'Chat unmuted'),
        );
      case 'archive':
        final nextArch = !conv.archived;
        await ctrl.archiveConversation(conv.conversationId, archived: nextArch);
        if (nextArch) {
          _showToast(
            s.t('已折叠该聊天', 'Chat archived'),
            undoLabel: s.t('撤销', 'Undo'),
            onUndo: () => unawaited(
              ctrl.archiveConversation(conv.conversationId, archived: false),
            ),
          );
        } else {
          _showToast(s.t('已移出折叠聊天', 'Chat unarchived'));
        }
      case 'delete':
        await ctrl.deleteConversation(conv.conversationId);
    }
  }

  Future<void> _openImageLightbox(AttachmentSummary att) async {
    final path = att.localCachePath;
    if (path == null) return;
    final ctrl = widget.store.controller;
    final s = widget.store.strings;
    final convId = ctrl.selectedConversationId;
    final gallery = <AttachmentSummary>[];
    if (convId != null) {
      for (final m in ctrl.effectiveTimelineFor(convId)) {
        if (m.isRedacted) continue;
        for (final a in m.attachments) {
          if (a.isImage && a.isDownloaded && a.localCachePath != null) {
            gallery.add(a);
          }
        }
      }
    }
    if (!gallery.any((a) => a.attachmentId == att.attachmentId)) {
      gallery.add(att);
    }
    var currentIndex = gallery.indexWhere(
      (a) => a.attachmentId == att.attachmentId,
    );
    if (currentIndex < 0) currentIndex = 0;

    await showDialog<void>(
      context: context,
      barrierColor: const Color(0xE8000000),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final current = gallery[currentIndex];
          final currentPath = current.localCachePath!;
          return Dialog.fullscreen(
            backgroundColor: Colors.black,
            child: Stack(
              key: const Key('image-lightbox-dialog'),
              children: [
                Center(
                  child: InteractiveViewer(
                    minScale: 0.8,
                    maxScale: 4.5,
                    child: ValueListenableBuilder<int>(
                      valueListenable:
                          widget.store.assetCache.fileAvailabilityListenable,
                      builder: (ctx, _, _) => Image(
                        image: ResizeImage(
                          widget.store.assetCache.decryptedAttachmentImage(
                                current.attachmentId,
                                () => widget.store.controller
                                    .readAttachmentBytes(current.attachmentId),
                              ) ??
                              FileImage(File(currentPath)),
                          width:
                              (MediaQuery.sizeOf(context).width *
                                      MediaQuery.devicePixelRatioOf(context) *
                                      1.5)
                                  .round()
                                  .clamp(720, 2048),
                          height:
                              (MediaQuery.sizeOf(context).height *
                                      MediaQuery.devicePixelRatioOf(context) *
                                      1.5)
                                  .round()
                                  .clamp(720, 2048),
                          policy: ResizeImagePolicy.fit,
                        ),
                        gaplessPlayback: true,
                        fit: BoxFit.contain,
                        errorBuilder: (_, _, _) => const Icon(
                          Icons.broken_image_outlined,
                          size: 48,
                          color: Colors.white54,
                        ),
                      ),
                    ),
                  ),
                ),
                if (gallery.length > 1 && currentIndex > 0)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: IconButton.filled(
                        key: const Key('lightbox-prev-btn'),
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black54,
                        ),
                        tooltip: s.t('上一张', 'Previous'),
                        icon: const Icon(
                          Icons.chevron_left_rounded,
                          color: Colors.white,
                          size: 28,
                        ),
                        onPressed: () => setModalState(() => currentIndex--),
                      ),
                    ),
                  ),
                if (gallery.length > 1 && currentIndex < gallery.length - 1)
                  Align(
                    alignment: Alignment.centerRight,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 12),
                      child: IconButton.filled(
                        key: const Key('lightbox-next-btn'),
                        style: IconButton.styleFrom(
                          backgroundColor: Colors.black54,
                        ),
                        tooltip: s.t('下一张', 'Next'),
                        icon: const Icon(
                          Icons.chevron_right_rounded,
                          color: Colors.white,
                          size: 28,
                        ),
                        onPressed: () => setModalState(() => currentIndex++),
                      ),
                    ),
                  ),
                SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                current.fileName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                '${WeChatFormatters.formatBytes(current.bytes)}${gallery.length > 1 ? " · ${currentIndex + 1}/${gallery.length}" : ""}',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: const Key('lightbox-save-btn'),
                          tooltip: s.t('保存到下载', 'Save to Downloads'),
                          icon: const Icon(
                            Icons.save_alt_rounded,
                            color: Colors.white,
                            size: 22,
                          ),
                          onPressed: () async {
                            final out = await widget.store.mediaBridge
                                .exportFileToDownloads(
                                  currentPath,
                                  current.fileName,
                                );
                            if (ctx.mounted && out != null) {
                              ScaffoldMessenger.of(ctx).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    s.t('已保存到：$out', 'Saved to: $out'),
                                  ),
                                ),
                              );
                            }
                          },
                        ),
                        IconButton(
                          key: const Key('image-lightbox-close-btn'),
                          tooltip: s.t('关闭', 'Close'),
                          icon: const Icon(
                            Icons.close_rounded,
                            color: Colors.white,
                            size: 26,
                          ),
                          onPressed: () => Navigator.of(ctx).pop(),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _openBatchForwardDialog() async {
    if (_selectedMessageIds.isEmpty) return;
    final ctrl = widget.store.controller;
    final candidates = ctrl.allConversations
        .where((c) => !c.archived)
        .toList(growable: false);
    if (candidates.isEmpty) return;
    var targetId = candidates.first.conversationId;
    var confirmed = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => WeChatDialog(
          title: '批量转发 (${_selectedMessageIds.length} 条)',
          icon: Icons.forward_to_inbox_rounded,
          iconColor: WeChatColors.blueAccent,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              WeChatSelectField<String>(
                label: '目标会话',
                value: targetId,
                options: [
                  for (final c in candidates)
                    WeChatSelectOption(
                      value: c.conversationId,
                      label: c.displayTitle,
                      subtitle: WeChatFormatters.conversationTypeLabel(c),
                    ),
                ],
                onChanged: (v) => setModalState(() {
                  targetId = v;
                  confirmed = false;
                }),
              ),
              const SizedBox(height: 10),
              WeChatCheckRow(
                title: '确认转发所选消息',
                value: confirmed,
                highlightedCard: true,
                onChanged: (v) => setModalState(() => confirmed = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(widget.store.strings.t('取消', 'Cancel')),
            ),
            FilledButton(
              onPressed: confirmed ? () => Navigator.pop(ctx, true) : null,
              child: Text(widget.store.strings.t('转发', 'Forward')),
            ),
          ],
        ),
      ),
    );
    if (ok == true && confirmed && mounted) {
      final ids = _selectedMessageIds.toList(growable: false);
      setState(() {
        _multiSelectMode = false;
        _selectedMessageIds.clear();
      });
      await ctrl.batchForwardMessages(ids, targetId, audienceConfirmed: true);
    }
  }

  Future<bool> _ensurePublicBroadcastConsent(ConversationSummary conv) async {
    final ctrl = widget.store.controller;
    if (!conv.isPublicBroadcast ||
        ctrl.hasAcceptedPublicBroadcastConsentFor(conv.conversationId)) {
      return true;
    }
    final s = widget.store.strings;
    final isNearbyRadio = conv.plane == 'relaymesh' || conv.plane == 'bitchat';
    final agreed = await showDialog<bool>(
      context: context,
      builder: (ctx) => WeChatDialog(
        key: const Key('public-broadcast-consent-dialog'),
        title: isNearbyRadio
            ? s.t('未加密近场公开广播提醒', 'Unencrypted Nearby Broadcast Warning')
            : s.t('公开频道发言提醒', 'Unencrypted Public Channel Warning'),
        icon: Icons.campaign_rounded,
        iconColor: WeChatColors.unreadRed,
        maxWidth: 410,
        content: Text(
          isNearbyRadio
              ? s.t(
                  '当前是未加密近场无线广播频道（BLE/局域网明文发送），附近任何设备都可被动截获你发送的内容，切勿泄露真实身份或隐私！确定继续发送吗？',
                  'This is an UNENCRYPTED nearby radio broadcast (cleartext BLE/LAN). Anyone nearby can passively intercept messages. Do not share secrets. Send anyway?',
                )
              : s.t(
                  '当前是未加密公开频道，你在频道里发送的内容所有人都可以看到，请注意保护个人隐私。确定继续发送吗？',
                  'This is an UNENCRYPTED public channel. Everyone on the relay can read your message. Send anyway?',
                ),
          style: const TextStyle(
            fontSize: 14,
            height: 1.5,
            color: WeChatColors.textSecondary,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(s.t('取消', 'Cancel')),
          ),
          FilledButton(
            key: const Key('confirm-public-broadcast-btn'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('继续发送', 'Send Anyway')),
          ),
        ],
      ),
    );
    if (agreed == true) {
      ctrl.acceptPublicBroadcastConsentFor(conv.conversationId);
      return true;
    }
    return false;
  }

  Future<void> _openJoinCallDialog(String conversationId) async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    if (targetAccountId == null) return;
    final submitted = await showDialog<(String, String)?>(
      context: context,
      builder: (ctx) =>
          DialogResourceScope<(TextEditingController, TextEditingController)>(
            create: () => (TextEditingController(), TextEditingController()),
            dispose: (r) {
              r.$1.clear();
              r.$2.clear();
              r.$1.dispose();
              r.$2.dispose();
            },
            builder: (ctx, ctrls) {
              final (callIdCtrl, capCtrl) = ctrls;
              return WeChatDialog(
                title: '加入语音 / 视频通话',
                subtitle: '输入房间号快速加入加密多人通话',
                icon: Icons.video_call_rounded,
                iconColor: WeChatColors.brandGreen,
                maxWidth: 410,
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: callIdCtrl,
                      decoration: InputDecoration(
                        labelText: widget.store.strings.t(
                          '房间号',
                          'Call Room ID',
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: capCtrl,
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: widget.store.strings.t(
                          '通话邀请码（选填）',
                          'Call Invite Token (optional)',
                        ),
                      ),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(widget.store.strings.t('取消', 'Cancel')),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, (
                      callIdCtrl.text.trim(),
                      capCtrl.text.trim(),
                    )),
                    child: Text(widget.store.strings.t('加入通话', 'Join Call')),
                  ),
                ],
              );
            },
          ),
    );
    if (submitted != null &&
        submitted.$1.isNotEmpty &&
        mounted &&
        ctrl.activeAccount?.accountId == targetAccountId &&
        !ctrl.isAccountLocked) {
      await ctrl.joinCall(
        callId: submitted.$1,
        conversationId: conversationId,
        invitationCapability: submitted.$2.isEmpty ? null : submitted.$2,
      );
    }
  }

  Future<void> _openCallMembersDialog(CallSessionView call) async {
    final ctrl = widget.store.controller;
    await showDialog<void>(
      context: context,
      builder: (ctx) => DialogResourceScope<TextEditingController>(
        create: TextEditingController.new,
        dispose: (c) => c.dispose(),
        builder: (ctx, addPeerCtrl) => ListenableBuilder(
          listenable: widget.store,
          builder: (ctx, _) {
            final latest = ctrl.activeCall ?? call;
            return WeChatDialog(
              key: const Key('call-members-dialog'),
              title: '通话成员 (${latest.participants.length})',
              subtitle: '通话安全保护中 · 轮次 #${latest.keyEpoch}',
              icon: Icons.groups_rounded,
              iconColor: WeChatColors.brandGreen,
              maxWidth: 430,
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final p in latest.participants)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: WeChatAvatar(
                        label: WeChatFormatters.peerDisplayName(
                          p,
                          ctrl.peers,
                          myExternalId: ctrl.activeAccount?.primaryExternalId,
                        ),
                        seed: p,
                        size: 34,
                      ),
                      title: Text(
                        WeChatFormatters.peerDisplayName(
                          p,
                          ctrl.peers,
                          myExternalId: ctrl.activeAccount?.primaryExternalId,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: p == ctrl.activeAccount?.primaryExternalId
                          ? const Text(
                              '我',
                              style: TextStyle(
                                color: WeChatColors.textSecondary,
                                fontSize: 12,
                              ),
                            )
                          : IconButton(
                              tooltip: widget.store.strings.t(
                                '移出通话',
                                'Remove from Call',
                              ),
                              icon: const Icon(Icons.person_remove_outlined),
                              onPressed: ctrl.busy
                                  ? null
                                  : () => ctrl.updateActiveCallParticipants(
                                      removeParticipants: [p],
                                    ),
                            ),
                    ),
                  const Divider(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const Key('call-add-member-input'),
                          controller: addPeerCtrl,
                          decoration: InputDecoration(
                            labelText: widget.store.strings.t(
                              '邀请好友加入通话（输入微联号）',
                              'Invite Friend to Call (enter RelayChat ID)',
                            ),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        key: const Key('call-add-member-btn'),
                        onPressed: ctrl.busy
                            ? null
                            : () async {
                                final v = addPeerCtrl.text.trim();
                                if (v.isEmpty) return;
                                addPeerCtrl.clear();
                                await ctrl.updateActiveCallParticipants(
                                  addParticipants: [v],
                                );
                              },
                        child: Text(widget.store.strings.t('邀请', 'Invite')),
                      ),
                    ],
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(widget.store.strings.t('关闭', 'Close')),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Future<void> _openShareCrossPlaneDialog(MessageItem msg) async {
    if (msg.isRedacted) return;
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    if (targetAccountId == null) return;
    final candidates = ctrl.allConversations
        .where((c) => !c.archived)
        .toList(growable: false);
    if (candidates.isEmpty) return;
    var targetId =
        candidates
            .where((c) => c.conversationId != msg.conversationId)
            .firstOrNull
            ?.conversationId ??
        candidates.first.conversationId;
    var confirmedAudience = false;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final targetConv = candidates.firstWhere(
            (c) => c.conversationId == targetId,
            orElse: () => candidates.first,
          );
          final isPublicTarget = targetConv.isPublicBroadcast;
          return WeChatDialog(
            key: const Key('cross-plane-share-dialog'),
            title: '转发给朋友',
            subtitle: '选择目标会话并确认接收范围',
            icon: Icons.forward_to_inbox_rounded,
            iconColor: WeChatColors.blueAccent,
            maxWidth: 436,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                WeChatSelectField<String>(
                  key: const Key('share-target-dropdown'),
                  label: '选择聊天',
                  value: targetId,
                  options: [
                    for (final c in candidates)
                      WeChatSelectOption(
                        value: c.conversationId,
                        label: c.displayTitle,
                        subtitle: WeChatFormatters.conversationTypeLabel(c),
                        icon: c.isPublicBroadcast
                            ? Icons.campaign_rounded
                            : c.kind == 'group'
                            ? Icons.groups_rounded
                            : Icons.chat_bubble_outline_rounded,
                        iconColor: c.isPublicBroadcast
                            ? WeChatColors.orangeAccent
                            : c.kind == 'group'
                            ? WeChatColors.blueAccent
                            : WeChatColors.brandGreen,
                      ),
                  ],
                  onChanged: (v) => setModalState(() {
                    targetId = v;
                    confirmedAudience = false;
                  }),
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: isPublicTarget
                        ? const Color(0xFFFFF1F0)
                        : const Color(0xFFF4F6F9),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: isPublicTarget
                          ? const Color(0xFFFFCCC7)
                          : WeChatColors.cardBorder,
                    ),
                  ),
                  child: Text(
                    isPublicTarget
                        ? '提醒：「${targetConv.displayTitle}」是公开频道，转发后所有人都能看到这条消息。'
                        : '即将把消息转发给「${targetConv.displayTitle}」。',
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.45,
                      color: isPublicTarget
                          ? WeChatColors.unreadRed
                          : WeChatColors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                WeChatCheckRow(
                  key: const Key('share-audience-confirm-checkbox'),
                  title: '确认转发到该聊天',
                  value: confirmedAudience,
                  highlightedCard: true,
                  onChanged: (v) => setModalState(() => confirmedAudience = v),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(widget.store.strings.t('取消', 'Cancel')),
              ),
              FilledButton(
                key: const Key('confirm-cross-plane-share-btn'),
                onPressed: confirmedAudience
                    ? () => Navigator.pop(ctx, true)
                    : null,
                child: Text(widget.store.strings.t('发送', 'Send')),
              ),
            ],
          );
        },
      ),
    );

    if (ok == true &&
        confirmedAudience &&
        mounted &&
        ctrl.activeAccount?.accountId == targetAccountId &&
        !ctrl.isAccountLocked) {
      await ctrl.shareMessageCrossPlane(
        sourceMessageId: msg.messageId,
        targetConversationId: targetId,
        audienceConfirmed: true,
      );
    }
  }

  Widget _buildGroupInfoContent({
    required BuildContext context,
    required ConversationSummary conv,
    required TextEditingController addPeerCtrl,
    required FocusNode addPeerFocus,
    required bool showAdvancedSecurity,
    required VoidCallback onToggleAdvancedSecurity,
    required VoidCallback onAfterLeave,
  }) {
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    final latestConv =
        ctrl.allConversations
            .where((c) => c.conversationId == conv.conversationId)
            .firstOrNull ??
        conv;
    final members = ctrl.membersFor(conv.conversationId);
    final myMember = members
        .where(
          (m) =>
              ctrl.activeAccount?.ownsExternalId(m.externalId) ??
              (m.externalId == ctrl.activeAccount?.primaryExternalId),
        )
        .firstOrNull;
    final canManageMembers =
        myMember != null &&
        (myMember.role == 'owner' ||
            myMember.role == 'admin' ||
            myMember.role == 'moderator');

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final m in members)
              SizedBox(
                width: 60,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Stack(
                      clipBehavior: Clip.none,
                      children: [
                        WeChatAvatar(
                          label: ctrl.displayNameForPeer(
                            m.externalId,
                            fallback: WeChatFormatters.peerDisplayName(
                              m.externalId,
                              ctrl.peers,
                              myExternalId:
                                  ctrl.activeAccount?.primaryExternalId,
                              myAccount: ctrl.activeAccount,
                            ),
                          ),
                          seed: m.externalId,
                          size: 44,
                        ),
                        if (canManageMembers &&
                            m.role != 'owner' &&
                            !(ctrl.activeAccount?.ownsExternalId(
                                  m.externalId,
                                ) ??
                                (m.externalId ==
                                    ctrl.activeAccount?.primaryExternalId)))
                          Positioned(
                            right: -6,
                            top: -6,
                            child: InkWell(
                              onTap: ctrl.busy
                                  ? null
                                  : () => ctrl.modifyGroupMembership(
                                      conversationId: conv.conversationId,
                                      action: 'remove',
                                      peer: m.externalId,
                                    ),
                              child: Container(
                                padding: const EdgeInsets.all(2),
                                decoration: const BoxDecoration(
                                  color: WeChatColors.unreadRed,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(
                                  Icons.remove,
                                  size: 12,
                                  color: Colors.white,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      ctrl.displayNameForPeer(
                        m.externalId,
                        fallback: WeChatFormatters.peerDisplayName(
                          m.externalId,
                          ctrl.peers,
                          myExternalId: ctrl.activeAccount?.primaryExternalId,
                          myAccount: ctrl.activeAccount,
                        ),
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: pal.textSecondary,
                      ),
                    ),
                    if (m.role == 'owner' || m.role == 'moderator')
                      Text(
                        m.role == 'owner' ? '群主' : '管理员',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: pal.accent,
                        ),
                      ),
                    if (canManageMembers &&
                        !(ctrl.activeAccount?.ownsExternalId(m.externalId) ??
                            (m.externalId ==
                                ctrl.activeAccount?.primaryExternalId)) &&
                        m.role != 'owner')
                      InkWell(
                        key: Key('group-role-toggle-${m.externalId}'),
                        borderRadius: BorderRadius.circular(4),
                        onTap: ctrl.busy
                            ? null
                            : () => ctrl.modifyGroupMembership(
                                conversationId: conv.conversationId,
                                action: m.role == 'moderator'
                                    ? 'demote'
                                    : 'promote',
                                peer: m.externalId,
                              ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 3,
                            vertical: 1,
                          ),
                          child: Text(
                            m.role == 'moderator' ? '撤管理' : '设管理',
                            style: TextStyle(fontSize: 10, color: pal.accent),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            SizedBox(
              width: 60,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  InkWell(
                    key: const Key('group-grid-invite-tile'),
                    borderRadius: BorderRadius.circular(12),
                    onTap: canManageMembers ? addPeerFocus.requestFocus : null,
                    child: Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: pal.surfaceSubtle,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: pal.cardBorder, width: 1),
                      ),
                      child: Icon(
                        Icons.add,
                        size: 22,
                        color: pal.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '邀请',
                    style: TextStyle(fontSize: 11.5, color: pal.textSecondary),
                  ),
                ],
              ),
            ),
          ],
        ),
        Divider(height: 24, color: pal.divider),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('group-add-member-input'),
                enabled: canManageMembers,
                controller: addPeerCtrl,
                focusNode: addPeerFocus,
                decoration: InputDecoration(
                  labelText: widget.store.strings.t(
                    '邀请好友入群（输入好友微联号）',
                    'Invite Friend to Group (enter RelayChat ID)',
                  ),
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              key: const Key('group-add-member-btn'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                minimumSize: const Size(52, 40),
              ),
              onPressed: ctrl.busy || !canManageMembers
                  ? null
                  : () async {
                      final v = addPeerCtrl.text.trim();
                      if (v.isEmpty) return;
                      addPeerCtrl.clear();
                      await ctrl.modifyGroupMembership(
                        conversationId: conv.conversationId,
                        action: 'add',
                        peer: v,
                      );
                    },
              child: Text(widget.store.strings.t('邀请', 'Invite')),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('group-rename-input'),
                controller: _groupRenameCtrl,
                decoration: InputDecoration(
                  labelText: widget.store.strings.t('群聊名称', 'Group Name'),
                  hintText: latestConv.displayTitle,
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              key: const Key('group-rename-btn'),
              onPressed: ctrl.busy
                  ? null
                  : () async {
                      final next = _groupRenameCtrl.text.trim();
                      if (next.isEmpty) return;
                      _groupRenameCtrl.clear();
                      await ctrl.renameConversation(conv.conversationId, next);
                    },
              child: Text(widget.store.strings.t('改名', 'Rename')),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const Key('group-announcement-input'),
                controller: _groupAnnouncementCtrl,
                decoration: InputDecoration(
                  labelText: widget.store.strings.t(
                    '群公告',
                    'Group Announcement',
                  ),
                  hintText:
                      ctrl.groupAnnouncementFor(conv.conversationId) ??
                      '设置置顶群公告…',
                  isDense: true,
                ),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton(
              key: const Key('group-announcement-save-btn'),
              onPressed: ctrl.busy
                  ? null
                  : () async {
                      final notice = _groupAnnouncementCtrl.text.trim();
                      await ctrl.saveGroupAnnouncement(
                        conv.conversationId,
                        notice,
                      );
                      _groupAnnouncementCtrl.clear();
                      if (mounted) setState(() {});
                    },
              child: Text(widget.store.strings.t('发布', 'Publish')),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                key: const Key('group-invite-token-btn'),
                onPressed: !canManageMembers
                    ? null
                    : () async {
                        final tok = await ctrl.createGroupInviteToken(
                          conv.conversationId,
                          ttl: const Duration(hours: 24),
                          maxUses: 10,
                        );
                        if (mounted && tok != null) {
                          setState(() => _activeGroupInviteToken = tok);
                        }
                      },
                icon: const Icon(Icons.qr_code_2_rounded, size: 16),
                label: Text(
                  widget.store.strings.t(
                    '生成 24h 限时群邀请码',
                    'Create 24h Group Invite',
                  ),
                ),
              ),
            ),
            if (_activeGroupInviteToken != null &&
                _activeGroupInviteToken!.conversationId ==
                    conv.conversationId) ...[
              const SizedBox(width: 8),
              OutlinedButton(
                key: const Key('group-invite-revoke-btn'),
                onPressed: () {
                  unawaited(
                    ctrl.revokeGroupInviteToken(_activeGroupInviteToken!.nonce),
                  );
                  setState(() => _activeGroupInviteToken = null);
                },
                child: Text(widget.store.strings.t('作废', 'Revoke')),
              ),
            ],
          ],
        ),
        if (_activeGroupInviteToken != null &&
            _activeGroupInviteToken!.conversationId == conv.conversationId) ...[
          const SizedBox(height: 10),
          Container(
            key: const Key('group-invite-qr-card'),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: pal.surfaceSubtle,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: pal.cardBorder, width: 0.7),
            ),
            child: Row(
              children: [
                InkWell(
                  onTap: () =>
                      widget.store.mediaBridge.copySensitiveToClipboard(
                        _activeGroupInviteToken!.encode(),
                      ),
                  child: QrCodeView(
                    data: _activeGroupInviteToken!.encode(),
                    size: 110,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '限时入群二维码（最多 ${_activeGroupInviteToken!.maxUses} 次）',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: pal.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _activeGroupInviteToken!.encode(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: WeChatTypography.mono(
                          fontSize: 10.5,
                          color: pal.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 12),
        WeChatSwitchRow(
          value: latestConv.pinned,
          title: '置顶聊天',
          onChanged: ctrl.busy
              ? null
              : (v) => ctrl.pinConversation(conv.conversationId, pinned: v),
        ),
        Divider(height: 8, thickness: 0.6, color: pal.divider),
        WeChatSwitchRow(
          value: latestConv.muted,
          title: '消息免打扰',
          onChanged: ctrl.busy
              ? null
              : (v) => ctrl.muteConversation(conv.conversationId, muted: v),
        ),
        Divider(height: 16, color: pal.divider),
        InkWell(
          key: const Key('group-advanced-security-toggle'),
          borderRadius: BorderRadius.circular(8),
          onTap: onToggleAdvancedSecurity,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                const Icon(
                  Icons.verified_user_outlined,
                  size: 17,
                  color: WeChatColors.brandGreen,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '群聊隐私保护已开启',
                    style: TextStyle(fontSize: 13.5, color: pal.textSecondary),
                  ),
                ),
                Text(
                  showAdvancedSecurity ? '收起详情' : '安全详情',
                  style: TextStyle(
                    fontSize: 13,
                    color: Theme.of(context).colorScheme.secondary,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (showAdvancedSecurity) ...[
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: pal.surfaceSubtle,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: pal.cardBorder, width: 0.7),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '密钥保护轮次：Epoch #${latestConv.mlsEpoch ?? 0}',
                  style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(
                      key: const Key('mls-self-update-btn'),
                      onPressed: ctrl.busy
                          ? null
                          : () => ctrl.modifyGroupMembership(
                              conversationId: conv.conversationId,
                              action: 'self_update',
                            ),
                      child: Text(
                        widget.store.strings.t('刷新本机安全密钥', 'Rotate Local Key'),
                      ),
                    ),
                    OutlinedButton(
                      onPressed: ctrl.busy ? null : ctrl.publishMlsKeyPackage,
                      child: Text(
                        widget.store.strings.t('更新入群名片', 'Refresh Key Package'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 18),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton(
            key: const Key('mls-leave-group-btn'),
            style: OutlinedButton.styleFrom(
              foregroundColor: WeChatColors.unreadRed,
              side: const BorderSide(color: Color(0x33FA5151)),
              padding: const EdgeInsets.symmetric(vertical: 11),
            ),
            onPressed: ctrl.busy
                ? null
                : () async {
                    onAfterLeave();
                    await ctrl.modifyGroupMembership(
                      conversationId: conv.conversationId,
                      action: 'leave',
                    );
                  },
            child: Text(widget.store.strings.t('退出群聊', 'Leave Group')),
          ),
        ),
      ],
    );
  }

  Widget _buildDesktopGroupDrawer(
    BuildContext context,
    ConversationSummary conv,
  ) {
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    final members = ctrl.membersFor(conv.conversationId);
    return Container(
      key: const Key('desktop-group-info-drawer'),
      width: WeChatLayout.desktopGroupDrawerWidth,
      decoration: BoxDecoration(
        color: pal.surface,
        border: Border(left: BorderSide(color: pal.divider, width: 0.8)),
      ),
      child: Column(
        children: [
          Container(
            height: WeChatLayout.desktopHeaderHeight,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            decoration: BoxDecoration(
              color: pal.surface,
              border: Border(
                bottom: BorderSide(color: pal.divider, width: 0.8),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '群聊信息 (${members.length})',
                    style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                      color: pal.textPrimary,
                    ),
                  ),
                ),
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: pal.textSecondary,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(44, 32),
                  ),
                  onPressed: () => setState(() => _showGroupDrawer = false),
                  child: Text(widget.store.strings.t('关闭', 'Close')),
                ),
              ],
            ),
          ),
          Expanded(
            child: Material(
              color: pal.surface,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 18, 16, 24),
                child: _buildGroupInfoContent(
                  context: context,
                  conv: conv,
                  addPeerCtrl: _groupAddPeerCtrl,
                  addPeerFocus: _groupAddPeerFocus,
                  showAdvancedSecurity: _showGroupAdvancedSecurity,
                  onToggleAdvancedSecurity: () => setState(
                    () => _showGroupAdvancedSecurity =
                        !_showGroupAdvancedSecurity,
                  ),
                  onAfterLeave: () => setState(() => _showGroupDrawer = false),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _openMlsInspector(
    ConversationSummary conv, {
    required bool wide,
  }) async {
    if (wide) {
      setState(() {
        _showGroupDrawer = !_showGroupDrawer;
        if (!_showGroupDrawer) _showGroupAdvancedSecurity = false;
      });
      return;
    }
    final ctrl = widget.store.controller;
    var showAdvancedSecurity = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => DialogResourceScope<(TextEditingController, FocusNode)>(
        create: () => (TextEditingController(), FocusNode()),
        dispose: (r) {
          r.$2.dispose();
          r.$1.dispose();
        },
        builder: (ctx, res) {
          final (addPeerCtrl, addPeerFocus) = res;
          return StatefulBuilder(
            builder: (ctx, setModalState) => ListenableBuilder(
              listenable: widget.store,
              builder: (ctx, _) {
                final members = ctrl.membersFor(conv.conversationId);
                return WeChatDialog(
                  title: '群聊信息 (${members.length})',
                  icon: Icons.groups_rounded,
                  iconColor: WeChatColors.blueAccent,
                  maxWidth: 456,
                  content: _buildGroupInfoContent(
                    context: ctx,
                    conv: conv,
                    addPeerCtrl: addPeerCtrl,
                    addPeerFocus: addPeerFocus,
                    showAdvancedSecurity: showAdvancedSecurity,
                    onToggleAdvancedSecurity: () => setModalState(
                      () => showAdvancedSecurity = !showAdvancedSecurity,
                    ),
                    onAfterLeave: () {
                      if (ctx.mounted) Navigator.pop(ctx);
                      ctrl.selectConversation(null);
                    },
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(widget.store.strings.t('关闭', 'Close')),
                    ),
                  ],
                );
              },
            ),
          );
        },
      ),
    );
  }

  Future<void> _sendText() async {
    final text = _composerCtrl.text;
    if (text.trim().isEmpty) return;
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    final conv = ctrl.selectedConversation;
    final targetConvId = conv?.conversationId;
    if (conv != null) {
      if (conv.isBitchatPublic && utf8.encode(text).length > 138) {
        return;
      }
      final ok = await _ensurePublicBroadcastConsent(conv);
      if (!ok) return;
      if (!mounted ||
          ctrl.activeAccount?.accountId != targetAccountId ||
          ctrl.isAccountLocked ||
          ctrl.selectedConversationId != targetConvId) {
        return;
      }
    }
    WeChatPlatform.lightImpactHaptic();
    if (targetConvId != null) {
      unawaited(ctrl.saveDraft(targetConvId, ''));
    }
    _composerCtrl.clear();
    await ctrl.sendComposerText(text);
    if (!mounted) return;
    if (ctrl.errorMessage == null) {
      _composerEditingMessageBody = null;
      _scheduleScrollToBottom();
    } else if (ctrl.lastSendRemovedOptimistic &&
        ctrl.activeAccount?.accountId == targetAccountId &&
        ctrl.selectedConversationId == targetConvId &&
        _composerCtrl.text.isEmpty) {
      _composerCtrl.text = text;
    }
  }

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            _searchFocus.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () =>
            _searchFocus.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            unawaited(_openQuickChatSwitcher()),
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
            unawaited(_openQuickChatSwitcher()),
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): () =>
            unawaited(_tryPasteClipboardImage()),
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_multiSelectMode) {
            setState(() {
              _multiSelectMode = false;
              _selectedMessageIds.clear();
            });
          } else if (_showEmojiPanel || _showPlusPanel || _showGroupDrawer) {
            setState(() {
              _showEmojiPanel = false;
              _showPlusPanel = false;
              _showGroupDrawer = false;
            });
          } else if (_searchCtrl.text.isNotEmpty) {
            _searchCtrl.clear();
            ctrl.searchDecryptedMessages('');
          }
        },
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: ValueListenableBuilder<int>(
          valueListenable: widget.store.conversationsListenable,
          builder: (context, _, _) => LayoutBuilder(
            builder: (context, constraints) {
              final wide =
                  constraints.maxWidth >= WeChatLayout.desktopSplitBreakpoint;
              final selected = ctrl.selectedConversation;
              final showDrawer =
                  wide &&
                  selected != null &&
                  selected.isMarmotGroup &&
                  _showGroupDrawer;
              if (selected == null) {
                _syncTtlCountdownTimer(false);
              }
              if (wide) {
                return Row(
                  children: [
                    Container(
                      width: WeChatLayout.desktopMasterWidth,
                      decoration: BoxDecoration(
                        color: pal.surface,
                        border: Border(
                          right: BorderSide(color: pal.divider, width: 0.8),
                        ),
                      ),
                      child: _buildInboxList(context, wide: true),
                    ),
                    Expanded(
                      child: ColoredBox(
                        color: pal.canvasBg,
                        child: selected == null
                            ? _buildEmptyConversationState(context)
                            : _buildConversationPane(
                                context,
                                selected,
                                showBack: false,
                              ),
                      ),
                    ),
                    if (showDrawer)
                      ListenableBuilder(
                        listenable: Listenable.merge([
                          widget.store.timelineListenable,
                          widget.store.statusListenable,
                        ]),
                        builder: (ctx, _) =>
                            _buildDesktopGroupDrawer(ctx, selected),
                      ),
                  ],
                );
              }
              if (selected != null) {
                return ColoredBox(
                  color: pal.canvasBg,
                  child: _buildConversationPane(
                    context,
                    selected,
                    showBack: true,
                  ),
                );
              }
              return _buildInboxList(context, wide: false);
            },
          ),
        ),
      ),
    );
  }

  Widget _buildInboxList(BuildContext context, {required bool wide}) =>
      ListenableBuilder(
        listenable: Listenable.merge([
          widget.store.conversationsListenable,
          widget.store.timelineListenable,
          widget.store.meshPeersListenable,
          widget.store.accountBusyListenable,
        ]),
        builder: (context, _) => _buildInboxListContent(context, wide: wide),
      );

  Widget _buildInboxListContent(BuildContext context, {required bool wide}) {
    final s = widget.store.strings;
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    final convs = ctrl.filteredConversations;
    final filters = [
      ('all', s.t('全部', 'All')),
      ('nostr', s.t('好友', 'Friends')),
      ('marmot', s.t('群聊', 'Groups')),
      ('relaymesh', s.t('附近', 'Nearby')),
    ];

    return Material(
      color: pal.surface,
      child: Column(
        children: [
          ValueListenableBuilder<int>(
            valueListenable: widget.store.statusListenable,
            builder: (context, _, _) {
              final due = ctrl.dueReminders.entries.firstOrNull;
              final safetyId = ctrl.safetyConversationId;
              if (safetyId == null && due == null) {
                return const SizedBox.shrink();
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (safetyId != null)
                    TextButton.icon(
                      icon: const Icon(Icons.alarm),
                      label: Text(
                        s.t('安全签到 · 查看或取消', 'Safety check-in · Review'),
                      ),
                      onPressed: () => ctrl.selectConversation(safetyId),
                    ),
                  if (due != null)
                    Row(
                      children: [
                        Expanded(
                          child: TextButton.icon(
                            key: const Key('open-due-reminder'),
                            icon: const Icon(Icons.alarm),
                            label: Text(
                              s.t(
                                '查看到期提醒 (${ctrl.dueReminders.length})',
                                'Review reminders (${ctrl.dueReminders.length})',
                              ),
                            ),
                            onPressed: () async {
                              ctrl.dismissReminder(due.key);
                              await ctrl.selectConversation(due.value);
                              if (mounted) await _jumpToMessage(due.key);
                            },
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => ctrl.dismissReminder(due.key),
                        ),
                      ],
                    ),
                ],
              );
            },
          ),
          Container(
            color: pal.surface,
            padding: const EdgeInsets.fromLTRB(12, 12, 10, 8),
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: TextField(
                      key: const Key('global-message-search'),
                      controller: _searchCtrl,
                      focusNode: _searchFocus,
                      onChanged: (query) {
                        _searchTimer?.cancel();
                        if (query.trim().isEmpty) {
                          ctrl.searchDecryptedMessages('');
                          return;
                        }
                        _searchTimer = Timer(
                          const Duration(milliseconds: 180),
                          () {
                            if (mounted &&
                                _searchCtrl.text == query &&
                                !ctrl.isAccountLocked) {
                              ctrl.searchDecryptedMessages(query);
                            }
                          },
                        );
                      },
                      style: TextStyle(fontSize: 13.5, color: pal.textPrimary),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: pal.surfaceSubtle,
                        hintText: WeChatPlatform.isDesktop()
                            ? s.t(
                                '搜索聊天记录或联系人 (Ctrl+F)',
                                'Search chats or contacts (Ctrl+F)',
                              )
                            : s.t('搜索聊天记录或联系人', 'Search chats or contacts'),
                        hintStyle: TextStyle(fontSize: 13, color: pal.textHint),
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          size: 18,
                          color: pal.textHint,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: BorderSide.none,
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(
                            color: Color(0x5507C160),
                            width: 1.2,
                          ),
                        ),
                        contentPadding: const EdgeInsets.symmetric(vertical: 6),
                        suffixIcon: _searchCtrl.text.isEmpty
                            ? null
                            : IconButton(
                                padding: EdgeInsets.zero,
                                icon: const Icon(Icons.cancel, size: 17),
                                onPressed: () {
                                  _searchCtrl.clear();
                                  ctrl.searchDecryptedMessages('');
                                },
                              ),
                      ),
                    ),
                  ),
                ),
                if (ctrl.unreadConversationCount > 0) ...[
                  const SizedBox(width: 4),
                  IconButton(
                    key: const Key('inbox-mark-all-read-btn'),
                    tooltip: s.t('全部标为已读', 'Mark All Read'),
                    onPressed: ctrl.busy ? null : ctrl.markAllConversationsRead,
                    icon: Icon(
                      Icons.done_all_rounded,
                      color: pal.accent,
                      size: 20,
                    ),
                  ),
                ],
                if (ctrl.pendingOutboxCount > 0) ...[
                  const SizedBox(width: 6),
                  IconButton(
                    key: const Key('inbox-flush-outbox-btn'),
                    tooltip: widget.store.strings.t(
                      '重发待发送消息 (${ctrl.pendingOutboxCount})',
                      'Retry Pending (${ctrl.pendingOutboxCount})',
                    ),
                    onPressed: ctrl.busy ? null : ctrl.flushPendingOutbox,
                    icon: const Icon(
                      Icons.sync_problem_outlined,
                      color: WeChatColors.orangeAccent,
                      size: 21,
                    ),
                  ),
                ],
                const SizedBox(width: 6),
                IconButton(
                  key: const Key('open-new-conv-dialog'),
                  tooltip: widget.store.strings.t('发起聊天', 'New Chat'),
                  style: IconButton.styleFrom(
                    backgroundColor: pal.surfaceSubtle,
                    side: BorderSide(color: pal.cardBorder, width: 0.7),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    minimumSize: const Size(36, 36),
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: _openCreateDialog,
                  icon: Icon(
                    Icons.add_rounded,
                    size: 21,
                    color: pal.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          Container(
            color: pal.surface,
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 9),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final (id, label) in filters) ...[
                    WeChatFilterPill(
                      label: label,
                      selected: ctrl.planeFilter == id,
                      onTap: () => ctrl.setPlaneFilter(id),
                    ),
                    const SizedBox(width: 3),
                  ],
                  if (ctrl.unreadConversationCount > 0 ||
                      ctrl.planeFilter == 'unread') ...[
                    WeChatFilterPill(
                      key: const Key('filter-unread-chip'),
                      label: ctrl.unreadConversationCount > 0
                          ? s.t(
                              '未读 (${ctrl.unreadConversationCount})',
                              'Unread (${ctrl.unreadConversationCount})',
                            )
                          : s.t('未读', 'Unread'),
                      selected: ctrl.planeFilter == 'unread',
                      onTap: () => ctrl.setPlaneFilter(
                        ctrl.planeFilter == 'unread' ? 'all' : 'unread',
                      ),
                    ),
                    const SizedBox(width: 3),
                  ],
                  if (ctrl.messageRequestsCount > 0 ||
                      ctrl.planeFilter == 'requests') ...[
                    WeChatFilterPill(
                      key: const Key('filter-message-requests-chip'),
                      icon: Icons.mark_chat_unread_outlined,
                      label: s.t(
                        '陌生人请求 (${ctrl.messageRequestsCount})',
                        'Requests (${ctrl.messageRequestsCount})',
                      ),
                      selected: ctrl.planeFilter == 'requests',
                      onTap: () => ctrl.setPlaneFilter(
                        ctrl.planeFilter == 'requests' ? 'all' : 'requests',
                      ),
                    ),
                    const SizedBox(width: 3),
                  ],
                  WeChatFilterPill(
                    key: const Key('toggle-archived-chip'),
                    icon: Icons.inventory_2_outlined,
                    label: ctrl.archivedConversationCount > 0
                        ? s.t(
                            '折叠 (${ctrl.archivedConversationCount})',
                            'Archive (${ctrl.archivedConversationCount})',
                          )
                        : s.t('折叠', 'Archive'),
                    selected: ctrl.showArchived,
                    onTap: () => ctrl.setShowArchived(!ctrl.showArchived),
                  ),
                ],
              ),
            ),
          ),
          Divider(height: 0.6, thickness: 0.6, color: pal.divider),
          if (ctrl.searchQuery.trim().isNotEmpty)
            Expanded(
              child: ctrl.searchResults.isEmpty
                  ? Center(
                      child: Text(
                        '没有找到相关聊天记录',
                        style: TextStyle(color: pal.textSecondary),
                      ),
                    )
                  : ListView.separated(
                      itemCount: ctrl.searchResults.length,
                      separatorBuilder: (_, _) =>
                          Divider(height: 0.6, color: pal.divider),
                      itemBuilder: (ctx, idx) {
                        final hit = ctrl.searchResults[idx];
                        final matchConv = ctrl.allConversations
                            .where(
                              (c) => c.conversationId == hit.conversationId,
                            )
                            .firstOrNull;
                        final convTitle = matchConv?.displayTitle ?? '聊天记录';
                        return ListTile(
                          tileColor: pal.surface,
                          leading: WeChatAvatar(label: convTitle, size: 40),
                          title: Text(
                            convTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w500,
                              color: pal.textPrimary,
                            ),
                          ),
                          subtitle: Text(
                            hit.displayText,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: pal.textSecondary),
                          ),
                          onTap: () async {
                            _searchCtrl.clear();
                            ctrl.searchDecryptedMessages('');
                            await ctrl.selectConversation(hit.conversationId);
                            if (mounted) _jumpToMessage(hit.messageId);
                          },
                        );
                      },
                    ),
            )
          else
            Expanded(
              child: convs.isEmpty
                  ? Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(28),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 72,
                              height: 72,
                              decoration: BoxDecoration(
                                color: pal.chipSelectedBg,
                                borderRadius: BorderRadius.circular(22),
                                border: Border.all(
                                  color: const Color(0x3307C160),
                                ),
                              ),
                              child: const Icon(
                                Icons.chat_bubble_outline_rounded,
                                size: 34,
                                color: WeChatColors.brandGreen,
                              ),
                            ),
                            const SizedBox(height: 16),
                            Text(
                              s.t('还没有聊天消息', 'No conversations yet'),
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: pal.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              s.t(
                                '支持端到端加密好友私聊、安全群聊与附近无网直连',
                                'End-to-end encrypted DMs, OpenMLS groups & offline mesh',
                              ),
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: pal.textSecondary,
                                height: 1.45,
                              ),
                            ),
                            const SizedBox(height: 16),
                            Container(
                              key: const Key('inbox-welcome-guide-card'),
                              constraints: const BoxConstraints(maxWidth: 320),
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: pal.surface,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: pal.cardBorder,
                                  width: 0.7,
                                ),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    s.t('快速开始 3 步上手', 'Quick Start'),
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: pal.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    s.t(
                                      '① 复制专属邀请链接发给好友\n② 无网时去「发现」面对面扫码直连\n③ 先打开「文件传输助手」随时记事发语音',
                                      '1. Share your invite link with friends\n2. Meet offline in Discover via face-to-face QR\n3. Try Saved Messages for private notes & voice',
                                    ),
                                    style: TextStyle(
                                      fontSize: 12,
                                      height: 1.5,
                                      color: pal.textSecondary,
                                    ),
                                  ),
                                  const SizedBox(height: 12),
                                  Wrap(
                                    alignment: WrapAlignment.center,
                                    spacing: 8,
                                    runSpacing: 8,
                                    children: [
                                      FilledButton.icon(
                                        onPressed: _openCreateDialog,
                                        icon: const Icon(
                                          Icons.add_rounded,
                                          size: 18,
                                        ),
                                        label: Text(s.t('发起聊天', 'New Chat')),
                                      ),
                                      OutlinedButton.icon(
                                        key: const Key('inbox-copy-invite-btn'),
                                        onPressed: () {
                                          final acct = ctrl.activeAccount;
                                          if (acct == null) return;
                                          final peerId = acct.primaryExternalId;
                                          final link =
                                              RelayChatDeepLink.buildWebInviteUrl(
                                                serviceUrl:
                                                    ctrl.endpoints.serviceUrl,
                                                peerId: peerId,
                                                displayName: acct.title,
                                              ) ??
                                              Uri(
                                                scheme: 'relaychat',
                                                host: 'add',
                                                queryParameters:
                                                    <String, String>{
                                                      'id': peerId,
                                                      if (acct.title
                                                          .trim()
                                                          .isNotEmpty)
                                                        'name': acct.title
                                                            .trim(),
                                                    },
                                              ).toString();
                                          unawaited(
                                            widget.store.mediaBridge
                                                .copySensitiveToClipboard(link),
                                          );
                                          _showToast(
                                            s.t(
                                              '已复制专属邀请链接，直接发给好友即可',
                                              'Invite link copied — share with friends',
                                            ),
                                          );
                                        },
                                        icon: const Icon(
                                          Icons.link_rounded,
                                          size: 17,
                                        ),
                                        label: Text(
                                          s.t('复制邀请链接', 'Copy Invite'),
                                        ),
                                      ),
                                      OutlinedButton.icon(
                                        key: const Key(
                                          'inbox-saved-messages-btn',
                                        ),
                                        onPressed: ctrl.busy
                                            ? null
                                            : () => ctrl.openSavedMessages(
                                                title: s.t(
                                                  '文件传输助手',
                                                  'Saved Messages',
                                                ),
                                              ),
                                        icon: const Icon(
                                          Icons.bookmark_border_rounded,
                                          size: 17,
                                        ),
                                        label: Text(
                                          s.t('文件传输助手', 'Saved Messages'),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      addAutomaticKeepAlives: false,
                      scrollCacheExtent: const ScrollCacheExtent.pixels(280),
                      // Uniform prototypeItem unlocks O(1) RenderSliverFixedExtentList
                      // scroll layout while adapting dynamically to user fontScale.
                      prototypeItem: Container(
                        decoration: const BoxDecoration(
                          border: Border(bottom: BorderSide(width: 0.5)),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        child: const Row(
                          children: [
                            SizedBox(width: 46, height: 46),
                            SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'A',
                                    maxLines: 1,
                                    style: TextStyle(
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  SizedBox(height: 4),
                                  Text(
                                    'A',
                                    maxLines: 1,
                                    style: TextStyle(fontSize: 13),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      itemCount: convs.length,
                      itemBuilder: (ctx, idx) {
                        final c = convs[idx];
                        final selected =
                            c.conversationId == ctrl.selectedConversationId;
                        final timeline = ctrl.effectiveTimelineFor(
                          c.conversationId,
                        );
                        final unifiedUnread = ctrl.unifiedUnreadCountFor(c);
                        final isHighlighted = wide && selected;
                        final rowBg = isHighlighted
                            ? pal.listSelectedBg
                            : c.pinned
                            ? pal.pinnedRowBg
                            : Colors.transparent;
                        final avatarIcon = switch (c.kind) {
                          'group' => Icons.groups_rounded,
                          'channel' =>
                            (c.plane == 'relaymesh' || c.plane == 'bitchat')
                                ? Icons.wifi_tethering
                                : Icons.campaign_rounded,
                          _ => null,
                        };
                        final groupMembers = c.kind == 'group'
                            ? ctrl.membersFor(c.conversationId)
                            : const <Never>[];
                        final memberLabels = groupMembers
                            .map(
                              (m) => WeChatFormatters.peerDisplayName(
                                m.externalId,
                                ctrl.peers,
                                myExternalId:
                                    ctrl.activeAccount?.primaryExternalId,
                              ),
                            )
                            .toList(growable: false);
                        final memberSeeds = groupMembers
                            .map((m) => m.externalId)
                            .toList(growable: false);
                        return RepaintBoundary(
                          child: Dismissible(
                            key: Key('conv-swipe-${c.conversationId}'),
                            background: Container(
                              color: pal.accent.withValues(alpha: 0.14),
                              alignment: Alignment.centerLeft,
                              padding: const EdgeInsets.only(left: 18),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.push_pin_outlined,
                                    size: 18,
                                    color: pal.accent,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    c.pinned
                                        ? s.t('取消置顶', 'Unpin')
                                        : s.t('置顶', 'Pin'),
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: pal.accent,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            secondaryBackground: Container(
                              color: pal.meshAmber.withValues(alpha: 0.16),
                              alignment: Alignment.centerRight,
                              padding: const EdgeInsets.only(right: 18),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    c.archived
                                        ? s.t('移出折叠', 'Unarchive')
                                        : s.t('折叠', 'Archive'),
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: pal.meshAmber,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Icon(
                                    Icons.inventory_2_outlined,
                                    size: 18,
                                    color: pal.meshAmber,
                                  ),
                                ],
                              ),
                            ),
                            confirmDismiss: (direction) async {
                              WeChatPlatform.selectionHaptic();
                              if (direction == DismissDirection.startToEnd) {
                                final nextPin = !c.pinned;
                                await ctrl.pinConversation(
                                  c.conversationId,
                                  pinned: nextPin,
                                );
                                _showToast(
                                  nextPin
                                      ? s.t('已置顶该聊天', 'Chat pinned')
                                      : s.t('已取消置顶', 'Chat unpinned'),
                                );
                              } else {
                                final nextArch = !c.archived;
                                await ctrl.archiveConversation(
                                  c.conversationId,
                                  archived: nextArch,
                                );
                                if (nextArch) {
                                  _showToast(
                                    s.t('已折叠该聊天', 'Chat archived'),
                                    undoLabel: s.t('撤销', 'Undo'),
                                    onUndo: () => unawaited(
                                      ctrl.archiveConversation(
                                        c.conversationId,
                                        archived: false,
                                      ),
                                    ),
                                  );
                                } else {
                                  _showToast(s.t('已移出折叠聊天', 'Chat unarchived'));
                                }
                              }
                              return false;
                            },
                            child: Semantics(
                              label:
                                  '聊天 ${c.displayTitle}${c.pinned ? ", 已置顶" : ""}${c.muted ? ", 免打扰" : ""}${c.unreadCount > 0 ? ", 未读 ${c.unreadCount} 条" : ""}',
                              child: Container(
                                decoration: BoxDecoration(
                                  color: rowBg,
                                  border: Border(
                                    bottom: BorderSide(
                                      color: pal.divider.withValues(
                                        alpha: 0.55,
                                      ),
                                      width: 0.5,
                                    ),
                                  ),
                                ),
                                child: Material(
                                  color: Colors.transparent,
                                  child: GestureDetector(
                                    onSecondaryTapUp: (details) => unawaited(
                                      _openConversationContextMenu(
                                        context,
                                        c,
                                        unifiedUnread: unifiedUnread,
                                        globalPos: details.globalPosition,
                                      ),
                                    ),
                                    child: InkWell(
                                      key: Key('conv-tile-${c.conversationId}'),
                                      onTap: () {
                                        WeChatPlatform.selectionHaptic();
                                        ctrl.selectConversation(
                                          c.conversationId,
                                        );
                                      },
                                      onLongPress: () => unawaited(
                                        _openConversationContextMenu(
                                          context,
                                          c,
                                          unifiedUnread: unifiedUnread,
                                        ),
                                      ),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 14,
                                          vertical: 11,
                                        ),
                                        child: Row(
                                          children: [
                                            c.kind == 'group' &&
                                                    memberLabels.length >= 2
                                                ? WeChatGroupMosaicAvatar(
                                                    memberLabels: memberLabels,
                                                    memberSeeds: memberSeeds,
                                                    fallbackLabel:
                                                        c.displayTitle,
                                                    fallbackSeed:
                                                        c.conversationId,
                                                    size: 46,
                                                    unreadCount: unifiedUnread,
                                                    showMutedRedDot: c.muted,
                                                    badgeKey: Key(
                                                      'conv-unread-badge-${c.conversationId}',
                                                    ),
                                                  )
                                                : WeChatAvatar(
                                                    label: c.displayTitle,
                                                    seed: c.conversationId,
                                                    icon: avatarIcon,
                                                    size: 46,
                                                    unreadCount: unifiedUnread,
                                                    showMutedRedDot: c.muted,
                                                    badgeKey: Key(
                                                      'conv-unread-badge-${c.conversationId}',
                                                    ),
                                                  ),
                                            const SizedBox(width: 12),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Row(
                                                    children: [
                                                      if (c.pinned) ...[
                                                        Icon(
                                                          Icons.push_pin,
                                                          key: Key(
                                                            'conv-pinned-icon-${c.conversationId}',
                                                          ),
                                                          size: 13,
                                                          color: pal.accent,
                                                        ),
                                                        const SizedBox(
                                                          width: 3,
                                                        ),
                                                      ],
                                                      if (c.plane ==
                                                              'relaymesh' ||
                                                          c.plane ==
                                                              'bitchat') ...[
                                                        Container(
                                                          width: 6,
                                                          height: 6,
                                                          decoration:
                                                              BoxDecoration(
                                                                color: pal
                                                                    .meshAmber,
                                                                shape: BoxShape
                                                                    .circle,
                                                              ),
                                                        ),
                                                        const SizedBox(
                                                          width: 4,
                                                        ),
                                                      ],
                                                      Expanded(
                                                        child: Text(
                                                          c.archived
                                                              ? '[已折叠] ${ctrl.displayTitleForConversation(c)}'
                                                              : ctrl.displayTitleForConversation(
                                                                  c,
                                                                ),
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 15.5,
                                                            fontWeight:
                                                                FontWeight.w500,
                                                            color:
                                                                pal.textPrimary,
                                                          ),
                                                        ),
                                                      ),
                                                      const SizedBox(width: 6),
                                                      Text(
                                                        WeChatFormatters.formatTimeShort(
                                                          ctrl.unifiedLastActivityMsFor(
                                                            c,
                                                          ),
                                                          isEnglish:
                                                              s.isEnglish,
                                                        ),
                                                        style: TextStyle(
                                                          fontSize: 11.5,
                                                          color: pal.textHint,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                  const SizedBox(height: 4),
                                                  Row(
                                                    children: [
                                                      if (!selected &&
                                                          ctrl
                                                              .draftFor(
                                                                c.conversationId,
                                                              )
                                                              .trim()
                                                              .isNotEmpty)
                                                        Text(
                                                          s.draftPrefix,
                                                          style: const TextStyle(
                                                            fontSize: 13,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                            color: WeChatColors
                                                                .unreadRed,
                                                          ),
                                                        )
                                                      else if (ctrl
                                                          .hasUnreadMention(
                                                            c.conversationId,
                                                          ))
                                                        Text(
                                                          s.mentionBadge,
                                                          style: const TextStyle(
                                                            fontSize: 13,
                                                            fontWeight:
                                                                FontWeight.w600,
                                                            color: WeChatColors
                                                                .unreadRed,
                                                          ),
                                                        ),
                                                      Expanded(
                                                        child: Text(
                                                          (!selected &&
                                                                  ctrl
                                                                      .draftFor(
                                                                        c.conversationId,
                                                                      )
                                                                      .trim()
                                                                      .isNotEmpty)
                                                              ? ctrl
                                                                    .draftFor(
                                                                      c.conversationId,
                                                                    )
                                                                    .trim()
                                                              : WeChatFormatters.conversationSubtitle(
                                                                  c,
                                                                  timeline,
                                                                  isEnglish: s
                                                                      .isEnglish,
                                                                ),
                                                          maxLines: 1,
                                                          overflow: TextOverflow
                                                              .ellipsis,
                                                          style: TextStyle(
                                                            fontSize: 13,
                                                            color: pal
                                                                .textSecondary,
                                                          ),
                                                        ),
                                                      ),
                                                      if (c.muted) ...[
                                                        const SizedBox(
                                                          width: 4,
                                                        ),
                                                        Icon(
                                                          Icons
                                                              .notifications_off_outlined,
                                                          key: Key(
                                                            'conv-muted-icon-${c.conversationId}',
                                                          ),
                                                          size: 14,
                                                          color: pal.textHint,
                                                        ),
                                                      ],
                                                    ],
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
        ],
      ),
    );
  }

  Widget _buildEmptyConversationState(BuildContext context) {
    final pal = WeChatColors.of(context);
    final title = widget.store.controller.activeAccount?.title;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 84,
              height: 84,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    WeChatColors.brandGreen.withValues(alpha: 0.14),
                    WeChatColors.brandGreen.withValues(alpha: 0.04),
                  ],
                ),
                borderRadius: BorderRadius.circular(26),
                border: Border.all(
                  color: WeChatColors.brandGreen.withValues(alpha: 0.18),
                ),
              ),
              child: const Icon(
                Icons.forum_rounded,
                size: 40,
                color: WeChatColors.brandGreen,
              ),
            ),
            const SizedBox(height: 18),
            Text(
              title != null && title.isNotEmpty
                  ? '微联 · $title'
                  : '微联 RelayChat',
              style: TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: pal.textPrimary,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '端到端加密聊天 · 联网自动同步 · 断网也能面对面直连',
              style: TextStyle(fontSize: 13, color: pal.textSecondary),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConversationPane(
    BuildContext context,
    ConversationSummary initialConv, {
    required bool showBack,
  }) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.store.timelineListenable,
      widget.store.conversationsListenable,
      widget.store.meshPeersListenable,
      widget.store.accountBusyListenable,
    ]),
    builder: (context, _) {
      final ctrl = widget.store.controller;
      final conv =
          ctrl.allConversations
              .where((c) => c.conversationId == initialConv.conversationId)
              .firstOrNull ??
          initialConv;
      return _buildConversationPaneContent(context, conv, showBack: showBack);
    },
  );

  Widget _buildConversationPaneContent(
    BuildContext context,
    ConversationSummary conv, {
    required bool showBack,
  }) {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final dualBinding = ctrl.bindingForConversation(conv);
    final merged = dualBinding != null && ctrl.showMergedChat;
    final rawAllMessages = merged
        ? ctrl.unifiedTimelineFor(conv.conversationId)
        : ctrl.timelineFor(conv.conversationId);
    final inChatQuery = _showInChatSearch
        ? _inChatSearchCtrl.text.trim().toLowerCase()
        : '';
    final projection = _resolveTimelineProjection(
      ctrl,
      conv.conversationId,
      rawAllMessages,
      inChatQuery,
    );
    final messages = projection.messages;
    final byRef = projection.byRef;
    _syncTtlCountdownTimer(projection.hasExpiring);
    final pinnedMsg = ctrl.pinnedMessageFor(conv.conversationId);
    final myId = ctrl.activeAccount?.primaryExternalId ?? '';
    final myName = ctrl.activeAccount?.title ?? s.t('我', 'Me');
    final groupMembers = conv.kind == 'group'
        ? ctrl.membersFor(conv.conversationId)
        : const <ParticipantSummary>[];
    final memberCount = conv.isMarmotGroup ? groupMembers.length : 0;
    final groupAnnouncement = ctrl.groupAnnouncementFor(conv.conversationId);
    final showAnnouncementBanner =
        groupAnnouncement != null &&
        _dismissedAnnouncementForConv != conv.conversationId;

    final ttlOptions = <(int?, String)>[
      (null, s.t('定时销毁：关闭', 'Disappearing: Off')),
      (30000, s.t('30秒后自动销毁', 'Expire in 30s')),
      (300000, s.t('5分钟后自动销毁', 'Expire in 5m')),
      (3600000, s.t('1小时后自动销毁', 'Expire in 1h')),
      (86400000, s.t('24小时后自动销毁', 'Expire in 24h')),
    ];

    // Evaluate `conv.isPublicBroadcast` FIRST so plaintext RelayMesh/BitChat broadcast
    // channels can NEVER be mistaken for E2EE Noise XX direct chats (Round-3 #6).
    final headerSubtitle = conv.isPublicBroadcast
        ? ((conv.plane == 'relaymesh' || conv.plane == 'bitchat')
              ? s.t('未加密近场公开广播（明文）', 'Unencrypted Nearby Broadcast')
              : s.t('未加密公开频道（所有人可见）', 'Unencrypted Public Channel'))
        : (dualBinding != null && ctrl.unifiedDualPlaneEnabled)
        ? s.t('在线 + 附近直连（断网自动切换）', 'Online + Nearby Mesh (Auto-Failover)')
        : (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
        ? s.t('无网近场端到端加密', 'Offline Nearby E2EE Mesh')
        : s.t('端到端隐私保护', 'End-to-End Encrypted');

    final convDisplayTitle = ctrl.displayTitleForConversation(conv);
    final pal = WeChatColors.of(context);
    return ColoredBox(
      color: pal.canvasBg,
      child: Column(
        children: [
          Container(
            height: WeChatLayout.desktopHeaderHeight,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: pal.chromeBg,
              border: Border(
                bottom: BorderSide(color: pal.divider, width: 0.6),
              ),
            ),
            child: Row(
              children: [
                if (showBack)
                  IconButton(
                    key: const Key('conv-back-btn'),
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      WeChatPlatform.backIcon(),
                      size: 20,
                      color: pal.textPrimary,
                    ),
                    onPressed: () {
                      WeChatPlatform.selectionHaptic();
                      ctrl.selectConversation(null);
                    },
                  )
                else ...[
                  WeChatAvatar(
                    label: convDisplayTitle,
                    seed: conv.conversationId,
                    icon: conv.kind == 'group'
                        ? Icons.groups_rounded
                        : conv.kind == 'channel'
                        ? Icons.wifi_tethering
                        : null,
                    size: 34,
                  ),
                  const SizedBox(width: 10),
                ],
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: showBack
                        ? CrossAxisAlignment.center
                        : CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${conv.archived ? "[已折叠] " : ""}$convDisplayTitle${memberCount > 0 ? " ($memberCount)" : ""}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.2,
                          color: pal.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            conv.isPublicBroadcast
                                ? Icons.campaign_rounded
                                : (conv.plane == 'relaymesh' ||
                                      conv.plane == 'bitchat')
                                ? Icons.wifi_tethering_rounded
                                : Icons.lock_rounded,
                            size: 11.5,
                            color: conv.isPublicBroadcast
                                ? WeChatColors.unreadRed
                                : (conv.plane == 'relaymesh' ||
                                      conv.plane == 'bitchat')
                                ? pal.meshAmber
                                : pal.accent,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            headerSubtitle,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: conv.isPublicBroadcast
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: conv.isPublicBroadcast
                                  ? WeChatColors.unreadRed
                                  : (conv.plane == 'relaymesh' ||
                                        conv.plane == 'bitchat')
                                  ? pal.meshAmber
                                  : pal.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (dualBinding != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: WeChatPopupMenu<String>(
                      key: const Key('dual-plane-switch-btn'),
                      tooltip: widget.store.strings.t(
                        '有网 / 无网互通切换',
                        'Switch Online / Offline Channel',
                      ),
                      minWidth: 186,
                      onSelected: (action) {
                        if (action == 'toggle_merge') {
                          ctrl.setChatMerge(!merged);
                        } else if (action == 'switch_plane') {
                          unawaited(
                            ctrl.switchOrCreateLinkedPlaneConversation(conv),
                          );
                        }
                      },
                      itemsBuilder: (_) => [
                        WeChatMenuAction(
                          value: 'toggle_merge',
                          label: merged ? '关闭合并时间线' : '合并查看有网/无网记录',
                          icon: Icons.merge_type_rounded,
                          selected: merged,
                        ),
                        WeChatMenuAction(
                          value: 'switch_plane',
                          label: conv.plane == 'nostr'
                              ? '切换至无网近场直连发送'
                              : '切换至互联网 NIP-17 发送',
                          icon: conv.plane == 'nostr'
                              ? Icons.wifi_tethering_rounded
                              : Icons.public_rounded,
                        ),
                      ],
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: pal.chipSelectedBg,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: const Color(0x4407C160),
                            width: 0.8,
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.swap_horiz_rounded,
                              size: 13.5,
                              color: WeChatColors.brandGreen,
                            ),
                            const SizedBox(width: 3),
                            Text(
                              conv.plane == 'nostr' ? '互通' : '无网',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: pal.chipSelectedText,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (conv.supportsCalls) ...[
                  IconButton(
                    key: const Key('start-audio-call-btn'),
                    visualDensity: VisualDensity.compact,
                    tooltip: widget.store.strings.t('语音通话', 'Voice Call'),
                    icon: Icon(
                      Icons.call_outlined,
                      size: 21,
                      color: pal.textPrimary,
                    ),
                    onPressed: ctrl.busy
                        ? null
                        : () => ctrl.startCall(
                            conversationId: conv.conversationId,
                            video: false,
                          ),
                  ),
                  if (!showBack)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: widget.store.strings.t('视频通话', 'Video Call'),
                      icon: Icon(
                        Icons.videocam_outlined,
                        size: 22,
                        color: pal.textPrimary,
                      ),
                      onPressed: ctrl.busy
                          ? null
                          : () => ctrl.startCall(
                              conversationId: conv.conversationId,
                              video: true,
                            ),
                    ),
                ],
                if (conv.isMarmotGroup)
                  IconButton(
                    key: const Key('mls-inspector-btn'),
                    visualDensity: VisualDensity.compact,
                    tooltip: widget.store.strings.t('群聊信息', 'Group Info'),
                    icon: Icon(
                      Icons.people_outline_rounded,
                      size: 21,
                      color: !showBack && _showGroupDrawer
                          ? WeChatColors.brandGreen
                          : pal.textPrimary,
                    ),
                    onPressed: () => _openMlsInspector(conv, wide: !showBack),
                  ),
                WeChatPopupMenu<String>(
                  key: const Key('conv-more-menu-btn'),
                  tooltip: widget.store.strings.t('聊天设置', 'Chat Info'),
                  icon: Icon(
                    Icons.more_horiz,
                    size: 22,
                    color: pal.textPrimary,
                  ),
                  onSelected: (action) async {
                    if (ctrl.busy &&
                        action != 'join_call' &&
                        action != 'in_chat_search' &&
                        action != 'media_gallery' &&
                        action != 'starred_messages' &&
                        action != 'export_history') {
                      return;
                    }
                    switch (action) {
                      case 'in_chat_search':
                        setState(() {
                          _showInChatSearch = !_showInChatSearch;
                          if (!_showInChatSearch) _inChatSearchCtrl.clear();
                        });
                      case 'starred_messages':
                        await _openStarredMessagesDialog(conv);
                      case 'export_history':
                        await _openExportHistoryDialog(conv);
                      case 'safety':
                        await _scheduleCheckIn(conv);
                      case 'media_gallery':
                        await _openMediaGalleryDialog(conv);
                      case 'video_call':
                        await ctrl.startCall(
                          conversationId: conv.conversationId,
                          video: true,
                        );
                      case 'join_call':
                        await _openJoinCallDialog(conv.conversationId);
                      case 'pin':
                        await ctrl.pinConversation(
                          conv.conversationId,
                          pinned: !conv.pinned,
                        );
                      case 'mute':
                        await ctrl.muteConversation(
                          conv.conversationId,
                          muted: !conv.muted,
                        );
                      case 'flush_outbox':
                        await ctrl.flushPendingOutbox();
                      case 'archive':
                        final archiving = !conv.archived;
                        await ctrl.archiveConversation(
                          conv.conversationId,
                          archived: archiving,
                        );
                        if (showBack && archiving) {
                          await ctrl.selectConversation(null);
                        }
                      case 'delete':
                        await ctrl.deleteConversation(conv.conversationId);
                        if (showBack) {
                          await ctrl.selectConversation(null);
                        }
                    }
                  },
                  itemsBuilder: (_) => [
                    WeChatMenuAction(
                      key: const Key('conv-in-chat-search-item'),
                      value: 'in_chat_search',
                      label: s.t('查找聊天内容', 'Search in Chat'),
                      icon: Icons.search_rounded,
                      selected: _showInChatSearch,
                    ),
                    WeChatMenuAction(
                      key: const Key('conv-starred-item'),
                      value: 'starred_messages',
                      label: s.t('收藏消息', 'Starred Messages'),
                      icon: Icons.star_outline_rounded,
                    ),
                    WeChatMenuAction(
                      key: const Key('conv-export-item'),
                      value: 'export_history',
                      label: s.t('导出本地记录 (MD/JSON)', 'Export History'),
                      icon: Icons.download_outlined,
                    ),
                    WeChatMenuAction(
                      key: const Key('conv-media-gallery-item'),
                      value: 'media_gallery',
                      label: s.t('媒体与文件', 'Media & Files'),
                      icon: Icons.photo_library_outlined,
                    ),
                    if (ctrl.safetyConversationId == null &&
                        ctrl.canScheduleCheckIn(conv))
                      WeChatMenuAction(
                        key: const Key('schedule-safety'),
                        value: 'safety',
                        label: s.t('定时安全签到', 'Safety check-in'),
                        icon: Icons.alarm,
                      ),
                    if (conv.supportsCalls && showBack)
                      WeChatMenuAction(
                        value: 'video_call',
                        label: s.t('视频通话', 'Video Call'),
                        icon: Icons.videocam_outlined,
                      ),
                    if (conv.supportsCalls)
                      WeChatMenuAction(
                        value: 'join_call',
                        label: s.t('加入多人通话房间', 'Join Call Room'),
                        icon: Icons.call_merge_rounded,
                      ),
                    WeChatMenuAction(
                      key: const Key('conv-pin-item'),
                      value: 'pin',
                      label: conv.pinned
                          ? s.t('取消置顶', 'Unpin Chat')
                          : s.t('置顶聊天', 'Pin Chat'),
                      icon: Icons.push_pin_outlined,
                      selected: conv.pinned,
                    ),
                    WeChatMenuAction(
                      key: const Key('conv-mute-item'),
                      value: 'mute',
                      label: conv.muted
                          ? s.t('关闭免打扰', 'Unmute')
                          : s.t('消息免打扰', 'Mute Notifications'),
                      icon: conv.muted
                          ? Icons.notifications_active_outlined
                          : Icons.notifications_off_outlined,
                      selected: conv.muted,
                    ),
                    WeChatMenuAction(
                      key: const Key('conv-flush-outbox-item'),
                      value: 'flush_outbox',
                      label: s.t('重发待发送消息', 'Retry Pending'),
                      icon: Icons.refresh_rounded,
                    ),
                    WeChatMenuAction(
                      key: const Key('conv-archive-item'),
                      value: 'archive',
                      label: conv.archived
                          ? s.t('移出折叠聊天', 'Unarchive')
                          : s.t('折叠该聊天', 'Archive Chat'),
                      icon: Icons.inventory_2_outlined,
                    ),
                    WeChatMenuAction(
                      key: const Key('conv-delete-item'),
                      value: 'delete',
                      label: s.t('删除该聊天', 'Delete Chat'),
                      icon: Icons.delete_outline_rounded,
                      isDestructive: true,
                      dividerBefore: true,
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (ctrl.isConversationMessageRequest(conv))
            Container(
              key: const Key('message-request-banner'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: pal.bannerWarnBg,
                border: Border(
                  bottom: BorderSide(color: pal.bannerWarnBorder, width: 0.7),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.mark_chat_unread_outlined,
                    size: 18,
                    color: WeChatColors.orangeAccent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t(
                        '陌生人消息请求（已禁用自动下载媒体与通知提示）',
                        'Message Request from unknown sender (media auto-download & alerts muted)',
                      ),
                      style: TextStyle(fontSize: 12.5, color: pal.textPrimary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    key: const Key('message-request-block-btn'),
                    onPressed: ctrl.busy
                        ? null
                        : () => unawaited(ctrl.blockMessageRequest(conv)),
                    child: Text(s.t('拉黑', 'Block')),
                  ),
                  const SizedBox(width: 6),
                  FilledButton(
                    key: const Key('message-request-accept-btn'),
                    onPressed: ctrl.busy
                        ? null
                        : () => unawaited(ctrl.acceptMessageRequest(conv)),
                    child: Text(s.t('接受', 'Accept')),
                  ),
                ],
              ),
            ),
          if (conv.isPublicBroadcast)
            Container(
              key: const Key('public-broadcast-warning-banner'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              decoration: BoxDecoration(
                color: pal.bannerWarnBg,
                border: Border(
                  bottom: BorderSide(color: pal.bannerWarnBorder, width: 0.7),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.campaign_rounded,
                    size: 16,
                    color: WeChatColors.unreadRed,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
                          ? s.t(
                              '未加密近场公开广播：附近任何设备可见，请勿发送隐私信息',
                              'Unencrypted Nearby Broadcast: visible to any radio nearby — do not share secrets',
                            )
                          : s.t(
                              '未加密公开频道：全网中继可见，请勿发送隐私信息',
                              'Unencrypted Public Channel: publicly visible on relays — do not share secrets',
                            ),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: WeChatColors.unreadRed,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (ctrl.safetyDeadline(conv.conversationId) case final int due)
            TextButton.icon(
              key: const Key('cancel-safety'),
              icon: const Icon(Icons.check_circle_outline),
              onPressed: ctrl.cancelCheckIn,
              label: Text(
                s.t(
                  '我已安全，取消 ${DateTime.fromMillisecondsSinceEpoch(due).toString().substring(0, 16)} 的自动提醒',
                  'I am safe. Cancel alert at ${DateTime.fromMillisecondsSinceEpoch(due).toString().substring(0, 16)}',
                ),
              ),
            ),
          if (_showInChatSearch)
            Container(
              key: const Key('in-chat-search-bar'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              decoration: BoxDecoration(
                color: pal.surface,
                border: Border(
                  bottom: BorderSide(color: pal.divider, width: 0.7),
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: SizedBox(
                      height: 34,
                      child: TextField(
                        key: const Key('in-chat-search-input'),
                        controller: _inChatSearchCtrl,
                        autofocus: true,
                        onChanged: (_) => setState(() {
                          _anchorId = null;
                          _inChatSearchMatchIndex = -1;
                        }),
                        style: TextStyle(
                          fontSize: 13.5,
                          color: pal.textPrimary,
                        ),
                        decoration: InputDecoration(
                          filled: true,
                          fillColor: pal.surfaceSubtle,
                          hintText: s.t('在本会话中搜索消息…', 'Search in this chat…'),
                          prefixIcon: const Icon(
                            Icons.search_rounded,
                            size: 17,
                          ),
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: 4,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(9),
                            borderSide: BorderSide.none,
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(9),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (inChatQuery.isNotEmpty) ...[
                    Padding(
                      padding: const EdgeInsets.only(left: 10),
                      child: Text(
                        s.t(
                          '${messages.length} 条匹配',
                          '${messages.length} match(es)',
                        ),
                        style: TextStyle(
                          fontSize: 12,
                          color: pal.textSecondary,
                        ),
                      ),
                    ),
                    if (messages.isNotEmpty) ...[
                      IconButton(
                        key: const Key('in-chat-search-prev-btn'),
                        visualDensity: VisualDensity.compact,
                        tooltip: s.t('上一条匹配', 'Previous match'),
                        icon: const Icon(
                          Icons.keyboard_arrow_up_rounded,
                          size: 18,
                        ),
                        onPressed: () {
                          final next =
                              (math.max(0, _inChatSearchMatchIndex) -
                                  1 +
                                  messages.length) %
                              messages.length;
                          setState(() => _inChatSearchMatchIndex = next);
                          _jumpToMessage(messages[next].messageId);
                        },
                      ),
                      IconButton(
                        key: const Key('in-chat-search-next-btn'),
                        visualDensity: VisualDensity.compact,
                        tooltip: s.t('下一条匹配', 'Next match'),
                        icon: const Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 18,
                        ),
                        onPressed: () {
                          final next =
                              (_inChatSearchMatchIndex + 1) % messages.length;
                          setState(() => _inChatSearchMatchIndex = next);
                          _jumpToMessage(messages[next].messageId);
                        },
                      ),
                    ],
                  ],
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close_rounded, size: 18),
                    onPressed: () => setState(() {
                      _showInChatSearch = false;
                      _inChatSearchCtrl.clear();
                    }),
                  ),
                ],
              ),
            ),
          if (pinnedMsg != null)
            Container(
              key: const Key('pinned-message-banner'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              decoration: BoxDecoration(
                color: pal.surfaceElevated,
                border: Border(
                  bottom: BorderSide(color: pal.divider, width: 0.6),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.push_pin_rounded, size: 14.5, color: pal.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${s.t("置顶消息：", "Pinned: ")}${pinnedMsg.displayText}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: pal.textPrimary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('unpin-message-btn'),
                    visualDensity: VisualDensity.compact,
                    tooltip: s.t('取消置顶', 'Unpin'),
                    icon: Icon(
                      Icons.close_rounded,
                      size: 16,
                      color: pal.textSecondary,
                    ),
                    onPressed: () =>
                        ctrl.setPinnedMessage(conv.conversationId, null),
                  ),
                ],
              ),
            ),
          if (showAnnouncementBanner)
            Container(
              key: const Key('group-announcement-banner'),
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: pal.chipSelectedBg,
                border: Border(
                  bottom: BorderSide(color: pal.divider, width: 0.6),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.campaign_rounded, size: 16, color: pal.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '群公告：$groupAnnouncement',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: pal.chipSelectedText,
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: Icon(
                      Icons.close_rounded,
                      size: 16,
                      color: pal.textSecondary,
                    ),
                    onPressed: () => setState(
                      () => _dismissedAnnouncementForConv = conv.conversationId,
                    ),
                  ),
                ],
              ),
            ),
          ValueListenableBuilder<int>(
            valueListenable: widget.store.callsListenable,
            builder: (context, _, _) {
              final activeCall = ctrl.activeCall;
              if (activeCall == null) return const SizedBox.shrink();
              return RepaintBoundary(
                child: _buildActiveCallBar(context, activeCall),
              );
            },
          ),
          Expanded(
            child: messages.isEmpty
                ? Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: pal.surfaceSubtle,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: pal.cardBorder, width: 0.7),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            conv.isPublicBroadcast
                                ? Icons.campaign_outlined
                                : Icons.lock_outline_rounded,
                            size: 14,
                            color: conv.isPublicBroadcast
                                ? pal.textSecondary
                                : WeChatColors.brandGreen,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            conv.isPublicBroadcast
                                ? '已进入公开频道，发条消息打个招呼吧'
                                : '消息已全程开启隐私保护，开始聊天吧',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: pal.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : Builder(
                    builder: (context) {
                      final older = ctrl.hasOlderInChat(conv, merged: merged)
                          ? 1
                          : 0;
                      final anchor = _anchorId == null
                          ? -1
                          : messages.indexWhere(
                              (m) => m.messageId == _anchorId,
                            );
                      final pivot = anchor < 0 ? 0 : anchor + older;
                      const center = ValueKey('timeline-center');
                      Widget row(BuildContext ctx, int idx) {
                        final hasOlder = older != 0;
                        if (hasOlder && idx == 0) {
                          return Center(
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: TextButton.icon(
                                key: const Key('load-older-messages-btn'),
                                style: TextButton.styleFrom(
                                  foregroundColor: Theme.of(context)
                                      .colorScheme
                                      .secondary,
                                ),
                                onPressed: ctrl.busy
                                    ? null
                                    : () => ctrl.loadEarlierInChat(
                                        conv,
                                        merged: merged,
                                      ),
                                icon: const Icon(Icons.history, size: 16),
                                label: Text(
                                  widget.store.strings.t(
                                    '查看更多历史消息',
                                    'Load Older Messages',
                                  ),
                                ),
                              ),
                            ),
                          );
                        }
                        final msgIndex = hasOlder ? idx - 1 : idx;
                        final msg = messages[msgIndex];
                        final prevMsg = msgIndex > 0
                            ? messages[msgIndex - 1]
                            : null;
                        final showTimestamp =
                            prevMsg == null ||
                            (msg.createdAtMs - prevMsg.createdAtMs).abs() >=
                                300000;
                        final tsLabel = showTimestamp
                            ? WeChatFormatters.formatChatTimestamp(
                                msg.createdAtMs,
                                isEnglish: s.isEnglish,
                              )
                            : '';
                        final outgoing =
                            ctrl.activeAccount?.ownsExternalId(
                              msg.senderExternalId,
                            ) ??
                            (msg.senderExternalId == myId);
                        final isHighlighted =
                            _highlightedMessageId == msg.messageId;
                        return Center(
                          key: ValueKey(
                            'msg-row-${msg.conversationId}-${msg.messageId}',
                          ),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              maxWidth: WeChatLayout.chatReadingMaxWidth,
                            ),
                            child: Container(
                              decoration: BoxDecoration(
                                color: isHighlighted
                                    ? pal.accent.withValues(alpha: 0.12)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (tsLabel.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(
                                        top: 8,
                                        bottom: 10,
                                      ),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 3,
                                        ),
                                        decoration: BoxDecoration(
                                          color: pal.isDark
                                              ? const Color(0xFF1E2632)
                                              : const Color(0x0D0F172A),
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: Text(
                                          tsLabel,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: pal.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  RepaintBoundary(
                                    child: _buildMessageBubble(
                                      context,
                                      conv,
                                      msg,
                                      outgoing,
                                      myId: myId,
                                      myName: myName,
                                      byRef: byRef,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      }

                      // Anchor the target at offset zero, independent of bubble heights.
                      return Stack(
                        children: [
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            child: CustomScrollView(
                              controller: _timelineScrollCtrl,
                              scrollCacheExtent: const ScrollCacheExtent.pixels(
                                360,
                              ),
                              keyboardDismissBehavior:
                                  ScrollViewKeyboardDismissBehavior.onDrag,
                              center: center,
                              slivers: [
                                if (pivot > 0)
                                  SliverList.builder(
                                    addAutomaticKeepAlives: false,
                                    itemCount: pivot,
                                    itemBuilder: (ctx, i) =>
                                        row(ctx, pivot - 1 - i),
                                  ),
                                SliverPadding(
                                  key: center,
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 12,
                                  ),
                                  sliver: SliverList.builder(
                                    addAutomaticKeepAlives: false,
                                    itemCount: messages.length + older - pivot,
                                    itemBuilder: (ctx, i) =>
                                        row(ctx, pivot + i),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (_showScrollToBottomPill)
                            Positioned(
                              right: 18,
                              bottom: 14,
                              child: Material(
                                color: pal.surface,
                                borderRadius: BorderRadius.circular(18),
                                child: InkWell(
                                  key: const Key('scroll-to-bottom-pill'),
                                  borderRadius: BorderRadius.circular(18),
                                  onTap: () {
                                    setState(() => _unreadWhileScrolledUp = 0);
                                    _scheduleScrollToBottom(jump: false);
                                  },
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 7,
                                    ),
                                    decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(18),
                                      border: Border.all(
                                        color: pal.cardBorder,
                                        width: 0.8,
                                      ),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.arrow_downward_rounded,
                                          size: 15,
                                          color: pal.accent,
                                        ),
                                        const SizedBox(width: 5),
                                        Text(
                                          _unreadWhileScrolledUp > 0
                                              ? s.t(
                                                  '$_unreadWhileScrolledUp 条新消息',
                                                  '$_unreadWhileScrolledUp new',
                                                )
                                              : s.t('回到底部', 'Latest'),
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: pal.textPrimary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      );
                    },
                  ),
          ),
          if (_holdRecording)
            ListenableBuilder(
              listenable: _recordTick,
              builder: (_, _) => Container(
                key: const Key('hold-to-talk-overlay'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 14,
                ),
                decoration: BoxDecoration(
                  color: _holdRecordCancelling
                      ? WeChatColors.unreadRed.withValues(alpha: 0.92)
                      : const Color(0xEE13221C),
                  border: Border(
                    top: BorderSide(color: pal.divider, width: 0.6),
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      _holdRecordCancelling
                          ? Icons.delete_sweep_rounded
                          : Icons.mic_rounded,
                      color: Colors.white,
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    SizedBox(
                      height: 22,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          for (final lv in _holdRecordLevels)
                            Container(
                              width: 3.5,
                              height: (5 + lv * 17).clamp(5.0, 22.0),
                              margin: const EdgeInsets.symmetric(
                                horizontal: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: _holdRecordCancelling
                                    ? Colors.white70
                                    : WeChatColors.brandGreenBright,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Text(
                      '${(_holdRecordElapsedMs / 1000).toStringAsFixed(1)}s · ${_holdRecordCancelling ? widget.store.strings.releaseToCancel : widget.store.strings.holdToTalkHint}',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (conv.kind == 'group' && groupMembers.isNotEmpty)
            ValueListenableBuilder<TextEditingValue>(
              valueListenable: _composerCtrl,
              builder: (_, value, child) =>
                  value.text.endsWith('@') ? child! : const SizedBox.shrink(),
              child: Container(
                key: const Key('group-mention-picker'),
                width: double.infinity,
                color: pal.chromeBg,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      WeChatChoicePill(
                        label: '@所有人',
                        selected: false,
                        onTap: () {
                          _composerCtrl.text = '${_composerCtrl.text}所有人 ';
                          _composerCtrl.selection = TextSelection.collapsed(
                            offset: _composerCtrl.text.length,
                          );
                        },
                      ),
                      const SizedBox(width: 6),
                      for (final m in groupMembers.where(
                        (gm) =>
                            !(ctrl.activeAccount?.ownsExternalId(
                                  gm.externalId,
                                ) ??
                                false),
                      )) ...[
                        Builder(
                          builder: (_) {
                            final mName = WeChatFormatters.peerDisplayName(
                              m.externalId,
                              ctrl.peers,
                              myExternalId: myId,
                              myAccount: ctrl.activeAccount,
                            );
                            return Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: WeChatChoicePill(
                                label: '@$mName',
                                selected: false,
                                onTap: () {
                                  _composerCtrl.text =
                                      '${_composerCtrl.text}$mName ';
                                  _composerCtrl.selection =
                                      TextSelection.collapsed(
                                        offset: _composerCtrl.text.length,
                                      );
                                },
                              ),
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          if (_multiSelectMode)
            Container(
              key: const Key('multi-select-toolbar'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: pal.surface,
                border: Border(top: BorderSide(color: pal.divider, width: 0.8)),
              ),
              child: SafeArea(
                top: false,
                child: Row(
                  children: [
                    Text(
                      '已选 ${_selectedMessageIds.length} 条',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: pal.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    OutlinedButton.icon(
                      key: const Key('batch-forward-btn'),
                      onPressed: _selectedMessageIds.isEmpty || ctrl.busy
                          ? null
                          : _openBatchForwardDialog,
                      icon: const Icon(
                        Icons.forward_to_inbox_rounded,
                        size: 16,
                      ),
                      label: Text(widget.store.strings.t('转发', 'Forward')),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: const Key('batch-redact-btn'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: WeChatColors.unreadRed,
                      ),
                      onPressed: _selectedMessageIds.isEmpty || ctrl.busy
                          ? null
                          : () async {
                              final ids = _selectedMessageIds.toList(
                                growable: false,
                              );
                              setState(() {
                                _multiSelectMode = false;
                                _selectedMessageIds.clear();
                              });
                              await ctrl.batchRedactMessages(ids);
                            },
                      icon: const Icon(Icons.undo_rounded, size: 16),
                      label: Text(widget.store.strings.t('撤回', 'Recall')),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      key: const Key('exit-multi-select-btn'),
                      onPressed: () => setState(() {
                        _multiSelectMode = false;
                        _selectedMessageIds.clear();
                      }),
                      child: Text(widget.store.strings.t('取消', 'Cancel')),
                    ),
                  ],
                ),
              ),
            ),
          if (ctrl.replyingTo != null || ctrl.editingMessage != null)
            Container(
              color: pal.surfaceSubtle,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Row(
                children: [
                  Icon(
                    ctrl.editingMessage != null ? Icons.edit : Icons.reply,
                    size: 16,
                    color: pal.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      ctrl.editingMessage != null
                          ? '重新编辑：${ctrl.editingMessage!.displayText}'
                          : '引用：${ctrl.replyingTo!.displayText}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13, color: pal.textSecondary),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: widget.store.strings.t('取消', 'Cancel'),
                    icon: Icon(Icons.close, size: 17, color: pal.textSecondary),
                    onPressed: () {
                      final editingBody = ctrl.editingMessage?.decryptedBody;
                      if (editingBody != null &&
                          _composerCtrl.text == editingBody) {
                        _composerCtrl.clear();
                      }
                      ctrl.setReplyingTo(null);
                      ctrl.setEditingMessage(null);
                    },
                  ),
                ],
              ),
            ),
          Material(
            color: pal.canvasBg,
            child: SafeArea(
              top: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ValueListenableBuilder<int>(
                    valueListenable: widget.store.transfersListenable,
                    builder: (context, _, _) {
                      final pct = ctrl.activeUploadPercent;
                      if (pct == null) return const SizedBox.shrink();
                      final progress = LinearProgressIndicator(
                        key: const Key('attachment-upload-progress'),
                        value: (pct / 100.0).clamp(0.05, 1.0),
                        minHeight: 2.5,
                        color: pal.accent,
                      );
                      if (!ctrl.canCancelUpload) return progress;
                      return Row(
                        children: [
                          Expanded(child: progress),
                          TextButton(
                            key: const Key('pause-upload'),
                            onPressed: () async {
                              final paused = await ctrl.cancelCurrentUpload();
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    paused
                                        ? s.t(
                                            '上传已停止。重新选择同一文件可续传。',
                                            'Upload stopped. Select the same file to resume.',
                                          )
                                        : s.t(
                                            '当前无法停止，请检查发送状态',
                                            'Cannot stop now. Check delivery status.',
                                          ),
                                  ),
                                ),
                              );
                            },
                            child: Text(s.t('停止上传', 'Stop upload')),
                          ),
                        ],
                      );
                    },
                  ),
                  Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: WeChatLayout.chatReadingMaxWidth,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: pal.surface,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: pal.cardBorder,
                              width: 0.7,
                            ),
                          ),
                          child: ValueListenableBuilder<TextEditingValue>(
                            valueListenable: _composerCtrl,
                            builder: (context, value, _) {
                              final utf8Len = conv.isBitchatPublic
                                  ? utf8.encode(value.text).length
                                  : 0;
                              final overBitchatLimit =
                                  conv.isBitchatPublic && utf8Len > 138;
                              return Row(
                                children: [
                                  if (conv.supportsAttachments)
                                    GestureDetector(
                                      onLongPressStart: ctrl.busy
                                          ? null
                                          : (_) =>
                                                unawaited(_startHoldToTalk()),
                                      onLongPressMoveUpdate: (details) {
                                        if (!_holdRecording) return;
                                        final cancelling =
                                            details.offsetFromOrigin.dy < -55;
                                        if (cancelling !=
                                            _holdRecordCancelling) {
                                          setState(
                                            () => _holdRecordCancelling =
                                                cancelling,
                                          );
                                        }
                                      },
                                      onLongPressEnd: (_) => unawaited(
                                        _finishHoldToTalk(
                                          cancel: _holdRecordCancelling,
                                        ),
                                      ),
                                      onLongPressCancel: () => unawaited(
                                        _finishHoldToTalk(cancel: true),
                                      ),
                                      child: IconButton(
                                        key: const Key('record-voice-note-btn'),
                                        visualDensity: VisualDensity.compact,
                                        tooltip: widget.store.strings.t(
                                          '点击发送语音 · 长按自由录音（上滑取消）',
                                          'Tap to send voice · Hold to record (slide up to cancel)',
                                        ),
                                        icon: Icon(
                                          _holdRecording
                                              ? Icons.mic_rounded
                                              : Icons.keyboard_voice_outlined,
                                          size: 24,
                                          color: _holdRecording
                                              ? WeChatColors.brandGreen
                                              : pal.textPrimary,
                                        ),
                                        onPressed: ctrl.busy
                                            ? null
                                            : _recordAndSendVoiceNote,
                                      ),
                                    ),
                                  Expanded(
                                    child: Focus(
                                      onKeyEvent: (_, event) {
                                        if (WeChatPlatform.isDesktop() &&
                                            event is KeyDownEvent &&
                                            (event.logicalKey ==
                                                    LogicalKeyboardKey.enter ||
                                                event.logicalKey ==
                                                    LogicalKeyboardKey
                                                        .numpadEnter) &&
                                            !HardwareKeyboard
                                                .instance
                                                .isShiftPressed &&
                                            !ctrl.busy &&
                                            !overBitchatLimit) {
                                          _sendText();
                                          return KeyEventResult.handled;
                                        }
                                        return KeyEventResult.ignored;
                                      },
                                      child: TextField(
                                        key: const Key('composer-input'),
                                        controller: _composerCtrl,
                                        focusNode: _composerFocus,
                                        minLines: 1,
                                        maxLines: 4,
                                        textCapitalization:
                                            TextCapitalization.sentences,
                                        onTap: () {
                                          if (_showEmojiPanel ||
                                              _showPlusPanel) {
                                            setState(() {
                                              _showEmojiPanel = false;
                                              _showPlusPanel = false;
                                            });
                                          }
                                        },
                                        onSubmitted: (_) => _sendText(),
                                        style: TextStyle(
                                          fontSize: 15,
                                          color: pal.textPrimary,
                                        ),
                                        decoration: InputDecoration(
                                          filled: true,
                                          fillColor: pal.surfaceSubtle,
                                          hintText: conv.plane == 'bitchat'
                                              ? s.t('输入简短消息…', 'Short message…')
                                              : WeChatPlatform.isDesktop()
                                              ? s.t(
                                                  '发消息… (Enter 发送，Shift+Enter 换行)',
                                                  'Message… (Enter to send, Shift+Enter newline)',
                                                )
                                              : s.t('发消息…', 'Message…'),
                                          hintStyle: TextStyle(
                                            color: pal.textHint,
                                            fontSize: 14,
                                          ),
                                          border: OutlineInputBorder(
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            borderSide: BorderSide.none,
                                          ),
                                          enabledBorder: OutlineInputBorder(
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            borderSide: BorderSide.none,
                                          ),
                                          focusedBorder: OutlineInputBorder(
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                            borderSide: const BorderSide(
                                              color: Color(0x5507C160),
                                              width: 1.2,
                                            ),
                                          ),
                                          contentPadding:
                                              const EdgeInsets.symmetric(
                                                horizontal: 14,
                                                vertical: 10,
                                              ),
                                          isDense: true,
                                        ),
                                      ),
                                    ),
                                  ),
                                  if (conv.isBitchatPublic)
                                    Padding(
                                      padding: const EdgeInsets.only(left: 4),
                                      child: Text(
                                        '$utf8Len/138B',
                                        key: const Key('bitchat-byte-counter'),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: overBitchatLimit
                                              ? WeChatColors.unreadRed
                                              : pal.textSecondary,
                                        ),
                                      ),
                                    ),
                                  IconButton(
                                    key: const Key('toggle-emoji-panel-btn'),
                                    visualDensity: VisualDensity.compact,
                                    tooltip: widget.store.strings.t(
                                      '表情',
                                      'Emoji',
                                    ),
                                    icon: Icon(
                                      _showEmojiPanel
                                          ? Icons.keyboard_alt_outlined
                                          : Icons
                                                .sentiment_satisfied_alt_rounded,
                                      size: 24,
                                      color: _showEmojiPanel
                                          ? WeChatColors.brandGreen
                                          : pal.textPrimary,
                                    ),
                                    onPressed: () {
                                      WeChatPlatform.selectionHaptic();
                                      setState(() {
                                        _showEmojiPanel = !_showEmojiPanel;
                                        if (_showEmojiPanel) {
                                          _showPlusPanel = false;
                                        }
                                      });
                                    },
                                  ),
                                  if (ctrl.disappearingTtlMs != null)
                                    WeChatPopupMenu<int?>(
                                      tooltip: widget.store.strings.t(
                                        '定时销毁已开启',
                                        'Disappearing Timer Active',
                                      ),
                                      minWidth: 168,
                                      icon: const Icon(
                                        Icons.timer_outlined,
                                        size: 20,
                                        color: WeChatColors.brandGreen,
                                      ),
                                      onSelected: ctrl.setDisappearingTtlMs,
                                      itemsBuilder: (_) => [
                                        for (final (ttl, label) in ttlOptions)
                                          WeChatMenuAction<int?>(
                                            value: ttl,
                                            label: label,
                                            icon: ttl == null
                                                ? Icons.timer_off_outlined
                                                : Icons.timer_outlined,
                                            selected:
                                                ctrl.disappearingTtlMs == ttl,
                                          ),
                                      ],
                                    ),
                                  if (!showBack ||
                                      _composerCtrl.text.trim().isEmpty)
                                    IconButton(
                                      key: const Key('toggle-plus-panel-btn'),
                                      visualDensity: VisualDensity.compact,
                                      tooltip: widget.store.strings.t(
                                        '更多功能',
                                        'More Actions',
                                      ),
                                      icon: Icon(
                                        _showPlusPanel
                                            ? Icons.cancel_outlined
                                            : Icons.add_circle_outline,
                                        size: 25,
                                        color: _showPlusPanel
                                            ? WeChatColors.brandGreen
                                            : pal.textPrimary,
                                      ),
                                      onPressed: () {
                                        WeChatPlatform.selectionHaptic();
                                        setState(() {
                                          _showPlusPanel = !_showPlusPanel;
                                          if (_showPlusPanel) {
                                            _showEmojiPanel = false;
                                          }
                                        });
                                      },
                                    ),
                                  if (!showBack ||
                                      _composerCtrl.text.trim().isNotEmpty) ...[
                                    const SizedBox(width: 4),
                                    Semantics(
                                      button: true,
                                      label: '发送消息',
                                      child: FilledButton(
                                        key: const Key('composer-send-btn'),
                                        style: FilledButton.styleFrom(
                                          backgroundColor:
                                              (ctrl.busy || overBitchatLimit)
                                              ? pal.surfaceSubtle
                                              : pal.accent,
                                          disabledBackgroundColor:
                                              pal.surfaceSubtle,
                                          foregroundColor: Colors.white,
                                          elevation: 0,
                                          shadowColor: Colors.transparent,
                                          minimumSize: const Size(58, 36),
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 14,
                                          ),
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(
                                              7,
                                            ),
                                          ),
                                        ),
                                        onPressed: ctrl.busy || overBitchatLimit
                                            ? null
                                            : _sendText,
                                        child: Text(
                                          s.t('发送', 'Send'),
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              );
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (_showEmojiPanel)
                    Container(
                      key: const Key('composer-emoji-panel'),
                      width: double.infinity,
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                      decoration: BoxDecoration(
                        color: pal.chromeBg,
                        border: Border(
                          top: BorderSide(color: pal.divider, width: 0.7),
                        ),
                      ),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final emoji in _commonWeChatEmojis)
                            InkWell(
                              key: Key('emoji-item-$emoji'),
                              borderRadius: BorderRadius.circular(10),
                              onTap: () {
                                WeChatPlatform.selectionHaptic();
                                final sel = _composerCtrl.selection;
                                final text = _composerCtrl.text;
                                if (sel.isValid && sel.start >= 0) {
                                  final start = math
                                      .min(sel.start, sel.end)
                                      .clamp(0, text.length);
                                  final end = math
                                      .max(sel.start, sel.end)
                                      .clamp(start, text.length);
                                  final next = text.replaceRange(
                                    start,
                                    end,
                                    emoji,
                                  );
                                  _composerCtrl.value = TextEditingValue(
                                    text: next,
                                    selection: TextSelection.collapsed(
                                      offset: start + emoji.length,
                                    ),
                                  );
                                } else {
                                  _composerCtrl.text = '$text$emoji';
                                }
                              },
                              child: Container(
                                width: 38,
                                height: 38,
                                alignment: Alignment.center,
                                child: Text(
                                  emoji,
                                  style: const TextStyle(fontSize: 22),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  if (_showPlusPanel)
                    Container(
                      key: const Key('composer-plus-panel'),
                      width: double.infinity,
                      padding: const EdgeInsets.fromLTRB(12, 18, 12, 20),
                      decoration: BoxDecoration(
                        color: pal.chromeBg,
                        border: Border(
                          top: BorderSide(color: pal.divider, width: 0.7),
                        ),
                      ),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 640),
                          child: Wrap(
                            spacing: showBack ? 10 : 16,
                            runSpacing: 12,
                            alignment: WrapAlignment.start,
                            children: [
                              if (conv.supportsAttachments)
                                _buildPlusActionTile(
                                  key: const Key('plus-action-file'),
                                  icon: Icons.photo_library_outlined,
                                  label: '相册 / 文件',
                                  accentColor: WeChatColors.blueAccent,
                                  onTap: ctrl.busy
                                      ? null
                                      : () {
                                          setState(
                                            () => _showPlusPanel = false,
                                          );
                                          _openSendAttachmentDialog();
                                        },
                                ),
                              if (conv.supportsAttachments)
                                _buildPlusActionTile(
                                  key: const Key('plus-action-voice'),
                                  icon: Icons.mic_none_rounded,
                                  label: '语音消息',
                                  accentColor: WeChatColors.brandGreen,
                                  onTap: ctrl.busy
                                      ? null
                                      : () {
                                          setState(
                                            () => _showPlusPanel = false,
                                          );
                                          _recordAndSendVoiceNote();
                                        },
                                ),
                              if (conv.supportsCalls)
                                _buildPlusActionTile(
                                  key: const Key('plus-action-audio-call'),
                                  icon: Icons.call_outlined,
                                  label: '语音通话',
                                  accentColor: const Color(0xFF0FB981),
                                  onTap: ctrl.busy
                                      ? null
                                      : () {
                                          setState(
                                            () => _showPlusPanel = false,
                                          );
                                          ctrl.startCall(
                                            conversationId: conv.conversationId,
                                            video: false,
                                          );
                                        },
                                ),
                              if (conv.supportsCalls)
                                _buildPlusActionTile(
                                  key: const Key('plus-action-video-call'),
                                  icon: Icons.videocam_outlined,
                                  label: '视频通话',
                                  accentColor: const Color(0xFF6366F1),
                                  onTap: ctrl.busy
                                      ? null
                                      : () {
                                          setState(
                                            () => _showPlusPanel = false,
                                          );
                                          ctrl.startCall(
                                            conversationId: conv.conversationId,
                                            video: true,
                                          );
                                        },
                                ),
                              _buildPlusActionTile(
                                key: const Key('plus-action-location'),
                                icon: Icons.location_on_outlined,
                                label: s.t('位置坐标', 'Location'),
                                accentColor: WeChatColors.brandGreen,
                                onTap: ctrl.busy
                                    ? null
                                    : () {
                                        setState(() => _showPlusPanel = false);
                                        unawaited(_openSendLocationDialog());
                                      },
                              ),
                              if (!conv.isPublicBroadcast)
                                _buildPlusActionTile(
                                  key: const Key('plus-action-poll'),
                                  icon: Icons.poll_outlined,
                                  label: s.t('加密投票', 'Poll'),
                                  accentColor: pal.accent,
                                  onTap: ctrl.busy
                                      ? null
                                      : () {
                                          setState(
                                            () => _showPlusPanel = false,
                                          );
                                          unawaited(_openCreatePollDialog());
                                        },
                                ),
                              _buildPlusActionTile(
                                key: const Key('plus-action-ttl'),
                                icon: ctrl.disappearingTtlMs != null
                                    ? Icons.timer
                                    : Icons.timer_outlined,
                                label: ctrl.disappearingTtlMs != null
                                    ? '关闭定时销毁'
                                    : '定时销毁',
                                accentColor: ctrl.disappearingTtlMs != null
                                    ? WeChatColors.brandGreen
                                    : WeChatColors.orangeAccent,
                                onTap: () {
                                  ctrl.setDisappearingTtlMs(
                                    ctrl.disappearingTtlMs == null
                                        ? 300000
                                        : null,
                                  );
                                },
                              ),
                              if (conv.isMarmotGroup)
                                _buildPlusActionTile(
                                  key: const Key('plus-action-group-info'),
                                  icon: Icons.groups_outlined,
                                  label: '群聊信息',
                                  accentColor: const Color(0xFF4F46E5),
                                  onTap: () {
                                    setState(() => _showPlusPanel = false);
                                    _openMlsInspector(conv, wide: !showBack);
                                  },
                                )
                              else if (conv.supportsCalls)
                                _buildPlusActionTile(
                                  key: const Key('plus-action-join-room'),
                                  icon: Icons.meeting_room_outlined,
                                  label: '加入房间',
                                  accentColor: const Color(0xFF0EA5E9),
                                  onTap: () {
                                    setState(() => _showPlusPanel = false);
                                    _openJoinCallDialog(conv.conversationId);
                                  },
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCallGlassPill({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
    bool active = false,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
          decoration: BoxDecoration(
            color: active
                ? const Color(0x4514D26E)
                : Colors.white.withValues(alpha: 0.11),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: active
                  ? const Color(0x9914D26E)
                  : Colors.white.withValues(alpha: 0.14),
              width: 0.8,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 15,
                color: active ? const Color(0xFF8EF5B8) : Colors.white,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: active ? const Color(0xFFD5FCE4) : Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActiveCallBar(BuildContext context, CallSessionView call) {
    final ctrl = widget.store.controller;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: WeChatLayout.chatReadingMaxWidth,
        ),
        child: Container(
          margin: const EdgeInsets.fromLTRB(14, 10, 14, 6),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
          decoration: BoxDecoration(
            color: const Color(0xFF1E2220),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFF2E3833), width: 0.7),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: WeChatColors.of(context).accent,
                      shape: BoxShape.circle,
                    ),
                    child: const Icon(
                      Icons.call_rounded,
                      color: Colors.white,
                      size: 16,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '通话进行中 · E2EE SFrame (Epoch ${call.keyEpoch} · TX ${widget.store.callSframeTxCount} / RX ${widget.store.callSframeRxCount} · ${call.participants.length}人)',
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                        fontSize: 13.5,
                      ),
                    ),
                  ),
                  if (ctrl.selectedConversationId != null &&
                      call.conversationId.isNotEmpty &&
                      call.conversationId != ctrl.selectedConversationId)
                    TextButton(
                      key: const Key('jump-to-active-call-conv-btn'),
                      style: TextButton.styleFrom(
                        foregroundColor: const Color(0xFF8EF5B8),
                      ),
                      onPressed: () =>
                          ctrl.selectConversation(call.conversationId),
                      child: Text(
                        widget.store.strings.t('返回通话聊天', 'Back to Call Chat'),
                      ),
                    ),
                  if (call.invitationCapability != null)
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.white.withValues(alpha: 0.78),
                      ),
                      onPressed: () =>
                          widget.store.mediaBridge.copySensitiveToClipboard(
                            'call_id=${call.callId}\ncapability=${call.invitationCapability}',
                          ),
                      icon: const Icon(Icons.person_add_outlined, size: 15),
                      label: const Text(
                        '复制邀请码',
                        style: TextStyle(fontSize: 12.5),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              if (widget.store.currentSpeaker case final String speaker)
                Text(
                  '${ctrl.displayNameForPeer(speaker)} · ${widget.store.strings.t("正在发言", "Speaking")}',
                  style: const TextStyle(color: Colors.white),
                ),
              if (_callStageExpanded || call.cameraEnabled)
                Container(
                  key: const Key('call-video-stage'),
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.34),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0x3314D26E),
                      width: 0.8,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(
                            Icons.enhanced_encryption_rounded,
                            size: 13.5,
                            color: Color(0xFF8EF5B8),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              'AES-256-GCM SFrame · Epoch #${call.keyEpoch} · 安全码 ${WeChatFormatters.clipRunes(call.keyFingerprint, 12)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFFB7EBD0),
                                fontSize: 11.5,
                                fontFeatures: WeChatTypography.tabular,
                              ),
                            ),
                          ),
                          Text(
                            widget.store.livekitBridge.isConnected
                                ? 'LiveKit E2EE Live'
                                : (call.sfuUrl != null &&
                                      call.sfuUrl!.isNotEmpty)
                                ? 'LiveKit SFU'
                                : 'P2P / Mesh',
                            style: const TextStyle(
                              color: Colors.white60,
                              fontSize: 11,
                            ),
                          ),
                          if (widget.store.livekitBridge.localVideoTrack !=
                              null) ...[
                            const SizedBox(width: 6),
                            InkWell(
                              key: const Key('call-flip-camera-btn'),
                              borderRadius: BorderRadius.circular(10),
                              onTap: () => unawaited(
                                widget.store.livekitBridge.switchCamera(),
                              ),
                              child: const Padding(
                                padding: EdgeInsets.all(2),
                                child: Icon(
                                  Icons.cameraswitch_rounded,
                                  size: 15,
                                  color: Color(0xFF8EF5B8),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 10),
                      if (widget.store.livekitBridge.localVideoTrack != null ||
                          widget
                              .store
                              .livekitBridge
                              .remoteVideoTracks
                              .isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Wrap(
                            spacing: 10,
                            runSpacing: 10,
                            children: [
                              if (widget.store.livekitBridge.localVideoTrack !=
                                  null)
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(11),
                                  child: SizedBox(
                                    width: 144,
                                    height: 108,
                                    child: lk.VideoTrackRenderer(
                                      widget
                                          .store
                                          .livekitBridge
                                          .localVideoTrack!,
                                    ),
                                  ),
                                ),
                              for (final r
                                  in widget
                                      .store
                                      .livekitBridge
                                      .remoteVideoTracks
                                      .take(4))
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(11),
                                  child: SizedBox(
                                    width: 144,
                                    height: 108,
                                    child: lk.VideoTrackRenderer(r.track),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        children: [
                          for (final p in call.participants.take(6))
                            Builder(
                              builder: (_) {
                                final isMe =
                                    ctrl.activeAccount?.ownsExternalId(p) ??
                                    false;
                                final pName = WeChatFormatters.peerDisplayName(
                                  p,
                                  ctrl.peers,
                                  myExternalId:
                                      ctrl.activeAccount?.primaryExternalId,
                                  myAccount: ctrl.activeAccount,
                                );
                                return Container(
                                  width: 118,
                                  height: 82,
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    gradient: LinearGradient(
                                      begin: Alignment.topLeft,
                                      end: Alignment.bottomRight,
                                      colors: (isMe && call.cameraEnabled)
                                          ? const [
                                              Color(0xFF1A3A2E),
                                              Color(0xFF0E211A),
                                            ]
                                          : const [
                                              Color(0xFF1D2733),
                                              Color(0xFF131921),
                                            ],
                                    ),
                                    borderRadius: BorderRadius.circular(11),
                                    border: Border.all(
                                      color: (isMe && call.cameraEnabled)
                                          ? const Color(0x8814D26E)
                                          : Colors.white12,
                                    ),
                                  ),
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      WeChatAvatar(
                                        label: pName,
                                        seed: p,
                                        imagePath: isMe
                                            ? widget.store.avatarPath
                                            : null,
                                        size: 32,
                                      ),
                                      const SizedBox(height: 5),
                                      Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.center,
                                        children: [
                                          if (isMe && call.cameraEnabled)
                                            const Padding(
                                              padding: EdgeInsets.only(
                                                right: 3,
                                              ),
                                              child: Icon(
                                                Icons.videocam_rounded,
                                                size: 11,
                                                color: Color(0xFF8EF5B8),
                                              ),
                                            ),
                                          Flexible(
                                            child: Text(
                                              pName,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w500,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (widget.store.meshPtt && !call.muted)
                    Listener(
                      key: const Key('mesh-live-ptt'),
                      onPointerDown: (_) => widget.store.holdMeshPtt(true),
                      onPointerUp: (_) => widget.store.holdMeshPtt(false),
                      onPointerCancel: (_) => widget.store.holdMeshPtt(false),
                      child: _buildCallGlassPill(
                        icon: Icons.record_voice_over,
                        label: widget.store.transmitting ? '正在发言' : '按住对讲',
                        active: widget.store.transmitting,
                        onTap: () {},
                      ),
                    ),
                  _buildCallGlassPill(
                    icon: call.muted
                        ? Icons.mic_off_rounded
                        : Icons.mic_rounded,
                    label: call.muted ? '已静音' : '静音',
                    active: call.muted,
                    onTap: () => ctrl.toggleCallMute(call),
                  ),
                  _buildCallGlassPill(
                    icon: call.cameraEnabled
                        ? Icons.videocam_rounded
                        : Icons.videocam_off_rounded,
                    label: call.cameraEnabled ? '摄像头已开' : '开启视频',
                    active: call.cameraEnabled,
                    onTap: () => ctrl.toggleCallCamera(call),
                  ),
                  _buildCallGlassPill(
                    key: const Key('call-audio-route-btn'),
                    icon: switch (_callAudioRoute) {
                      'bluetooth' => Icons.bluetooth_audio_rounded,
                      'earpiece' => Icons.hearing_rounded,
                      _ => Icons.volume_up_rounded,
                    },
                    label: switch (_callAudioRoute) {
                      'bluetooth' => '蓝牙',
                      'earpiece' => '听筒',
                      _ => '扬声器',
                    },
                    active: _callAudioRoute != 'earpiece',
                    onTap: () {
                      final next = switch (_callAudioRoute) {
                        'speaker' => 'earpiece',
                        'earpiece' => 'bluetooth',
                        _ => 'speaker',
                      };
                      setState(() => _callAudioRoute = next);
                      unawaited(widget.store.mediaBridge.setAudioRoute(next));
                    },
                  ),
                  _buildCallGlassPill(
                    key: const Key('call-toggle-stage-btn'),
                    icon: _callStageExpanded
                        ? Icons.unfold_less_rounded
                        : Icons.aspect_ratio_rounded,
                    label: _callStageExpanded ? '收起画面' : '展开画面',
                    active: _callStageExpanded,
                    onTap: () => setState(
                      () => _callStageExpanded = !_callStageExpanded,
                    ),
                  ),
                  _buildCallGlassPill(
                    key: const Key('call-manage-members-chip'),
                    icon: Icons.group_outlined,
                    label: '通话成员 (${call.participants.length})',
                    onTap: () => _openCallMembersDialog(call),
                  ),
                  if (ctrl.selectedConversation?.plane == 'relaymesh')
                    _buildCallGlassPill(
                      key: const Key('send-mesh-call-frame-btn'),
                      icon: Icons.graphic_eq_rounded,
                      label: '发送语音片段',
                      onTap: () async {
                        final captured = await widget.store.mediaBridge
                            .captureVoiceNotePcm(durationMs: 120);
                        await ctrl.sendMeshCallAudioFrame(
                          call.callId,
                          captured.pcmBase64,
                        );
                      },
                    ),
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: WeChatColors.unreadRed,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(18),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 7,
                      ),
                      minimumSize: const Size(0, 32),
                    ),
                    onPressed: () {
                      unawaited(
                        widget.store.mediaBridge.setAudioRoute('reset'),
                      );
                      unawaited(ctrl.endCall(call.callId));
                    },
                    icon: const Icon(Icons.call_end_rounded, size: 15),
                    label: Text(
                      widget.store.strings.t('挂断', 'Hang Up'),
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMessageBubble(
    BuildContext context,
    ConversationSummary conv,
    MessageItem msg,
    bool outgoing, {
    required String myId,
    required String myName,
    required Map<String, MessageItem> byRef,
  }) {
    final ctrl = widget.store.controller;
    final quoted = msg.replyToId != null ? byRef[msg.replyToId!] : null;
    final senderName = outgoing
        ? myName
        : ctrl.displayNameForPeer(
            msg.senderExternalId,
            fallback: WeChatFormatters.peerDisplayName(
              msg.senderExternalId,
              ctrl.peers,
              myExternalId: myId,
            ),
          );
    final showSenderLabel = !outgoing && conv.kind != 'direct';
    final needsRetry =
        outgoing &&
        (msg.deliveryState == 'queued' ||
            msg.deliveryState == 'uncertain' ||
            msg.deliveryState == 'failed');

    final avatar = WeChatAvatar(
      label: senderName,
      seed: outgoing
          ? (ctrl.activeAccount?.accountId ?? myId)
          : msg.senderExternalId,
      imagePath: outgoing ? widget.store.avatarPath : null,
      size: 38,
    );

    final isPureAudioNote =
        !msg.isRedacted &&
        msg.attachments.length == 1 &&
        msg.attachments.first.isAudio &&
        (msg.decryptedBody == null ||
            msg.decryptedBody!.isEmpty ||
            msg.displayText.trim() == msg.attachments.first.fileName ||
            msg.displayText.startsWith('🎤') ||
            msg.displayText.startsWith('[语音') ||
            msg.displayText.contains('语音消息'));

    final isPureFileCard =
        !msg.isRedacted &&
        msg.attachments.length == 1 &&
        !msg.attachments.first.isAudio &&
        (msg.decryptedBody == null ||
            msg.decryptedBody!.isEmpty ||
            msg.displayText.startsWith('📎') ||
            msg.displayText.startsWith('[附件') ||
            msg.displayText.contains(msg.attachments.first.fileName));

    final contextMenuButton = msg.isRedacted
        ? null
        : WeChatPopupMenu<String>(
            key: Key('msg-menu-${msg.messageId}'),
            tooltip: widget.store.strings.t('更多操作', 'More Options'),
            minWidth: 158,
            alignRight: outgoing,
            onSelected: (action) {
              switch (action) {
                case 'reply':
                  ctrl.setReplyingTo(msg);
                case 'copy':
                  unawaited(
                    widget.store.mediaBridge.copySensitiveToClipboard(
                      msg.displayText,
                    ),
                  );
                case 'react_fire':
                  ctrl.toggleReaction(msg.messageId, '🔥');
                case 'react_like':
                  ctrl.toggleReaction(msg.messageId, '👍');
                case 'pin_message':
                  unawaited(
                    ctrl.setPinnedMessage(conv.conversationId, msg.messageId),
                  );
                case 'star_message':
                  unawaited(
                    ctrl.toggleStarMessage(conv.conversationId, msg.messageId),
                  );
                case 'remind':
                  unawaited(_remind(msg));
                case 'multi_select':
                  setState(() {
                    _multiSelectMode = true;
                    _selectedMessageIds.add(msg.messageId);
                  });
                case 'edit':
                  ctrl.setEditingMessage(msg);
                  final body = msg.decryptedBody ?? '';
                  _composerEditingMessageBody = body;
                  _composerCtrl.text = body;
                case 'share':
                  _openShareCrossPlaneDialog(msg);
                case 'redact':
                  ctrl.redactMessage(msg.messageId);
              }
            },
            itemsBuilder: (_) => [
              const WeChatMenuAction(
                value: 'reply',
                label: '引用',
                icon: Icons.reply_rounded,
              ),
              if (msg.displayText.isNotEmpty)
                const WeChatMenuAction(
                  value: 'copy',
                  label: '复制文本',
                  icon: Icons.copy_rounded,
                ),
              const WeChatMenuAction(
                value: 'react_like',
                label: '赞 👍',
                icon: Icons.thumb_up_alt_outlined,
              ),
              const WeChatMenuAction(
                value: 'react_fire',
                label: '火 🔥',
                icon: Icons.local_fire_department_outlined,
              ),
              WeChatMenuAction(
                key: Key('msg-share-${msg.messageId}'),
                value: 'share',
                label: '转发给朋友…',
                icon: Icons.forward_to_inbox_outlined,
              ),
              WeChatMenuAction(
                key: Key('msg-pin-${msg.messageId}'),
                value: 'pin_message',
                label: widget.store.strings.t('置顶消息', 'Pin Message'),
                icon: Icons.push_pin_outlined,
              ),
              WeChatMenuAction(
                key: Key('msg-star-${msg.messageId}'),
                value: 'star_message',
                label: ctrl.isMessageStarred(msg.messageId)
                    ? widget.store.strings.t('取消收藏', 'Unstar')
                    : widget.store.strings.t('收藏', 'Star'),
                icon: ctrl.isMessageStarred(msg.messageId)
                    ? Icons.star_rounded
                    : Icons.star_outline_rounded,
              ),
              WeChatMenuAction(
                key: Key('msg-remind-${msg.messageId}'),
                value: 'remind',
                icon: ctrl.hasReminder(msg.messageId)
                    ? Icons.alarm_on
                    : Icons.alarm_add,
                label: widget.store.strings.t('稍后提醒', 'Remind me'),
              ),
              WeChatMenuAction(
                key: Key('msg-multiselect-${msg.messageId}'),
                value: 'multi_select',
                label: widget.store.strings.t('多选', 'Select'),
                icon: Icons.checklist_rounded,
              ),
              if (outgoing) ...const [
                WeChatMenuAction(
                  value: 'edit',
                  label: '重新编辑',
                  icon: Icons.edit_outlined,
                  dividerBefore: true,
                ),
                WeChatMenuAction(
                  value: 'redact',
                  label: '撤回',
                  icon: Icons.undo_rounded,
                  isDestructive: true,
                ),
              ],
            ],
            child: const SizedBox(
              width: 24,
              height: 24,
              child: Center(
                child: Icon(
                  Icons.more_horiz,
                  size: 16,
                  color: Color(0xFF9E9E9E),
                ),
              ),
            ),
          );

    final pal = WeChatColors.of(context);
    final bubbleTextColor = outgoing ? pal.outgoingText : pal.textPrimary;
    final bubbleMutedColor = outgoing && pal.isDark
        ? Colors.white.withValues(alpha: 0.78)
        : pal.textSecondary;

    final Widget bubbleSurface;
    if (isPureFileCard) {
      bubbleSurface = WeChatBubbleContainer(
        outgoing: outgoing,
        color: pal.surface,
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        child: _buildStandaloneFileCard(
          context,
          msg.attachments.first,
          outgoing,
        ),
      );
    } else {
      bubbleSurface = WeChatBubbleContainer(
        outgoing: outgoing,
        padding: isPureAudioNote
            ? const EdgeInsets.symmetric(horizontal: 10, vertical: 7)
            : const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (msg.displayText.isNotEmpty && !isPureAudioNote)
              _buildStructuredOrRichMessageBody(
                context,
                msg,
                textColor: msg.isRedacted ? bubbleMutedColor : bubbleTextColor,
                outgoing: outgoing,
              ),
            for (final att in msg.attachments)
              _buildAttachmentCard(context, att, outgoing),
            if (msg.edited ||
                msg.expiresAtMs != null ||
                ctrl.isMessageStarred(msg.messageId) ||
                (msg.plane == 'relaymesh' && conv.plane != 'relaymesh'))
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (msg.plane == 'relaymesh' &&
                        conv.plane != 'relaymesh') ...[
                      Icon(
                        Icons.wifi_tethering_rounded,
                        size: 11.5,
                        color: pal.meshAmber,
                      ),
                      const SizedBox(width: 3),
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: Text(
                          'Mesh',
                          key: Key('msg-mesh-badge-${msg.messageId}'),
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: pal.meshAmber,
                          ),
                        ),
                      ),
                    ],
                    if (ctrl.isMessageStarred(msg.messageId)) ...[
                      Icon(
                        Icons.star_rounded,
                        key: Key('msg-starred-icon-${msg.messageId}'),
                        size: 12,
                        color: pal.meshAmber,
                      ),
                      const SizedBox(width: 4),
                    ],
                    if (msg.edited)
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: Text(
                          widget.store.strings.t('已编辑', 'Edited'),
                          style: TextStyle(
                            fontSize: 11,
                            color: bubbleMutedColor,
                          ),
                        ),
                      ),
                    if (msg.expiresAtMs != null) ...[
                      Icon(
                        Icons.timer_outlined,
                        size: 12,
                        color: bubbleMutedColor,
                      ),
                      const SizedBox(width: 3),
                      ListenableBuilder(
                        listenable: _ttlTick,
                        builder: (_, _) => Text(
                          WeChatFormatters.formatCountdown(
                            msg.expiresAtMs!,
                            isEnglish: widget.store.strings.isEnglish,
                          ),
                          key: Key('ttl-countdown-${msg.messageId}'),
                          style: TextStyle(
                            fontSize: 10.5,
                            color: bubbleMutedColor,
                            fontFeatures: WeChatTypography.tabular,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      );
    }

    final bubble = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 460),
      child: Column(
        crossAxisAlignment: outgoing
            ? CrossAxisAlignment.end
            : CrossAxisAlignment.start,
        children: [
          if (showSenderLabel)
            Padding(
              padding: const EdgeInsets.only(left: 7, bottom: 3),
              child: Text(
                senderName,
                style: const TextStyle(
                  fontSize: 12,
                  color: WeChatColors.textSecondary,
                ),
              ),
            ),
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (outgoing && contextMenuButton != null)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: contextMenuButton,
                ),
              if (outgoing && msg.deliveryState == 'sending')
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      color: pal.accent,
                    ),
                  ),
                )
              else if (outgoing && needsRetry)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: InkWell(
                    key: Key('retry-outbox-${msg.messageId}'),
                    borderRadius: BorderRadius.circular(12),
                    onTap: ctrl.busy
                        ? null
                        : () {
                            if (msg.messageId.startsWith('optimistic-') &&
                                msg.deliveryState == 'failed') {
                              unawaited(ctrl.retryOptimisticMessage(msg));
                            } else {
                              unawaited(ctrl.flushPendingOutbox());
                            }
                          },
                    child: Tooltip(
                      message: switch (msg.deliveryState) {
                        'queued' => widget.store.strings.t(
                          '本地排队中，点击重试',
                          'Queued locally. Tap to retry',
                        ),
                        'uncertain' => widget.store.strings.t(
                          '送达状态未知',
                          'Delivery unknown',
                        ),
                        _ => widget.store.strings.t(
                          '发送失败，点击重试',
                          'Failed. Tap to retry',
                        ),
                      },
                      child: Icon(
                        msg.deliveryState == 'queued'
                            ? Icons.schedule
                            : Icons.error_rounded,
                        color: msg.deliveryState == 'queued'
                            ? pal.textSecondary
                            : WeChatColors.unreadRed,
                        size: 20,
                      ),
                    ),
                  ),
                )
              else if (outgoing &&
                  const {'accepted', 'delivered'}.contains(msg.deliveryState))
                Tooltip(
                  message: msg.deliveryState == 'delivered'
                      ? widget.store.strings.t('已送达设备', 'Delivered to device')
                      : widget.store.strings.t(
                          '已受理，尚未确认送达',
                          'Accepted, delivery not confirmed',
                        ),
                  child: Icon(
                    msg.deliveryState == 'delivered'
                        ? Icons.done_all
                        : Icons.done,
                    size: 14,
                    color: pal.textHint,
                  ),
                )
              else if (outgoing && msg.deliveryState == 'read')
                const Padding(
                  padding: EdgeInsets.only(right: 6),
                  child: Text(
                    '已读',
                    style: TextStyle(
                      fontSize: 11,
                      color: WeChatColors.textSecondary,
                    ),
                  ),
                ),
              Flexible(child: bubbleSurface),
              if (!outgoing && contextMenuButton != null)
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: contextMenuButton,
                ),
            ],
          ),
          if (msg.replyToId != null)
            InkWell(
              borderRadius: BorderRadius.circular(5),
              onTap: quoted == null
                  ? null
                  : () => _jumpToMessage(quoted.messageId),
              child: Container(
                key: Key('reply-quote-${msg.messageId}'),
                margin: const EdgeInsets.only(top: 5),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                decoration: BoxDecoration(
                  color: pal.replyChipBg,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  quoted != null
                      ? '${WeChatFormatters.peerDisplayName(quoted.senderExternalId, ctrl.peers, myExternalId: myId, myAccount: ctrl.activeAccount)}：${quoted.displayText}'
                      : '引用了一条消息',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: pal.textSecondary),
                ),
              ),
            ),
          if (msg.reactions.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Wrap(
                spacing: 5,
                children: [
                  for (final entry in msg.reactions.entries)
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () =>
                          ctrl.toggleReaction(msg.messageId, entry.key),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2.5,
                        ),
                        decoration: BoxDecoration(
                          color: pal.surface,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: pal.cardBorder, width: 0.6),
                        ),
                        child: Text(
                          '${entry.key} ${entry.value.length}',
                          style: TextStyle(
                            fontSize: 12,
                            color: pal.textPrimary,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );

    final rowContent = Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        mainAxisAlignment: outgoing
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_multiSelectMode && !msg.isRedacted)
            Padding(
              padding: const EdgeInsets.only(right: 10, top: 8),
              child: WeChatCheckbox(
                key: Key('select-msg-${msg.messageId}'),
                value: _selectedMessageIds.contains(msg.messageId),
                onChanged: (checked) => setState(() {
                  if (checked) {
                    _selectedMessageIds.add(msg.messageId);
                  } else {
                    _selectedMessageIds.remove(msg.messageId);
                  }
                }),
              ),
            ),
          if (outgoing) ...[
            Flexible(child: bubble),
            const SizedBox(width: 10),
            avatar,
          ] else ...[
            avatar,
            const SizedBox(width: 10),
            Flexible(child: bubble),
          ],
        ],
      ),
    );

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragEnd: msg.isRedacted
          ? null
          : (details) {
              final vel = details.primaryVelocity ?? 0;
              if (vel.abs() > 260) {
                WeChatPlatform.selectionHaptic();
                ctrl.setReplyingTo(msg);
                _composerFocus.requestFocus();
              }
            },
      onLongPress: msg.isRedacted
          ? null
          : () => unawaited(
              _openMessageActionSheet(context, conv, msg, outgoing: outgoing),
            ),
      onSecondaryTapUp: msg.isRedacted
          ? null
          : (details) async {
              final pos = details.globalPosition;
              final action = await showMenu<String>(
                context: context,
                position: RelativeRect.fromLTRB(pos.dx, pos.dy, pos.dx, pos.dy),
                items: [
                  PopupMenuItem(
                    value: 'reply',
                    child: Text(widget.store.strings.t('引用', 'Reply')),
                  ),
                  if (msg.displayText.isNotEmpty)
                    PopupMenuItem(
                      value: 'copy',
                      child: Text(widget.store.strings.t('复制文本', 'Copy Text')),
                    ),
                  PopupMenuItem(
                    value: 'react:👍',
                    child: Text(widget.store.strings.t('赞 👍', 'Like 👍')),
                  ),
                  PopupMenuItem(
                    value: 'react:❤️',
                    child: Text(widget.store.strings.t('爱 ❤️', 'Love ❤️')),
                  ),
                  PopupMenuItem(
                    value: 'react:🔥',
                    child: Text(widget.store.strings.t('火 🔥', 'Fire 🔥')),
                  ),
                  PopupMenuItem(
                    value: 'share',
                    child: Text(widget.store.strings.t('转发给朋友…', 'Forward…')),
                  ),
                  PopupMenuItem(
                    value: 'star_message',
                    child: Text(
                      ctrl.isMessageStarred(msg.messageId)
                          ? widget.store.strings.t('取消收藏', 'Unstar')
                          : widget.store.strings.t('收藏', 'Star'),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'pin_message',
                    child: Text(widget.store.strings.t('置顶消息', 'Pin Message')),
                  ),
                  PopupMenuItem(
                    value: 'remind',
                    child: Text(widget.store.strings.t('稍后提醒', 'Remind Later')),
                  ),
                  PopupMenuItem(
                    value: 'multi_select',
                    child: Text(widget.store.strings.t('多选', 'Select')),
                  ),
                  if (outgoing) ...[
                    PopupMenuItem(
                      value: 'edit',
                      child: Text(widget.store.strings.t('重新编辑', 'Edit')),
                    ),
                    PopupMenuItem(
                      value: 'redact',
                      child: Text(widget.store.strings.t('撤回', 'Recall')),
                    ),
                  ],
                ],
              );
              if (!mounted || action == null) return;
              _dispatchMessageAction(conv, msg, action);
            },
      child: rowContent,
    );
  }

  Widget _buildPlusActionTile({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    Color? accentColor,
  }) {
    return Builder(
      builder: (context) {
        final pal = WeChatColors.of(context);
        return SizedBox(
          width: 68,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                decoration: BoxDecoration(
                  color: pal.surface,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: pal.cardBorder, width: 0.8),
                  boxShadow: pal.cardShadow,
                ),
                child: Material(
                  color: Colors.transparent,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: key,
                    borderRadius: BorderRadius.circular(16),
                    onTap: onTap == null
                        ? null
                        : () {
                            WeChatPlatform.selectionHaptic();
                            onTap();
                          },
                    child: SizedBox(
                      width: 56,
                      height: 56,
                      child: Icon(
                        icon,
                        size: 25,
                        color: accentColor ?? pal.textPrimary,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: pal.textSecondary,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildStandaloneFileCard(
    BuildContext context,
    AttachmentSummary att,
    bool outgoing,
  ) {
    final cache = widget.store.assetCache;
    if (!att.isDownloaded) {
      return _buildStandaloneFileCardBody(
        context,
        att,
        outgoing,
        hasLocalFile: false,
      );
    }
    return ValueListenableBuilder<int>(
      valueListenable: cache.fileAvailabilityListenable,
      builder: (context, _, _) => _buildStandaloneFileCardBody(
        context,
        att,
        outgoing,
        hasLocalFile: cache.isFilePresent(
          att.localCachePath,
          assumePresentUntilVerified: true,
        ),
      ),
    );
  }

  Widget _buildStandaloneFileCardBody(
    BuildContext context,
    AttachmentSummary att,
    bool outgoing, {
    required bool hasLocalFile,
  }) {
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    final cache = widget.store.assetCache;
    final conv = ctrl.selectedConversation;
    final isMessageReq =
        !outgoing && conv != null && ctrl.isConversationMessageRequest(conv);
    // Never decode untrusted stranger images or inline `thumb` bytes via Skia
    // until the user explicitly accepts the Message Request (Round-3 #4).
    final thumbImage =
        (!isMessageReq &&
            att.isImage &&
            !hasLocalFile &&
            att.thumbnailB64 != null)
        ? cache.thumbnailImage(att.attachmentId, att.thumbnailB64)
        : null;

    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 230, maxWidth: 280),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isMessageReq && att.isImage)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Container(
                key: Key('sandboxed-image-placeholder-${att.attachmentId}'),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: pal.surfaceSubtle,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.shield_outlined,
                      size: 16,
                      color: pal.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        widget.store.strings.t(
                          '陌生人请求：已暂停图片解码预览',
                          'Message Request: image preview paused',
                        ),
                        style: TextStyle(
                          fontSize: 12,
                          color: pal.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            )
          else if (att.isImage && hasLocalFile)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GestureDetector(
                onTap: () => unawaited(_openImageLightbox(att)),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 200),
                    child: Image(
                      key: Key('inline-image-${att.attachmentId}'),
                      image: ResizeImage(
                        cache.decryptedAttachmentImage(
                              att.attachmentId,
                              () => widget.store.controller.readAttachmentBytes(
                                att.attachmentId,
                              ),
                            ) ??
                            FileImage(File(att.localCachePath!)),
                        width: (280 * MediaQuery.devicePixelRatioOf(context))
                            .round()
                            .clamp(240, 840),
                        height: (240 * MediaQuery.devicePixelRatioOf(context))
                            .round()
                            .clamp(240, 720),
                        policy: ResizeImagePolicy.fit,
                      ),
                      filterQuality: FilterQuality.low,
                      gaplessPlayback: true,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) {
                        cache.markFileMissing(att.localCachePath);
                        return const Icon(Icons.broken_image_outlined);
                      },
                    ),
                  ),
                ),
              ),
            )
          else if (thumbImage != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Image(
                      image: thumbImage,
                      key: Key('inline-thumb-${att.attachmentId}'),
                      height: 110,
                      width: double.infinity,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => const SizedBox.shrink(),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black54,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.download_rounded,
                            size: 14,
                            color: Colors.white,
                          ),
                          SizedBox(width: 4),
                          Text(
                            'Decrypt Full',
                            style: TextStyle(
                              fontSize: 11,
                              color: Colors.white,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ValueListenableBuilder<int>(
            valueListenable: widget.store.transfersListenable,
            builder: (context, _, _) {
              final downloadPct = ctrl.attachmentProgressFor(att.attachmentId);
              if (downloadPct == null) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: LinearProgressIndicator(
                  key: Key('att-progress-${att.attachmentId}'),
                  value: (downloadPct / 100.0).clamp(0.05, 1.0),
                  minHeight: 3,
                  color: WeChatColors.brandGreen,
                ),
              );
            },
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      att.fileName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                        color: pal.textPrimary,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      '${WeChatFormatters.formatBytes(att.bytes)} · ${hasLocalFile ? "已保存" : "点击下载"}',
                      style: TextStyle(fontSize: 12, color: pal.textSecondary),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              WeChatFileTypeBadge(
                fileName: att.fileName,
                isImage: att.isImage,
                size: 42,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Divider(height: 1, thickness: 0.6, color: pal.divider),
          const SizedBox(height: 5),
          Row(
            children: [
              Icon(Icons.verified_user_outlined, size: 13, color: pal.textHint),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  '微联安全文件',
                  style: TextStyle(fontSize: 11, color: pal.textHint),
                ),
              ),
              if (!hasLocalFile)
                InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: ctrl.busy
                      ? null
                      : () => ctrl.downloadAttachment(att.attachmentId),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: pal.isDark
                          ? const Color(0xFF1F2B3D)
                          : const Color(0xFFEEF4FB),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '下载',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: pal.isDark
                            ? const Color(0xFF7FA6E0)
                            : WeChatColors.linkBlue,
                      ),
                    ),
                  ),
                )
              else
                Icon(Icons.check_circle_rounded, size: 15, color: pal.accent),
              if (outgoing) ...[
                const SizedBox(width: 6),
                SizedBox(
                  width: 22,
                  height: 22,
                  child: IconButton(
                    key: Key('delete-attachment-${att.attachmentId}'),
                    padding: EdgeInsets.zero,
                    tooltip: widget.store.strings.t(
                      '撤回并删除文件',
                      'Recall & Delete File',
                    ),
                    icon: const Icon(
                      Icons.delete_outline,
                      size: 15,
                      color: WeChatColors.textSecondary,
                    ),
                    onPressed: ctrl.busy
                        ? null
                        : () => ctrl.deleteRemoteAttachment(att.attachmentId),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAttachmentCard(
    BuildContext context,
    AttachmentSummary att,
    bool outgoing,
  ) {
    final cache = widget.store.assetCache;
    if (!att.isDownloaded) {
      return _buildAttachmentCardBody(
        context,
        att,
        outgoing,
        hasLocalFile: false,
      );
    }
    return ValueListenableBuilder<int>(
      valueListenable: cache.fileAvailabilityListenable,
      builder: (context, _, _) => _buildAttachmentCardBody(
        context,
        att,
        outgoing,
        hasLocalFile: cache.isFilePresent(
          att.localCachePath,
          assumePresentUntilVerified: true,
        ),
      ),
    );
  }

  Widget _buildAttachmentCardBody(
    BuildContext context,
    AttachmentSummary att,
    bool outgoing, {
    required bool hasLocalFile,
  }) {
    final ctrl = widget.store.controller;
    final bars = att.waveform.isNotEmpty
        ? att.waveform
        : const [24, 52, 81, 64, 38, 90, 72, 45, 60, 33];
    final maxBarVal = bars.fold<int>(0, (m, v) => v > m ? v : m);
    final barScale = maxBarVal > 100 ? 255.0 : 100.0;

    final pal = WeChatColors.of(context);
    final voiceFg = outgoing ? pal.outgoingText : pal.textPrimary;

    if (att.isAudio) {
      final isPlaying = _playingAttachmentId == att.attachmentId;
      final txState = widget.store.transcriptionStateFor(att.attachmentId);
      final isTranscribing = txState == VoiceTranscriptionState.transcribing;
      final isQueued = txState == VoiceTranscriptionState.queued;
      final txError = widget.store.transcriptionErrorFor(att.attachmentId);
      final cachedTranscript = ctrl.transcriptForAttachment(att.attachmentId);
      final durSec = (att.durationMs ?? 1800) / 1000.0;
      final waveWidth = (64.0 + durSec * 14.0).clamp(76.0, 180.0);
      return RepaintBoundary(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              key: Key('voice-waveform-${att.attachmentId}'),
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: outgoing
                        ? (pal.isDark
                              ? Colors.white.withValues(alpha: 0.18)
                              : const Color(0x22046E36))
                        : pal.chipSelectedBg,
                    shape: BoxShape.circle,
                  ),
                  child: IconButton(
                    key: Key('play-voice-${att.attachmentId}'),
                    padding: EdgeInsets.zero,
                    tooltip: isPlaying
                        ? '停止播放'
                        : (hasLocalFile ? '播放语音' : '下载并播放语音'),
                    icon: Icon(
                      isPlaying
                          ? Icons.pause_rounded
                          : (hasLocalFile
                                ? Icons.play_arrow_rounded
                                : Icons.download_rounded),
                      size: 19,
                      color: outgoing ? voiceFg : pal.accent,
                    ),
                    onPressed: isPlaying
                        ? _stopVoicePlayback
                        : hasLocalFile
                        ? () => _startVoicePlayback(att)
                        : () => ctrl.downloadAttachment(att.attachmentId),
                  ),
                ),
                if (hasLocalFile)
                  SizedBox(
                    width: 24,
                    height: 24,
                    child: IconButton(
                      key: Key('stop-voice-${att.attachmentId}'),
                      padding: EdgeInsets.zero,
                      tooltip: widget.store.strings.t('停止播放', 'Stop Playback'),
                      icon: Icon(Icons.stop_rounded, size: 16, color: voiceFg),
                      onPressed: _stopVoicePlayback,
                    ),
                  ),
                const SizedBox(width: 6),
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: waveWidth),
                    child: LayoutBuilder(
                      builder: (context, waveConstraints) {
                        final actualW =
                            waveConstraints.maxWidth.isFinite &&
                                waveConstraints.maxWidth > 0
                            ? waveConstraints.maxWidth
                            : waveWidth;
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: hasLocalFile
                              ? (details) {
                                  final frac =
                                      (details.localPosition.dx / actualW)
                                          .clamp(0.0, 0.95);
                                  _startVoicePlayback(att, startFraction: frac);
                                }
                              : null,
                          child: SizedBox(
                            width: actualW,
                            height: 22,
                            child: ListenableBuilder(
                              listenable: _playbackTick,
                              builder: (_, _) => Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  for (var i = 0; i < bars.length; i++)
                                    Expanded(
                                      child: Container(
                                        margin: const EdgeInsets.symmetric(
                                          horizontal: 1,
                                        ),
                                        height:
                                            4 +
                                            (((bars[i] / barScale) * 100).clamp(
                                                  5.0,
                                                  100.0,
                                                ) *
                                                0.14),
                                        decoration: BoxDecoration(
                                          color:
                                              isPlaying &&
                                                  ((i + 1) / bars.length) <=
                                                      _voicePlaybackProgress
                                              ? (outgoing
                                                    ? voiceFg
                                                    : pal.accent)
                                              : voiceFg.withValues(alpha: 0.45),
                                          borderRadius: BorderRadius.circular(
                                            2,
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                if (isPlaying)
                  Padding(
                    padding: const EdgeInsets.only(right: 5),
                    child: InkWell(
                      key: Key('voice-speed-btn-${att.attachmentId}'),
                      borderRadius: BorderRadius.circular(8),
                      onTap: _cycleVoicePlaybackSpeed,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1.5,
                        ),
                        decoration: BoxDecoration(
                          color: voiceFg.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          _voicePlaybackSpeed == 1.0
                              ? '1x'
                              : _voicePlaybackSpeed == 1.5
                              ? '1.5x'
                              : '2x',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                            color: voiceFg,
                            fontFeatures: WeChatTypography.tabular,
                          ),
                        ),
                      ),
                    ),
                  ),
                Text(
                  att.formattedDuration.isNotEmpty
                      ? att.formattedDuration
                      : WeChatFormatters.formatBytes(att.bytes),
                  key: Key('voice-duration-${att.attachmentId}'),
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    color: voiceFg,
                  ),
                ),
                if (hasLocalFile && cachedTranscript == null) ...[
                  const SizedBox(width: 4),
                  InkWell(
                    key: Key('transcribe-voice-${att.attachmentId}'),
                    borderRadius: BorderRadius.circular(5),
                    onTap: () async {
                      if (isTranscribing || isQueued) {
                        widget.store.cancelTranscription(att.attachmentId);
                        return;
                      }
                      final res = await widget.store.transcribeVoiceAttachment(
                        att,
                      );
                      if (!res.ok &&
                          context.mounted &&
                          (res.reason == 'sensevoice_model_missing' ||
                              res.reason == 'cohere_nano_model_missing')) {
                        unawaited(_showVoicePackSetupSheet(context, att));
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: voiceFg.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        isTranscribing
                            ? widget.store.strings.t('转写中…', 'Working…')
                            : isQueued
                            ? widget.store.strings.t('排队中…', 'Queued…')
                            : widget.store.strings.t('转文字', 'Transcribe'),
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: voiceFg,
                        ),
                      ),
                    ),
                  ),
                ],
                if (outgoing) ...[
                  const SizedBox(width: 4),
                  SizedBox(
                    width: 24,
                    height: 24,
                    child: IconButton(
                      key: Key('delete-attachment-${att.attachmentId}'),
                      padding: EdgeInsets.zero,
                      tooltip: widget.store.strings.t(
                        '删除语音文件',
                        'Delete Voice Note',
                      ),
                      icon: Icon(
                        Icons.delete_outline,
                        size: 15,
                        color: voiceFg.withValues(alpha: 0.72),
                      ),
                      onPressed: ctrl.busy
                          ? null
                          : () => ctrl.deleteRemoteAttachment(att.attachmentId),
                    ),
                  ),
                ],
              ],
            ),
            if (cachedTranscript != null && cachedTranscript.isNotEmpty)
              Container(
                key: Key('voice-transcript-${att.attachmentId}'),
                margin: const EdgeInsets.only(top: 6),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: pal.replyChipBg,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Text(
                  cachedTranscript,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: pal.textPrimary,
                    height: 1.35,
                  ),
                ),
              )
            else if (txError != null)
              ValueListenableBuilder<int>(
                valueListenable: widget.store.statusListenable,
                builder: (context, _, _) {
                  if (widget.store.isDownloadingAsrModel) {
                    return Container(
                      key: Key('voice-pack-downloading-${att.attachmentId}'),
                      margin: const EdgeInsets.only(top: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: pal.replyChipBg,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            widget.store.strings.t(
                              '正在后台下载离线语音包 (${(widget.store.asrDownloadProgress * 100).round()}%)…',
                              'Downloading offline voice pack (${(widget.store.asrDownloadProgress * 100).round()}%)…',
                            ),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: pal.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 4),
                          LinearProgressIndicator(
                            value: widget.store.asrDownloadProgress > 0
                                ? widget.store.asrDownloadProgress
                                : null,
                            minHeight: 3,
                            color: pal.accent,
                            backgroundColor: pal.divider,
                          ),
                        ],
                      ),
                    );
                  }
                  return Container(
                    key: Key('voice-transcript-error-${att.attachmentId}'),
                    margin: const EdgeInsets.only(top: 6),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: pal.bannerWarnBg,
                      borderRadius: BorderRadius.circular(5),
                      border: Border.all(
                        color: pal.bannerWarnBorder,
                        width: 0.6,
                      ),
                    ),
                    child: Text(
                      txError,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: pal.textSecondary,
                        height: 1.3,
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: pal.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: pal.divider, width: 0.7),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (att.isImage && hasLocalFile)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GestureDetector(
                onTap: () => unawaited(_openImageLightbox(att)),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 220),
                    child: Image(
                      key: Key('inline-image-${att.attachmentId}'),
                      image: ResizeImage(
                        widget.store.assetCache.decryptedAttachmentImage(
                              att.attachmentId,
                              () => widget.store.controller.readAttachmentBytes(
                                att.attachmentId,
                              ),
                            ) ??
                            FileImage(File(att.localCachePath!)),
                        width: (280 * MediaQuery.devicePixelRatioOf(context))
                            .round()
                            .clamp(240, 840),
                        height: (260 * MediaQuery.devicePixelRatioOf(context))
                            .round()
                            .clamp(240, 780),
                        policy: ResizeImagePolicy.fit,
                      ),
                      filterQuality: FilterQuality.low,
                      gaplessPlayback: true,
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) =>
                          const Icon(Icons.broken_image_outlined),
                    ),
                  ),
                ),
              ),
            ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: WeChatColors.orangeAccent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Icon(
                  att.isImage
                      ? Icons.image_outlined
                      : Icons.insert_drive_file_outlined,
                  color: Colors.white,
                  size: 20,
                ),
              ),
              const SizedBox(width: 10),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      att.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: WeChatColors.textPrimary,
                      ),
                    ),
                    Text(
                      '${WeChatFormatters.formatBytes(att.bytes)} · ${hasLocalFile ? "已保存到本地" : "点击下载查看"}',
                      style: const TextStyle(
                        fontSize: 12,
                        color: WeChatColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (!hasLocalFile)
                OutlinedButton(
                  onPressed: ctrl.busy
                      ? null
                      : () => ctrl.downloadAttachment(att.attachmentId),
                  child: Text(widget.store.strings.t('下载', 'Download')),
                )
              else
                const Icon(
                  Icons.check_circle_rounded,
                  size: 18,
                  color: WeChatColors.brandGreen,
                ),
              if (outgoing)
                IconButton(
                  key: Key('delete-attachment-${att.attachmentId}'),
                  visualDensity: VisualDensity.compact,
                  tooltip: widget.store.strings.t(
                    '撤回并删除文件',
                    'Recall & Delete File',
                  ),
                  icon: const Icon(Icons.delete_outline, size: 18),
                  onPressed: ctrl.busy
                      ? null
                      : () => ctrl.deleteRemoteAttachment(att.attachmentId),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ImageSendPreviewDialog extends StatefulWidget {
  const _ImageSendPreviewDialog({
    required this.filePath,
    required this.initialQuality,
    required this.strings,
  });

  final String filePath;
  final String initialQuality;
  final RelayChatStrings strings;

  @override
  State<_ImageSendPreviewDialog> createState() =>
      _ImageSendPreviewDialogState();
}

class _ImageSendPreviewDialogState extends State<_ImageSendPreviewDialog> {
  final _captionCtrl = TextEditingController();
  late String _quality;

  @override
  void initState() {
    super.initState();
    _quality = widget.initialQuality;
  }

  @override
  void dispose() {
    _captionCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final s = widget.strings;
    return WeChatDialog(
      key: const Key('image-send-preview-dialog'),
      title: s.t('发送加密图片', 'Send Encrypted Image'),
      icon: Icons.photo_outlined,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Container(
              height: 180,
              color: pal.surfaceSubtle,
              alignment: Alignment.center,
              child: Image(
                image: ResizeImage(
                  FileImage(File(widget.filePath)),
                  width: (360 * MediaQuery.devicePixelRatioOf(context))
                      .round()
                      .clamp(320, 960),
                  height: (220 * MediaQuery.devicePixelRatioOf(context))
                      .round()
                      .clamp(220, 660),
                  policy: ResizeImagePolicy.fit,
                ),
                filterQuality: FilterQuality.low,
                gaplessPlayback: true,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) =>
                    Icon(Icons.image_outlined, size: 48, color: pal.textHint),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  s.t('画质（自动抹除位置信息）', 'Quality (EXIF stripped)'),
                  style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
                ),
              ),
              WeChatSegmentedControl<String>(
                key: const Key('image-preview-quality-segmented'),
                selected: _quality,
                onChanged: (v) => setState(() => _quality = v),
                options: [
                  WeChatSegmentOption(
                    value: 'standard',
                    label: s.t('省流', 'Standard'),
                  ),
                  WeChatSegmentOption(
                    value: 'original',
                    label: s.t('原图', 'Original'),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('image-preview-caption-input'),
            controller: _captionCtrl,
            maxLines: 2,
            minLines: 1,
            decoration: InputDecoration(
              hintText: s.t('添加说明文字（可选）…', 'Add a caption (optional)…'),
              isDense: true,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(s.t('取消', 'Cancel')),
        ),
        FilledButton.icon(
          key: const Key('image-preview-send-btn'),
          onPressed: () => Navigator.pop(context, (
            quality: _quality,
            caption: _captionCtrl.text.trim(),
          )),
          icon: const Icon(Icons.send_rounded, size: 16),
          label: Text(s.t('发送', 'Send')),
        ),
      ],
    );
  }
}

class _QuickChatSwitcherDialog extends StatefulWidget {
  const _QuickChatSwitcherDialog({
    required this.controller,
    required this.strings,
  });

  final RelayChatController controller;
  final RelayChatStrings strings;

  @override
  State<_QuickChatSwitcherDialog> createState() =>
      _QuickChatSwitcherDialogState();
}

class _QuickChatSwitcherDialogState extends State<_QuickChatSwitcherDialog> {
  final _queryCtrl = TextEditingController();

  @override
  void dispose() {
    _queryCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final ctrl = widget.controller;
    final s = widget.strings;
    final q = _queryCtrl.text.trim().toLowerCase();
    final items = ctrl.allConversations
        .where((c) => !c.archived)
        .where((c) {
          if (q.isEmpty) return true;
          final title = ctrl.displayTitleForConversation(c);
          return title.toLowerCase().contains(q) ||
              c.externalId.toLowerCase().contains(q);
        })
        .take(12)
        .toList(growable: false);
    return WeChatDialog(
      key: const Key('quick-switcher-dialog'),
      title: s.t('快速切换聊天 (Ctrl+K)', 'Quick Switch Chat (Ctrl+K)'),
      icon: Icons.search_rounded,
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const Key('quick-switcher-input'),
              controller: _queryCtrl,
              autofocus: true,
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                if (items.isNotEmpty) {
                  Navigator.pop(context, items.first.conversationId);
                }
              },
              decoration: InputDecoration(
                hintText: s.t('输入联系人或群名…', 'Type a contact or group…'),
                prefixIcon: const Icon(Icons.search_rounded, size: 18),
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            if (items.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Text(
                  s.t('没有匹配的会话', 'No matching chats'),
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 13, color: pal.textSecondary),
                ),
              )
            else
              SizedBox(
                height: math.min(260.0, math.max(52.0, items.length * 48.0)),
                child: ListView.builder(
                  addAutomaticKeepAlives: false,
                  scrollCacheExtent: const ScrollCacheExtent.pixels(160),
                  itemCount: items.length,
                  itemBuilder: (_, i) {
                    final c = items[i];
                    return Material(
                      color: Colors.transparent,
                      child: InkWell(
                        key: Key('quick-switch-item-${c.conversationId}'),
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => Navigator.pop(context, c.conversationId),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 8,
                          ),
                          child: Row(
                            children: [
                              WeChatAvatar(
                                label: ctrl.displayTitleForConversation(c),
                                seed: c.conversationId,
                                size: 30,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  ctrl.displayTitleForConversation(c),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 14,
                                    color: pal.textPrimary,
                                  ),
                                ),
                              ),
                              if (c.unreadCount > 0)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: WeChatColors.unreadRed,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '${c.unreadCount}',
                                    style: const TextStyle(
                                      fontSize: 11,
                                      color: Colors.white,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(s.t('关闭', 'Close')),
        ),
      ],
    );
  }
}
