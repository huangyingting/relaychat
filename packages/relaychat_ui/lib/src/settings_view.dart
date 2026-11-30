import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'store.dart';

/// U13–U15 Multi-Account Vault, Relays/Blossom/Call Service Configuration,
/// NIP-98 + Ed25519 Device Session Registration, and Argon2id Key Backup.
class SettingsView extends StatefulWidget {
  const SettingsView({
    super.key,
    required this.store,
    required this.onAddAnotherAccount,
  });

  final RelayChatStore store;
  final VoidCallback onAddAnotherAccount;

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  late final TextEditingController _relaysCtrl;
  late final TextEditingController _dmRelaysCtrl;
  late final TextEditingController _blossomCtrl;
  late final TextEditingController _serviceCtrl;
  late final TextEditingController _callCtrl;
  final _backupPassCtrl = TextEditingController();
  String? _loadedForAccountId;

  @override
  void initState() {
    super.initState();
    _relaysCtrl = TextEditingController();
    _dmRelaysCtrl = TextEditingController();
    _blossomCtrl = TextEditingController();
    _serviceCtrl = TextEditingController();
    _callCtrl = TextEditingController();
    _syncFieldsFromStore();
  }

  @override
  void dispose() {
    _relaysCtrl.dispose();
    _dmRelaysCtrl.dispose();
    _blossomCtrl.dispose();
    _serviceCtrl.dispose();
    _callCtrl.dispose();
    _backupPassCtrl.dispose();
    super.dispose();
  }

  void _syncFieldsFromStore() {
    final ctrl = widget.store.controller;
    final acctId = ctrl.activeAccount?.accountId;
    if (_loadedForAccountId == acctId) return;
    _loadedForAccountId = acctId;
    final ep = ctrl.endpoints;
    _relaysCtrl.text = ep.relays.join(', ');
    _dmRelaysCtrl.text = ep.dmRelays.join(', ');
    _blossomCtrl.text = ep.blossomUrl;
    _serviceCtrl.text = ep.serviceUrl;
    _callCtrl.text = ep.callUrl;
  }

  List<String> _parseList(String raw) => raw
      .split(RegExp(r'[\s,]+'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);

  Future<void> _saveEndpoints() async {
    await widget.store.controller.updateEndpoints(
      EndpointConfig(
        relays: _parseList(_relaysCtrl.text),
        dmRelays: _parseList(_dmRelaysCtrl.text),
        blossomUrl: _blossomCtrl.text.trim(),
        serviceUrl: _serviceCtrl.text.trim(),
        callUrl: _callCtrl.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _syncFieldsFromStore();
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    final theme = Theme.of(context);
    if (acct == null) return const SizedBox.shrink();

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880),
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '当前加密账户与多身份切换 (U13)',
                          style: theme.textTheme.titleMedium,
                        ),
                        const Spacer(),
                        OutlinedButton.icon(
                          key: const Key('settings-add-account-btn'),
                          onPressed: widget.onAddAnotherAccount,
                          icon: const Icon(Icons.person_add_alt),
                          label: const Text('新增/导入账户'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final item in ctrl.accounts)
                          ChoiceChip(
                            selected: item.accountId == acct.accountId,
                            label: Text('${item.title} (${item.kind})'),
                            onSelected: (_) =>
                                ctrl.switchAccount(item.accountId),
                          ),
                      ],
                    ),
                    const Divider(height: 24),
                    if (acct.npub != null)
                      ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Nostr 公开身份 (npub)'),
                        subtitle: SelectableText(acct.npub!),
                        trailing: IconButton(
                          icon: const Icon(Icons.copy),
                          onPressed: () => Clipboard.setData(
                            ClipboardData(text: acct.npub!),
                          ),
                        ),
                      ),
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: const Text('RelayMesh 节点指纹 (SHA-256)'),
                      subtitle: SelectableText(acct.meshFingerprint),
                      trailing: IconButton(
                        icon: const Icon(Icons.copy),
                        onPressed: () => Clipboard.setData(
                          ClipboardData(text: acct.meshFingerprint),
                        ),
                      ),
                    ),
                    Text(
                      '账户类型: ${acct.kind} · 会话隔离代数 (Session Generation): #${acct.sessionGeneration}',
                      style: theme.textTheme.bodySmall,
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
                      '中继网络、Blossom 加密媒体与通话服务配置 (U14)',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      key: const Key('settings-relays'),
                      controller: _relaysCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Nostr 读写中继 (wss://...)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const Key('settings-dm-relays'),
                      controller: _dmRelaysCtrl,
                      decoration: const InputDecoration(
                        labelText: 'NIP-17 私信收件箱中继 (kind 10050)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const Key('settings-blossom-url'),
                      controller: _blossomCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Blossom 密文对象存储服务 URL (BUD-01/02/06/11)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const Key('settings-service-url'),
                      controller: _serviceCtrl,
                      decoration: const InputDecoration(
                        labelText: '辅助服务 URL (NIP-98 设备推送与引导 API)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const Key('settings-call-url'),
                      controller: _callCtrl,
                      decoration: const InputDecoration(
                        labelText: '音视频通话准入服务 URL (LiveKit SFU JoinGrant API)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          key: const Key('settings-save-endpoints-btn'),
                          onPressed: ctrl.busy ? null : _saveEndpoints,
                          icon: const Icon(Icons.save_outlined),
                          label: const Text('保存并重连端点'),
                        ),
                        OutlinedButton.icon(
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final svc = _serviceCtrl.text.trim();
                                  if (svc.isEmpty) return;
                                  final found = await ctrl
                                      .discoverBootstrapRelays(svc);
                                  if (found.isNotEmpty) {
                                    _relaysCtrl.text = found.join(', ');
                                    _dmRelaysCtrl.text = found.join(', ');
                                  }
                                },
                          icon: const Icon(Icons.explore_outlined),
                          label: const Text('拉取推荐中继'),
                        ),
                        if (acct.isNostr) ...[
                          OutlinedButton.icon(
                            onPressed: ctrl.busy
                                ? null
                                : () => ctrl.registerDeviceSession(),
                            icon: Icon(
                              ctrl.deviceSessionRegistered
                                  ? Icons.check_circle
                                  : Icons.verified_outlined,
                            ),
                            label: Text(
                              ctrl.deviceSessionRegistered
                                  ? '设备会话已激活'
                                  : '注册 NIP-98 设备会话',
                            ),
                          ),
                          OutlinedButton.icon(
                            onPressed: ctrl.busy
                                ? null
                                : ctrl.publishMlsKeyPackage,
                            icon: const Icon(Icons.vpn_key_outlined),
                            label: const Text('发布 OpenMLS KeyPackage'),
                          ),
                        ],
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
                      '加密保险箱备份与会话销毁 (U15)',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('settings-backup-passphrase'),
                            controller: _backupPassCtrl,
                            obscureText: true,
                            decoration: const InputDecoration(
                              labelText:
                                  '设置备份加密口令（Argon2id + XChaCha20-Poly1305）',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonalIcon(
                          key: const Key('settings-export-backup-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () {
                                  final pass = _backupPassCtrl.text;
                                  if (pass.isEmpty) return;
                                  ctrl.exportBackup(pass);
                                },
                          icon: const Icon(Icons.enhanced_encryption),
                          label: const Text('生成加密备份'),
                        ),
                      ],
                    ),
                    if (ctrl.lastBackup != null) ...[
                      const SizedBox(height: 12),
                      Text('便携全账户加密备份包:', style: theme.textTheme.labelMedium),
                      SelectableText(
                        ctrl.lastBackup!.encryptedBundle,
                        maxLines: 3,
                        style: theme.textTheme.bodySmall,
                      ),
                      if (ctrl.lastBackup!.ncryptsec != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          'NIP-49 标准私钥密文 (ncryptsec1):',
                          style: theme.textTheme.labelMedium,
                        ),
                        SelectableText(
                          ctrl.lastBackup!.ncryptsec!,
                          maxLines: 2,
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ],
                    const Divider(height: 24),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          key: const Key('settings-logout-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () => ctrl.logoutCurrentAccount(
                                  eraseLocalData: false,
                                ),
                          icon: const Icon(Icons.logout),
                          label: const Text('锁定并退出当前会话'),
                        ),
                        FilledButton.icon(
                          key: const Key('settings-wipe-btn'),
                          style: FilledButton.styleFrom(
                            backgroundColor: theme.colorScheme.error,
                            foregroundColor: theme.colorScheme.onError,
                          ),
                          onPressed: ctrl.busy
                              ? null
                              : () => ctrl.logoutCurrentAccount(
                                  eraseLocalData: true,
                                ),
                          icon: const Icon(Icons.delete_forever_outlined),
                          label: const Text('彻底擦除本地账户与密文库'),
                        ),
                      ],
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
