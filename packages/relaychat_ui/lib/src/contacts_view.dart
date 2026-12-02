import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'qr_code_view.dart';
import 'store.dart';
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
  bool _showLookupBar = false;
  final _nip05Ctrl = TextEditingController();

  @override
  void dispose() {
    _nip05Ctrl.dispose();
    super.dispose();
  }

  Future<void> _openAddContactDialog() async {
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    if (targetAccountId == null) return;
    var plane = (ctrl.activeAccount?.isNostr ?? false) ? 'nostr' : 'relaymesh';
    var showModeChoice = false;
    final idCtrl = TextEditingController();
    final nameCtrl = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('添加朋友'),
          content: SizedBox(
            width: 400,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  key: const Key('contact-external-id'),
                  controller: idCtrl,
                  decoration: InputDecoration(
                    labelText: plane == 'nostr' ? '对方微联号' : '附近好友识别码',
                    hintText: '粘贴好友发来的微联号或扫码填入',
                    suffixIcon: IconButton(
                      tooltip: '扫一扫名片',
                      icon: const Icon(Icons.qr_code_scanner, size: 20),
                      onPressed: () async {
                        final raw = await showQrScannerOrPasteDialog(
                          context: ctx,
                          store: widget.store,
                          title: '扫描好友二维码名片',
                        );
                        if (raw != null && raw.isNotEmpty) {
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
                  decoration: const InputDecoration(
                    labelText: '设置备注名（选填）',
                    hintText: '例如：张伟 / 同事小李',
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
                    onPressed: () =>
                        setModalState(() => showModeChoice = !showModeChoice),
                    child: Text(showModeChoice ? '收起连接方式' : '切换为无网面对面添加'),
                  ),
                ),
                if (showModeChoice)
                  DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: plane,
                    decoration: const InputDecoration(labelText: '连接方式'),
                    items: const [
                      DropdownMenuItem(value: 'nostr', child: Text('普通互联网好友')),
                      DropdownMenuItem(
                        value: 'relaymesh',
                        child: Text('附近无网面对面好友'),
                      ),
                    ],
                    onChanged: (v) {
                      if (v != null) setModalState(() => plane = v);
                    },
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
              key: const Key('contact-save-btn'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('添加到通讯录'),
            ),
          ],
        ),
      ),
    );
    final extId = idCtrl.text.trim();
    final alias = nameCtrl.text.trim();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    idCtrl.dispose();
    nameCtrl.dispose();

    if (ok == true &&
        extId.isNotEmpty &&
        mounted &&
        ctrl.activeAccount?.accountId == targetAccountId) {
      await ctrl.addOrUpdateContact(
        plane: plane,
        externalId: extId,
        name: alias.isEmpty ? null : alias,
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

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.store.controller;
    final peers = switch (_planeFilter) {
      'all' => ctrl.peers,
      'blocked' => ctrl.blockedPeers,
      _ =>
        ctrl.peers
            .where((p) => p.plane == _planeFilter)
            .toList(growable: false),
    };

    final isNostr = ctrl.activeAccount?.isNostr ?? false;
    final nip05Res = ctrl.lastNip05Verification;

    return ColoredBox(
      color: WeChatColors.canvasBg,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 820),
          child: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              if (ctrl.quarantinedPeers.isNotEmpty)
                Container(
                  margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF8E6),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFFFFD591)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(
                            Icons.shield_outlined,
                            color: WeChatColors.orangeAccent,
                            size: 20,
                          ),
                          SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '安全提醒：以下好友更换了登录设备，请确认是本人后再恢复聊天',
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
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
                              Expanded(child: Text(qp.displayName)),
                              OutlinedButton(
                                onPressed: () => ctrl.resolveQuarantinedPeer(
                                  peerId: qp.peerId,
                                  reverifyAndTrust: false,
                                ),
                                child: const Text('拉黑'),
                              ),
                              const SizedBox(width: 6),
                              FilledButton(
                                onPressed: () => ctrl.resolveQuarantinedPeer(
                                  peerId: qp.peerId,
                                  reverifyAndTrust: true,
                                ),
                                child: const Text('确认是本人'),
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
                    key: const Key('open-add-contact-btn'),
                    icon: Icons.person_add_alt_1_rounded,
                    iconColor: WeChatColors.orangeAccent,
                    title: '添加朋友',
                    subtitle: '输入好友微联号或面对面扫码添加',
                    onTap: _openAddContactDialog,
                  ),
                  WeChatCell(
                    key: const Key('toggle-account-lookup-cell'),
                    icon: Icons.search_rounded,
                    iconColor: WeChatColors.brandGreen,
                    title: '按账号查找',
                    subtitle: '支持输入 name@domain.com 查找认证好友',
                    onTap: () =>
                        setState(() => _showLookupBar = !_showLookupBar),
                  ),
                  if (isNostr)
                    WeChatCell(
                      icon: Icons.cloud_sync_rounded,
                      iconColor: WeChatColors.blueAccent,
                      title: '云端通讯录同步',
                      showChevron: false,
                      trailing: Wrap(
                        spacing: 6,
                        children: [
                          OutlinedButton(
                            key: const Key('nip02-sync-btn'),
                            onPressed: ctrl.busy ? null : ctrl.syncNip02Contacts,
                            child: const Text('恢复'),
                          ),
                          OutlinedButton(
                            key: const Key('nip02-publish-btn'),
                            onPressed:
                                ctrl.busy ? null : ctrl.publishNip02Contacts,
                            child: const Text('备份'),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              if (_showLookupBar || (nip05Res != null && nip05Res.verified))
                Container(
                  color: WeChatColors.cellBg,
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
                              decoration: const InputDecoration(
                                labelText: '输入认证账号（如 alice@relaychat.io）',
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
                            child: const Text('查找'),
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
                                  crossAxisAlignment: CrossAxisAlignment.start,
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
                                child: const Text('加为好友'),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Wrap(
                  spacing: 8,
                  children: [
                    ChoiceChip(
                      selected: _planeFilter == 'all',
                      label: Text('全部好友 (${ctrl.peers.length})'),
                      onSelected: (_) => setState(() => _planeFilter = 'all'),
                    ),
                    ChoiceChip(
                      selected: _planeFilter == 'relaymesh',
                      label: const Text('附近认识'),
                      onSelected: (_) =>
                          setState(() => _planeFilter = 'relaymesh'),
                    ),
                    ChoiceChip(
                      key: const Key('contacts-blocked-filter-chip'),
                      selected: _planeFilter == 'blocked',
                      label: Text('黑名单 (${ctrl.blockedPeers.length})'),
                      onSelected: (_) =>
                          setState(() => _planeFilter = 'blocked'),
                    ),
                  ],
                ),
              ),
              if (peers.isEmpty)
                Container(
                  color: WeChatColors.cellBg,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 40,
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
                            : '还没有添加好友，点击上方「添加朋友」开始聊天吧',
                        style: const TextStyle(
                          color: WeChatColors.textSecondary,
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ),
                )
              else
                WeChatCellGroup(
                  header: _planeFilter == 'blocked' ? '已拉黑的联系人' : '我的联系人',
                  children: [
                    for (final p in peers)
                      InkWell(
                        onTap: p.trust == 'blocked'
                            ? null
                            : () => _startChatWithPeer(p),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          child: Row(
                            children: [
                              WeChatAvatar(
                                label: p.displayName,
                                seed: p.externalId,
                                size: 42,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            p.displayName,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: const TextStyle(
                                              fontSize: 16,
                                              fontWeight: FontWeight.w500,
                                              color: WeChatColors.textPrimary,
                                            ),
                                          ),
                                        ),
                                        if (p.trust == 'verified') ...[
                                          const SizedBox(width: 6),
                                          const Icon(
                                            Icons.verified_rounded,
                                            size: 16,
                                            color: WeChatColors.brandGreen,
                                          ),
                                        ],
                                      ],
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      p.trust == 'blocked'
                                          ? '已加入黑名单'
                                          : p.plane == 'relaymesh'
                                          ? '附近面对面好友'
                                          : '微联号：${WeChatFormatters.shortId(p.externalId)}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12.5,
                                        color: WeChatColors.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (p.trust == 'blocked')
                                OutlinedButton(
                                  key: Key('unblock-peer-${p.peerId}'),
                                  onPressed: () =>
                                      ctrl.updatePeerTrust(p.peerId, 'unknown'),
                                  child: const Text('移出黑名单'),
                                )
                              else ...[
                                IconButton(
                                  tooltip: '发消息',
                                  icon: const Icon(
                                    Icons.chat_bubble_outline_rounded,
                                    color: WeChatColors.linkBlue,
                                    size: 20,
                                  ),
                                  onPressed: () => _startChatWithPeer(p),
                                ),
                                PopupMenuButton<String>(
                                  key: Key('peer-more-menu-${p.peerId}'),
                                  tooltip: '好友设置',
                                  icon: const Icon(
                                    Icons.more_horiz,
                                    color: WeChatColors.textSecondary,
                                    size: 20,
                                  ),
                                  onSelected: (v) =>
                                      ctrl.updatePeerTrust(p.peerId, v),
                                  itemBuilder: (_) => const [
                                    PopupMenuItem(
                                      value: 'verified',
                                      child: Text('标记为已当面核实'),
                                    ),
                                    PopupMenuItem(
                                      value: 'unverified',
                                      child: Text('取消当面核实标记'),
                                    ),
                                    PopupMenuItem(
                                      value: 'blocked',
                                      child: Text('加入黑名单'),
                                    ),
                                  ],
                                ),
                              ],
                            ],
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
}
