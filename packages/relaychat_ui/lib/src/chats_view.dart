import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'store.dart';
import 'wechat_theme.dart';

/// WeChat-style `消息` (Chats) inbox, `#EDEDED` conversation canvas, `#95EC69`
/// outgoing / `#FFFFFF` incoming speech bubbles, voice/file cards, and calls.
class ChatsView extends StatefulWidget {
  const ChatsView({super.key, required this.store});

  final RelayChatStore store;

  @override
  State<ChatsView> createState() => _ChatsViewState();
}

class _ChatsViewState extends State<ChatsView> {
  final _searchCtrl = TextEditingController();
  final _composerCtrl = TextEditingController();
  String? _lastSelectedConversationId;
  String? _composerEditingMessageBody;

  @override
  void initState() {
    super.initState();
    _lastSelectedConversationId = widget.store.controller.selectedConversationId;
    _composerCtrl.addListener(_onComposerChanged);
    widget.store.addListener(_onStoreChanged);
  }

  @override
  void didUpdateWidget(covariant ChatsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.store != widget.store) {
      oldWidget.store.removeListener(_onStoreChanged);
      _lastSelectedConversationId =
          widget.store.controller.selectedConversationId;
      widget.store.addListener(_onStoreChanged);
    }
  }

  void _onStoreChanged() {
    final selectedId = widget.store.controller.selectedConversationId;
    if (selectedId != _lastSelectedConversationId) {
      final shouldClearEdit = _composerEditingMessageBody != null &&
          _composerCtrl.text == _composerEditingMessageBody;
      _composerEditingMessageBody = null;
      _lastSelectedConversationId = selectedId;
      if (shouldClearEdit) {
        _composerCtrl.clear();
      }
    }
  }

  void _onComposerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.store.removeListener(_onStoreChanged);
    _composerCtrl.removeListener(_onComposerChanged);
    _searchCtrl.dispose();
    _composerCtrl.dispose();
    super.dispose();
  }

  Future<void> _openCreateDialog() async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    if (targetAccountId == null) return;
    final hasNostr = ctrl.activeAccount?.isNostr ?? false;
    var preset = hasNostr ? 'nip17_dm' : 'mesh_dm';
    var showCompatModes = false;
    final titleCtrl = TextEditingController();
    final targetCtrl = TextEditingController();

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('发起聊天'),
          content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DropdownButtonFormField<String>(
                    key: const Key('new-conv-preset-dropdown'),
                    isExpanded: true,
                    initialValue: preset,
                    decoration: const InputDecoration(labelText: '聊天方式'),
                    items: [
                      if (hasNostr) ...const [
                        DropdownMenuItem(
                          value: 'nip17_dm',
                          child: Text('发起私聊（好友一对一）'),
                        ),
                        DropdownMenuItem(
                          value: 'marmot_group',
                          child: Text('发起群聊（多人安全群）'),
                        ),
                        DropdownMenuItem(
                          value: 'nip28_channel',
                          child: Text('公共频道（公开讨论区）'),
                        ),
                      ],
                      const DropdownMenuItem(
                        value: 'mesh_dm',
                        child: Text('附近面对面私聊（无网可用）'),
                      ),
                      const DropdownMenuItem(
                        value: 'mesh_channel',
                        child: Text('附近广播群聊（无网群聊）'),
                      ),
                      if (showCompatModes ||
                          preset == 'bitchat_dm' ||
                          preset == 'bitchat_channel') ...const [
                        DropdownMenuItem(
                          value: 'bitchat_dm',
                          child: Text('极简蓝牙私聊（兼容模式）'),
                        ),
                        DropdownMenuItem(
                          value: 'bitchat_channel',
                          child: Text('极简蓝牙广播（兼容模式）'),
                        ),
                      ],
                    ],
                    onChanged: (v) {
                      if (v != null) setModalState(() => preset = v);
                    },
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    key: const Key('new-conv-title'),
                    controller: titleCtrl,
                    decoration: InputDecoration(
                      labelText: switch (preset) {
                        'nip17_dm' || 'mesh_dm' || 'bitchat_dm' =>
                          '好友备注名称（选填）',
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
                        child: const Text('更多兼容模式'),
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('new-conv-confirm'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );

    final title = titleCtrl.text.trim();
    final invitees = targetCtrl.text
        .split(RegExp(r'[\s,]+'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    titleCtrl.dispose();
    targetCtrl.dispose();

    if (confirmed != true ||
        !mounted ||
        ctrl.activeAccount?.accountId != targetAccountId ||
        ctrl.isAccountLocked) {
      return;
    }
    final (plane, suite, kind) = switch (preset) {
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
    final pathCtrl = TextEditingController();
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

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('发送图片或文件'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '照片和文件将自动进行隐私保护后发送给对方。',
                style: TextStyle(
                  fontSize: 13,
                  color: WeChatColors.textSecondary,
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('attachment-file-path'),
                      controller: pathCtrl,
                      onChanged: inferMime,
                      decoration: const InputDecoration(
                        labelText: '选择文件',
                        hintText: '点击右侧选择照片或文档',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final picked = await widget.store.mediaBridge
                          .pickAttachmentFile();
                      if (picked != null) {
                        pathCtrl.text = picked;
                        inferMime(picked);
                      }
                    },
                    icon: const Icon(Icons.folder_open_outlined),
                    label: const Text('选择'),
                  ),
                ],
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('发送'),
          ),
        ],
      ),
    );
    final filePath = pathCtrl.text.trim();
    inferMime(filePath);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    pathCtrl.dispose();
    if (ok == true &&
        filePath.isNotEmpty &&
        mounted &&
        ctrl.activeAccount?.accountId == targetAccountId &&
        !ctrl.isAccountLocked &&
        ctrl.selectedConversationId == conv.conversationId) {
      await ctrl.sendEncryptedAttachment(
        filePath: filePath,
        mimeType: detectedMime,
      );
    }
  }

  Future<void> _recordAndSendVoiceNote() async {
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

  Future<bool> _ensurePublicBroadcastConsent(ConversationSummary conv) async {
    final ctrl = widget.store.controller;
    if (!conv.isPublicBroadcast || ctrl.hasAcceptedPublicBroadcastConsent) {
      return true;
    }
    final agreed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('public-broadcast-consent-dialog'),
        title: const Text('公开频道发言提醒'),
        content: const Text(
          '当前是公开频道，你在频道里发送的内容所有人都可以看到，请注意保护个人隐私。确定继续发送吗？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('confirm-public-broadcast-btn'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('继续发送'),
          ),
        ],
      ),
    );
    if (agreed == true) {
      ctrl.acceptPublicBroadcastConsent();
      return true;
    }
    return false;
  }

  Future<void> _openJoinCallDialog(String conversationId) async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    if (targetAccountId == null) return;
    final callIdCtrl = TextEditingController();
    final capCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('加入语音 / 视频通话'),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: callIdCtrl,
                decoration: const InputDecoration(labelText: '房间号'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: capCtrl,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(labelText: '通话邀请码（选填）'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('加入通话'),
          ),
        ],
      ),
    );
    final callId = callIdCtrl.text.trim();
    final cap = capCtrl.text.trim();
    callIdCtrl.clear();
    capCtrl.clear();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    callIdCtrl.dispose();
    capCtrl.dispose();
    if (ok == true &&
        callId.isNotEmpty &&
        mounted &&
        ctrl.activeAccount?.accountId == targetAccountId &&
        !ctrl.isAccountLocked) {
      await ctrl.joinCall(
        callId: callId,
        conversationId: conversationId,
        invitationCapability: cap.isEmpty ? null : cap,
      );
    }
  }

  Future<void> _openCallMembersDialog(CallSessionView call) async {
    final ctrl = widget.store.controller;
    final addPeerCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.store,
        builder: (ctx, _) {
          final latest = ctrl.activeCall ?? call;
          return AlertDialog(
            key: const Key('call-members-dialog'),
            title: Text('通话成员 (${latest.participants.length})'),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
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
                                tooltip: '移出通话',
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
                            decoration: const InputDecoration(
                              labelText: '邀请好友加入通话（输入微联号）',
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
                          child: const Text('邀请'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '通话安全保护中 · 轮次 #${latest.keyEpoch}',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: WeChatColors.textHint,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('关闭'),
              ),
            ],
          );
        },
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    addPeerCtrl.dispose();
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
    var targetId = candidates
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
          return AlertDialog(
            key: const Key('cross-plane-share-dialog'),
            title: const Text('转发给朋友'),
            content: SizedBox(
              width: 420,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    DropdownButtonFormField<String>(
                      key: const Key('share-target-dropdown'),
                      isExpanded: true,
                      initialValue: targetId,
                      decoration: const InputDecoration(labelText: '选择聊天'),
                      items: [
                        for (final c in candidates)
                          DropdownMenuItem(
                            value: c.conversationId,
                            child: Text(
                              '${c.displayTitle}（${WeChatFormatters.conversationTypeLabel(c)}）',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) {
                          setModalState(() {
                            targetId = v;
                            confirmedAudience = false;
                          });
                        }
                      },
                    ),
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: isPublicTarget
                            ? const Color(0xFFFFF1F0)
                            : WeChatColors.chromeBg,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        isPublicTarget
                            ? '提醒：「${targetConv.displayTitle}」是公开频道，转发后所有人都能看到这条消息。'
                            : '即将把消息转发给「${targetConv.displayTitle}」。',
                        style: const TextStyle(
                          fontSize: 13,
                          color: WeChatColors.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    CheckboxListTile(
                      key: const Key('share-audience-confirm-checkbox'),
                      contentPadding: EdgeInsets.zero,
                      value: confirmedAudience,
                      title: const Text(
                        '确认转发到该聊天',
                        style: TextStyle(fontSize: 14),
                      ),
                      onChanged: (v) =>
                          setModalState(() => confirmedAudience = v ?? false),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('confirm-cross-plane-share-btn'),
                onPressed: confirmedAudience
                    ? () => Navigator.pop(ctx, true)
                    : null,
                child: const Text('发送'),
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

  Future<void> _openMlsInspector(ConversationSummary conv) async {
    final ctrl = widget.store.controller;
    final addPeerCtrl = TextEditingController();
    var showAdvancedSecurity = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => ListenableBuilder(
          listenable: widget.store,
          builder: (ctx, _) {
            final latestConv =
                ctrl.allConversations
                    .where((c) => c.conversationId == conv.conversationId)
                    .firstOrNull ??
                conv;
            final members = ctrl.membersFor(conv.conversationId);
            return AlertDialog(
              title: Text('群聊信息 (${members.length})'),
              content: SizedBox(
                width: 460,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 14,
                        runSpacing: 12,
                        children: [
                          for (final m in members)
                            SizedBox(
                              width: 68,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Stack(
                                    clipBehavior: Clip.none,
                                    children: [
                                      WeChatAvatar(
                                        label: WeChatFormatters.peerDisplayName(
                                          m.externalId,
                                          ctrl.peers,
                                          myExternalId: ctrl
                                              .activeAccount
                                              ?.primaryExternalId,
                                        ),
                                        seed: m.externalId,
                                        size: 46,
                                      ),
                                      if (m.externalId !=
                                          ctrl.activeAccount?.primaryExternalId)
                                        Positioned(
                                          right: -6,
                                          top: -6,
                                          child: InkWell(
                                            onTap: ctrl.busy
                                                ? null
                                                : () =>
                                                      ctrl.modifyGroupMembership(
                                                        conversationId:
                                                            conv.conversationId,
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
                                    WeChatFormatters.peerDisplayName(
                                      m.externalId,
                                      ctrl.peers,
                                      myExternalId:
                                          ctrl.activeAccount?.primaryExternalId,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: WeChatColors.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                      const Divider(height: 24),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const Key('group-add-member-input'),
                              controller: addPeerCtrl,
                              decoration: const InputDecoration(
                                labelText: '邀请好友入群（输入好友微联号）',
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            key: const Key('group-add-member-btn'),
                            onPressed: ctrl.busy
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
                            child: const Text('邀请'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      InkWell(
                        key: const Key('group-advanced-security-toggle'),
                        onTap: () => setModalState(
                          () => showAdvancedSecurity = !showAdvancedSecurity,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.verified_user_outlined,
                                size: 17,
                                color: WeChatColors.brandGreen,
                              ),
                              const SizedBox(width: 6),
                              const Expanded(
                                child: Text(
                                  '群聊隐私保护已开启',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    color: WeChatColors.textSecondary,
                                  ),
                                ),
                              ),
                              Text(
                                showAdvancedSecurity ? '收起详情' : '安全详情',
                                style: const TextStyle(
                                  fontSize: 13,
                                  color: WeChatColors.linkBlue,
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
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: WeChatColors.chromeBg,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '密钥保护轮次：Epoch #${latestConv.mlsEpoch ?? 0}',
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  color: WeChatColors.textSecondary,
                                ),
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
                                    child: const Text('刷新本机安全密钥'),
                                  ),
                                  OutlinedButton(
                                    onPressed: ctrl.busy
                                        ? null
                                        : ctrl.publishMlsKeyPackage,
                                    child: const Text('更新入群名片'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                      const Divider(height: 24),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton(
                          key: const Key('mls-leave-group-btn'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: WeChatColors.unreadRed,
                          ),
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final isNarrow =
                                      MediaQuery.sizeOf(context).width < 760;
                                  Navigator.pop(ctx);
                                  await ctrl.modifyGroupMembership(
                                    conversationId: conv.conversationId,
                                    action: 'leave',
                                  );
                                  if (isNarrow) {
                                    await ctrl.selectConversation(null);
                                  }
                                },
                          child: const Text('退出群聊'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭'),
                ),
              ],
            );
          },
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    addPeerCtrl.dispose();
  }

  Future<void> _sendText() async {
    final text = _composerCtrl.text;
    if (text.trim().isEmpty) return;
    final ctrl = widget.store.controller;
    final conv = ctrl.selectedConversation;
    final targetConvId = conv?.conversationId;
    if (conv != null) {
      if (conv.isBitchatPublic && utf8.encode(text).length > 138) {
        return;
      }
      final ok = await _ensurePublicBroadcastConsent(conv);
      if (!ok) return;
      if (!mounted || ctrl.selectedConversationId != targetConvId) {
        return;
      }
    }
    _composerCtrl.clear();
    await ctrl.sendComposerText(text);
    if (mounted &&
        ctrl.errorMessage != null &&
        ctrl.selectedConversationId == targetConvId &&
        _composerCtrl.text.isEmpty) {
      _composerCtrl.text = text;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.store.controller;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 760;
        final selected = ctrl.selectedConversation;
        if (wide) {
          return Row(
            children: [
              Container(
                width: 310,
                decoration: const BoxDecoration(
                  color: WeChatColors.chromeBg,
                  border: Border(
                    right: BorderSide(color: WeChatColors.divider, width: 0.8),
                  ),
                ),
                child: _buildInboxList(context, wide: true),
              ),
              Expanded(
                child: ColoredBox(
                  color: WeChatColors.canvasBg,
                  child: selected == null
                      ? _buildEmptyConversationState(context)
                      : _buildConversationPane(
                          context,
                          selected,
                          showBack: false,
                        ),
                ),
              ),
            ],
          );
        }
        if (selected != null) {
          return ColoredBox(
            color: WeChatColors.canvasBg,
            child: _buildConversationPane(context, selected, showBack: true),
          );
        }
        return _buildInboxList(context, wide: false);
      },
    );
  }

  Widget _buildInboxList(BuildContext context, {required bool wide}) {
    final ctrl = widget.store.controller;
    final convs = ctrl.filteredConversations;
    final filters = const [
      ('all', '全部'),
      ('nostr', '好友'),
      ('marmot', '群聊'),
      ('relaymesh', '附近'),
    ];

    return Material(
      color: wide ? WeChatColors.chromeBg : WeChatColors.cellBg,
      child: Column(
        children: [
          Container(
            color: WeChatColors.chromeBg,
            padding: const EdgeInsets.fromLTRB(12, 10, 10, 8),
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 36,
                    child: TextField(
                      key: const Key('global-message-search'),
                      controller: _searchCtrl,
                      onChanged: ctrl.searchDecryptedMessages,
                      style: const TextStyle(fontSize: 14),
                      decoration: InputDecoration(
                        hintText: '搜索聊天记录或联系人',
                        hintStyle: const TextStyle(
                          fontSize: 13.5,
                          color: WeChatColors.textHint,
                        ),
                        prefixIcon: const Icon(
                          Icons.search,
                          size: 18,
                          color: WeChatColors.textHint,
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
                if (ctrl.pendingOutboxCount > 0) ...[
                  const SizedBox(width: 6),
                  IconButton(
                    key: const Key('inbox-flush-outbox-btn'),
                    tooltip: '重发待发送消息 (${ctrl.pendingOutboxCount})',
                    onPressed: ctrl.busy ? null : ctrl.flushPendingOutbox,
                    icon: const Icon(
                      Icons.sync_problem_outlined,
                      color: WeChatColors.orangeAccent,
                      size: 21,
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                IconButton(
                  key: const Key('open-new-conv-dialog'),
                  tooltip: '发起聊天',
                  style: IconButton.styleFrom(
                    backgroundColor: const Color(0xFFE5E5E5),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(6),
                    ),
                    minimumSize: const Size(34, 34),
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: _openCreateDialog,
                  icon: const Icon(
                    Icons.add,
                    size: 21,
                    color: WeChatColors.textPrimary,
                  ),
                ),
              ],
            ),
          ),
          Container(
            color: WeChatColors.chromeBg,
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                for (final (id, label) in filters)
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    selected: ctrl.planeFilter == id,
                    label: Text(label, style: const TextStyle(fontSize: 12)),
                    onSelected: (_) => ctrl.setPlaneFilter(id),
                  ),
                FilterChip(
                  key: const Key('toggle-archived-chip'),
                  visualDensity: VisualDensity.compact,
                  selected: ctrl.showArchived,
                  label: Text(
                    ctrl.archivedConversationCount > 0
                        ? '折叠的聊天 (${ctrl.archivedConversationCount})'
                        : '折叠的聊天',
                    style: const TextStyle(fontSize: 12),
                  ),
                  onSelected: (v) => ctrl.setShowArchived(v),
                ),
              ],
            ),
          ),
          const Divider(height: 0.6, thickness: 0.6, color: WeChatColors.divider),
          if (ctrl.searchQuery.trim().isNotEmpty)
            Expanded(
              child: ctrl.searchResults.isEmpty
                  ? const Center(
                      child: Text(
                        '没有找到相关聊天记录',
                        style: TextStyle(color: WeChatColors.textSecondary),
                      ),
                    )
                  : ListView.separated(
                      itemCount: ctrl.searchResults.length,
                      separatorBuilder: (_, _) => const Divider(height: 0.6),
                      itemBuilder: (ctx, idx) {
                        final hit = ctrl.searchResults[idx];
                        final matchConv = ctrl.allConversations
                            .where(
                              (c) => c.conversationId == hit.conversationId,
                            )
                            .firstOrNull;
                        final convTitle =
                            matchConv?.displayTitle ?? '聊天记录';
                        return ListTile(
                          tileColor: WeChatColors.cellBg,
                          leading: WeChatAvatar(label: convTitle, size: 40),
                          title: Text(
                            convTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w500),
                          ),
                          subtitle: Text(
                            hit.displayText,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          onTap: () {
                            _searchCtrl.clear();
                            ctrl.searchDecryptedMessages('');
                            ctrl.selectConversation(hit.conversationId);
                          },
                        );
                      },
                    ),
            )
          else
            Expanded(
              child: convs.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.chat_bubble_outline_rounded,
                              size: 46,
                              color: WeChatColors.textHint,
                            ),
                            const SizedBox(height: 12),
                            const Text(
                              '还没有聊天消息',
                              style: TextStyle(
                                fontSize: 15,
                                color: WeChatColors.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 14),
                            FilledButton.icon(
                              onPressed: _openCreateDialog,
                              icon: const Icon(Icons.add, size: 18),
                              label: const Text('发起聊天'),
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: convs.length,
                      itemBuilder: (ctx, idx) {
                        final c = convs[idx];
                        final selected =
                            c.conversationId == ctrl.selectedConversationId;
                        final timeline = ctrl.timelineFor(c.conversationId);
                        final rowBg = (wide && selected)
                            ? WeChatColors.listSelectedBg
                            : c.pinned
                            ? WeChatColors.pinnedRowBg
                            : WeChatColors.cellBg;
                        final avatarIcon = switch (c.kind) {
                          'group' => Icons.groups_rounded,
                          'channel' =>
                            (c.plane == 'relaymesh' || c.plane == 'bitchat')
                                ? Icons.wifi_tethering
                                : Icons.campaign_rounded,
                          _ => null,
                        };
                        return Semantics(
                          label:
                              '聊天 ${c.displayTitle}${c.pinned ? ", 已置顶" : ""}${c.muted ? ", 免打扰" : ""}${c.unreadCount > 0 ? ", 未读 ${c.unreadCount} 条" : ""}',
                          child: Material(
                            color: rowBg,
                            child: InkWell(
                              key: Key('conv-tile-${c.conversationId}'),
                              onTap: () =>
                                  ctrl.selectConversation(c.conversationId),
                              child: Column(
                                children: [
                                  Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 11,
                                    ),
                                    child: Row(
                                      children: [
                                        WeChatAvatar(
                                          label: c.displayTitle,
                                          seed: c.conversationId,
                                          icon: avatarIcon,
                                          size: 46,
                                          unreadCount: c.unreadCount,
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
                                                      color: WeChatColors
                                                          .brandGreen,
                                                    ),
                                                    const SizedBox(width: 3),
                                                  ],
                                                  Expanded(
                                                    child: Text(
                                                      c.archived
                                                          ? '[已折叠] ${c.displayTitle}'
                                                          : c.displayTitle,
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        fontSize: 15.5,
                                                        fontWeight:
                                                            FontWeight.w500,
                                                        color: WeChatColors
                                                            .textPrimary,
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    WeChatFormatters.formatTimeShort(
                                                      c.lastActivityMs,
                                                    ),
                                                    style: const TextStyle(
                                                      fontSize: 11.5,
                                                      color:
                                                          WeChatColors.textHint,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 4),
                                              Row(
                                                children: [
                                                  Expanded(
                                                    child: Text(
                                                      WeChatFormatters.conversationSubtitle(
                                                        c,
                                                        timeline,
                                                      ),
                                                      maxLines: 1,
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      style: const TextStyle(
                                                        fontSize: 13,
                                                        color: WeChatColors
                                                            .textSecondary,
                                                      ),
                                                    ),
                                                  ),
                                                  if (c.muted) ...[
                                                    const SizedBox(width: 4),
                                                    Icon(
                                                      Icons
                                                          .notifications_off_outlined,
                                                      key: Key(
                                                        'conv-muted-icon-${c.conversationId}',
                                                      ),
                                                      size: 14,
                                                      color:
                                                          WeChatColors.textHint,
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
                                  const Padding(
                                    padding: EdgeInsets.only(left: 72),
                                    child: Divider(
                                      height: 0.6,
                                      thickness: 0.6,
                                      color: WeChatColors.divider,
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
    );
  }

  Widget _buildEmptyConversationState(BuildContext context) {
    final title = widget.store.controller.activeAccount?.title;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.forum_rounded, size: 68, color: Color(0xFFD6D6D6)),
          if (title != null && title.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              title,
              style: const TextStyle(
                fontSize: 14,
                color: WeChatColors.textHint,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildConversationPane(
    BuildContext context,
    ConversationSummary conv, {
    required bool showBack,
  }) {
    final ctrl = widget.store.controller;
    final messages = ctrl.timelineFor(conv.conversationId);
    final myId = ctrl.activeAccount?.primaryExternalId ?? '';
    final myName = ctrl.activeAccount?.title ?? '我';
    final activeCall = ctrl.activeCall;
    final memberCount = conv.isMarmotGroup
        ? ctrl.membersFor(conv.conversationId).length
        : 0;

    final ttlOptions = const <(int?, String)>[
      (null, '定时销毁：关闭'),
      (30000, '30秒后自动销毁'),
      (300000, '5分钟后自动销毁'),
      (3600000, '1小时后自动销毁'),
      (86400000, '24小时后自动销毁'),
    ];

    final headerSubtitle = (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
        ? '无网近场直连'
        : conv.isPublicBroadcast
        ? '公开频道'
        : null;

    return ColoredBox(
      color: WeChatColors.canvasBg,
      child: Column(
        children: [
          Container(
            height: 52,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: const BoxDecoration(
              color: WeChatColors.canvasBg,
              border: Border(
                bottom: BorderSide(color: WeChatColors.divider, width: 0.8),
              ),
            ),
            child: Row(
              children: [
                if (showBack)
                  IconButton(
                    key: const Key('conv-back-btn'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.arrow_back_ios_new, size: 18),
                    onPressed: () => ctrl.selectConversation(null),
                  )
                else
                  const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: showBack
                        ? CrossAxisAlignment.center
                        : CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${conv.archived ? "[已折叠] " : ""}${conv.displayTitle}${memberCount > 0 ? " ($memberCount)" : ""}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 16.5,
                          fontWeight: FontWeight.w600,
                          color: WeChatColors.textPrimary,
                        ),
                      ),
                      if (headerSubtitle != null)
                        Text(
                          headerSubtitle,
                          style: const TextStyle(
                            fontSize: 11,
                            color: WeChatColors.textSecondary,
                          ),
                        ),
                    ],
                  ),
                ),
                if (conv.supportsCalls) ...[
                  IconButton(
                    key: const Key('start-audio-call-btn'),
                    visualDensity: VisualDensity.compact,
                    tooltip: '语音通话',
                    icon: const Icon(Icons.call_outlined, size: 21),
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
                      tooltip: '视频通话',
                      icon: const Icon(Icons.videocam_outlined, size: 22),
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
                    tooltip: '群聊信息',
                    icon: const Icon(Icons.people_outline_rounded, size: 21),
                    onPressed: () => _openMlsInspector(conv),
                  ),
                PopupMenuButton<String>(
                  key: const Key('conv-more-menu-btn'),
                  tooltip: '聊天设置',
                  icon: const Icon(Icons.more_horiz, size: 22),
                  onSelected: (action) async {
                    switch (action) {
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
                  itemBuilder: (_) => [
                    if (conv.supportsCalls && showBack)
                      const PopupMenuItem(
                        value: 'video_call',
                        child: Text('视频通话'),
                      ),
                    if (conv.supportsCalls)
                      const PopupMenuItem(
                        value: 'join_call',
                        child: Text('加入多人通话房间'),
                      ),
                    PopupMenuItem(
                      key: const Key('conv-pin-item'),
                      value: 'pin',
                      child: Text(conv.pinned ? '取消置顶' : '置顶聊天'),
                    ),
                    PopupMenuItem(
                      key: const Key('conv-mute-item'),
                      value: 'mute',
                      child: Text(conv.muted ? '关闭免打扰' : '消息免打扰'),
                    ),
                    const PopupMenuItem(
                      key: Key('conv-flush-outbox-item'),
                      value: 'flush_outbox',
                      child: Text('重发待发送消息'),
                    ),
                    PopupMenuItem(
                      key: const Key('conv-archive-item'),
                      value: 'archive',
                      child: Text(conv.archived ? '移出折叠聊天' : '折叠该聊天'),
                    ),
                    const PopupMenuItem(
                      key: Key('conv-delete-item'),
                      value: 'delete',
                      child: Text('删除该聊天'),
                    ),
                  ],
                ),
              ],
            ),
          ),
          if (activeCall != null) _buildActiveCallBar(context, activeCall),
          Expanded(
            child: messages.isEmpty
                ? Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFE1E1E1),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        conv.isPublicBroadcast
                            ? '已进入公开频道，发条消息打个招呼吧'
                            : '消息已全程开启隐私保护，开始聊天吧',
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: WeChatColors.textSecondary,
                        ),
                      ),
                    ),
                  )
                : Builder(
                    builder: (context) {
                      final byRef = <String, MessageItem>{};
                      for (final m in messages) {
                        byRef[m.messageId] = m;
                        if (m.providerEventId != null &&
                            m.providerEventId!.isNotEmpty) {
                          byRef[m.providerEventId!] = m;
                        }
                      }
                      return ListView.builder(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        itemCount:
                            messages.length +
                            (ctrl.hasMoreTimelineFor(conv.conversationId)
                                ? 1
                                : 0),
                        itemBuilder: (ctx, idx) {
                          final hasOlder = ctrl.hasMoreTimelineFor(
                            conv.conversationId,
                          );
                          if (hasOlder && idx == 0) {
                            return Center(
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: TextButton.icon(
                                  key: const Key('load-older-messages-btn'),
                                  style: TextButton.styleFrom(
                                    foregroundColor: WeChatColors.linkBlue,
                                  ),
                                  onPressed: ctrl.busy
                                      ? null
                                      : () => ctrl.loadOlderMessages(
                                          conv.conversationId,
                                        ),
                                  icon: const Icon(Icons.history, size: 16),
                                  label: const Text('查看更多历史消息'),
                                ),
                              ),
                            );
                          }
                          final msg = messages[hasOlder ? idx - 1 : idx];
                          final outgoing = msg.senderExternalId == myId;
                          return _buildMessageBubble(
                            context,
                            conv,
                            msg,
                            outgoing,
                            myId: myId,
                            myName: myName,
                            byRef: byRef,
                          );
                        },
                      );
                    },
                  ),
          ),
          if (ctrl.replyingTo != null || ctrl.editingMessage != null)
            Container(
              color: const Color(0xFFEFEFEF),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Row(
                children: [
                  Icon(
                    ctrl.editingMessage != null ? Icons.edit : Icons.reply,
                    size: 16,
                    color: WeChatColors.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      ctrl.editingMessage != null
                          ? '重新编辑：${ctrl.editingMessage!.displayText}'
                          : '引用：${ctrl.replyingTo!.displayText}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        color: WeChatColors.textSecondary,
                      ),
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '取消',
                    icon: const Icon(Icons.close, size: 17),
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
          Container(
            decoration: const BoxDecoration(
              color: WeChatColors.chromeBg,
              border: Border(
                top: BorderSide(color: WeChatColors.divider, width: 0.8),
              ),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            child: SafeArea(
              top: false,
              child: Builder(
                builder: (context) {
                  final utf8Len = utf8.encode(_composerCtrl.text).length;
                  final overBitchatLimit =
                      conv.isBitchatPublic && utf8Len > 138;
                  return Row(
                    children: [
                      if (conv.supportsAttachments)
                        IconButton(
                          key: const Key('record-voice-note-btn'),
                          visualDensity: VisualDensity.compact,
                          tooltip: '发送语音消息',
                          icon: const Icon(
                            Icons.keyboard_voice_outlined,
                            size: 23,
                            color: WeChatColors.textPrimary,
                          ),
                          onPressed: ctrl.busy ? null : _recordAndSendVoiceNote,
                        ),
                      Expanded(
                        child: TextField(
                          key: const Key('composer-input'),
                          controller: _composerCtrl,
                          minLines: 1,
                          maxLines: 4,
                          onSubmitted: (_) => _sendText(),
                          style: const TextStyle(fontSize: 15),
                          decoration: InputDecoration(
                            hintText: conv.plane == 'bitchat'
                                ? '输入简短消息…'
                                : '发消息…',
                            hintStyle: const TextStyle(
                              color: WeChatColors.textHint,
                              fontSize: 14.5,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(6),
                              borderSide: BorderSide.none,
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(6),
                              borderSide: BorderSide.none,
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(6),
                              borderSide: BorderSide.none,
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 9,
                            ),
                            isDense: true,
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
                                  : WeChatColors.textSecondary,
                            ),
                          ),
                        ),
                      PopupMenuButton<int?>(
                        tooltip: '定时销毁',
                        padding: EdgeInsets.zero,
                        icon: Icon(
                          ctrl.disappearingTtlMs != null
                              ? Icons.timer
                              : Icons.timer_outlined,
                          size: 22,
                          color: ctrl.disappearingTtlMs != null
                              ? WeChatColors.brandGreen
                              : WeChatColors.textPrimary,
                        ),
                        onSelected: ctrl.setDisappearingTtlMs,
                        itemBuilder: (_) => [
                          for (final (ttl, label) in ttlOptions)
                            PopupMenuItem<int?>(value: ttl, child: Text(label)),
                        ],
                      ),
                      if (conv.supportsAttachments)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: '发送照片或文件',
                          icon: const Icon(
                            Icons.add_circle_outline,
                            size: 24,
                            color: WeChatColors.textPrimary,
                          ),
                          onPressed: ctrl.busy
                              ? null
                              : _openSendAttachmentDialog,
                        ),
                      const SizedBox(width: 4),
                      Semantics(
                        button: true,
                        label: '发送消息',
                        child: FilledButton(
                          key: const Key('composer-send-btn'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(56, 36),
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                          ),
                          onPressed:
                              ctrl.busy || overBitchatLimit ? null : _sendText,
                          child: const Text('发送'),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveCallBar(BuildContext context, CallSessionView call) {
    final ctrl = widget.store.controller;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF28322C),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: const BoxDecoration(
                  color: WeChatColors.brandGreen,
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.call, color: Colors.white, size: 16),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '通话进行中 · 已开启隐私加密保护 (${call.participants.length}人)',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w500,
                    fontSize: 14,
                  ),
                ),
              ),
              if (ctrl.selectedConversationId != null &&
                  call.conversationId.isNotEmpty &&
                  call.conversationId != ctrl.selectedConversationId)
                TextButton(
                  key: const Key('jump-to-active-call-conv-btn'),
                  style: TextButton.styleFrom(
                    foregroundColor: WeChatColors.outgoingBubble,
                  ),
                  onPressed: () => ctrl.selectConversation(call.conversationId),
                  child: const Text('返回通话聊天'),
                ),
              if (call.invitationCapability != null)
                TextButton.icon(
                  style: TextButton.styleFrom(foregroundColor: Colors.white70),
                  onPressed: () => widget.store.mediaBridge
                      .copySensitiveToClipboard(
                        'call_id=${call.callId}\ncapability=${call.invitationCapability}',
                      ),
                  icon: const Icon(Icons.person_add_outlined, size: 16),
                  label: const Text('复制邀请码'),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilterChip(
                selected: call.muted,
                label: Text(call.muted ? '已静音' : '静音'),
                avatar: Icon(call.muted ? Icons.mic_off : Icons.mic, size: 16),
                onSelected: (_) => ctrl.toggleCallMute(call),
              ),
              FilterChip(
                selected: call.cameraEnabled,
                label: Text(call.cameraEnabled ? '摄像头已开' : '开启视频'),
                avatar: Icon(
                  call.cameraEnabled ? Icons.videocam : Icons.videocam_off,
                  size: 16,
                ),
                onSelected: (_) => ctrl.toggleCallCamera(call),
              ),
              ActionChip(
                key: const Key('call-manage-members-chip'),
                avatar: const Icon(Icons.group_outlined, size: 16),
                label: Text('通话成员 (${call.participants.length})'),
                onPressed: () => _openCallMembersDialog(call),
              ),
              if (ctrl.selectedConversation?.plane == 'relaymesh')
                ActionChip(
                  key: const Key('send-mesh-call-frame-btn'),
                  avatar: const Icon(Icons.graphic_eq, size: 16),
                  label: const Text('发送语音片段'),
                  onPressed: () async {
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
                ),
                onPressed: () => ctrl.endCall(call.callId),
                icon: const Icon(Icons.call_end, size: 16),
                label: const Text('挂断'),
              ),
            ],
          ),
        ],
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
        : WeChatFormatters.peerDisplayName(
            msg.senderExternalId,
            ctrl.peers,
            myExternalId: myId,
          );
    final showSenderLabel = !outgoing && conv.kind != 'direct';
    final needsRetry =
        outgoing &&
        (msg.deliveryState == 'queued' ||
            msg.deliveryState == 'uncertain' ||
            msg.deliveryState == 'failed');

    final avatar = WeChatAvatar(
      label: senderName,
      seed: outgoing ? (ctrl.activeAccount?.accountId ?? myId) : msg.senderExternalId,
      size: 38,
    );

    final bubble = ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 460),
      child: Column(
        crossAxisAlignment:
            outgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          if (showSenderLabel)
            Padding(
              padding: const EdgeInsets.only(left: 2, bottom: 3),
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
              if (outgoing && needsRetry)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: InkWell(
                    key: Key('retry-outbox-${msg.messageId}'),
                    borderRadius: BorderRadius.circular(12),
                    onTap: ctrl.busy ? null : ctrl.flushPendingOutbox,
                    child: const Tooltip(
                      message: '未发出，点击重发',
                      child: Icon(
                        Icons.error_rounded,
                        color: WeChatColors.unreadRed,
                        size: 20,
                      ),
                    ),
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
              Flexible(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 9,
                  ),
                  decoration: BoxDecoration(
                    color: outgoing
                        ? WeChatColors.outgoingBubble
                        : WeChatColors.incomingBubble,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (msg.displayText.isNotEmpty &&
                          !(msg.attachments.isNotEmpty &&
                              msg.attachments.first.isAudio &&
                              msg.displayText.startsWith('[语音消息')))
                        SelectableText(
                          msg.displayText,
                          style: TextStyle(
                            fontSize: 15,
                            height: 1.38,
                            color: msg.isRedacted
                                ? WeChatColors.textSecondary
                                : WeChatColors.textPrimary,
                          ),
                        ),
                      for (final att in msg.attachments)
                        _buildAttachmentCard(context, att, outgoing),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (msg.edited)
                            const Padding(
                              padding: EdgeInsets.only(right: 6, top: 2),
                              child: Text(
                                '已编辑',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: WeChatColors.textSecondary,
                                ),
                              ),
                            ),
                          if (msg.expiresAtMs != null)
                            const Padding(
                              padding: EdgeInsets.only(right: 6, top: 2),
                              child: Icon(
                                Icons.timer_outlined,
                                size: 12,
                                color: WeChatColors.textSecondary,
                              ),
                            ),
                          if (!msg.isRedacted)
                            SizedBox(
                              width: 22,
                              height: 20,
                              child: PopupMenuButton<String>(
                                key: Key('msg-menu-${msg.messageId}'),
                                tooltip: '更多操作',
                                padding: EdgeInsets.zero,
                                iconSize: 15,
                                icon: const Icon(
                                  Icons.more_horiz,
                                  size: 15,
                                  color: Color(0xFF666666),
                                ),
                                onSelected: (action) {
                                  switch (action) {
                                    case 'reply':
                                      ctrl.setReplyingTo(msg);
                                    case 'react_fire':
                                      ctrl.toggleReaction(msg.messageId, '🔥');
                                    case 'react_like':
                                      ctrl.toggleReaction(msg.messageId, '👍');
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
                                itemBuilder: (_) => [
                                  const PopupMenuItem(
                                    value: 'reply',
                                    child: Text('引用'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'react_like',
                                    child: Text('赞 👍'),
                                  ),
                                  const PopupMenuItem(
                                    value: 'react_fire',
                                    child: Text('火 🔥'),
                                  ),
                                  PopupMenuItem(
                                    key: Key('msg-share-${msg.messageId}'),
                                    value: 'share',
                                    child: const Text('转发给朋友…'),
                                  ),
                                  if (outgoing) ...const [
                                    PopupMenuItem(
                                      value: 'edit',
                                      child: Text('重新编辑'),
                                    ),
                                    PopupMenuItem(
                                      value: 'redact',
                                      child: Text('撤回'),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          if (msg.replyToId != null)
            Container(
              key: Key('reply-quote-${msg.messageId}'),
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFFE1E1E1),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                quoted != null
                    ? '${WeChatFormatters.peerDisplayName(quoted.senderExternalId, ctrl.peers, myExternalId: myId)}：${quoted.displayText}'
                    : '引用了一条消息',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 12,
                  color: WeChatColors.textSecondary,
                ),
              ),
            ),
          if (msg.reactions.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Wrap(
                spacing: 4,
                children: [
                  for (final entry in msg.reactions.entries)
                    InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () =>
                          ctrl.toggleReaction(msg.messageId, entry.key),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.85),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          '${entry.key} ${entry.value.length}',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        mainAxisAlignment:
            outgoing ? MainAxisAlignment.end : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: outgoing
            ? [
                Flexible(child: bubble),
                const SizedBox(width: 10),
                avatar,
              ]
            : [
                avatar,
                const SizedBox(width: 10),
                Flexible(child: bubble),
              ],
      ),
    );
  }

  Widget _buildAttachmentCard(
    BuildContext context,
    AttachmentSummary att,
    bool outgoing,
  ) {
    final ctrl = widget.store.controller;
    final hasLocalFile =
        att.isDownloaded &&
        FileSystemEntity.typeSync(att.localCachePath!, followLinks: false) ==
            FileSystemEntityType.file;
    final bars = att.waveform.isNotEmpty
        ? att.waveform
        : const [24, 52, 81, 64, 38, 90, 72, 45, 60, 33];

    if (att.isAudio) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          key: Key('voice-waveform-${att.attachmentId}'),
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              key: Key('play-voice-${att.attachmentId}'),
              visualDensity: VisualDensity.compact,
              icon: const Icon(
                Icons.volume_up_rounded,
                size: 20,
                color: WeChatColors.textPrimary,
              ),
              onPressed: hasLocalFile
                  ? () => widget.store.mediaBridge.playAudioFile(
                      att.localCachePath!,
                    )
                  : () => ctrl.downloadAttachment(att.attachmentId),
            ),
            if (hasLocalFile)
              IconButton(
                key: Key('stop-voice-${att.attachmentId}'),
                visualDensity: VisualDensity.compact,
                tooltip: '停止播放',
                icon: const Icon(Icons.stop_rounded, size: 18),
                onPressed: widget.store.mediaBridge.stopAudioPlayback,
              ),
            SizedBox(
              width: 96,
              height: 22,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  for (final amp in bars)
                    Expanded(
                      child: Container(
                        margin: const EdgeInsets.symmetric(horizontal: 1),
                        height: 5 + (amp.clamp(5, 100) * 0.15),
                        decoration: BoxDecoration(
                          color: WeChatColors.textPrimary.withValues(
                            alpha: 0.65,
                          ),
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              att.formattedDuration.isNotEmpty
                  ? att.formattedDuration
                  : WeChatFormatters.formatBytes(att.bytes),
              key: Key('voice-duration-${att.attachmentId}'),
              style: const TextStyle(
                fontSize: 13,
                color: WeChatColors.textPrimary,
              ),
            ),
            if (outgoing)
              IconButton(
                key: Key('delete-attachment-${att.attachmentId}'),
                visualDensity: VisualDensity.compact,
                tooltip: '删除语音文件',
                icon: const Icon(Icons.delete_outline, size: 16),
                onPressed: ctrl.busy
                    ? null
                    : () => ctrl.deleteRemoteAttachment(att.attachmentId),
              ),
          ],
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: WeChatColors.divider, width: 0.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (att.isImage && hasLocalFile)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 220),
                  child: Image.file(
                    File(att.localCachePath!),
                    key: Key('inline-image-${att.attachmentId}'),
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) =>
                        const Icon(Icons.broken_image_outlined),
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
                  child: const Text('下载'),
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
                  tooltip: '撤回并删除文件',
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
