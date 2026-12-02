import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'qr_code_view.dart';
import 'store.dart';

enum _OnboardingMode {
  createNostr,
  importKey,
  nip46Bunker,
  localMesh,
  pairDevice,
  restoreBackup,
}

/// U01–U03 Onboarding & Encrypted Vault Setup Screen.
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({
    super.key,
    required this.store,
    this.onCancelAddAccount,
  });

  final RelayChatStore store;
  final VoidCallback? onCancelAddAccount;

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  _OnboardingMode _mode = _OnboardingMode.createNostr;

  final _nameCtrl = TextEditingController();
  final _relaysCtrl = TextEditingController(
    text: const String.fromEnvironment(
      'RELAYCHAT_RELAYS',
      defaultValue: 'wss://relay.damus.io, wss://nos.lol',
    ),
  );
  final _serviceUrlCtrl = TextEditingController(
    text: const String.fromEnvironment('RELAYCHAT_SERVICE_URL'),
  );
  final _secretInputCtrl = TextEditingController();
  final _nip49PassCtrl = TextEditingController();
  final _bunkerUriCtrl = TextEditingController();
  final _pairTokenCtrl = TextEditingController();
  final _backupBundleCtrl = TextEditingController();
  final _backupPassCtrl = TextEditingController();

  @override
  void dispose() {
    _clearSensitiveFields();
    _nameCtrl.dispose();
    _relaysCtrl.dispose();
    _serviceUrlCtrl.dispose();
    _secretInputCtrl.dispose();
    _nip49PassCtrl.dispose();
    _bunkerUriCtrl.dispose();
    _pairTokenCtrl.dispose();
    _backupBundleCtrl.dispose();
    _backupPassCtrl.dispose();
    super.dispose();
  }

  List<String> _parseUrls(String raw) => raw
      .split(RegExp(r'[\s,]+'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);

  EndpointConfig _buildEndpoints() {
    final relays = _parseUrls(_relaysCtrl.text);
    final svc = _serviceUrlCtrl.text.trim();
    return EndpointConfig(
      relays: relays,
      dmRelays: relays,
      blossomUrl: svc,
      serviceUrl: svc,
      callUrl: svc,
    );
  }

  Future<void> _bootstrap() async {
    final svc = _serviceUrlCtrl.text.trim();
    if (svc.isEmpty) return;
    final found = await widget.store.controller.discoverBootstrapRelays(svc);
    if (mounted && found.isNotEmpty) {
      _relaysCtrl.text = found.join(', ');
    }
  }

  void _clearSensitiveFields() {
    _secretInputCtrl.clear();
    _nip49PassCtrl.clear();
    _bunkerUriCtrl.clear();
    _pairTokenCtrl.clear();
    _backupBundleCtrl.clear();
    _backupPassCtrl.clear();
  }

  Future<void> _submit() async {
    final ctrl = widget.store.controller;
    final prevAccountId = ctrl.activeAccount?.accountId;
    switch (_mode) {
      case _OnboardingMode.createNostr:
        await ctrl.createNostrAccount(
          displayName: _nameCtrl.text,
          endpoints: _buildEndpoints(),
        );
      case _OnboardingMode.importKey:
        final secret = _secretInputCtrl.text.trim();
        if (secret.isEmpty) return;
        await ctrl.importNostrAccount(
          secretInput: secret,
          password: _nip49PassCtrl.text.isEmpty ? null : _nip49PassCtrl.text,
          displayName: _nameCtrl.text,
          endpoints: _buildEndpoints(),
        );
      case _OnboardingMode.nip46Bunker:
        final bunkerUri = _bunkerUriCtrl.text.trim();
        if (bunkerUri.isEmpty) return;
        await ctrl.connectNip46Bunker(
          bunkerUri: bunkerUri,
          displayName: _nameCtrl.text,
          endpoints: _buildEndpoints(),
        );
      case _OnboardingMode.localMesh:
        await ctrl.createLocalMeshAccount(displayName: _nameCtrl.text);
      case _OnboardingMode.pairDevice:
        final pairToken = _pairTokenCtrl.text.trim();
        if (pairToken.isEmpty) return;
        await ctrl.acceptMlsDevicePairing(pairToken);
      case _OnboardingMode.restoreBackup:
        final bundle = _backupBundleCtrl.text.trim();
        if (bundle.isEmpty || _backupPassCtrl.text.isEmpty) return;
        await ctrl.restoreBackup(
          passphrase: _backupPassCtrl.text,
          encryptedBundle: bundle,
        );
    }
    if (!mounted) return;
    final succeeded =
        ctrl.errorMessage == null &&
        ctrl.activeAccount != null &&
        (prevAccountId == null ||
            ctrl.activeAccount?.accountId != prevAccountId ||
            _mode == _OnboardingMode.pairDevice);
    if (succeeded) {
      _clearSensitiveFields();
      if (widget.onCancelAddAccount != null) {
        widget.onCancelAddAccount!();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.store.controller;
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('RelayChat · 去中心化全栈加密通信'),
        leading: widget.onCancelAddAccount != null
            ? IconButton(
                icon: const Icon(Icons.arrow_back),
                onPressed: widget.onCancelAddAccount,
              )
            : null,
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              Row(
                children: [
                  CircleAvatar(
                    radius: 28,
                    backgroundColor: theme.colorScheme.primaryContainer,
                    child: Icon(
                      Icons.shield_outlined,
                      size: 30,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Nostr 全球中继 + RelayMesh 无网近场双模架构',
                          style: theme.textTheme.titleLarge,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'NIP-17 礼物封装 · Marmot OpenMLS 群组 · Blossom 密文媒体 · Noise XX 蓝牙离线网格',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedButton<_OnboardingMode>(
                  key: const Key('onboarding-mode-selector'),
                  segments: const [
                    ButtonSegment(
                      value: _OnboardingMode.createNostr,
                      label: Text('创建身份'),
                      icon: Icon(Icons.person_add_alt_1),
                    ),
                    ButtonSegment(
                      value: _OnboardingMode.importKey,
                      label: Text('导入密钥'),
                      icon: Icon(Icons.key),
                    ),
                    ButtonSegment(
                      value: _OnboardingMode.nip46Bunker,
                      label: Text('远程签名(NIP-46)'),
                      icon: Icon(Icons.vpn_key_outlined),
                    ),
                    ButtonSegment(
                      value: _OnboardingMode.localMesh,
                      label: Text('纯离线Mesh'),
                      icon: Icon(Icons.radar),
                    ),
                    ButtonSegment(
                      value: _OnboardingMode.pairDevice,
                      label: Text('扫码配对设备'),
                      icon: Icon(Icons.phonelink_setup),
                    ),
                    ButtonSegment(
                      value: _OnboardingMode.restoreBackup,
                      label: Text('恢复备份'),
                      icon: Icon(Icons.restore),
                    ),
                  ],
                  selected: {_mode},
                  onSelectionChanged: (s) {
                    if (s.first != _mode) {
                      _clearSensitiveFields();
                      setState(() => _mode = s.first);
                    }
                  },
                ),
              ),
              const SizedBox(height: 24),
              if (ctrl.errorMessage != null)
                Card(
                  color: theme.colorScheme.errorContainer,
                  margin: const EdgeInsets.only(bottom: 16),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      ctrl.errorMessage!,
                      style: TextStyle(
                        color: theme.colorScheme.onErrorContainer,
                      ),
                    ),
                  ),
                ),
              if (_mode != _OnboardingMode.restoreBackup &&
                  _mode != _OnboardingMode.pairDevice) ...[
                TextField(
                  key: const Key('onboarding-display-name'),
                  controller: _nameCtrl,
                  decoration: const InputDecoration(
                    labelText: '显示昵称（可选，本地加密保存）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
              ],
              if (_mode == _OnboardingMode.nip46Bunker) ...[
                TextField(
                  key: const Key('onboarding-bunker-uri'),
                  controller: _bunkerUriCtrl,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText:
                        'NIP-46 远程签名器 URI (bunker://<pubkey>?relay=wss://...)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
              ],
              if (_mode == _OnboardingMode.pairDevice) ...[
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('onboarding-pair-token'),
                        controller: _pairTokenCtrl,
                        enableSuggestions: false,
                        autocorrect: false,
                        minLines: 2,
                        maxLines: 4,
                        decoration: const InputDecoration(
                          labelText: '主设备生成的 MLS 多设备配对二维码载荷',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final scanned = await showQrScannerOrPasteDialog(
                          context: context,
                          store: widget.store,
                          title: '扫描主设备配对二维码',
                        );
                        if (scanned != null) _pairTokenCtrl.text = scanned;
                      },
                      icon: const Icon(Icons.qr_code_scanner),
                      label: const Text('扫码'),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
              ],
              if (_mode == _OnboardingMode.importKey) ...[
                TextField(
                  key: const Key('onboarding-secret-input'),
                  controller: _secretInputCtrl,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText:
                        'Nostr 私钥（nsec1... / 64位Hex / NIP-49 ncryptsec1...）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('onboarding-nip49-password'),
                  controller: _nip49PassCtrl,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: 'NIP-49 解密口令（仅导入 ncryptsec1 时必填）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
              ],
              if (_mode == _OnboardingMode.createNostr ||
                  _mode == _OnboardingMode.importKey ||
                  _mode == _OnboardingMode.nip46Bunker) ...[
                TextField(
                  key: const Key('onboarding-relays'),
                  controller: _relaysCtrl,
                  minLines: 1,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Nostr 中继列表（逗号或空格分隔，留空可先离线创建）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('onboarding-service-url'),
                        controller: _serviceUrlCtrl,
                        decoration: const InputDecoration(
                          labelText:
                              '辅助/Blossom/通话服务 URL（可选，如 http://127.0.0.1:8080）',
                          border: OutlineInputBorder(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: ctrl.busy ? null : _bootstrap,
                      icon: const Icon(Icons.cloud_download_outlined),
                      label: const Text('发现中继'),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
              ],
              if (_mode == _OnboardingMode.localMesh)
                const Card(
                  margin: EdgeInsets.only(bottom: 16),
                  child: Padding(
                    padding: EdgeInsets.all(16),
                    child: Text(
                      '纯离线模式不会生成或广播任何在线 Nostr 信息，仅在本地加密保险箱内生成 '
                      'Curve25519 (Noise XX) 与 Ed25519 近场网格身份，无网即可完成附近加密通信与二维码核验。',
                    ),
                  ),
                ),
              if (_mode == _OnboardingMode.restoreBackup) ...[
                TextField(
                  key: const Key('onboarding-backup-bundle'),
                  controller: _backupBundleCtrl,
                  enableSuggestions: false,
                  autocorrect: false,
                  minLines: 3,
                  maxLines: 5,
                  decoration: const InputDecoration(
                    labelText: '粘贴便携加密备份密文包',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('onboarding-backup-passphrase'),
                  controller: _backupPassCtrl,
                  obscureText: true,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '备份口令（Argon2id 密钥派生）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
              ],
              FilledButton.icon(
                key: const Key('onboarding-submit-button'),
                onPressed: ctrl.busy ? null : _submit,
                icon: ctrl.busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.lock_open),
                label: Text(switch (_mode) {
                  _OnboardingMode.createNostr => '生成本地加密身份并进入 RelayChat',
                  _OnboardingMode.importKey => '导入私钥并解锁加密保险箱',
                  _OnboardingMode.nip46Bunker => '连接 NIP-46 远程签名器',
                  _OnboardingMode.localMesh => '创建纯离线 Mesh 身份',
                  _OnboardingMode.pairDevice => '配对并注册 MLS 设备叶子',
                  _OnboardingMode.restoreBackup => '解密恢复账户',
                }),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
