import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'qr_code_view.dart';
import 'store.dart';

/// U10–U11 Nearby Offline Mesh Radar, Duty-Cycle Power Selector,
/// Store-and-Forward Courier Monitor, Out-of-Band QR Identity Verification,
/// and BitChat ≤255B Compatibility Launcher.
class NearbyView extends StatefulWidget {
  const NearbyView({
    super.key,
    required this.store,
    required this.onJumpToChats,
  });

  final RelayChatStore store;
  final VoidCallback onJumpToChats;

  @override
  State<NearbyView> createState() => _NearbyViewState();
}

class _NearbyViewState extends State<NearbyView> {
  final _peerUdpCtrl = TextEditingController();
  final _verifyQrInputCtrl = TextEditingController();
  bool _bindNostrInQr = true;
  String? _loadedAccountId;

  @override
  void dispose() {
    _verifyQrInputCtrl.clear();
    _peerUdpCtrl.dispose();
    _verifyQrInputCtrl.dispose();
    super.dispose();
  }

  List<String> _parsePeers() => _peerUdpCtrl.text
      .split(RegExp(r'[\s,]+'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.store.controller;
    final acctId = ctrl.activeAccount?.accountId;
    if (_loadedAccountId != acctId) {
      _loadedAccountId = acctId;
      _verifyQrInputCtrl.clear();
    }
    final mesh = ctrl.mesh;
    final meshPeers = ctrl.peers
        .where((p) => p.plane == 'relaymesh' || p.plane == 'bitchat')
        .toList(growable: false);
    final quarantined = ctrl.quarantinedPeers;
    final theme = Theme.of(context);

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (quarantined.isNotEmpty) ...[
              Card(
                key: const Key('quarantine-alert-card'),
                color: theme.colorScheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.gpp_maybe_outlined,
                            color: theme.colorScheme.onErrorContainer,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '安全隔离告警：检测到 ${quarantined.length} 个近场节点静态密钥发生变更！',
                              style: theme.textTheme.titleSmall?.copyWith(
                                color: theme.colorScheme.onErrorContainer,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      for (final qp in quarantined)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(
                            qp.displayName,
                            style: TextStyle(
                              color: theme.colorScheme.onErrorContainer,
                            ),
                          ),
                          subtitle: Text(
                            '新指纹: ${qp.externalId}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: theme.colorScheme.onErrorContainer,
                            ),
                          ),
                          trailing: Wrap(
                            spacing: 6,
                            children: [
                              OutlinedButton(
                                key: Key('quarantine-block-${qp.peerId}'),
                                onPressed: () => ctrl.resolveQuarantinedPeer(
                                  peerId: qp.peerId,
                                  reverifyAndTrust: false,
                                ),
                                child: const Text('永久屏蔽'),
                              ),
                              FilledButton(
                                key: Key('quarantine-trust-${qp.peerId}'),
                                onPressed: () => ctrl.resolveQuarantinedPeer(
                                  peerId: qp.peerId,
                                  reverifyAndTrust: true,
                                ),
                                child: const Text('已当面核验放行'),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          mesh.enabled ? Icons.radar : Icons.portable_wifi_off,
                          color: mesh.enabled
                              ? theme.colorScheme.primary
                              : theme.colorScheme.outline,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'RelayMesh v1 无网近场加密网格',
                                style: theme.textTheme.titleMedium,
                              ),
                              Text(
                                'GATT MTU 分片重组 · 3跳受控中继 · Noise XX 1:1 加密 · 离线信使转发队列',
                                style: theme.textTheme.bodySmall,
                              ),
                            ],
                          ),
                        ),
                        Chip(
                          label: Text(
                            mesh.enabled ? '运行中: ${mesh.mode}' : '已关闭',
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SegmentedButton<String>(
                        key: const Key('mesh-mode-selector'),
                        segments: const [
                          ButtonSegment(value: 'off', label: Text('关闭')),
                          ButtonSegment(
                            value: 'foreground',
                            label: Text('前台高频'),
                          ),
                          ButtonSegment(value: 'balanced', label: Text('均衡省电')),
                          ButtonSegment(
                            value: 'emergency',
                            label: Text('应急信使'),
                          ),
                        ],
                        selected: {mesh.enabled ? mesh.mode : 'off'},
                        onSelectionChanged: ctrl.busy
                            ? null
                            : (sel) => widget.store.setMeshMode(
                                sel.first,
                                peerUdpAddrs: _parsePeers(),
                              ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('mesh-udp-peers-input'),
                      controller: _peerUdpCtrl,
                      decoration: const InputDecoration(
                        labelText: '桌面 / 局域网直连 UDP 节点（可选，如 127.0.0.1:49200，移动端自动桥接 BLE）',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        Chip(
                          avatar: const Icon(Icons.bluetooth, size: 16),
                          label: Text('蓝牙状态: ${mesh.bluetoothState}'),
                        ),
                        Chip(
                          avatar: const Icon(
                            Icons.people_alt_outlined,
                            size: 16,
                          ),
                          label: Text('附近节点: ${mesh.nearbyPeerCount}'),
                        ),
                        Chip(
                          avatar: const Icon(Icons.forward_to_inbox, size: 16),
                          label: Text('离线信使待投递: ${mesh.courierQueueLen}'),
                        ),
                        if (mesh.localUdpAddr != null)
                          ActionChip(
                            avatar: const Icon(Icons.copy, size: 16),
                            label: Text('本机 Mesh 端口: ${mesh.localUdpAddr}'),
                            onPressed: () => Clipboard.setData(
                              ClipboardData(text: mesh.localUdpAddr!),
                            ),
                          ),
                      ],
                    ),
                    SwitchListTile(
                      key: const Key('mesh-courier-switch'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '启用离线信使存储转发 (Store-and-Forward Courier)',
                      ),
                      subtitle: const Text(
                        '暂存不可达节点的 Noise XX 密文包并在偶遇时自动投递（最多 256 帧 / 8 MiB）',
                      ),
                      value: mesh.courierEnabled,
                      onChanged: ctrl.busy ? null : ctrl.setMeshCourierOptIn,
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          key: const Key('open-nearby-public-channel'),
                          onPressed: () async {
                            final conv = await ctrl.createConversation(
                              plane: 'relaymesh',
                              cryptoSuite: 'public',
                              kind: 'channel',
                              title: 'nearby-general',
                            );
                            if (mounted && conv != null) {
                              widget.onJumpToChats();
                            }
                          },
                          icon: const Icon(Icons.wifi_tethering),
                          label: const Text('打开 #nearby-general 近场广播'),
                        ),
                        OutlinedButton.icon(
                          key: const Key('open-bitchat-compat-channel'),
                          onPressed: () async {
                            final conv = await ctrl.createConversation(
                              plane: 'bitchat',
                              cryptoSuite: 'public',
                              kind: 'channel',
                              title: 'BitChat Public Mesh',
                            );
                            if (mounted && conv != null) {
                              widget.onJumpToChats();
                            }
                          },
                          icon: const Icon(Icons.bluetooth_audio),
                          label: const Text('打开 BitChat v1 二进制兼容频道'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '带外二维码身份核验与 Noise XX 密钥固定 (U11)',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '面对面核验 Ed25519 签名证明，防止蓝牙近场中间人攻击，并可选绑定在线 Nostr 身份。',
                      style: theme.textTheme.bodySmall,
                    ),
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('在二维码证明中附带我的 Nostr 公钥绑定'),
                      value: _bindNostrInQr,
                      onChanged: (v) =>
                          setState(() => _bindNostrInQr = v ?? true),
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          key: const Key('generate-mesh-qr-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () => ctrl.generateMeshIdentityQr(
                                  includeNostrBinding: _bindNostrInQr,
                                ),
                          icon: const Icon(Icons.qr_code_2),
                          label: const Text('生成我的签名二维码载荷'),
                        ),
                        if (ctrl.lastMeshQr != null)
                          OutlinedButton.icon(
                            onPressed: () => widget.store.mediaBridge
                                .copySensitiveToClipboard(ctrl.lastMeshQr!),
                            icon: const Icon(Icons.copy),
                            label: const Text('复制二维码载荷'),
                          ),
                      ],
                    ),
                    if (ctrl.lastMeshQr != null) ...[
                      const SizedBox(height: 12),
                      Center(
                        child: QrCodeView(
                          key: const Key('mesh-identity-qr-matrix'),
                          data: ctrl.lastMeshQr!,
                          size: 210,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: SelectableText(
                          ctrl.lastMeshQr!,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    ],
                    const Divider(height: 24),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('verify-mesh-qr-input'),
                            controller: _verifyQrInputCtrl,
                            decoration: const InputDecoration(
                              labelText: '粘贴或扫描对端签名二维码 JSON',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.outlined(
                          tooltip: '打开摄像头扫描二维码',
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final targetAccountId =
                                      ctrl.activeAccount?.accountId;
                                  final raw = await showQrScannerOrPasteDialog(
                                    context: context,
                                    store: widget.store,
                                    title: '扫描对端近场二维码',
                                  );
                                  if (mounted &&
                                      raw != null &&
                                      raw.isNotEmpty &&
                                      ctrl.activeAccount?.accountId ==
                                          targetAccountId) {
                                    await ctrl.verifyPeerMeshQr(raw);
                                  }
                                },
                          icon: const Icon(Icons.qr_code_scanner),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonal(
                          key: const Key('verify-mesh-qr-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final raw = _verifyQrInputCtrl.text.trim();
                                  if (raw.isEmpty) return;
                                  final peer = await ctrl.verifyPeerMeshQr(raw);
                                  if (mounted && peer != null) {
                                    _verifyQrInputCtrl.clear();
                                  }
                                },
                          child: const Text('校验并固定密钥'),
                        ),
                      ],
                    ),
                    if (ctrl.identityBindings.isNotEmpty) ...[
                      const Divider(height: 24),
                      Text(
                        '已授权跨平面身份绑定 (${ctrl.identityBindings.length})',
                        style: theme.textTheme.titleSmall,
                      ),
                      const SizedBox(height: 6),
                      for (final b in ctrl.identityBindings)
                        ListTile(
                          key: Key('identity-binding-tile-${b.bindingId}'),
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.link, size: 18),
                          title: Text(
                            'Nostr ${b.nostrPubkey.runes.length > 12 ? "${String.fromCharCodes(b.nostrPubkey.runes.take(12))}…" : b.nostrPubkey} ↔ Mesh ${b.meshFingerprint.runes.length > 12 ? "${String.fromCharCodes(b.meshFingerprint.runes.take(12))}…" : b.meshFingerprint}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text('核验方式: ${b.verifiedBy}'),
                          trailing: OutlinedButton(
                            key: Key('revoke-binding-${b.bindingId}'),
                            onPressed: ctrl.busy
                                ? null
                                : () => ctrl.revokeIdentityBinding(b.bindingId),
                            child: const Text('撤销绑定'),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '已发现 / 已核验近场节点 (${meshPeers.length})',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    if (meshPeers.isEmpty)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Text('暂未发现附近 Mesh 节点。开启上方网格或完成二维码核验后将自动显示在此。'),
                      )
                    else
                      for (final peer in meshPeers)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    peer.trust == 'verified'
                                        ? Icons.verified_user
                                        : Icons.person_pin_circle_outlined,
                                    color: peer.trust == 'verified'
                                        ? theme.colorScheme.primary
                                        : null,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          peer.displayName,
                                          style: theme.textTheme.bodyLarge,
                                        ),
                                        Text(
                                          '指纹: ${peer.externalId} · 信任等级: ${peer.trust}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodySmall,
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                children: [
                                  OutlinedButton(
                                    onPressed: () async {
                                      final conv =
                                          await ctrl.createConversation(
                                            plane: 'bitchat',
                                            cryptoSuite: 'bitchat',
                                            kind: 'direct',
                                            title:
                                                '${peer.displayName} (BitChat)',
                                            invitees: [peer.externalId],
                                          );
                                      if (mounted && conv != null) {
                                        widget.onJumpToChats();
                                      }
                                    },
                                    child: const Text('BitChat私聊'),
                                  ),
                                  FilledButton.tonalIcon(
                                    onPressed: () async {
                                      final conv =
                                          await ctrl.createConversation(
                                            plane: 'relaymesh',
                                            cryptoSuite: 'noise',
                                            kind: 'direct',
                                            title: peer.displayName,
                                            invitees: [peer.externalId],
                                          );
                                      if (mounted && conv != null) {
                                        widget.onJumpToChats();
                                      }
                                    },
                                    icon: const Icon(
                                      Icons.lock_outline,
                                      size: 16,
                                    ),
                                    label: const Text('Noise XX 私聊'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
