import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'store.dart';

String _clipRunes(String value, int maxRunes, {bool ellipsis = false}) {
  final runes = value.runes;
  if (runes.length <= maxRunes) return value;
  final prefix = String.fromCharCodes(runes.take(maxRunes));
  return ellipsis ? '$prefix…' : prefix;
}

/// U04–U09 Unified Multi-Plane Inbox, Rich Timeline, Marmot MLS Inspector,
/// Blossom E2EE Attachments, and E2EE Voice/Video Call Overlay.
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
    final titleCtrl = TextEditingController();
    final targetCtrl = TextEditingController();

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('新建多平面会话'),
          content: SizedBox(
            width: 480,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DropdownButtonFormField<String>(
                    key: const Key('new-conv-preset-dropdown'),
                    isExpanded: true,
                    initialValue: preset,
                    decoration: const InputDecoration(
                      labelText: '通信平面与加密协议',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      if (hasNostr) ...const [
                        DropdownMenuItem(
                          value: 'nip17_dm',
                          child: Text('NIP-17 礼物封装私聊（端到端加密 1:1）'),
                        ),
                        DropdownMenuItem(
                          value: 'marmot_group',
                          child: Text('Marmot OpenMLS 群组（RFC 9420 前向安全）'),
                        ),
                        DropdownMenuItem(
                          value: 'nip28_channel',
                          child: Text('NIP-28 公共频道（公开签名广播）'),
                        ),
                      ],
                      const DropdownMenuItem(
                        value: 'mesh_dm',
                        child: Text('RelayMesh 离线私聊（Noise XX 近场加密）'),
                      ),
                      const DropdownMenuItem(
                        value: 'bitchat_dm',
                        child: Text('BitChat 离线私聊（v1 Noise XX 二进制帧）'),
                      ),
                      const DropdownMenuItem(
                        value: 'mesh_channel',
                        child: Text('RelayMesh 近场公共频道（多跳中继广播）'),
                      ),
                      const DropdownMenuItem(
                        value: 'bitchat_channel',
                        child: Text('BitChat ≤255B 兼容频道（极简近场广播）'),
                      ),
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
                        'nip17_dm' || 'mesh_dm' || 'bitchat_dm' => '会话备注名称（可选）',
                        'mesh_channel' => '近场频道名（如 nearby-general）',
                        _ => '群组 / 频道名称',
                      },
                      border: const OutlineInputBorder(),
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
                          'nip17_dm' => '对端 npub1... 或 64位公钥 Hex',
                          'marmot_group' =>
                            '初始成员（逗号分隔 npub/64位Hex 或 KeyPackage Base64，可留空先建群）',
                          'nip28_channel' =>
                            '已有频道 64位 Event ID Hex（留空则新建并发布 kind 40 频道）',
                          _ => '对端 64位 Mesh 指纹（从“附近”二维码核验或发现列表获取）',
                        },
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ],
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
              child: const Text('创建'),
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
    final mimeCtrl = TextEditingController(text: 'application/octet-stream');
    final isOfflineMesh = conv.plane == 'relaymesh';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          isOfflineMesh
              ? '发送 RelayMesh 离线分片 AES-256-GCM 密文附件'
              : '发送 Blossom AES-256-GCM 端到端加密附件',
        ),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                isOfflineMesh
                    ? '文件将在本地完成 AES-256-GCM 加密，并通过 RelayMesh v1 512 分片窗口无网直传对端。'
                    : '文件将在本地使用随机 256-bit 密钥与 96-bit Nonce 完成 AES-256-GCM 加密，仅密文上传至 Blossom。',
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('attachment-file-path'),
                      controller: pathCtrl,
                      decoration: const InputDecoration(
                        labelText: '本地文件路径',
                        hintText: '/path/to/photo.png',
                        border: OutlineInputBorder(),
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
                        final lower = picked.toLowerCase();
                        if (lower.endsWith('.png')) {
                          mimeCtrl.text = 'image/png';
                        } else if (lower.endsWith('.jpg') ||
                            lower.endsWith('.jpeg')) {
                          mimeCtrl.text = 'image/jpeg';
                        } else if (lower.endsWith('.webp')) {
                          mimeCtrl.text = 'image/webp';
                        } else if (lower.endsWith('.gif')) {
                          mimeCtrl.text = 'image/gif';
                        } else if (lower.endsWith('.wav')) {
                          mimeCtrl.text = 'audio/wav';
                        } else if (lower.endsWith('.ogg') ||
                            lower.endsWith('.opus')) {
                          mimeCtrl.text = 'audio/ogg';
                        } else if (lower.endsWith('.m4a')) {
                          mimeCtrl.text = 'audio/mp4';
                        } else if (lower.endsWith('.mp4')) {
                          mimeCtrl.text = 'video/mp4';
                        } else if (lower.endsWith('.pdf')) {
                          mimeCtrl.text = 'application/pdf';
                        }
                      }
                    },
                    icon: const Icon(Icons.folder_open_outlined),
                    label: const Text('浏览'),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: mimeCtrl,
                decoration: const InputDecoration(
                  labelText: 'MIME 类型',
                  border: OutlineInputBorder(),
                ),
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
            child: const Text('加密并发送'),
          ),
        ],
      ),
    );
    final filePath = pathCtrl.text.trim();
    final mime = mimeCtrl.text.trim();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    pathCtrl.dispose();
    mimeCtrl.dispose();
    if (ok == true &&
        filePath.isNotEmpty &&
        mounted &&
        ctrl.activeAccount?.accountId == targetAccountId &&
        !ctrl.isAccountLocked &&
        ctrl.selectedConversationId == conv.conversationId) {
      await ctrl.sendEncryptedAttachment(
        filePath: filePath,
        mimeType: mime.isEmpty ? null : mime,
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
        title: const Text('公开广播可见性安全确认'),
        content: Text(
          '当前会话（${conv.protocolBadge}）属于未加密公开广播频道。\n\n'
          '消息附带您的密码学签名以确保真实性，但中继节点或附近蓝牙接收者均可阅读明文内容。确定继续发送吗？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('confirm-public-broadcast-btn'),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('我已知晓并发送'),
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
        title: const Text('加入端到端加密音视频通话'),
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: callIdCtrl,
                decoration: const InputDecoration(
                  labelText: '通话 ID (Call ID)',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: capCtrl,
                enableSuggestions: false,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: '邀请能力令牌 (Invitation Capability)',
                  border: OutlineInputBorder(),
                ),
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
            title: Text('通话参与者与媒体密钥轮换 · Epoch #${latest.keyEpoch}'),
            content: SizedBox(
              width: 440,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final p in latest.participants)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.person_outline),
                        title: Text(
                          p,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: p == ctrl.activeAccount?.primaryExternalId
                            ? const Chip(label: Text('本机'))
                            : IconButton(
                                tooltip: '移出通话并立即轮换媒体密钥',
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
                              labelText: '邀请新参与者 (64位公钥/指纹)',
                              border: OutlineInputBorder(),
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
                          child: const Text('添加并轮换'),
                        ),
                      ],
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
          final isCrossPlane = targetConv.plane != msg.plane;
          final isPublicTarget = targetConv.isPublicBroadcast;
          return AlertDialog(
            key: const Key('cross-plane-share-dialog'),
            title: const Text('受控跨会话 / 跨平面消息转发'),
            content: SizedBox(
              width: 460,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    DropdownButtonFormField<String>(
                      key: const Key('share-target-dropdown'),
                      isExpanded: true,
                      initialValue: targetId,
                      decoration: const InputDecoration(
                        labelText: '目标会话',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        for (final c in candidates)
                          DropdownMenuItem(
                            value: c.conversationId,
                            child: Text(
                              '${c.displayTitle} (${c.protocolBadge})',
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
                            ? Theme.of(ctx).colorScheme.errorContainer
                            : Theme.of(ctx).colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        isPublicTarget
                            ? '⚠️ 安全提醒：目标会话为公开未加密广播频道（${targetConv.protocolBadge}），转发后所有人均可阅读！'
                            : isCrossPlane
                            ? '提示：消息将跨平面从 ${msg.plane} 转发至 ${targetConv.protocolBadge}，请核验目标受众与加密策略。'
                            : '提示：消息将转发至 ${targetConv.displayTitle}（${targetConv.protocolBadge}）。',
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
                    ),
                    const SizedBox(height: 8),
                    CheckboxListTile(
                      key: const Key('share-audience-confirm-checkbox'),
                      contentPadding: EdgeInsets.zero,
                      value: confirmedAudience,
                      title: const Text('我已核实目标会话受众与隐私加密边界'),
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
                child: const Text('确认转发'),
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
    await showDialog<void>(
      context: context,
      builder: (ctx) => ListenableBuilder(
        listenable: widget.store,
        builder: (ctx, _) {
          final latestConv =
              ctrl.allConversations
                  .where((c) => c.conversationId == conv.conversationId)
                  .firstOrNull ??
              conv;
          final members = ctrl.membersFor(conv.conversationId);
          return AlertDialog(
            title: Text(
              'Marmot OpenMLS 群组安全详情 · Epoch #${latestConv.mlsEpoch ?? 0}',
            ),
            content: SizedBox(
              width: 480,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SelectableText(
                      '路由标识 (隐匿真实 GroupID): ${latestConv.externalId}',
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: ctrl.busy
                              ? null
                              : ctrl.publishMlsKeyPackage,
                          icon: const Icon(Icons.vpn_key_outlined),
                          label: const Text('发布最新 KeyPackage'),
                        ),
                        FilledButton.tonalIcon(
                          key: const Key('mls-self-update-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () => ctrl.modifyGroupMembership(
                                  conversationId: conv.conversationId,
                                  action: 'self_update',
                                ),
                          icon: const Icon(Icons.autorenew),
                          label: const Text('自更新叶节点密钥'),
                        ),
                        OutlinedButton.icon(
                          key: const Key('mls-leave-group-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  Navigator.pop(ctx);
                                  await ctrl.modifyGroupMembership(
                                    conversationId: conv.conversationId,
                                    action: 'leave',
                                  );
                                },
                          icon: Icon(
                            Icons.exit_to_app,
                            color: Theme.of(ctx).colorScheme.error,
                          ),
                          label: const Text('退出群组'),
                        ),
                      ],
                    ),
                    const Divider(height: 24),
                    Text(
                      '当前成员 (${members.length})',
                      style: Theme.of(ctx).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 8),
                    for (final m in members)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.verified_user_outlined),
                        title: Text(
                          m.externalId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${m.role} · ${m.membership} · trust=${m.trust}',
                        ),
                        trailing:
                            m.externalId ==
                                ctrl.activeAccount?.primaryExternalId
                            ? null
                            : IconButton(
                                tooltip: '移除并轮换群组密钥',
                                icon: const Icon(Icons.person_remove_outlined),
                                onPressed: ctrl.busy
                                    ? null
                                    : () => ctrl.modifyGroupMembership(
                                        conversationId: conv.conversationId,
                                        action: 'remove',
                                        peer: m.externalId,
                                      ),
                              ),
                      ),
                    const Divider(height: 24),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: addPeerCtrl,
                            decoration: const InputDecoration(
                              labelText: '添加成员（npub / 64位Hex / KeyPackage）',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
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
                          child: const Text('添加'),
                        ),
                      ],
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
        final wide = constraints.maxWidth >= 860;
        final selected = ctrl.selectedConversation;
        if (wide) {
          return Row(
            children: [
              SizedBox(width: 350, child: _buildInboxList(context, wide: true)),
              const VerticalDivider(width: 1),
              Expanded(
                child: selected == null
                    ? _buildEmptyConversationState(context)
                    : _buildConversationPane(
                        context,
                        selected,
                        showBack: false,
                      ),
              ),
            ],
          );
        }
        if (selected != null) {
          return _buildConversationPane(context, selected, showBack: true);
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
      ('nostr', 'Nostr'),
      ('marmot', 'MLS群组'),
      ('relaymesh', '附近Mesh'),
      ('bitchat', 'BitChat'),
    ];

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('global-message-search'),
                  controller: _searchCtrl,
                  onChanged: ctrl.searchDecryptedMessages,
                  decoration: InputDecoration(
                    hintText: '全文检索本地已解密消息…',
                    prefixIcon: const Icon(Icons.search),
                    isDense: true,
                    suffixIcon: _searchCtrl.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              _searchCtrl.clear();
                              ctrl.searchDecryptedMessages('');
                            },
                          ),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ),
              if (ctrl.pendingOutboxCount > 0) ...[
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  key: const Key('inbox-flush-outbox-btn'),
                  tooltip: '立即重发离线待发队列 (${ctrl.pendingOutboxCount})',
                  onPressed: ctrl.busy ? null : ctrl.flushPendingOutbox,
                  icon: const Icon(Icons.sync_problem_outlined),
                ),
              ],
              const SizedBox(width: 8),
              FilledButton.tonalIcon(
                key: const Key('open-new-conv-dialog'),
                onPressed: _openCreateDialog,
                icon: const Icon(Icons.add_comment_outlined),
                label: const Text('新建'),
              ),
            ],
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              for (final (id, label) in filters)
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: FilterChip(
                    selected: ctrl.planeFilter == id,
                    label: Text(label),
                    onSelected: (_) => ctrl.setPlaneFilter(id),
                  ),
                ),
              FilterChip(
                key: const Key('toggle-archived-chip'),
                selected: ctrl.showArchived,
                avatar: const Icon(Icons.inventory_2_outlined, size: 16),
                label: Text('已归档 (${ctrl.archivedConversationCount})'),
                onSelected: (v) => ctrl.setShowArchived(v),
              ),
            ],
          ),
        ),
        const Divider(height: 12),
        if (ctrl.searchQuery.trim().isNotEmpty)
          Expanded(
            child: ctrl.searchResults.isEmpty
                ? const Center(child: Text('未找到匹配的解密消息'))
                : ListView.builder(
                    itemCount: ctrl.searchResults.length,
                    itemBuilder: (ctx, idx) {
                      final hit = ctrl.searchResults[idx];
                      return ListTile(
                        leading: const Icon(Icons.manage_search),
                        title: Text(
                          hit.displayText,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text('${hit.plane} · ${hit.conversationId}'),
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
                          const Icon(Icons.forum_outlined, size: 48),
                          const SizedBox(height: 12),
                          const Text('暂无会话，点击右上角“新建”创建私聊、MLS群组或离线频道'),
                          const SizedBox(height: 12),
                          FilledButton.icon(
                            onPressed: _openCreateDialog,
                            icon: const Icon(Icons.add),
                            label: const Text('创建首个加密会话'),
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
                      return Semantics(
                        label:
                            '会话 ${c.displayTitle}, ${c.protocolBadge}${c.pinned ? ", 已置顶" : ""}${c.muted ? ", 免打扰" : ""}${c.unreadCount > 0 ? ", 未读 ${c.unreadCount} 条" : ""}',
                        child: ListTile(
                          key: Key('conv-tile-${c.conversationId}'),
                          selected: wide && selected,
                          leading: CircleAvatar(
                            child: Icon(switch (c.plane) {
                              'marmot' => Icons.groups_2_outlined,
                              'relaymesh' => Icons.radar,
                              'bitchat' => Icons.bluetooth_audio,
                              _ =>
                                c.kind == 'channel'
                                    ? Icons.tag
                                    : Icons.lock_outline,
                            }),
                          ),
                          title: Row(
                            children: [
                              if (c.pinned) ...[
                                Icon(
                                  Icons.push_pin,
                                  key: Key('conv-pinned-icon-${c.conversationId}'),
                                  size: 15,
                                  color: Theme.of(ctx).colorScheme.primary,
                                ),
                                const SizedBox(width: 4),
                              ],
                              Expanded(
                                child: Text(
                                  c.archived
                                      ? '[已归档] ${c.displayTitle}'
                                      : c.displayTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              if (c.muted) ...[
                                const SizedBox(width: 4),
                                Icon(
                                  Icons.notifications_off_outlined,
                                  key: Key('conv-muted-icon-${c.conversationId}'),
                                  size: 15,
                                  color: Theme.of(ctx).colorScheme.outline,
                                ),
                              ],
                            ],
                          ),
                          subtitle: Text(
                            c.protocolBadge,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: c.unreadCount > 0
                              ? Badge.count(
                                  key: Key('conv-unread-badge-${c.conversationId}'),
                                  count: c.unreadCount,
                                )
                              : null,
                          onTap: () => ctrl.selectConversation(c.conversationId),
                        ),
                      );
                    },
                  ),
          ),
      ],
    );
  }

  Widget _buildEmptyConversationState(BuildContext context) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Icons.enhanced_encryption_outlined,
          size: 64,
          color: Theme.of(context).colorScheme.outline,
        ),
        const SizedBox(height: 12),
        const Text('选择左侧会话或新建 NIP-17 / Marmot MLS / RelayMesh 会话'),
      ],
    ),
  );

  Widget _buildConversationPane(
    BuildContext context,
    ConversationSummary conv, {
    required bool showBack,
  }) {
    final ctrl = widget.store.controller;
    final theme = Theme.of(context);
    final messages = ctrl.timelineFor(conv.conversationId);
    final myId = ctrl.activeAccount?.primaryExternalId ?? '';
    final activeCall = ctrl.activeCall;

    final ttlOptions = const <(int?, String)>[
      (null, '阅后即焚：关'),
      (30000, '30秒后销毁'),
      (300000, '5分钟后销毁'),
      (3600000, '1小时后销毁'),
      (86400000, '24小时后销毁'),
    ];

    return Column(
      children: [
        Material(
          elevation: 1,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Row(
              children: [
                if (showBack)
                  IconButton(
                    key: const Key('conv-back-btn'),
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.arrow_back),
                    onPressed: () => ctrl.selectConversation(null),
                  ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        conv.archived
                            ? '[已归档] ${conv.displayTitle}'
                            : conv.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium,
                      ),
                      Text(
                        '${conv.protocolBadge} · ${conv.externalId}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall,
                      ),
                    ],
                  ),
                ),
                if (conv.isMarmotGroup)
                  IconButton(
                    key: const Key('mls-inspector-btn'),
                    visualDensity: VisualDensity.compact,
                    tooltip: 'Marmot OpenMLS 群成员与前向棘轮',
                    icon: const Icon(Icons.manage_accounts_outlined),
                    onPressed: () => _openMlsInspector(conv),
                  ),
                if (conv.supportsCalls) ...[
                  IconButton(
                    key: const Key('start-audio-call-btn'),
                    visualDensity: VisualDensity.compact,
                    tooltip: '发起端到端加密语音通话',
                    icon: const Icon(Icons.call_outlined),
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
                      tooltip: '发起端到端加密视频通话',
                      icon: const Icon(Icons.videocam_outlined),
                      onPressed: ctrl.busy
                          ? null
                          : () => ctrl.startCall(
                              conversationId: conv.conversationId,
                              video: true,
                            ),
                    ),
                ],
                PopupMenuButton<String>(
                  key: const Key('conv-more-menu-btn'),
                  tooltip: '会话管理操作',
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
                        await ctrl.archiveConversation(
                          conv.conversationId,
                          archived: !conv.archived,
                        );
                      case 'delete':
                        await ctrl.deleteConversation(conv.conversationId);
                    }
                  },
                  itemBuilder: (_) => [
                    if (conv.supportsCalls && showBack)
                      const PopupMenuItem(
                        value: 'video_call',
                        child: Text('发起端到端加密视频通话'),
                      ),
                    if (conv.supportsCalls)
                      const PopupMenuItem(
                        value: 'join_call',
                        child: Text('使用邀请令牌加入通话'),
                      ),
                    PopupMenuItem(
                      key: const Key('conv-pin-item'),
                      value: 'pin',
                      child: Text(conv.pinned ? '取消置顶会话' : '置顶此会话'),
                    ),
                    PopupMenuItem(
                      key: const Key('conv-mute-item'),
                      value: 'mute',
                      child: Text(conv.muted ? '关闭免打扰' : '开启免打扰'),
                    ),
                    const PopupMenuItem(
                      key: Key('conv-flush-outbox-item'),
                      value: 'flush_outbox',
                      child: Text('立即重发离线队列'),
                    ),
                    PopupMenuItem(
                      key: const Key('conv-archive-item'),
                      value: 'archive',
                      child: Text(conv.archived ? '取消归档会话' : '归档此会话'),
                    ),
                    PopupMenuItem(
                      key: const Key('conv-delete-item'),
                      value: 'delete',
                      child: const Text('删除本地会话'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (activeCall != null) _buildActiveCallBar(context, activeCall),
        Expanded(
          child: messages.isEmpty
              ? const Center(child: Text('连接已就绪，发送第一条消息吧'))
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
                      padding: const EdgeInsets.all(12),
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
                              padding: const EdgeInsets.only(bottom: 8),
                              child: OutlinedButton.icon(
                                key: const Key('load-older-messages-btn'),
                                onPressed: ctrl.busy
                                    ? null
                                    : () => ctrl.loadOlderMessages(
                                        conv.conversationId,
                                      ),
                                icon: const Icon(Icons.history, size: 16),
                                label: const Text('加载更早历史消息'),
                              ),
                            ),
                          );
                        }
                        final msg = messages[hasOlder ? idx - 1 : idx];
                        final outgoing = msg.senderExternalId == myId;
                        return _buildMessageBubble(
                          context,
                          msg,
                          outgoing,
                          myId: myId,
                          byRef: byRef,
                        );
                      },
                    );
                  },
                ),
        ),
        if (ctrl.replyingTo != null || ctrl.editingMessage != null)
          Container(
            color: theme.colorScheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Icon(
                  ctrl.editingMessage != null ? Icons.edit : Icons.reply,
                  size: 16,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    ctrl.editingMessage != null
                        ? '正在编辑：${ctrl.editingMessage!.displayText}'
                        : '回复：${ctrl.replyingTo!.displayText}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: '取消回复或编辑',
                  icon: const Icon(Icons.close, size: 18),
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
        Padding(
          padding: const EdgeInsets.all(10),
          child: Builder(
            builder: (context) {
              final utf8Len = utf8.encode(_composerCtrl.text).length;
              final overBitchatLimit = conv.isBitchatPublic && utf8Len > 138;
              return Row(
                children: [
                  if (conv.supportsAttachments) ...[
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: '发送 AES-256-GCM 加密文件',
                      icon: const Icon(Icons.attach_file, size: 20),
                      onPressed: ctrl.busy ? null : _openSendAttachmentDialog,
                    ),
                    IconButton(
                      key: const Key('record-voice-note-btn'),
                      visualDensity: VisualDensity.compact,
                      tooltip: '录制并发送端到端加密语音消息',
                      icon: const Icon(Icons.mic_none_outlined, size: 20),
                      onPressed: ctrl.busy ? null : _recordAndSendVoiceNote,
                    ),
                  ],
                  PopupMenuButton<int?>(
                    tooltip: '阅后即焚定时销毁',
                    padding: EdgeInsets.zero,
                    icon: Icon(
                      ctrl.disappearingTtlMs != null
                          ? Icons.timer
                          : Icons.timer_off_outlined,
                      size: 20,
                    ),
                    onSelected: ctrl.setDisappearingTtlMs,
                    itemBuilder: (_) => [
                      for (final (ttl, label) in ttlOptions)
                        PopupMenuItem<int?>(value: ttl, child: Text(label)),
                    ],
                  ),
                  Expanded(
                    child: TextField(
                      key: const Key('composer-input'),
                      controller: _composerCtrl,
                      minLines: 1,
                      maxLines: 4,
                      onSubmitted: (_) => _sendText(),
                      decoration: InputDecoration(
                        hintText: conv.plane == 'bitchat'
                            ? 'BitChat 消息 (≤138B)…'
                            : '输入消息…',
                        suffixText: conv.isBitchatPublic
                            ? '$utf8Len / 138 B'
                            : null,
                        suffixStyle: TextStyle(
                          color: overBitchatLimit
                              ? theme.colorScheme.error
                              : theme.colorScheme.outline,
                        ),
                        border: const OutlineInputBorder(),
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
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: overBitchatLimit
                              ? theme.colorScheme.error
                              : theme.colorScheme.outline,
                        ),
                      ),
                    ),
                  const SizedBox(width: 6),
                  Semantics(
                    button: true,
                    label: '发送消息',
                    child: FilledButton(
                      key: const Key('composer-send-btn'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(44, 40),
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      onPressed:
                          ctrl.busy || overBitchatLimit ? null : _sendText,
                      child: const Icon(Icons.send, size: 18),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildActiveCallBar(BuildContext context, CallSessionView call) {
    final ctrl = widget.store.controller;
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.all(8),
      color: theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.lock_person_outlined, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'E2EE 通话中 (${call.state}) · 密钥轮次 Epoch #${call.keyEpoch} · 指纹 ${_clipRunes(call.keyFingerprint, 12)}',
                    style: theme.textTheme.labelLarge,
                  ),
                ),
                if (ctrl.selectedConversationId != null &&
                    call.conversationId.isNotEmpty &&
                    call.conversationId != ctrl.selectedConversationId)
                  TextButton.icon(
                    key: const Key('jump-to-active-call-conv-btn'),
                    onPressed: () =>
                        ctrl.selectConversation(call.conversationId),
                    icon: const Icon(Icons.open_in_new, size: 16),
                    label: const Text('跳转通话会话'),
                  ),
                if (call.invitationCapability != null)
                  TextButton.icon(
                    onPressed: () => widget.store.mediaBridge
                        .copySensitiveToClipboard(
                          'call_id=${call.callId}\ncapability=${call.invitationCapability}',
                        ),
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('复制邀请凭据'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilterChip(
                  selected: call.muted,
                  label: Text(call.muted ? '已静音' : '麦克风开启'),
                  avatar: Icon(
                    call.muted ? Icons.mic_off : Icons.mic,
                    size: 16,
                  ),
                  onSelected: (_) => ctrl.toggleCallMute(call),
                ),
                FilterChip(
                  selected: call.cameraEnabled,
                  label: Text(call.cameraEnabled ? '摄像头开启' : '摄像头关闭'),
                  avatar: Icon(
                    call.cameraEnabled ? Icons.videocam : Icons.videocam_off,
                    size: 16,
                  ),
                  onSelected: (_) => ctrl.toggleCallCamera(call),
                ),
                ActionChip(
                  avatar: const Icon(Icons.autorenew, size: 16),
                  label: const Text('棘轮轮换媒体密钥'),
                  onPressed: () => ctrl.rotateCallMediaKeys(call.callId),
                ),
                ActionChip(
                  key: const Key('call-manage-members-chip'),
                  avatar: const Icon(Icons.group_add_outlined, size: 16),
                  label: Text('成员轮换 (${call.participants.length})'),
                  onPressed: () => _openCallMembersDialog(call),
                ),
                if (ctrl.selectedConversation?.plane == 'relaymesh')
                  ActionChip(
                    key: const Key('send-mesh-call-frame-btn'),
                    avatar: const Icon(Icons.graphic_eq, size: 16),
                    label: const Text('发送 Mesh 加密音频帧'),
                    onPressed: () async {
                      final captured = await widget.store.mediaBridge
                          .captureVoiceNotePcm(durationMs: 120);
                      await ctrl.sendMeshCallAudioFrame(
                        call.callId,
                        captured.pcmBase64,
                      );
                    },
                  ),
                ActionChip(
                  avatar: Icon(
                    Icons.call_end,
                    size: 16,
                    color: theme.colorScheme.error,
                  ),
                  label: const Text('挂断结束'),
                  onPressed: () => ctrl.endCall(call.callId),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMessageBubble(
    BuildContext context,
    MessageItem msg,
    bool outgoing, {
    required String myId,
    required Map<String, MessageItem> byRef,
  }) {
    final ctrl = widget.store.controller;
    final theme = Theme.of(context);
    final quoted = msg.replyToId != null ? byRef[msg.replyToId!] : null;
    final needsRetry =
        outgoing &&
        (msg.deliveryState == 'queued' ||
            msg.deliveryState == 'uncertain' ||
            msg.deliveryState == 'failed');
    final statusBadge = outgoing
        ? switch (msg.deliveryState) {
            'read' => '✓✓ 已读 · 状态: read (${msg.honestDeliveryLabel})',
            'delivered' || 'carried' =>
              '✓✓ 已送达 · 状态: ${msg.deliveryState} (${msg.honestDeliveryLabel})',
            'accepted' => '✓ 状态: accepted · ${msg.honestDeliveryLabel}',
            _ => '状态: ${msg.deliveryState} · ${msg.honestDeliveryLabel}',
          }
        : '状态: ${msg.deliveryState}';
    return Align(
      alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Card(
          color: outgoing
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.surfaceContainerHigh,
          margin: const EdgeInsets.symmetric(vertical: 4),
          child: Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      outgoing
                          ? '我'
                          : _clipRunes(
                              msg.senderExternalId,
                              12,
                              ellipsis: true,
                            ),
                      style: theme.textTheme.labelSmall,
                    ),
                    if (msg.edited) ...[
                      const SizedBox(width: 6),
                      Text('· 已编辑', style: theme.textTheme.labelSmall),
                    ],
                    if (msg.expiresAtMs != null) ...[
                      const SizedBox(width: 6),
                      const Icon(Icons.timer_outlined, size: 13),
                    ],
                    const SizedBox(width: 6),
                    if (!msg.isRedacted)
                      PopupMenuButton<String>(
                        key: Key('msg-menu-${msg.messageId}'),
                        tooltip: '消息操作菜单',
                        padding: EdgeInsets.zero,
                        iconSize: 16,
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
                            child: Text('回复'),
                          ),
                          const PopupMenuItem(
                            value: 'react_like',
                            child: Text('回应 👍'),
                          ),
                          const PopupMenuItem(
                            value: 'react_fire',
                            child: Text('回应 🔥'),
                          ),
                          PopupMenuItem(
                            key: Key('msg-share-${msg.messageId}'),
                            value: 'share',
                            child: const Text('跨平面受控转发…'),
                          ),
                          if (outgoing) ...const [
                            PopupMenuItem(value: 'edit', child: Text('编辑消息')),
                            PopupMenuItem(
                              value: 'redact',
                              child: Text('撤回并销毁'),
                            ),
                          ],
                        ],
                      ),
                  ],
                ),
                if (msg.replyToId != null)
                  Container(
                    key: Key('reply-quote-${msg.messageId}'),
                    margin: const EdgeInsets.only(bottom: 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(
                          color: theme.colorScheme.primary,
                          width: 3,
                        ),
                      ),
                    ),
                    child: Text(
                      quoted != null
                          ? '引用 ${quoted.senderExternalId == myId ? "我" : _clipRunes(quoted.senderExternalId, 8)}：${quoted.displayText}'
                          : '引用 #${_clipRunes(msg.replyToId!, 10)}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                SelectableText(msg.displayText),
                for (final att in msg.attachments)
                  _buildAttachmentCard(context, att, outgoing),
                if (msg.reactions.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 4,
                    children: [
                      for (final entry in msg.reactions.entries)
                        ActionChip(
                          visualDensity: VisualDensity.compact,
                          label: Text('${entry.key} ${entry.value.length}'),
                          onPressed: () =>
                              ctrl.toggleReaction(msg.messageId, entry.key),
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: 2),
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      statusBadge,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: outgoing && msg.deliveryState == 'read'
                            ? theme.colorScheme.primary
                            : null,
                        fontWeight: outgoing && msg.deliveryState == 'read'
                            ? FontWeight.w600
                            : null,
                      ),
                    ),
                    if (needsRetry)
                      ActionChip(
                        key: Key('retry-outbox-${msg.messageId}'),
                        visualDensity: VisualDensity.compact,
                        avatar: const Icon(Icons.refresh, size: 14),
                        label: const Text('重试发送'),
                        onPressed: ctrl.busy ? null : ctrl.flushPendingOutbox,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAttachmentCard(
    BuildContext context,
    AttachmentSummary att,
    bool outgoing,
  ) {
    final ctrl = widget.store.controller;
    final theme = Theme.of(context);
    final hasLocalFile =
        att.isDownloaded &&
        FileSystemEntity.typeSync(att.localCachePath!, followLinks: false) ==
            FileSystemEntityType.file;
    final bars = att.waveform.isNotEmpty
        ? att.waveform
        : const [24, 52, 81, 64, 38, 90, 72, 45, 60, 33];

    return Card(
      margin: const EdgeInsets.only(top: 8),
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (att.isImage && hasLocalFile)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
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
            if (att.isAudio)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  key: Key('voice-waveform-${att.attachmentId}'),
                  children: [
                    IconButton.filledTonal(
                      key: Key('play-voice-${att.attachmentId}'),
                      icon: const Icon(Icons.play_arrow, size: 18),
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
                        tooltip: '停止语音播放',
                        icon: const Icon(Icons.stop_circle_outlined, size: 18),
                        onPressed: widget.store.mediaBridge.stopAudioPlayback,
                      ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: SizedBox(
                        height: 28,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            for (final amp in bars)
                              Expanded(
                                child: Container(
                                  margin: const EdgeInsets.symmetric(
                                    horizontal: 1,
                                  ),
                                  height: (6 + (amp.clamp(5, 100) * 0.2)),
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.primary,
                                    borderRadius: BorderRadius.circular(2),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      att.formattedDuration.isNotEmpty
                          ? att.formattedDuration
                          : '${att.bytes}B',
                      key: Key('voice-duration-${att.attachmentId}'),
                      style: theme.textTheme.labelSmall,
                    ),
                  ],
                ),
              ),
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                att.isRelayMeshInline
                    ? Icons.bluetooth_connected
                    : Icons.enhanced_encryption,
              ),
              title: Text(
                '${att.fileName} (${att.bytes} B)',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                hasLocalFile
                    ? '已解密缓存：${att.localCachePath}'
                    : 'AES-256-GCM 密文 SHA-256: ${_clipRunes(att.ciphertextSha256, 16)}…',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Wrap(
                spacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!hasLocalFile)
                    OutlinedButton(
                      onPressed: ctrl.busy
                          ? null
                          : () => ctrl.downloadAttachment(att.attachmentId),
                      child: const Text('解密下载'),
                    )
                  else
                    const Icon(Icons.check_circle_outline, size: 18),
                  if (outgoing)
                    IconButton(
                      key: Key('delete-attachment-${att.attachmentId}'),
                      tooltip: '销毁远端密文与本地缓存',
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: ctrl.busy
                          ? null
                          : () => ctrl.deleteRemoteAttachment(att.attachmentId),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
