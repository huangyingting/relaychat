import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'qr_code_view.dart';
import 'security_dialogs.dart';
import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

/// WeChat-style `通讯录` (Contacts) directory hiding raw cryptographic jargon.
class ContactsView extends StatefulWidget {
  const ContactsView({
    super.key,
    required this.store,
    required this.onJumpToChats,
  });

  final RelayChatStore store;
  final VoidCallback onJumpToChats;

  @override
  State<ContactsView> createState() => _ContactsViewState();
}

class _ContactsViewState extends State<ContactsView> {
  String _planeFilter = 'all';
  String? _tagFilter;
  bool _showLookupBar = false;
  String? _selectedPeerId;
  String? _letterFilter;
  String? _lastAccountId;
  final _nip05Ctrl = TextEditingController();
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _nip05Ctrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _openEditAliasAndTagsDialog(PeerSummary peer) async {
    final ctrl = widget.store.controller;
    final saved = await showDialog<(String, List<String>)?>(
      context: context,
      builder: (ctx) =>
          DialogResourceScope<(TextEditingController, TextEditingController)>(
            create: () => (
              TextEditingController(
                text: ctrl.contactAliasFor(peer.externalId) ?? '',
              ),
              TextEditingController(
                text: ctrl.contactTagsFor(peer.externalId).join(', '),
              ),
            ),
            dispose: (r) {
              r.$1.dispose();
              r.$2.dispose();
            },
            builder: (ctx, ctrls) {
              final (aliasCtrl, tagsCtrl) = ctrls;
              return WeChatDialog(
                key: const Key('contact-alias-tags-dialog'),
                title: '私密备注与标签',
                icon: Icons.label_outline_rounded,
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    TextField(
                      key: const Key('contact-alias-edit-input'),
                      controller: aliasCtrl,
                      decoration: InputDecoration(
                        labelText: widget.store.strings.t(
                          '本地备注名（仅保存在本机加密库，不上传中继）',
                          'Private Alias (stored locally only, never uploaded)',
                        ),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const Key('contact-tags-edit-input'),
                      controller: tagsCtrl,
                      decoration: InputDecoration(
                        labelText: widget.store.strings.t(
                          '标签（逗号分隔，如：户外队, 核心）',
                          'Tags (comma-separated, e.g. Trail, Team)',
                        ),
                        isDense: true,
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
                    key: const Key('contact-alias-tags-save-btn'),
                    onPressed: () {
                      final tags = tagsCtrl.text
                          .split(RegExp(r'[,，]+'))
                          .map((e) => e.trim())
                          .where((e) => e.isNotEmpty)
                          .toList(growable: false);
                      Navigator.pop(ctx, (aliasCtrl.text, tags));
                    },
                    child: Text(widget.store.strings.t('保存', 'Save')),
                  ),
                ],
              );
            },
          ),
    );
    if (saved != null && mounted) {
      await ctrl.setContactAliasAndTags(
        peer.externalId,
        alias: saved.$1,
        tags: saved.$2,
      );
    }
  }

  Future<void> _openAddContactDialog() async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    if (targetAccountId == null) return;
    var plane = (ctrl.activeAccount?.isNostr ?? false) ? 'nostr' : 'relaymesh';
    var showModeChoice = false;

    final submitted = await showDialog<(String, String, String)?>(
      context: context,
      builder: (ctx) =>
          DialogResourceScope<(TextEditingController, TextEditingController)>(
            create: () => (TextEditingController(), TextEditingController()),
            dispose: (r) {
              r.$1.dispose();
              r.$2.dispose();
            },
            builder: (ctx, ctrls) {
              final (idCtrl, nameCtrl) = ctrls;
              return StatefulBuilder(
                builder: (ctx, setModalState) => WeChatDialog(
                  title: '添加朋友',
                  subtitle: '输入微联号或扫码添加通讯录好友',
                  icon: Icons.person_add_alt_1_rounded,
                  iconColor: WeChatColors.brandGreen,
                  maxWidth: 420,
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      TextField(
                        key: const Key('contact-external-id'),
                        controller: idCtrl,
                        decoration: InputDecoration(
                          labelText: plane == 'nostr' ? '对方微联号' : '附近好友识别码',
                          hintText: widget.store.strings.t(
                            '粘贴好友发来的微联号或扫码填入',
                            'Paste friend ID or scan QR',
                          ),
                          suffixIcon: IconButton(
                            tooltip: widget.store.strings.t(
                              '扫一扫名片',
                              'Scan Contact QR',
                            ),
                            icon: const Icon(Icons.qr_code_scanner, size: 20),
                            onPressed: () async {
                              final raw = await showQrScannerOrPasteDialog(
                                context: ctx,
                                store: widget.store,
                                title: '扫描好友二维码名片',
                              );
                              if (ctx.mounted &&
                                  raw != null &&
                                  raw.isNotEmpty) {
                                idCtrl.text = raw;
                              }
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const Key('contact-alias'),
                        controller: nameCtrl,
                        decoration: InputDecoration(
                          labelText: widget.store.strings.t(
                            '设置备注名（选填）',
                            'Contact Remark (optional)',
                          ),
                          hintText: widget.store.strings.t(
                            '例如：张伟 / 同事小李',
                            'e.g. Alex / Sam',
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            foregroundColor: WeChatColors.linkBlue,
                          ),
                          onPressed: () => setModalState(
                            () => showModeChoice = !showModeChoice,
                          ),
                          child: Text(showModeChoice ? '收起连接方式' : '切换为无网面对面添加'),
                        ),
                      ),
                      if (showModeChoice) ...[
                        const SizedBox(height: 4),
                        WeChatSelectField<String>(
                          label: '连接方式',
                          value: plane,
                          options: const [
                            WeChatSelectOption(
                              value: 'nostr',
                              label: '普通互联网好友',
                              subtitle: '通过互联网随时收发端到端加密消息',
                              icon: Icons.public_rounded,
                              iconColor: WeChatColors.brandGreen,
                            ),
                            WeChatSelectOption(
                              value: 'relaymesh',
                              label: '附近无网面对面好友',
                              subtitle: '无网络环境下蓝牙 / 局域网直连',
                              icon: Icons.wifi_tethering_rounded,
                              iconColor: WeChatColors.orangeAccent,
                            ),
                          ],
                          onChanged: (v) => setModalState(() => plane = v),
                        ),
                      ],
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(widget.store.strings.t('取消', 'Cancel')),
                    ),
                    FilledButton(
                      key: const Key('contact-save-btn'),
                      onPressed: () => Navigator.pop(ctx, (
                        idCtrl.text.trim(),
                        nameCtrl.text.trim(),
                        plane,
                      )),
                      child: Text(
                        widget.store.strings.t('添加到通讯录', 'Add to Contacts'),
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
    );

    if (submitted != null &&
        submitted.$1.isNotEmpty &&
        mounted &&
        ctrl.activeAccount?.accountId == targetAccountId &&
        !ctrl.isAccountLocked) {
      await ctrl.addOrUpdateContact(
        plane: submitted.$3,
        externalId: submitted.$1,
        name: submitted.$2.isEmpty ? null : submitted.$2,
      );
    }
  }

  Future<void> _startChatWithPeer(PeerSummary p) async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    final isMesh = p.plane == 'relaymesh';
    final conv = await ctrl.createConversation(
      plane: isMesh ? 'relaymesh' : 'nostr',
      cryptoSuite: isMesh ? 'noise' : 'nip17',
      kind: 'direct',
      title: p.displayName,
      invitees: [p.externalId],
    );
    if (mounted &&
        conv != null &&
        ctrl.activeAccount?.accountId == targetAccountId) {
      widget.onJumpToChats();
    }
  }

  Future<void> _startAudioCallWithPeer(PeerSummary p) async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    final isMesh = p.plane == 'relaymesh';
    final conv = await ctrl.createConversation(
      plane: isMesh ? 'relaymesh' : 'nostr',
      cryptoSuite: isMesh ? 'noise' : 'nip17',
      kind: 'direct',
      title: p.displayName,
      invitees: [p.externalId],
    );
    if (mounted &&
        conv != null &&
        ctrl.activeAccount?.accountId == targetAccountId) {
      await ctrl.startCall(conversationId: conv.conversationId, video: false);
      if (mounted) widget.onJumpToChats();
    }
  }

  Widget _buildPeerBusinessCard(BuildContext context, PeerSummary? peer) {
    final s = widget.store.strings;
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    if (peer == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.badge_outlined,
              size: 64,
              color: pal.textHint.withValues(alpha: 0.45),
            ),
            const SizedBox(height: 12),
            Text(
              s.t('选择左侧联系人查看名片', 'Select a contact to view profile'),
              style: TextStyle(fontSize: 14, color: pal.textHint),
            ),
          ],
        ),
      );
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 24, 28, 32),
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500),
          child: Container(
            key: Key('contact-profile-card-${peer.peerId}'),
            decoration: BoxDecoration(
              color: pal.surface,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: pal.cardBorder, width: 0.7),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  padding: const EdgeInsets.fromLTRB(26, 26, 26, 22),
                  color: pal.surface,
                  child: Row(
                    children: [
                      WeChatAvatar(
                        label: peer.displayName,
                        seed: peer.externalId,
                        size: 64,
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    peer.displayName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 20,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.3,
                                      color: pal.textPrimary,
                                    ),
                                  ),
                                ),
                                if (peer.trust == 'verified') ...[
                                  const SizedBox(width: 6),
                                  const Icon(
                                    Icons.verified_rounded,
                                    size: 18,
                                    color: WeChatColors.brandGreen,
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: pal.surfaceSubtle,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                '微联号：${WeChatFormatters.shortId(peer.externalId)}',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: pal.textSecondary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(26, 4, 26, 26),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: pal.surfaceSubtle,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                SizedBox(
                                  width: 72,
                                  child: Text(
                                    '来源',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      color: pal.textSecondary,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    peer.plane == 'relaymesh'
                                        ? '附近面对面添加'
                                        : '微联号添加',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w500,
                                      color: pal.textPrimary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 9),
                              child: Divider(
                                height: 0.6,
                                thickness: 0.6,
                                color: pal.divider,
                              ),
                            ),
                            Row(
                              children: [
                                SizedBox(
                                  width: 72,
                                  child: Text(
                                    '安全状态',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      color: pal.textSecondary,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: Text(
                                    peer.trust == 'verified'
                                        ? '已当面核实本人'
                                        : peer.trust == 'blocked'
                                        ? '已加入黑名单'
                                        : '隐私加密保护中',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w500,
                                      color: peer.trust == 'verified'
                                          ? WeChatColors.brandGreen
                                          : peer.trust == 'blocked'
                                          ? WeChatColors.unreadRed
                                          : pal.textPrimary,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      Builder(
                        builder: (ctx) {
                          final peerKey =
                              (peer.fingerprint != null &&
                                  peer.fingerprint!.isNotEmpty)
                              ? peer.fingerprint!
                              : peer.externalId;
                          final sn = ctrl.cachedSafetyNumberFor(
                            peerKey,
                            plane: peer.plane,
                          );
                          if (sn == null) {
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              unawaited(
                                ctrl.loadSafetyNumberForPeer(
                                  peerKey,
                                  plane: peer.plane,
                                ),
                              );
                            });
                          }
                          return Container(
                            key: const Key('contact-safety-number-card'),
                            width: double.infinity,
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: pal.surfaceSubtle,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: pal.divider,
                                width: 0.7,
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.verified_user_outlined,
                                      size: 14,
                                      color: WeChatColors.brandGreen,
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      s.t(
                                        '语音核验安全码 (60位)',
                                        'Safety Number (Voice Verification)',
                                      ),
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: pal.textSecondary,
                                      ),
                                    ),
                                    const Spacer(),
                                    if (sn != null)
                                      InkWell(
                                        onTap: () {
                                          Clipboard.setData(
                                            ClipboardData(text: sn),
                                          );
                                        },
                                        child: Icon(
                                          Icons.copy_rounded,
                                          size: 14,
                                          color: pal.textSecondary,
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 6),
                                SelectableText(
                                  sn ?? '…',
                                  style: WeChatTypography.mono(
                                    fontSize: 12,
                                    height: 1.5,
                                    color: pal.textPrimary,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                      const SizedBox(height: 16),
                      if (peer.trust == 'blocked')
                        OutlinedButton(
                          onPressed: () =>
                              ctrl.updatePeerTrust(peer.peerId, 'unknown'),
                          child: Text(
                            widget.store.strings.t('移出黑名单', 'Unblock'),
                          ),
                        )
                      else
                        Row(
                          children: [
                            Expanded(
                              child: FilledButton.icon(
                                key: const Key('contact-card-send-msg-btn'),
                                style: FilledButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 13,
                                  ),
                                ),
                                onPressed: () => _startChatWithPeer(peer),
                                icon: const Icon(
                                  Icons.chat_bubble_outline_rounded,
                                  size: 18,
                                ),
                                label: Text(
                                  widget.store.strings.t('发消息', 'Message'),
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: OutlinedButton.icon(
                                key: const Key('contact-card-audio-call-btn'),
                                style: OutlinedButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 13,
                                  ),
                                ),
                                onPressed: () => _startAudioCallWithPeer(peer),
                                icon: const Icon(Icons.call_outlined, size: 18),
                                label: Text(
                                  widget.store.strings.t('语音通话', 'Voice Call'),
                                ),
                              ),
                            ),
                          ],
                        ),
                      const SizedBox(height: 10),
                      Builder(
                        builder: (context) {
                          final alias = ctrl.contactAliasFor(peer.externalId);
                          final tags = ctrl.contactTagsFor(peer.externalId);
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (alias != null || tags.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      if (alias != null)
                                        Chip(
                                          visualDensity: VisualDensity.compact,
                                          label: Text(
                                            '备注：$alias',
                                            style: const TextStyle(
                                              fontSize: 12,
                                            ),
                                          ),
                                        ),
                                      for (final tag in tags)
                                        Chip(
                                          visualDensity: VisualDensity.compact,
                                          label: Text(
                                            '#$tag',
                                            style: const TextStyle(
                                              fontSize: 11.5,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              Align(
                                alignment: Alignment.centerLeft,
                                child: TextButton.icon(
                                  key: const Key('contact-edit-alias-btn'),
                                  onPressed: () => unawaited(
                                    _openEditAliasAndTagsDialog(peer),
                                  ),
                                  icon: const Icon(
                                    Icons.label_outline_rounded,
                                    size: 16,
                                  ),
                                  label: Text(
                                    widget.store.strings.t(
                                      '编辑本地备注与标签',
                                      'Edit Local Alias & Tags',
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.store.meshPeersListenable,
      widget.store.conversationsListenable,
      widget.store.statusListenable,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final activeAcctId = ctrl.activeAccount?.accountId;
    if (activeAcctId != _lastAccountId) {
      _lastAccountId = activeAcctId;
      _planeFilter = 'all';
      _tagFilter = null;
      _showLookupBar = false;
      _selectedPeerId = null;
      _letterFilter = null;
      _nip05Ctrl.clear();
      _searchCtrl.clear();
    }
    final allTags = ctrl.allContactTags;
    if (_tagFilter != null && !allTags.contains(_tagFilter)) {
      _tagFilter = null;
    }
    final basePeers = switch (_planeFilter) {
      'all' => ctrl.peers,
      'blocked' => ctrl.blockedPeers,
      _ =>
        ctrl.peers
            .where((p) => p.plane == _planeFilter)
            .toList(growable: false),
    };
    final tagFilteredPeers = _tagFilter == null
        ? basePeers
        : basePeers
              .where(
                (p) => ctrl.contactTagsFor(p.externalId).contains(_tagFilter),
              )
              .toList(growable: false);

    final query = _searchCtrl.text.trim().toLowerCase();
    final filteredBase = query.isEmpty
        ? tagFilteredPeers
        : tagFilteredPeers
              .where((p) {
                final alias = ctrl.contactAliasFor(p.externalId) ?? '';
                final tags = ctrl.contactTagsFor(p.externalId).join(' ');
                return p.displayName.toLowerCase().contains(query) ||
                    p.externalId.toLowerCase().contains(query) ||
                    alias.toLowerCase().contains(query) ||
                    tags.toLowerCase().contains(query);
              })
              .toList(growable: false);

    final sortedPeers = [...filteredBase]
      ..sort((a, b) {
        final la = WeChatFormatters.contactIndexLetter(a.displayName);
        final lb = WeChatFormatters.contactIndexLetter(b.displayName);
        if (la != lb) {
          if (la == '#') return 1;
          if (lb == '#') return -1;
          return la.compareTo(lb);
        }
        return a.displayName.compareTo(b.displayName);
      });

    final availableLetters = <String>{
      for (final p in sortedPeers)
        WeChatFormatters.contactIndexLetter(p.displayName),
    };
    if (_letterFilter != null && !availableLetters.contains(_letterFilter)) {
      _letterFilter = null;
    }

    final peers = _letterFilter == null
        ? sortedPeers
        : sortedPeers
              .where(
                (p) =>
                    WeChatFormatters.contactIndexLetter(p.displayName) ==
                    _letterFilter,
              )
              .toList(growable: false);

    final groupedSections = <(String, List<PeerSummary>)>[];
    for (final p in peers) {
      final letter = _planeFilter == 'blocked'
          ? '黑名单'
          : WeChatFormatters.contactIndexLetter(p.displayName);
      if (groupedSections.isEmpty || groupedSections.last.$1 != letter) {
        groupedSections.add((letter, <PeerSummary>[p]));
      } else {
        groupedSections.last.$2.add(p);
      }
    }

    final selectedPeer = _selectedPeerId == null
        ? null
        : [
            ...ctrl.peers,
            ...ctrl.blockedPeers,
          ].where((p) => p.peerId == _selectedPeerId).firstOrNull;

    final isNostr = ctrl.activeAccount?.isNostr ?? false;
    final nip05Res = ctrl.lastNip05Verification;
    const azLetters = <String>[
      'A',
      'B',
      'C',
      'D',
      'E',
      'F',
      'G',
      'H',
      'I',
      'J',
      'K',
      'L',
      'M',
      'N',
      'O',
      'P',
      'Q',
      'R',
      'S',
      'T',
      'U',
      'V',
      'W',
      'X',
      'Y',
      'Z',
      '#',
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final pal = WeChatColors.of(context);
        final wide =
            constraints.maxWidth >= WeChatLayout.desktopSplitBreakpoint;
        final showAzGutter =
            _planeFilter != 'blocked' && sortedPeers.isNotEmpty;
        final directoryPane = Stack(
          children: [
            ListView(
              addAutomaticKeepAlives: false,
              scrollCacheExtent: const ScrollCacheExtent.pixels(240),
              padding: EdgeInsets.only(
                top: 6,
                bottom: 20,
                right: showAzGutter ? 20 : 0,
              ),
              children: [
                if (ctrl.quarantinedPeers.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: pal.bannerWarnBg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: pal.bannerWarnBorder),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(
                              Icons.gpp_maybe_rounded,
                              color: WeChatColors.unreadRed,
                              size: 20,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                s.t(
                                  '安全警报：以下好友加密密钥发生突变（可能存在中间人冒充攻击或设备重装），请线下核对指纹后再决定',
                                  'Security Alert: Contact identity keys changed (possible MITM or reinstall). Verify fingerprints out-of-band.',
                                ),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                  color: WeChatColors.unreadRed,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        for (final qp in ctrl.quarantinedPeers)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: Row(
                              children: [
                                WeChatAvatar(label: qp.displayName, size: 36),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        qp.displayName,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      Text(
                                        WeChatFormatters.shortId(
                                          qp.fingerprint ?? qp.externalId,
                                        ),
                                        style: WeChatTypography.mono(
                                          fontSize: 11,
                                          color: pal.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                FilledButton(
                                  style: FilledButton.styleFrom(
                                    backgroundColor: WeChatColors.unreadRed,
                                    foregroundColor: Colors.white,
                                  ),
                                  onPressed: () => ctrl.resolveQuarantinedPeer(
                                    peerId: qp.peerId,
                                    reverifyAndTrust: false,
                                  ),
                                  child: Text(
                                    widget.store.strings.t('拉黑', 'Block'),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                OutlinedButton(
                                  onPressed: () async {
                                    final ok =
                                        await showQuarantineReverifyDialog(
                                          context: context,
                                          store: widget.store,
                                          peer: qp,
                                        );
                                    if (ok && mounted) {
                                      await ctrl.resolveQuarantinedPeer(
                                        peerId: qp.peerId,
                                        reverifyAndTrust: true,
                                      );
                                    }
                                  },
                                  child: Text(
                                    widget.store.strings.t(
                                      '核对指纹',
                                      'Verify Key',
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                WeChatCellGroup(
                  children: [
                    WeChatCell(
                      key: const Key('open-saved-messages-cell'),
                      icon: Icons.bookmark_rounded,
                      iconColor: WeChatColors.brandGreen,
                      title: s.t('文件传输助手', 'Saved Messages'),
                      subtitle: s.t(
                        '加密笔记、链接与跨设备文件互传',
                        'Encrypted notes & cross-device files',
                      ),
                      onTap: ctrl.busy
                          ? null
                          : () async {
                              final conv = await ctrl.openSavedMessages(
                                title: s.t('文件传输助手', 'Saved Messages'),
                              );
                              if (mounted && conv != null) {
                                widget.onJumpToChats();
                              }
                            },
                    ),
                    WeChatCell(
                      key: const Key('open-add-contact-btn'),
                      icon: Icons.person_add_alt_1_rounded,
                      iconColor: WeChatColors.orangeAccent,
                      title: s.t('新的朋友', 'Add Friend'),
                      subtitle: s.t(
                        '输入微联号或面对面扫码加好友',
                        'Add by ID or face-to-face QR scan',
                      ),
                      onTap: _openAddContactDialog,
                    ),
                    WeChatCell(
                      key: const Key('toggle-account-lookup-cell'),
                      icon: Icons.verified_outlined,
                      iconColor: WeChatColors.brandGreen,
                      title: s.t('查找认证账号', 'Verify Handle (NIP-05)'),
                      subtitle: s.t(
                        '支持输入 name@domain.com 查找好友',
                        'Look up name@domain.com',
                      ),
                      onTap: () =>
                          setState(() => _showLookupBar = !_showLookupBar),
                    ),
                    if (isNostr)
                      WeChatCell(
                        icon: Icons.cloud_sync_rounded,
                        iconColor: WeChatColors.blueAccent,
                        title: s.t('云端通讯录', 'Cloud Sync'),
                        showChevron: false,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            OutlinedButton(
                              key: const Key('nip02-sync-btn'),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 0,
                                ),
                                minimumSize: const Size(48, 30),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: ctrl.busy
                                  ? null
                                  : ctrl.syncNip02Contacts,
                              child: Text(s.t('恢复', 'Pull')),
                            ),
                            const SizedBox(width: 6),
                            OutlinedButton(
                              key: const Key('nip02-publish-btn'),
                              style: OutlinedButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 0,
                                ),
                                minimumSize: const Size(48, 30),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: ctrl.busy
                                  ? null
                                  : ctrl.publishNip02Contacts,
                              child: Text(s.t('备份', 'Push')),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
                if (_showLookupBar || (nip05Res != null && nip05Res.verified))
                  WeChatPanel(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const Key('nip05-input'),
                                controller: _nip05Ctrl,
                                decoration: InputDecoration(
                                  labelText: widget.store.strings.t(
                                    '输入认证账号（如 alice@relaychat.io）',
                                    'Enter Handle (e.g. alice@relaychat.io)',
                                  ),
                                  prefixIcon: Icon(Icons.alternate_email),
                                  isDense: true,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              key: const Key('nip05-verify-btn'),
                              onPressed: ctrl.busy
                                  ? null
                                  : () => ctrl.verifyNip05Identifier(
                                      _nip05Ctrl.text,
                                    ),
                              child: Text(
                                widget.store.strings.t('查找', 'Lookup'),
                              ),
                            ),
                          ],
                        ),
                        if (nip05Res != null && nip05Res.verified)
                          Padding(
                            padding: const EdgeInsets.only(top: 10),
                            child: Row(
                              children: [
                                WeChatAvatar(
                                  label: nip05Res.identifier,
                                  seed: nip05Res.pubkeyHex,
                                  size: 40,
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        nip05Res.identifier,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      const Text(
                                        '官方域名认证通过',
                                        style: TextStyle(
                                          fontSize: 12,
                                          color: WeChatColors.brandGreen,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                FilledButton(
                                  key: const Key('nip05-add-verified-btn'),
                                  onPressed: () async {
                                    await ctrl.addOrUpdateContact(
                                      plane: 'nostr',
                                      externalId: nip05Res.pubkeyHex,
                                      name: nip05Res.identifier,
                                    );
                                  },
                                  child: Text(
                                    widget.store.strings.t(
                                      '加为好友',
                                      'Add Contact',
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 2, 24, 6),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        WeChatFilterPill(
                          label: s.t(
                            '全部 (${ctrl.peers.length})',
                            'All (${ctrl.peers.length})',
                          ),
                          selected:
                              _planeFilter == 'all' &&
                              _letterFilter == null &&
                              _tagFilter == null,
                          onTap: () => setState(() {
                            _planeFilter = 'all';
                            _letterFilter = null;
                            _tagFilter = null;
                          }),
                        ),
                        const SizedBox(width: 6),
                        WeChatFilterPill(
                          label: s.t('附近认识', 'Nearby'),
                          selected:
                              _planeFilter == 'relaymesh' && _tagFilter == null,
                          onTap: () => setState(() {
                            _planeFilter = 'relaymesh';
                            _letterFilter = null;
                            _tagFilter = null;
                          }),
                        ),
                        const SizedBox(width: 6),
                        WeChatFilterPill(
                          key: const Key('contacts-blocked-filter-chip'),
                          label: s.t(
                            '黑名单 (${ctrl.blockedPeers.length})',
                            'Blocked (${ctrl.blockedPeers.length})',
                          ),
                          selected:
                              _planeFilter == 'blocked' && _tagFilter == null,
                          onTap: () => setState(() {
                            _planeFilter = 'blocked';
                            _letterFilter = null;
                            _tagFilter = null;
                          }),
                        ),
                        for (final tag in allTags) ...[
                          const SizedBox(width: 6),
                          WeChatFilterPill(
                            key: Key('contacts-tag-filter-$tag'),
                            label: '#$tag',
                            selected: _tagFilter == tag,
                            onTap: () => setState(() {
                              _tagFilter = _tagFilter == tag ? null : tag;
                              _letterFilter = null;
                            }),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                if (peers.isEmpty)
                  WeChatPanel(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 38,
                    ),
                    child: Column(
                      children: [
                        const Icon(
                          Icons.people_outline_rounded,
                          size: 44,
                          color: WeChatColors.textHint,
                        ),
                        const SizedBox(height: 10),
                        Text(
                          _planeFilter == 'blocked'
                              ? '黑名单为空'
                              : '还没有添加好友，点击上方「新的朋友」开始聊天吧',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: WeChatColors.textSecondary,
                            fontSize: 14,
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  for (final (sectionTitle, sectionPeers) in groupedSections)
                    WeChatCellGroup(
                      header: sectionTitle,
                      children: [
                        for (final p in sectionPeers)
                          Material(
                            color: (wide && _selectedPeerId == p.peerId)
                                ? pal.listSelectedBg
                                : pal.surface,
                            child: InkWell(
                              key: Key('contact-row-${p.peerId}'),
                              onTap: p.trust == 'blocked'
                                  ? (wide
                                        ? () => setState(
                                            () => _selectedPeerId = p.peerId,
                                          )
                                        : null)
                                  : () {
                                      if (wide) {
                                        setState(
                                          () => _selectedPeerId = p.peerId,
                                        );
                                      } else {
                                        _startChatWithPeer(p);
                                      }
                                    },
                              child: Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  10,
                                  24,
                                  10,
                                ),
                                child: Row(
                                  children: [
                                    WeChatAvatar(
                                      label: p.displayName,
                                      seed: p.externalId,
                                      size: 40,
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Flexible(
                                                child: Text(
                                                  ctrl.displayNameForPeer(
                                                    p.externalId,
                                                    fallback: p.displayName,
                                                  ),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 15.5,
                                                    fontWeight: FontWeight.w500,
                                                    color: pal.textPrimary,
                                                  ),
                                                ),
                                              ),
                                              if (ctrl.contactAliasFor(
                                                    p.externalId,
                                                  ) !=
                                                  null) ...[
                                                const SizedBox(width: 5),
                                                Flexible(
                                                  child: Text(
                                                    '(${p.displayName})',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 12,
                                                      color: pal.textHint,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                              if (p.trust == 'verified') ...[
                                                const SizedBox(width: 5),
                                                const Icon(
                                                  Icons.verified_rounded,
                                                  size: 15,
                                                  color:
                                                      WeChatColors.brandGreen,
                                                ),
                                              ],
                                            ],
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            p.trust == 'blocked'
                                                ? '已加入黑名单'
                                                : ctrl
                                                      .contactTagsFor(
                                                        p.externalId,
                                                      )
                                                      .isNotEmpty
                                                ? ctrl
                                                      .contactTagsFor(
                                                        p.externalId,
                                                      )
                                                      .map((t) => '#$t')
                                                      .join('  ')
                                                : p.plane == 'relaymesh'
                                                ? '附近面对面好友'
                                                : '微联号：${WeChatFormatters.shortId(p.externalId)}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 12,
                                              color: pal.textSecondary,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (p.trust == 'blocked')
                                      OutlinedButton(
                                        key: Key('unblock-peer-${p.peerId}'),
                                        onPressed: () => ctrl.updatePeerTrust(
                                          p.peerId,
                                          'unknown',
                                        ),
                                        child: Text(
                                          widget.store.strings.t(
                                            '移出黑名单',
                                            'Unblock',
                                          ),
                                        ),
                                      )
                                    else ...[
                                      if (!wide)
                                        IconButton(
                                          tooltip: widget.store.strings.t(
                                            '发消息',
                                            'Message',
                                          ),
                                          visualDensity: VisualDensity.compact,
                                          icon: const Icon(
                                            Icons.chat_bubble_outline_rounded,
                                            color: WeChatColors.linkBlue,
                                            size: 19,
                                          ),
                                          onPressed: () =>
                                              _startChatWithPeer(p),
                                        ),
                                      WeChatPopupMenu<String>(
                                        key: Key('peer-more-menu-${p.peerId}'),
                                        tooltip: widget.store.strings.t(
                                          '好友设置',
                                          'Contact Info',
                                        ),
                                        icon: const Icon(
                                          Icons.more_horiz,
                                          color: WeChatColors.textSecondary,
                                          size: 19,
                                        ),
                                        onSelected: (v) {
                                          if (v == 'edit_alias_tags') {
                                            unawaited(
                                              _openEditAliasAndTagsDialog(p),
                                            );
                                          } else {
                                            ctrl.updatePeerTrust(p.peerId, v);
                                          }
                                        },
                                        itemsBuilder: (_) => [
                                          WeChatMenuAction(
                                            key: Key(
                                              'peer-edit-alias-item-${p.peerId}',
                                            ),
                                            value: 'edit_alias_tags',
                                            label: '编辑私密备注与标签',
                                            icon: Icons.label_outline_rounded,
                                          ),
                                          WeChatMenuAction(
                                            value: 'verified',
                                            label: '标记为已当面核实',
                                            icon: Icons.verified_outlined,
                                            selected: p.trust == 'verified',
                                          ),
                                          WeChatMenuAction(
                                            value: 'unverified',
                                            label: '取消当面核实标记',
                                            icon:
                                                Icons.remove_moderator_outlined,
                                            selected: p.trust == 'unverified',
                                          ),
                                          const WeChatMenuAction(
                                            value: 'blocked',
                                            label: '加入黑名单',
                                            icon: Icons.block_rounded,
                                            isDestructive: true,
                                            dividerBefore: true,
                                          ),
                                        ],
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
              ],
            ),
            if (_planeFilter != 'blocked' && sortedPeers.isNotEmpty)
              Positioned(
                right: 3,
                top: 90,
                bottom: 24,
                child: Center(
                  child: Container(
                    key: const Key('contacts-az-index-bar'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 2,
                      vertical: 4,
                    ),
                    child: SingleChildScrollView(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final ch in azLetters)
                            GestureDetector(
                              onTap: availableLetters.contains(ch)
                                  ? () => setState(() {
                                      _letterFilter = _letterFilter == ch
                                          ? null
                                          : ch;
                                    })
                                  : null,
                              child: Container(
                                width: 16,
                                height: 15,
                                alignment: Alignment.center,
                                decoration: _letterFilter == ch
                                    ? const BoxDecoration(
                                        color: WeChatColors.brandGreen,
                                        shape: BoxShape.circle,
                                      )
                                    : null,
                                child: Text(
                                  ch,
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: availableLetters.contains(ch)
                                        ? FontWeight.w600
                                        : FontWeight.w400,
                                    color: _letterFilter == ch
                                        ? Colors.white
                                        : availableLetters.contains(ch)
                                        ? WeChatColors.textSecondary
                                        : WeChatColors.textHint,
                                  ),
                                ),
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

        final searchHeader = Container(
          height: WeChatLayout.desktopHeaderHeight,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: pal.surface,
            border: Border(bottom: BorderSide(color: pal.divider, width: 0.8)),
          ),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 36,
                  child: TextField(
                    key: const Key('contacts-search-input'),
                    controller: _searchCtrl,
                    onChanged: (_) => setState(() {}),
                    style: TextStyle(fontSize: 13.5, color: pal.textPrimary),
                    decoration: InputDecoration(
                      hintText: s.t('搜索好友或微联号', 'Search contacts or IDs'),
                      hintStyle: TextStyle(fontSize: 13, color: pal.textHint),
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        size: 18,
                        color: pal.textHint,
                      ),
                      suffixIcon: _searchCtrl.text.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(Icons.close, size: 15),
                              onPressed: () {
                                _searchCtrl.clear();
                                setState(() {});
                              },
                            ),
                      filled: true,
                      fillColor: pal.surfaceSubtle,
                      contentPadding: const EdgeInsets.symmetric(vertical: 0),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 36,
                height: 36,
                child: Material(
                  color: pal.surfaceSubtle,
                  borderRadius: BorderRadius.circular(10),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: _openAddContactDialog,
                    child: Tooltip(
                      message: '添加朋友',
                      child: Icon(
                        Icons.person_add_alt_1_rounded,
                        size: 18,
                        color: pal.textPrimary,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );

        if (wide) {
          return ColoredBox(
            color: pal.canvasBg,
            child: Row(
              children: [
                Container(
                  width: WeChatLayout.desktopMasterWidth,
                  decoration: BoxDecoration(
                    color: pal.surface,
                    border: Border(
                      right: BorderSide(color: pal.divider, width: 0.8),
                    ),
                  ),
                  child: Column(
                    children: [
                      searchHeader,
                      Expanded(child: directoryPane),
                    ],
                  ),
                ),
                Expanded(
                  child: Column(
                    children: [
                      Container(
                        height: WeChatLayout.desktopHeaderHeight,
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        decoration: BoxDecoration(
                          color: pal.chromeBg,
                          border: Border(
                            bottom: BorderSide(color: pal.divider, width: 0.6),
                          ),
                        ),
                        child: Row(
                          children: [
                            Text(
                              selectedPeer != null
                                  ? s.t(
                                      '好友资料 · ${selectedPeer.displayName}',
                                      'Contact · ${selectedPeer.displayName}',
                                    )
                                  : s.tabContacts,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                                color: pal.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: _buildPeerBusinessCard(context, selectedPeer),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }

        return ColoredBox(
          color: pal.canvasBg,
          child: Column(
            children: [
              searchHeader,
              Expanded(child: directoryPane),
            ],
          ),
        );
      },
    );
  }
}
