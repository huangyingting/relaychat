import 'package:material_ui/material_ui.dart';

import 'store.dart';

/// U12 Multi-Plane Contacts & Cryptographic Trust Directory.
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
  final _nip05Ctrl = TextEditingController();

  @override
  void dispose() {
    _nip05Ctrl.dispose();
    super.dispose();
  }

  Future<void> _openAddContactDialog() async {
    final targetAccountId = widget.store.controller.activeAccount?.accountId;
    if (targetAccountId == null) return;
    var plane = (widget.store.controller.activeAccount?.isNostr ?? false)
        ? 'nostr'
        : 'relaymesh';
    final idCtrl = TextEditingController();
    final nameCtrl = TextEditingController();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) => AlertDialog(
          title: const Text('添加多平面联系人'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                DropdownButtonFormField<String>(
                  isExpanded: true,
                  initialValue: plane,
                  decoration: const InputDecoration(
                    labelText: '身份平面',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'nostr', child: Text('Nostr 在线公钥')),
                    DropdownMenuItem(
                      value: 'relaymesh',
                      child: Text('RelayMesh 近场指纹'),
                    ),
                  ],
                  onChanged: (v) {
                    if (v != null) setModalState(() => plane = v);
                  },
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('contact-external-id'),
                  controller: idCtrl,
                  decoration: InputDecoration(
                    labelText: plane == 'nostr'
                        ? 'npub1... 或 64位 Hex 公钥'
                        : '64位 Mesh 节点指纹',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('contact-alias'),
                  controller: nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '本地加密备注名',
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
              key: const Key('contact-save-btn'),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存'),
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
        widget.store.controller.activeAccount?.accountId == targetAccountId) {
      await widget.store.controller.addOrUpdateContact(
        plane: plane,
        externalId: extId,
        name: alias.isEmpty ? null : alias,
      );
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

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SegmentedButton<String>(
                      segments: [
                        const ButtonSegment(value: 'all', label: Text('全部')),
                        const ButtonSegment(
                          value: 'nostr',
                          label: Text('Nostr'),
                        ),
                        const ButtonSegment(
                          value: 'relaymesh',
                          label: Text('Mesh'),
                        ),
                        ButtonSegment(
                          value: 'blocked',
                          label: Text('已屏蔽 (${ctrl.blockedPeers.length})'),
                        ),
                      ],
                      selected: {_planeFilter},
                      onSelectionChanged: (s) =>
                          setState(() => _planeFilter = s.first),
                    ),
                  ),
                  if (isNostr) ...[
                    OutlinedButton.icon(
                      key: const Key('nip02-sync-btn'),
                      onPressed: ctrl.busy ? null : ctrl.syncNip02Contacts,
                      icon: const Icon(Icons.cloud_download_outlined, size: 18),
                      label: const Text('同步 NIP-02'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('nip02-publish-btn'),
                      onPressed: ctrl.busy ? null : ctrl.publishNip02Contacts,
                      icon: const Icon(Icons.cloud_upload_outlined, size: 18),
                      label: const Text('发布 NIP-02'),
                    ),
                  ],
                  FilledButton.icon(
                    key: const Key('open-add-contact-btn'),
                    onPressed: _openAddContactDialog,
                    icon: const Icon(Icons.person_add_outlined),
                    label: const Text('添加联系人'),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const Key('nip05-input'),
                          controller: _nip05Ctrl,
                          decoration: const InputDecoration(
                            labelText: 'NIP-05 域名身份核验 (如 alice@domain.com)',
                            prefixIcon: Icon(Icons.alternate_email),
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonal(
                        key: const Key('nip05-verify-btn'),
                        onPressed: ctrl.busy
                            ? null
                            : () => ctrl.verifyNip05Identifier(_nip05Ctrl.text),
                        child: const Text('核验 NIP-05'),
                      ),
                    ],
                  ),
                  if (nip05Res != null && nip05Res.verified)
                    Card(
                      margin: const EdgeInsets.only(top: 8),
                      child: ListTile(
                        dense: true,
                        leading: const Icon(Icons.verified_outlined),
                        title: Text('已验证: ${nip05Res.identifier}'),
                        subtitle: Text(
                          '公钥: ${nip05Res.pubkeyHex}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: FilledButton.tonal(
                          key: const Key('nip05-add-verified-btn'),
                          onPressed: () async {
                            await ctrl.addOrUpdateContact(
                              plane: 'nostr',
                              externalId: nip05Res.pubkeyHex,
                              name: nip05Res.identifier,
                            );
                          },
                          child: const Text('存为联系人'),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: peers.isEmpty
                  ? const Center(child: Text('暂无联系人，点击右上角“添加联系人”或通过近场二维码核验添加'))
                  : ListView.separated(
                      padding: const EdgeInsets.all(12),
                      itemCount: peers.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (ctx, idx) {
                        final p = peers[idx];
                        return ListTile(
                          leading: CircleAvatar(
                            child: Icon(
                              p.trust == 'verified'
                                  ? Icons.verified_user
                                  : p.trust == 'blocked'
                                  ? Icons.block
                                  : Icons.person_outline,
                            ),
                          ),
                          title: Text(p.displayName),
                          subtitle: Text(
                            '${p.plane} · ${p.externalId}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              DropdownButton<String>(
                                value:
                                    const {
                                      'unknown',
                                      'unverified',
                                      'verified',
                                      'quarantined',
                                      'blocked',
                                    }.contains(p.trust)
                                    ? p.trust
                                    : 'unknown',
                                underline: const SizedBox.shrink(),
                                items: const [
                                  DropdownMenuItem(
                                    value: 'unknown',
                                    child: Text('未知'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'unverified',
                                    child: Text('未核验'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'verified',
                                    child: Text('已核验'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'quarantined',
                                    child: Text('隔离待核验'),
                                  ),
                                  DropdownMenuItem(
                                    value: 'blocked',
                                    child: Text('已屏蔽'),
                                  ),
                                ],
                                onChanged: (t) {
                                  if (t != null) {
                                    ctrl.updatePeerTrust(p.peerId, t);
                                  }
                                },
                              ),
                              const SizedBox(width: 4),
                              if (p.trust == 'blocked')
                                TextButton(
                                  key: Key('unblock-peer-${p.peerId}'),
                                  onPressed: () =>
                                      ctrl.updatePeerTrust(p.peerId, 'unknown'),
                                  child: const Text('解除屏蔽'),
                                )
                              else
                                IconButton(
                                  tooltip: '发起端到端加密聊天',
                                  icon: const Icon(Icons.chat_bubble_outline),
                                  onPressed: () async {
                                    final targetAccountId =
                                        ctrl.activeAccount?.accountId;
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
                                        ctrl.activeAccount?.accountId ==
                                            targetAccountId) {
                                      widget.onJumpToChats();
                                    }
                                  },
                                ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
