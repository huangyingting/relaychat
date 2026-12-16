import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'qr_code_view.dart';
import 'security_dialogs.dart';
import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

enum _OnboardingMode {
  createNostr,
  importKey,
  nip46Bunker,
  localMesh,
  pairDevice,
  restoreBackup,
}

/// WeChat-inspired 1-step welcome screen with progressive disclosure for
/// existing accounts, QR pairing, backup restore, and custom servers.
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
  bool _showLoginMethods = false;
  bool _showCustomServer = false;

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
  final _pairCodeCtrl = TextEditingController();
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
    _pairCodeCtrl.dispose();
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
    _pairCodeCtrl.clear();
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
        await ctrl.acceptMlsDevicePairing(
          pairToken,
          passphrase: _pairCodeCtrl.text.trim(),
        );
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.store.accountListenable,
      widget.store.statusListenable,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;

    final modeOptions = <(_OnboardingMode, String, IconData)>[
      (
        _OnboardingMode.createNostr,
        s.t('快速注册', 'Quick Sign Up'),
        Icons.person_add_alt_1_outlined,
      ),
      (
        _OnboardingMode.pairDevice,
        s.t('扫码同步登录', 'Pair Device QR'),
        Icons.qr_code_scanner,
      ),
      (
        _OnboardingMode.restoreBackup,
        s.t('从备份恢复', 'Restore Backup'),
        Icons.restore_outlined,
      ),
      (
        _OnboardingMode.importKey,
        s.t('已有账号登录', 'Import Key'),
        Icons.key_outlined,
      ),
      (
        _OnboardingMode.localMesh,
        s.t('无网离线使用', 'Offline Mesh Only'),
        Icons.wifi_tethering,
      ),
      (
        _OnboardingMode.nip46Bunker,
        s.t('远程安全签名', 'Remote Signer'),
        Icons.verified_user_outlined,
      ),
    ];

    final pal = WeChatColors.of(context);
    return Scaffold(
      backgroundColor: pal.canvasBg,
      appBar: widget.onCancelAddAccount != null
          ? AppBar(
              backgroundColor: Colors.transparent,
              title: Text(s.t('添加或切换账号', 'Add or Switch Account')),
              leading: IconButton(
                icon: Icon(WeChatPlatform.backIcon(), size: 20),
                onPressed: widget.onCancelAddAccount,
              ),
            )
          : null,
      body: ColoredBox(
        color: pal.canvasBg,
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 68,
                      height: 68,
                      decoration: BoxDecoration(
                        color: pal.accent,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const Icon(
                        Icons.forum_rounded,
                        color: Colors.white,
                        size: 36,
                      ),
                    ),
                    const SizedBox(height: 18),
                    Text(
                      widget.store.strings.welcomeTitle,
                      style: TextStyle(
                        fontSize: 25,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.35,
                        color: pal.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      widget.store.strings.welcomeSubtitle,
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 14, color: pal.textSecondary),
                    ),
                    const SizedBox(height: 26),
                    Container(
                      decoration: BoxDecoration(
                        color: pal.surface,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: pal.cardBorder, width: 0.7),
                      ),
                      child: Material(
                        color: Colors.transparent,
                        borderRadius: BorderRadius.circular(10),
                        clipBehavior: Clip.antiAlias,
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (_showLoginMethods ||
                                  _mode != _OnboardingMode.createNostr) ...[
                                Wrap(
                                  key: const Key('onboarding-mode-selector'),
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    for (final (m, label, icon) in modeOptions)
                                      WeChatChoicePill(
                                        selected: _mode == m,
                                        icon: icon,
                                        label: label,
                                        onTap: () {
                                          if (m != _mode) {
                                            _clearSensitiveFields();
                                            setState(() => _mode = m);
                                          }
                                        },
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 18),
                              ],
                              if (ctrl.errorMessage != null)
                                Container(
                                  margin: const EdgeInsets.only(bottom: 14),
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: pal.bannerErrorBg,
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    widget.store.strings.friendlyError(
                                      ctrl.errorMessage!,
                                    ),
                                    style: const TextStyle(
                                      color: WeChatColors.unreadRed,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              if (_mode != _OnboardingMode.restoreBackup &&
                                  _mode != _OnboardingMode.pairDevice) ...[
                                ValueListenableBuilder<TextEditingValue>(
                                  valueListenable: _nameCtrl,
                                  builder: (context, val, _) {
                                    final previewName = val.text.trim().isEmpty
                                        ? '微'
                                        : val.text.trim();
                                    return Column(
                                      children: [
                                        Center(
                                          child: Stack(
                                            clipBehavior: Clip.none,
                                            children: [
                                              WeChatAvatar(
                                                label: previewName,
                                                seed: previewName,
                                                size: 64,
                                              ),
                                              Positioned(
                                                right: -4,
                                                bottom: -4,
                                                child: Container(
                                                  padding: const EdgeInsets.all(
                                                    4,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color: pal.surface,
                                                    shape: BoxShape.circle,
                                                    border: Border.all(
                                                      color: pal.cardBorder,
                                                    ),
                                                  ),
                                                  child: const Icon(
                                                    Icons.verified_user_rounded,
                                                    size: 13,
                                                    color:
                                                        WeChatColors.brandGreen,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(height: 18),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            vertical: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            border: Border(
                                              top: BorderSide(
                                                color: pal.divider,
                                                width: 0.6,
                                              ),
                                              bottom: BorderSide(
                                                color: pal.divider,
                                                width: 0.6,
                                              ),
                                            ),
                                          ),
                                          child: Row(
                                            children: [
                                              SizedBox(
                                                width: 68,
                                                child: Text(
                                                  s.t('昵称', 'Name'),
                                                  style: TextStyle(
                                                    fontSize: 16,
                                                    color: pal.textPrimary,
                                                  ),
                                                ),
                                              ),
                                              Expanded(
                                                child: TextField(
                                                  key: const Key(
                                                    'onboarding-display-name',
                                                  ),
                                                  controller: _nameCtrl,
                                                  textInputAction:
                                                      TextInputAction.done,
                                                  onSubmitted: (_) {
                                                    if (!ctrl.busy) _submit();
                                                  },
                                                  style: TextStyle(
                                                    fontSize: 16,
                                                    color: pal.textPrimary,
                                                  ),
                                                  decoration: InputDecoration(
                                                    hintText: s.t(
                                                      '例如：陈明 / Alice',
                                                      'e.g., Alice / Chen',
                                                    ),
                                                    filled: false,
                                                    border: InputBorder.none,
                                                    enabledBorder:
                                                        InputBorder.none,
                                                    focusedBorder:
                                                        InputBorder.none,
                                                    isDense: true,
                                                    contentPadding:
                                                        const EdgeInsets.symmetric(
                                                          vertical: 10,
                                                        ),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    );
                                  },
                                ),
                                const SizedBox(height: 20),
                              ],
                              if (_mode == _OnboardingMode.nip46Bunker) ...[
                                TextField(
                                  key: const Key('onboarding-bunker-uri'),
                                  controller: _bunkerUriCtrl,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  decoration: InputDecoration(
                                    labelText: widget.store.strings.t(
                                      '远程签名连接地址',
                                      'Remote Signer URL',
                                    ),
                                    hintText: 'bunker://...',
                                  ),
                                ),
                                const SizedBox(height: 16),
                              ],
                              if (_mode == _OnboardingMode.pairDevice) ...[
                                const Text(
                                  '打开已登录手机或电脑上的「我 → 登录设备管理」，扫描二维码即可同步账号：',
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: WeChatColors.textSecondary,
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Expanded(
                                      child: TextField(
                                        key: const Key('onboarding-pair-token'),
                                        controller: _pairTokenCtrl,
                                        enableSuggestions: false,
                                        autocorrect: false,
                                        minLines: 2,
                                        maxLines: 3,
                                        decoration: InputDecoration(
                                          labelText: widget.store.strings.t(
                                            '同步登录码',
                                            'Device Pairing Code',
                                          ),
                                          hintText: widget.store.strings.t(
                                            '点击右侧扫码或粘贴登录码',
                                            'Tap scan on the right or paste pairing code',
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OutlinedButton.icon(
                                      onPressed: () async {
                                        final scanned =
                                            await showQrScannerOrPasteDialog(
                                              context: context,
                                              store: widget.store,
                                              title: '扫描登录二维码',
                                            );
                                        if (mounted && scanned != null) {
                                          _pairTokenCtrl.text = scanned;
                                        }
                                      },
                                      icon: const Icon(Icons.qr_code_scanner),
                                      label: Text(
                                        widget.store.strings.t(
                                          '扫一扫',
                                          'Scan QR',
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                TextField(
                                  key: const Key('onboarding-pair-code'),
                                  controller: _pairCodeCtrl,
                                  obscureText: true,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  decoration: InputDecoration(
                                    labelText: widget.store.strings.t(
                                      '独立配对口令',
                                      'Out-of-Band Pairing Code',
                                    ),
                                    hintText: widget.store.strings.t(
                                      '输入旧设备屏幕上显示的独立配对口令',
                                      'Enter the pairing code shown on your existing device',
                                    ),
                                  ),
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
                                  decoration: InputDecoration(
                                    labelText: widget.store.strings.t(
                                      '账号密钥',
                                      'Account Key',
                                    ),
                                    hintText: widget.store.strings.t(
                                      '粘贴备份的账号密钥',
                                      'Paste your backed-up account key',
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                TextField(
                                  key: const Key('onboarding-nip49-password'),
                                  controller: _nip49PassCtrl,
                                  obscureText: true,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  decoration: InputDecoration(
                                    labelText: widget.store.strings.t(
                                      '保护密码（若设置了密码请填写）',
                                      'Passphrase (if encrypted)',
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 16),
                              ],
                              if (_mode == _OnboardingMode.localMesh)
                                Container(
                                  margin: const EdgeInsets.only(bottom: 16),
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: pal.surfaceSubtle,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Text(
                                    '无网离线模式无需连接互联网，开启后即可直接与身边同样打开微联的朋友面对面聊天。',
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: pal.textSecondary,
                                    ),
                                  ),
                                ),
                              if (_mode == _OnboardingMode.restoreBackup) ...[
                                TextField(
                                  key: const Key('onboarding-backup-bundle'),
                                  controller: _backupBundleCtrl,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  minLines: 2,
                                  maxLines: 4,
                                  decoration: InputDecoration(
                                    labelText: widget.store.strings.t(
                                      '粘贴账号备份内容',
                                      'Paste Account Backup Bundle',
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                TextField(
                                  key: const Key(
                                    'onboarding-backup-passphrase',
                                  ),
                                  controller: _backupPassCtrl,
                                  obscureText: true,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  decoration: InputDecoration(
                                    labelText: widget.store.strings.t(
                                      '备份时设置的密码',
                                      'Backup Passphrase',
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 16),
                              ],
                              if (_showCustomServer &&
                                  (_mode == _OnboardingMode.createNostr ||
                                      _mode == _OnboardingMode.importKey ||
                                      _mode ==
                                          _OnboardingMode.nip46Bunker)) ...[
                                TextField(
                                  key: const Key('onboarding-relays'),
                                  controller: _relaysCtrl,
                                  minLines: 1,
                                  maxLines: 2,
                                  decoration: InputDecoration(
                                    labelText: widget.store.strings.t(
                                      '消息服务器地址（已自动配置默认节点）',
                                      'Relay URLs (auto-configured by default)',
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Row(
                                  children: [
                                    Expanded(
                                      child: TextField(
                                        key: const Key(
                                          'onboarding-service-url',
                                        ),
                                        controller: _serviceUrlCtrl,
                                        decoration: InputDecoration(
                                          labelText: widget.store.strings.t(
                                            '私有文件与通话服务器（选填）',
                                            'Private Media & Call Server (optional)',
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    OutlinedButton(
                                      onPressed: ctrl.busy ? null : _bootstrap,
                                      child: Text(
                                        widget.store.strings.t(
                                          '自动获取',
                                          'Auto-Discover',
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                OutlinedButton.icon(
                                  key: const Key(
                                    'onboarding-scan-provision-btn',
                                  ),
                                  onPressed: ctrl.busy
                                      ? null
                                      : () async {
                                          final raw =
                                              await showQrScannerOrPasteDialog(
                                                context: context,
                                                store: widget.store,
                                                title: widget
                                                    .store
                                                    .strings
                                                    .scanProvisionBtn,
                                                hintText: 'relaychat://provision?relays=wss://…&service=https://…',
                                              );
                                          if (!mounted || raw == null) return;
                                          final bundle =
                                              ProvisioningBundle.tryParse(raw);
                                          if (bundle == null ||
                                              !mounted ||
                                              !context.mounted) {
                                            return;
                                          }
                                          final review =
                                              await showProvisioningReviewDialog(
                                                context: context,
                                                store: widget.store,
                                                bundle: bundle,
                                                requirePinIfConfigured: false,
                                              );
                                          if (!mounted || !review.confirmed) {
                                            return;
                                          }
                                          final resolved = bundle
                                              .toEndpointConfig();
                                          setState(() {
                                            if (resolved.relays.isNotEmpty) {
                                              _relaysCtrl.text = resolved.relays
                                                  .join(', ');
                                            }
                                            if (resolved
                                                .serviceUrl
                                                .isNotEmpty) {
                                              _serviceUrlCtrl.text =
                                                  resolved.serviceUrl;
                                            }
                                          });
                                        },
                                  icon: const Icon(
                                    Icons.qr_code_scanner_rounded,
                                    size: 17,
                                  ),
                                  label: Text(
                                    widget.store.strings.scanProvisionBtn,
                                  ),
                                ),
                                const SizedBox(height: 16),
                              ],
                              SizedBox(
                                height: 46,
                                child: FilledButton(
                                  key: const Key('onboarding-submit-button'),
                                  onPressed: ctrl.busy ? null : _submit,
                                  child: ctrl.busy
                                      ? const SizedBox(
                                          width: 20,
                                          height: 20,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: Colors.white,
                                          ),
                                        )
                                      : Text(switch (_mode) {
                                          _OnboardingMode.createNostr =>
                                            s.startUsing,
                                          _OnboardingMode.importKey => s.t(
                                            '登录账号',
                                            'Sign In',
                                          ),
                                          _OnboardingMode.nip46Bunker => s.t(
                                            '连接并登录',
                                            'Connect & Sign In',
                                          ),
                                          _OnboardingMode.localMesh => s.t(
                                            '进入无网畅聊',
                                            'Start Offline Mesh',
                                          ),
                                          _OnboardingMode.pairDevice => s.t(
                                            '确认同步登录',
                                            'Pair & Sign In',
                                          ),
                                          _OnboardingMode.restoreBackup => s.t(
                                            '恢复并进入',
                                            'Restore & Continue',
                                          ),
                                        }),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      alignment: WrapAlignment.center,
                      spacing: 16,
                      children: [
                        TextButton(
                          key: const Key('onboarding-toggle-login-methods'),
                          style: TextButton.styleFrom(
                            foregroundColor: WeChatColors.linkBlue,
                          ),
                          onPressed: () => setState(
                            () => _showLoginMethods = !_showLoginMethods,
                          ),
                          child: Text(
                            _showLoginMethods
                                ? s.t('收起其他登录方式', 'Hide Sign-In Options')
                                : s.t(
                                    '已有账号 / 扫码登录 / 恢复备份',
                                    'Existing Account / Pair QR / Restore',
                                  ),
                          ),
                        ),
                        if (_mode == _OnboardingMode.createNostr ||
                            _mode == _OnboardingMode.importKey ||
                            _mode == _OnboardingMode.nip46Bunker)
                          TextButton(
                            key: const Key('onboarding-toggle-custom-server'),
                            style: TextButton.styleFrom(
                              foregroundColor: WeChatColors.textSecondary,
                            ),
                            onPressed: () => setState(
                              () => _showCustomServer = !_showCustomServer,
                            ),
                            child: Text(
                              _showCustomServer
                                  ? s.t('隐藏服务器设置', 'Hide Server Settings')
                                  : s.t('自定义服务器', 'Custom Server'),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.verified_user_outlined,
                          size: 13.5,
                          color: WeChatColors.textHint,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          s.t(
                            '全程私密保护 · 聊天记录仅存于本机',
                            'End-to-End Encrypted · Stored Locally Only',
                          ),
                          style: const TextStyle(
                            fontSize: 12,
                            color: WeChatColors.textHint,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
