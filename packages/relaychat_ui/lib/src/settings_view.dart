import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'qr_code_view.dart';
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
  final _pinCtrl = TextEditingController();
  final _profileDisplayCtrl = TextEditingController();
  final _profileNip05Ctrl = TextEditingController();
  final _profileAboutCtrl = TextEditingController();
  final _pairAcceptCtrl = TextEditingController();
  final _pushTokenCtrl = TextEditingController();
  bool _screenPrivacyEnabled = true;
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
    _backupPassCtrl.clear();
    _pinCtrl.clear();
    _pairAcceptCtrl.clear();
    _pushTokenCtrl.clear();
    _relaysCtrl.dispose();
    _dmRelaysCtrl.dispose();
    _blossomCtrl.dispose();
    _serviceCtrl.dispose();
    _callCtrl.dispose();
    _backupPassCtrl.dispose();
    _pinCtrl.dispose();
    _profileDisplayCtrl.dispose();
    _profileNip05Ctrl.dispose();
    _profileAboutCtrl.dispose();
    _pairAcceptCtrl.dispose();
    _pushTokenCtrl.dispose();
    super.dispose();
  }

  void _syncFieldsFromStore() {
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    final acctId = acct?.accountId;
    if (_loadedForAccountId == acctId) return;
    _loadedForAccountId = acctId;
    final ep = ctrl.endpoints;
    _relaysCtrl.text = ep.relays.join(', ');
    _dmRelaysCtrl.text = ep.dmRelays.join(', ');
    _blossomCtrl.text = ep.blossomUrl;
    _serviceCtrl.text = ep.serviceUrl;
    _callCtrl.text = ep.callUrl;
    _profileDisplayCtrl.text = acct?.displayName ?? '';
    _profileNip05Ctrl.text = acct?.nip05 ?? '';
    _profileAboutCtrl.text = ctrl.currentProfile?.about ?? '';
    _backupPassCtrl.clear();
    _pinCtrl.clear();
    _pairAcceptCtrl.clear();
    _pushTokenCtrl.clear();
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
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        Text(
                          '当前加密账户与多身份切换 (U13)',
                          style: theme.textTheme.titleMedium,
                        ),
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
                          tooltip: '复制 npub 公开身份',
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
                        tooltip: '复制 RelayMesh 节点指纹',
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
                        if (ctrl.pendingOutboxCount > 0)
                          OutlinedButton.icon(
                            key: const Key('settings-flush-outbox-btn'),
                            onPressed: ctrl.busy
                                ? null
                                : ctrl.flushPendingOutbox,
                            icon: const Icon(Icons.sync_outlined),
                            label: Text(
                              '立即重发离线待发队列 (${ctrl.pendingOutboxCount})',
                            ),
                          ),
                        OutlinedButton.icon(
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final svc = _serviceCtrl.text.trim();
                                  if (svc.isEmpty) return;
                                  final targetAccountId = acct.accountId;
                                  final found = await ctrl
                                      .discoverBootstrapRelays(svc);
                                  if (mounted &&
                                      found.isNotEmpty &&
                                      ctrl.activeAccount?.accountId ==
                                          targetAccountId) {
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
                          OutlinedButton.icon(
                            key: const Key('settings-publish-nip65-btn'),
                            onPressed: ctrl.busy
                                ? null
                                : () {
                                    final urls = _parseList(_relaysCtrl.text);
                                    ctrl.publishNip65RelayPolicy([
                                      for (final u in urls)
                                        RelayPolicyEntry(
                                          url: u,
                                          read: true,
                                          write: true,
                                        ),
                                    ]);
                                  },
                            icon: const Icon(Icons.route_outlined),
                            label: const Text('发布 NIP-65 读写中继表'),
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
                      'PIN / 生物识别应用锁 (Argon2id Vault Lock)',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const Key('settings-pin-input'),
                      controller: _pinCtrl,
                      obscureText: true,
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: acct.hasPin
                            ? '输入当前或新 PIN 口令'
                            : '设置应用锁 PIN 口令（推荐 ≥4 位）',
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonal(
                          key: const Key('settings-set-pin-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final v = _pinCtrl.text.trim();
                                  if (v.isEmpty) return;
                                  final targetAccountId = acct.accountId;
                                  _pinCtrl.clear();
                                  await ctrl.setPinCode(v);
                                  if (mounted &&
                                      ctrl.errorMessage == null &&
                                      ctrl.activeAccount?.accountId ==
                                          targetAccountId &&
                                      (ctrl.activeAccount?.hasPin ?? false)) {
                                    unawaited(
                                      widget.store.mediaBridge.saveBiometricPin(
                                        accountId: targetAccountId,
                                        pin: v,
                                      ),
                                    );
                                  }
                                },
                          child: Text(acct.hasPin ? '更新 PIN' : '启用 PIN'),
                        ),
                        if (acct.hasPin) ...[
                          OutlinedButton(
                            key: const Key('settings-clear-pin-btn'),
                            onPressed: ctrl.busy
                                ? null
                                : () async {
                                    final v = _pinCtrl.text.trim();
                                    if (v.isEmpty) return;
                                    final targetAccountId = acct.accountId;
                                    _pinCtrl.clear();
                                    await ctrl.clearPinCode(v);
                                    if (mounted &&
                                        ctrl.errorMessage == null &&
                                        ctrl.activeAccount?.accountId ==
                                            targetAccountId &&
                                        !(ctrl.activeAccount?.hasPin ?? true)) {
                                      unawaited(
                                        widget.store.mediaBridge
                                            .clearBiometricPin(
                                              accountId: targetAccountId,
                                            ),
                                      );
                                    }
                                  },
                            child: const Text('解除 PIN'),
                          ),
                          FilledButton.icon(
                            key: const Key('settings-lock-now-btn'),
                            onPressed: ctrl.busy
                                ? null
                                : ctrl.lockCurrentAccount,
                            icon: const Icon(Icons.lock_outline, size: 16),
                            label: const Text('立即锁定'),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 8),
                    SwitchListTile(
                      key: const Key('settings-screen-privacy-switch'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('防截屏与后台应用切换器模糊保护'),
                      subtitle: const Text(
                        'Android FLAG_SECURE 截屏阻断 · iOS App Switcher 高斯遮罩 · 后台自动锁库',
                      ),
                      value: _screenPrivacyEnabled,
                      onChanged: (val) {
                        setState(() => _screenPrivacyEnabled = val);
                        unawaited(
                          widget.store.mediaBridge.setScreenPrivacy(
                            enabled: val,
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            if (acct.isNostr) ...[
              const SizedBox(height: 16),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'NIP-00 公开个人资料元数据 (kind 0)',
                        style: theme.textTheme.titleMedium,
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const Key('settings-profile-display-name'),
                              controller: _profileDisplayCtrl,
                              decoration: const InputDecoration(
                                labelText: '昵称 (display_name)',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: TextField(
                              key: const Key('settings-profile-nip05'),
                              controller: _profileNip05Ctrl,
                              decoration: const InputDecoration(
                                labelText: 'NIP-05 标识 (user@domain.com)',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        key: const Key('settings-profile-about'),
                        controller: _profileAboutCtrl,
                        decoration: const InputDecoration(
                          labelText: '简介 (about)',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 10),
                      FilledButton.tonalIcon(
                        key: const Key('settings-publish-profile-btn'),
                        onPressed: ctrl.busy
                            ? null
                            : () => ctrl.publishProfileMetadata(
                                ProfileMetadata(
                                  name: _profileDisplayCtrl.text.trim(),
                                  displayName: _profileDisplayCtrl.text.trim(),
                                  nip05: _profileNip05Ctrl.text.trim(),
                                  about: _profileAboutCtrl.text.trim(),
                                ),
                              ),
                        icon: const Icon(Icons.badge_outlined),
                        label: const Text('签名并发布 NIP-00 个人资料'),
                      ),
                    ],
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Marmot 多设备 MLS 配对与辅助推送服务',
                            style: theme.textTheme.titleMedium,
                          ),
                        ),
                        TextButton.icon(
                          onPressed: ctrl.busy
                              ? null
                              : ctrl.refreshPairedDevices,
                          icon: const Icon(Icons.devices_outlined, size: 18),
                          label: const Text('刷新设备列表'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          key: const Key('settings-export-device-pair-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () => ctrl.exportMlsDevicePairing(),
                          icon: const Icon(Icons.qr_code_2),
                          label: const Text('生成新设备扫码配对码'),
                        ),
                        if (acct.isNostr &&
                            _serviceCtrl.text.trim().isNotEmpty) ...[
                          OutlinedButton.icon(
                            key: const Key('settings-sync-prefs-btn'),
                            onPressed: ctrl.busy
                                ? null
                                : () => ctrl.saveSyncedPreferences({
                                    'theme': 'system',
                                    'courier_opt_in': ctrl.mesh.courierEnabled,
                                  }),
                            icon: const Icon(Icons.cloud_sync_outlined),
                            label: const Text('同步加密偏好'),
                          ),
                          OutlinedButton.icon(
                            key: const Key('settings-submit-diag-btn'),
                            onPressed: ctrl.busy
                                ? null
                                : () => ctrl.submitDiagnosticBundle(
                                    summary: 'RelayChat v2 client health ok',
                                    entries: ['mesh=${ctrl.mesh.mode}'],
                                  ),
                            icon: const Icon(
                              Icons.medical_information_outlined,
                            ),
                            label: const Text('上报脱敏诊断'),
                          ),
                        ],
                      ],
                    ),
                    if (ctrl.lastDevicePairingToken != null) ...[
                      const SizedBox(height: 12),
                      Center(
                        child: QrCodeView(
                          key: const Key('device-pairing-qr-matrix'),
                          data: ctrl.lastDevicePairingToken!,
                          size: 200,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Expanded(
                            child: SelectableText(
                              ctrl.lastDevicePairingToken!,
                              maxLines: 2,
                              style: theme.textTheme.bodySmall,
                            ),
                          ),
                          IconButton(
                            key: const Key('copy-device-pair-token-btn'),
                            tooltip: '安全复制配对令牌（45秒后自动清空剪贴板）',
                            icon: const Icon(Icons.copy, size: 18),
                            onPressed: () => widget.store.mediaBridge
                                .copySensitiveToClipboard(
                                  ctrl.lastDevicePairingToken!,
                                ),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('settings-pair-token-input'),
                            controller: _pairAcceptCtrl,
                            enableSuggestions: false,
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: '从另一台设备粘贴/扫码配对令牌',
                              border: OutlineInputBorder(),
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.outlined(
                          key: const Key('scan-device-pair-qr-btn'),
                          tooltip: '扫码导入配对令牌',
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final raw = await showQrScannerOrPasteDialog(
                                    context: context,
                                    store: widget.store,
                                    title: '扫描新设备 MLS 配对二维码',
                                  );
                                  if (raw != null && raw.isNotEmpty) {
                                    await ctrl.acceptMlsDevicePairing(raw);
                                  }
                                },
                          icon: const Icon(Icons.qr_code_scanner),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonal(
                          key: const Key('settings-accept-device-pair-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final v = _pairAcceptCtrl.text.trim();
                                  if (v.isEmpty) return;
                                  _pairAcceptCtrl.clear();
                                  await ctrl.acceptMlsDevicePairing(v);
                                },
                          child: const Text('配对设备'),
                        ),
                      ],
                    ),
                    if (ctrl.localDevices.isNotEmpty ||
                        ctrl.serviceDevices.isNotEmpty) ...[
                      const Divider(height: 20),
                      for (final dev in ctrl.localDevices)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.smartphone_outlined),
                          title: Text('${dev.label} (${dev.platform})'),
                          subtitle: Text('ID: ${dev.deviceId}'),
                          trailing: dev.current
                              ? const Chip(label: Text('本机'))
                              : dev.revoked
                              ? const Chip(label: Text('已吊销'))
                              : IconButton(
                                  key: Key(
                                    'revoke-local-device-${dev.deviceId}',
                                  ),
                                  tooltip: '吊销本地配对设备',
                                  icon: const Icon(Icons.link_off),
                                  onPressed: ctrl.busy
                                      ? null
                                      : () => ctrl.revokeLocalPairedDevice(
                                          dev.deviceId,
                                        ),
                                ),
                        ),
                      for (final dev in ctrl.serviceDevices)
                        ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.cloud_done_outlined),
                          title: Text('${dev.label} (${dev.platform})'),
                          subtitle: Text('ID: ${dev.deviceId}'),
                          trailing: dev.current
                              ? const Chip(label: Text('本机'))
                              : dev.revoked
                              ? const Chip(label: Text('已吊销'))
                              : IconButton(
                                  tooltip: '吊销辅助服务设备会话',
                                  icon: const Icon(Icons.link_off),
                                  onPressed: ctrl.busy
                                      ? null
                                      : () => ctrl.revokeAuxiliaryDevice(
                                          dev.deviceId,
                                        ),
                                ),
                        ),
                    ],
                    if (acct.isNostr &&
                        _serviceCtrl.text.trim().isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const Key('settings-push-token-input'),
                              controller: _pushTokenCtrl,
                              enableSuggestions: false,
                              autocorrect: false,
                              decoration: const InputDecoration(
                                labelText:
                                    '零明文唤醒推送令牌 (FCM / APNs / UnifiedPush)',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            key: const Key('settings-register-push-btn'),
                            onPressed: ctrl.busy
                                ? null
                                : () async {
                                    final tok = _pushTokenCtrl.text.trim();
                                    if (tok.isEmpty) return;
                                    _pushTokenCtrl.clear();
                                    final currentDev = ctrl.serviceDevices
                                            .where((d) => d.current)
                                            .firstOrNull ??
                                        ctrl.localDevices
                                            .where((d) => d.current)
                                            .firstOrNull;
                                    final devPlatform = currentDev?.platform ??
                                        '';
                                    final pushPlatform =
                                        const {'fcm', 'apns'}.contains(
                                          devPlatform,
                                        )
                                        ? devPlatform
                                        : Platform.isIOS
                                        ? 'apns'
                                        : 'fcm';
                                    await ctrl.registerPushToken(
                                      deviceId:
                                          currentDev?.deviceId ??
                                          'primary-device',
                                      platform: pushPlatform,
                                      token: tok,
                                    );
                                  },
                            child: const Text('注册推送'),
                          ),
                        ],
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
                      '加密保险箱备份与会话销毁 (U15)',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      key: const Key('settings-backup-passphrase'),
                      controller: _backupPassCtrl,
                      obscureText: true,
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: '设置备份加密口令（Argon2id + XChaCha20-Poly1305）',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          key: const Key('settings-export-backup-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : () {
                                  final pass = _backupPassCtrl.text;
                                  if (pass.isEmpty) return;
                                  _backupPassCtrl.clear();
                                  ctrl.exportBackup(pass);
                                },
                          icon: const Icon(Icons.enhanced_encryption),
                          label: const Text('生成加密备份'),
                        ),
                        OutlinedButton.icon(
                          key: const Key('settings-sweep-expired-btn'),
                          onPressed: ctrl.busy
                              ? null
                              : ctrl.sweepExpiredMessages,
                          icon: const Icon(Icons.auto_delete_outlined),
                          label: const Text('清理已到期阅后即焚消息'),
                        ),
                      ],
                    ),
                    if (ctrl.lastBackup != null) ...[
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '便携全账户加密备份包:',
                              style: theme.textTheme.labelMedium,
                            ),
                          ),
                          IconButton(
                            key: const Key('copy-backup-bundle-btn'),
                            tooltip: '安全复制备份包（45秒后自动清空剪贴板）',
                            icon: const Icon(Icons.copy, size: 18),
                            onPressed: () => widget.store.mediaBridge
                                .copySensitiveToClipboard(
                                  ctrl.lastBackup!.encryptedBundle,
                                ),
                          ),
                        ],
                      ),
                      SelectableText(
                        ctrl.lastBackup!.encryptedBundle,
                        maxLines: 3,
                        style: theme.textTheme.bodySmall,
                      ),
                      if (ctrl.lastBackup!.ncryptsec != null) ...[
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'NIP-49 标准私钥密文 (ncryptsec1):',
                                style: theme.textTheme.labelMedium,
                              ),
                            ),
                            IconButton(
                              key: const Key('copy-ncryptsec-btn'),
                              tooltip: '安全复制 ncryptsec1（45秒后自动清空剪贴板）',
                              icon: const Icon(Icons.copy, size: 18),
                              onPressed: () => widget.store.mediaBridge
                                  .copySensitiveToClipboard(
                                    ctrl.lastBackup!.ncryptsec!,
                                  ),
                            ),
                          ],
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
                              : () async {
                                  final targetAccountId = acct.accountId;
                                  final confirmed = await showDialog<bool>(
                                    context: context,
                                    builder: (ctx) => AlertDialog(
                                      key: const Key(
                                        'confirm-wipe-account-dialog',
                                      ),
                                      title: const Text('确认彻底擦除本地账户？'),
                                      content: Text(
                                        '此操作将永久销毁本地加密保险箱中的账户（${acct.title}）私钥、MLS 群组树状态与全部解密历史记录，且无法恢复。请确保您已妥善保存加密备份包。',
                                      ),
                                      actions: [
                                        TextButton(
                                          key: const Key(
                                            'cancel-wipe-account-btn',
                                          ),
                                          onPressed: () =>
                                              Navigator.pop(ctx, false),
                                          child: const Text('取消'),
                                        ),
                                        FilledButton(
                                          key: const Key(
                                            'confirm-wipe-account-btn',
                                          ),
                                          style: FilledButton.styleFrom(
                                            backgroundColor:
                                                theme.colorScheme.error,
                                            foregroundColor:
                                                theme.colorScheme.onError,
                                          ),
                                          onPressed: () =>
                                              Navigator.pop(ctx, true),
                                          child: const Text('确认永久销毁'),
                                        ),
                                      ],
                                    ),
                                  );
                                  if (confirmed != true ||
                                      !mounted ||
                                      ctrl.activeAccount?.accountId !=
                                          targetAccountId) {
                                    return;
                                  }
                                  unawaited(
                                    widget.store.mediaBridge.clearBiometricPin(
                                      accountId: targetAccountId,
                                    ),
                                  );
                                  await ctrl.logoutCurrentAccount(
                                    eraseLocalData: true,
                                  );
                                },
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
