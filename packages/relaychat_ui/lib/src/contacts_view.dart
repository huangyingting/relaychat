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

  Future<void> _openAddContactDialog() async {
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

    if (ok == true && extId.isNotEmpty) {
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
    final peers = _planeFilter == 'all'
        ? ctrl.peers
        : ctrl.peers
              .where((p) => p.plane == _planeFilter)
              .toList(growable: false);

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'all', label: Text('全部')),
                      ButtonSegment(value: 'nostr', label: Text('Nostr')),
                      ButtonSegment(value: 'relaymesh', label: Text('Mesh')),
                    ],
                    selected: {_planeFilter},
                    onSelectionChanged: (s) =>
                        setState(() => _planeFilter = s.first),
                  ),
                  const Spacer(),
                  FilledButton.icon(
                    key: const Key('open-add-contact-btn'),
                    onPressed: _openAddContactDialog,
                    icon: const Icon(Icons.person_add_outlined),
                    label: const Text('添加联系人'),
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
                              const SizedBox(width: 8),
                              IconButton(
                                tooltip: '发起端到端加密聊天',
                                icon: const Icon(Icons.chat_bubble_outline),
                                onPressed: () async {
                                  final isMesh = p.plane == 'relaymesh';
                                  await ctrl.createConversation(
                                    plane: isMesh ? 'relaymesh' : 'nostr',
                                    cryptoSuite: isMesh ? 'noise' : 'nip17',
                                    kind: 'direct',
                                    title: p.displayName,
                                    invitees: [p.externalId],
                                  );
                                  widget.onJumpToChats();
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
