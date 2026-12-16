import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_core/personal_sync.dart';

import 'cohere_transcribe_nano.dart';
import 'crash_diagnostics.dart';
import 'qr_code_view.dart';
import 'security_dialogs.dart';
import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

/// Authentic WeChat `我` (Me) profile header and grouped consumer cells with
/// advanced server/protocol options collapsed by default.
class SettingsView extends StatefulWidget {
  const SettingsView({
    super.key,
    required this.store,
    required this.onAddAnotherAccount,
    this.onJumpToChats,
  });

  final RelayChatStore store;
  final VoidCallback onAddAnotherAccount;
  final VoidCallback? onJumpToChats;

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> {
  late final TextEditingController _relaysCtrl;
  late final TextEditingController _dmRelaysCtrl;
  late final TextEditingController _blossomCtrl;
  late final TextEditingController _serviceCtrl;
  late final TextEditingController _callCtrl;
  final _proxyCtrl = TextEditingController();
  final _backupPassCtrl = TextEditingController();
  final _pinCtrl = TextEditingController();
  final _newPinCtrl = TextEditingController();
  final _duressPinCtrl = TextEditingController();
  String _duressAction = 'wipe';
  final _profileDisplayCtrl = TextEditingController();
  final _profileNip05Ctrl = TextEditingController();
  final _profileAboutCtrl = TextEditingController();
  final _pairAcceptCtrl = TextEditingController();
  final _pairCodeAcceptCtrl = TextEditingController();
  final _pushTokenCtrl = TextEditingController();
  final _favoritesSearchCtrl = TextEditingController();
  final _glitchtipDsnCtrl = TextEditingController();

  bool _showProfileEdit = false;
  bool _showAppearanceSection = false;
  bool _showGeneralVoiceSection = false;
  bool _showAsrTechDetails = false;
  bool _showSecuritySection = false;
  bool _showDevicesSection = false;
  bool _showBackupSection = false;
  bool _showAdvancedNetwork = false;
  bool _showFavoritesSection = false;
  bool _showStorageSection = false;
  String _desktopSection = 'overview';
  String? _exportedProvisionUri;
  String? _loadedForAccountId;
  bool? _personalSync;
  bool _savingSync = false;
  bool _loadingFavorites = false;
  List<MessageItem> _allStarred = const [];
  bool _loadingStorage = false;
  bool _cleaningStorage = false;
  String? _storageFeedback;
  String? _sentryFeedback;
  bool _testingSentry = false;
  List<
    ({
      ConversationSummary conversation,
      int cachedBytes,
      int cachedCount,
      List<AttachmentSummary> attachments,
    })
  >
  _storageRows = const [];

  @override
  void initState() {
    super.initState();
    _relaysCtrl = TextEditingController();
    _dmRelaysCtrl = TextEditingController();
    _blossomCtrl = TextEditingController();
    _serviceCtrl = TextEditingController();
    _callCtrl = TextEditingController();
    _syncFieldsFromStore();
    unawaited(widget.store.refreshAsrStatus());
  }

  Future<void> _refreshCohereStatus() =>
      widget.store.refreshAsrStatus(force: true);

  Future<void> _downloadCohereModel() async {
    // Issue #49: Warn mobile users before downloading 228-339 MB over cellular data.
    final transport = await widget.store.mediaBridge.getNetworkTransport();
    if (transport == 'cellular' && mounted) {
      final s = widget.store.strings;
      final sizeLabel =
          widget.store.offlineAsrModel == SenseVoiceSmallSpec.modelId
          ? SenseVoiceSmallSpec.sizeLabel
          : CohereTranscribeNanoSpec.sizeLabel;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (ctx) => WeChatDialog(
          key: const Key('cellular-download-confirm-dialog'),
          title: s.t('当前使用移动数据网络', 'Using Cellular Data'),
          icon: Icons.signal_cellular_alt_rounded,
          content: Text(
            s.t(
              '下载离线语音包约需消耗 $sizeLabel 移动流量，建议连接 Wi-Fi 后下载。仍要继续吗？',
              'Downloading this offline voice pack uses about $sizeLabel of cellular data. Continue anyway?',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(s.t('连接 Wi-Fi 再下', 'Wait for Wi-Fi')),
            ),
            FilledButton(
              key: const Key('cellular-download-confirm-btn'),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(s.t('继续下载', 'Download Anyway')),
            ),
          ],
        ),
      );
      if (proceed != true || !mounted) return;
    }
    await widget.store.startAsrModelDownload();
  }

  Future<void> _deleteCohereModel({String? modelId}) =>
      widget.store.deleteAsrModel(modelId: modelId);

  @override
  void dispose() {
    _backupPassCtrl.clear();
    _pinCtrl.clear();
    _newPinCtrl.clear();
    _duressPinCtrl.clear();
    _pairAcceptCtrl.clear();
    _pairCodeAcceptCtrl.clear();
    _pushTokenCtrl.clear();
    widget.store.controller.clearLastDevicePairingToken();
    widget.store.controller.clearLastBackup();
    _relaysCtrl.dispose();
    _dmRelaysCtrl.dispose();
    _blossomCtrl.dispose();
    _serviceCtrl.dispose();
    _callCtrl.dispose();
    _proxyCtrl.dispose();
    _backupPassCtrl.dispose();
    _pinCtrl.dispose();
    _newPinCtrl.dispose();
    _duressPinCtrl.dispose();
    _profileDisplayCtrl.dispose();
    _profileNip05Ctrl.dispose();
    _profileAboutCtrl.dispose();
    _pairAcceptCtrl.dispose();
    _pairCodeAcceptCtrl.dispose();
    _pushTokenCtrl.dispose();
    _favoritesSearchCtrl.dispose();
    _glitchtipDsnCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshFavorites() async {
    if (_loadingFavorites) return;
    final ctrl = widget.store.controller;
    final acctId = ctrl.activeAccount?.accountId;
    if (acctId == null || ctrl.isAccountLocked) return;
    setState(() => _loadingFavorites = true);
    try {
      final items = await ctrl.loadAllStarredMessages();
      if (mounted &&
          ctrl.activeAccount?.accountId == acctId &&
          !ctrl.isAccountLocked) {
        setState(() => _allStarred = items);
      }
    } finally {
      if (mounted) setState(() => _loadingFavorites = false);
    }
  }

  Future<void> _refreshStorageBreakdown() async {
    if (_loadingStorage) return;
    final ctrl = widget.store.controller;
    final acctId = ctrl.activeAccount?.accountId;
    if (acctId == null || ctrl.isAccountLocked) return;
    setState(() {
      _loadingStorage = true;
      _storageFeedback = null;
    });
    try {
      final rows = await ctrl.computeStorageBreakdown(
        cancelled: () =>
            !mounted ||
            ctrl.activeAccount?.accountId != acctId ||
            ctrl.isAccountLocked,
      );
      if (mounted &&
          ctrl.activeAccount?.accountId == acctId &&
          !ctrl.isAccountLocked) {
        setState(() => _storageRows = rows);
      }
    } finally {
      if (mounted) setState(() => _loadingStorage = false);
    }
  }

  Future<void> _cleanMediaCache({String? conversationId}) async {
    if (_cleaningStorage) return;
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    final acctId = ctrl.activeAccount?.accountId;
    if (acctId == null || ctrl.isAccountLocked) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => WeChatDialog(
        key: const Key('confirm-clear-cache-dialog'),
        title: s.t('清理本地媒体缓存？', 'Clear Local Media Cache?'),
        icon: Icons.cleaning_services_outlined,
        content: Text(
          s.t(
            '仅移除已下载且可从服务器重新拉取的图片/语音/文件本地副本，不会删除文字聊天记录或纯无网文件。',
            'Removes local copies of re-downloadable media only. Keeps chat history and offline-only files.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(s.t('取消', 'Cancel')),
          ),
          FilledButton(
            key: const Key('confirm-clear-cache-btn'),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('确认清理', 'Clear Cache')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _cleaningStorage = true);
    try {
      final evicted = await ctrl.clearEvictableMediaCache(
        conversationId: conversationId,
        cancelled: () =>
            !mounted ||
            ctrl.activeAccount?.accountId != acctId ||
            ctrl.isAccountLocked,
      );
      if (mounted) {
        await _refreshStorageBreakdown();
        if (mounted) {
          setState(() {
            _storageFeedback = evicted > 0
                ? s.t(
                    '已安全清理 $evicted 个本地缓存文件',
                    'Safely removed $evicted cached file(s)',
                  )
                : s.t(
                    '暂无可安全清理的远端媒体缓存',
                    'No re-downloadable media cache to clear',
                  );
          });
        }
      }
    } finally {
      if (mounted) setState(() => _cleaningStorage = false);
    }
  }

  void _syncFieldsFromStore() {
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    final acctId = acct?.accountId;
    if (_loadedForAccountId == acctId) return;
    _loadedForAccountId = acctId;
    _personalSync = null;
    _savingSync = false;
    if (acct != null && acct.isNostr && !acct.locked) {
      unawaited(
        ctrl.personalSyncEnabled().then((value) {
          if (mounted &&
              _loadedForAccountId == acctId &&
              !ctrl.isAccountLocked) {
            setState(() => _personalSync = value);
          }
        }),
      );
    }
    _exportedProvisionUri = null;
    _desktopSection = 'overview';
    _showProfileEdit = false;
    _showAppearanceSection = false;
    _showGeneralVoiceSection = false;
    _showAsrTechDetails = false;
    _showSecuritySection = false;
    _showDevicesSection = false;
    _showBackupSection = false;
    _showAdvancedNetwork = false;
    _showFavoritesSection = false;
    _showStorageSection = false;
    _allStarred = const [];
    _storageRows = const [];
    _storageFeedback = null;
    _favoritesSearchCtrl.clear();
    _glitchtipDsnCtrl.text = widget.store.glitchtipDsn;
    _sentryFeedback = null;
    final ep = ctrl.endpoints;
    _relaysCtrl.text = ep.relays.join(', ');
    _dmRelaysCtrl.text = ep.dmRelays.join(', ');
    _blossomCtrl.text = ep.blossomUrl;
    _serviceCtrl.text = ep.serviceUrl;
    _callCtrl.text = ep.callUrl;
    _proxyCtrl.text = ctrl.proxyUrl;
    _profileDisplayCtrl.text = acct?.displayName ?? '';
    _profileNip05Ctrl.text = acct?.nip05 ?? '';
    _profileAboutCtrl.text = ctrl.currentProfile?.about ?? '';
    _backupPassCtrl.clear();
    _pinCtrl.clear();
    _newPinCtrl.clear();
    _pairAcceptCtrl.clear();
    _pairCodeAcceptCtrl.clear();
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.store.accountListenable,
      widget.store.statusListenable,
      widget.store.themeModeListenable,
      widget.store.visualStyleListenable,
      widget.store.shellListenable,
      widget.store.meshPeersListenable,
      widget.store.conversationsListenable,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    _syncFieldsFromStore();
    final s = widget.store.strings;
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    if (acct == null) return const SizedBox.shrink();

    void showCopiedToast(String label) {
      if (!mounted) return;
      final messenger = ScaffoldMessenger.maybeOf(context);
      if (messenger == null) return;
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(label),
            duration: const Duration(seconds: 2),
            margin: const EdgeInsets.fromLTRB(20, 0, 20, 74),
          ),
        );
    }

    final copyableId = acct.npub ?? acct.meshFingerprint;
    final displayId = (acct.nip05 != null && acct.nip05!.isNotEmpty)
        ? acct.nip05!
        : WeChatFormatters.shortId(copyableId);

    Widget buildHeroProfileCard({required bool wide}) {
      return Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        decoration: BoxDecoration(
          color: pal.surface,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: wide && _desktopSection == 'profile'
                ? const Color(0x6607C160)
                : pal.cardBorder,
            width: 0.7,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const Key('me-profile-header-card'),
            onTap: acct.isNostr
                ? () => setState(() {
                    if (wide) {
                      _desktopSection = 'profile';
                      _showProfileEdit = true;
                    } else {
                      _showProfileEdit = !_showProfileEdit;
                    }
                  })
                : null,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                wide ? 16 : 20,
                wide ? 18 : 22,
                14,
                wide ? 16 : 20,
              ),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(2.5),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: const Color(0x3307C160),
                        width: 1.5,
                      ),
                    ),
                    child: WeChatAvatar(
                      label: acct.title,
                      seed: acct.accountId,
                      imagePath: widget.store.avatarPath,
                      size: wide ? 54 : 64,
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          acct.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: wide ? 18.5 : 21,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.3,
                            color: pal.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 5),
                        Row(
                          children: [
                            Flexible(
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2.5,
                                ),
                                decoration: BoxDecoration(
                                  color: pal.surfaceSubtle,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  s.t('微联号：$displayId', 'ID: $displayId'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: pal.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            InkWell(
                              key: const Key('me-copy-account-id-btn'),
                              borderRadius: BorderRadius.circular(6),
                              onTap: () {
                                WeChatPlatform.selectionHaptic();
                                Clipboard.setData(
                                  ClipboardData(text: copyableId),
                                );
                                showCopiedToast(s.t('已复制微联号', 'ID copied'));
                              },
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: Icon(
                                  Icons.copy_rounded,
                                  size: 14.5,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .secondary,
                                ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            Tooltip(
                              message: s.t('复制专属邀请链接', 'Copy Invite Link'),
                              child: InkWell(
                                key: const Key('me-copy-invite-link-btn'),
                                borderRadius: BorderRadius.circular(6),
                                onTap: () {
                                  final link =
                                      RelayChatDeepLink.buildWebInviteUrl(
                                        serviceUrl: ctrl.endpoints.serviceUrl,
                                        peerId: copyableId,
                                        displayName: acct.title,
                                      ) ??
                                      Uri(
                                        scheme: 'relaychat',
                                        host: 'add',
                                        queryParameters: <String, String>{
                                          'id': copyableId,
                                          if (acct.title.trim().isNotEmpty)
                                            'name': acct.title.trim(),
                                        },
                                      ).toString();
                                  WeChatPlatform.selectionHaptic();
                                  Clipboard.setData(ClipboardData(text: link));
                                  showCopiedToast(
                                    s.t('已复制邀请链接', 'Invite link copied'),
                                  );
                                },
                                child: Padding(
                                  padding: const EdgeInsets.all(4),
                                  child: Icon(
                                    Icons.share_outlined,
                                    size: 14.5,
                                    color: pal.accent,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        WeChatPopupMenu<String>(
                          key: const Key('me-status-pill'),
                          tooltip: s.t('设置我的状态', 'Set status'),
                          alignRight: false,
                          minWidth: 164,
                          onSelected: (val) => widget.store.setUserStatus(
                            val == '_clear' ? null : val,
                          ),
                          itemsBuilder: (_) => [
                            WeChatMenuAction(
                              value: s.t('🟢 在线', '🟢 Online'),
                              label: s.t('🟢 在线', '🟢 Online'),
                              selected:
                                  widget.store.userStatus ==
                                  s.t('🟢 在线', '🟢 Online'),
                            ),
                            WeChatMenuAction(
                              value: s.t('💻 工作中', '💻 Working'),
                              label: s.t('💻 工作中', '💻 Working'),
                              selected:
                                  widget.store.userStatus ==
                                  s.t('💻 工作中', '💻 Working'),
                            ),
                            WeChatMenuAction(
                              value: s.t('☕ 休息一下', '☕ On a break'),
                              label: s.t('☕ 休息一下', '☕ On a break'),
                              selected:
                                  widget.store.userStatus ==
                                  s.t('☕ 休息一下', '☕ On a break'),
                            ),
                            WeChatMenuAction(
                              value: s.t('🏕 户外无网', '🏕 Off-grid'),
                              label: s.t('🏕 户外无网', '🏕 Off-grid'),
                              selected:
                                  widget.store.userStatus ==
                                  s.t('🏕 户外无网', '🏕 Off-grid'),
                            ),
                            if (widget.store.userStatus != null)
                              WeChatMenuAction(
                                value: '_clear',
                                label: s.t('清除状态', 'Clear status'),
                                icon: Icons.close_rounded,
                                isDestructive: true,
                                dividerBefore: true,
                              ),
                          ],
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 11,
                              vertical: 4.5,
                            ),
                            decoration: BoxDecoration(
                              color: widget.store.userStatus != null
                                  ? pal.chipSelectedBg
                                  : pal.surface,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(
                                color: widget.store.userStatus != null
                                    ? const Color(0x6607C160)
                                    : pal.cardBorder,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  widget.store.userStatus ??
                                      s.t('+ 状态', '+ Status'),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w500,
                                    height: 1.25,
                                    leadingDistribution:
                                        TextLeadingDistribution.even,
                                    color: widget.store.userStatus != null
                                        ? pal.chipSelectedText
                                        : pal.textSecondary,
                                  ),
                                ),
                                const SizedBox(width: 2),
                                Icon(
                                  Icons.keyboard_arrow_down_rounded,
                                  size: 14,
                                  color: widget.store.userStatus != null
                                      ? pal.chipSelectedText
                                      : pal.textHint,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (!wide)
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: pal.surfaceSubtle,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Icon(
                        Icons.qr_code_2_rounded,
                        size: 20,
                        color: pal.textSecondary,
                      ),
                    ),
                  if (acct.isNostr) ...[
                    const SizedBox(width: 4),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 20,
                      color: pal.textHint,
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    }

    final profileEditPanel = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '编辑个人资料',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
              ),
              OutlinedButton.icon(
                key: const Key('settings-pick-avatar-btn'),
                onPressed: () async {
                  final picked = await widget.store.mediaBridge
                      .pickAttachmentFile();
                  if (picked != null && picked.isNotEmpty) {
                    if (mounted && !ctrl.isAccountLocked) {
                      final saved = await widget.store.setAvatarFromPickedFile(
                        picked,
                      );
                      if (mounted && saved) {
                        showCopiedToast('已加密保存本地头像');
                      }
                    } else if (picked.contains('relaychat_pick_')) {
                      unawaited(widget.store.mediaBridge.scrubTempFile(picked));
                    }
                  }
                },
                icon: const Icon(Icons.photo_camera_outlined, size: 16),
                label: Text(widget.store.strings.t('更换头像', 'Change Avatar')),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('settings-profile-display-name'),
                  controller: _profileDisplayCtrl,
                  decoration: InputDecoration(
                    labelText: widget.store.strings.t('昵称', 'Display Name'),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: TextField(
                  key: const Key('settings-profile-nip05'),
                  controller: _profileNip05Ctrl,
                  decoration: InputDecoration(
                    labelText: widget.store.strings.t(
                      '认证账号（如 name@domain.com）',
                      'Verified Handle (e.g. name@domain.com)',
                    ),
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
            decoration: InputDecoration(
              labelText: widget.store.strings.t('个性签名', 'Bio'),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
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
              child: Text(widget.store.strings.t('保存个人资料', 'Save Profile')),
            ),
          ),
        ],
      ),
    );

    final accountSwitcher = ctrl.accounts.length <= 1
        ? null
        : WeChatPanel(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const Text(
                  '切换账号：',
                  style: TextStyle(
                    fontSize: 13.5,
                    color: WeChatColors.textSecondary,
                  ),
                ),
                for (final item in ctrl.accounts)
                  WeChatChoicePill(
                    selected: item.accountId == acct.accountId,
                    label: item.title,
                    icon: Icons.person_outline_rounded,
                    onTap: () => ctrl.switchAccount(item.accountId),
                  ),
              ],
            ),
          );

    Widget buildGroup1Cells({required bool wide}) => WeChatCellGroup(
      children: [
        WeChatCell(
          key: const Key('me-security-cell'),
          icon: Icons.lock_outline_rounded,
          iconColor: WeChatColors.brandGreen,
          title: s.t('账号与锁屏安全', 'Security & Vault Lock'),
          valueText: acct.hasPin
              ? s.t('锁屏已开启', 'PIN Enabled')
              : s.t('未设置密码', 'No PIN'),
          selected: wide && _desktopSection == 'security',
          onTap: () => setState(() {
            if (wide) {
              _desktopSection = 'security';
              _showSecuritySection = true;
            } else {
              _showSecuritySection = !_showSecuritySection;
            }
          }),
        ),
        WeChatCell(
          key: const Key('me-devices-cell'),
          icon: Icons.devices_rounded,
          iconColor: WeChatColors.blueAccent,
          title: s.t('登录设备管理', 'Linked Devices'),
          subtitle: s.t('扫码同步手机或电脑登录', 'Pair another phone or desktop via QR'),
          selected: wide && _desktopSection == 'devices',
          onTap: () => setState(() {
            if (wide) {
              _desktopSection = 'devices';
              _showDevicesSection = true;
            } else {
              _showDevicesSection = !_showDevicesSection;
            }
          }),
        ),
        WeChatCell(
          key: const Key('me-backup-cell'),
          icon: Icons.cloud_done_rounded,
          iconColor: WeChatColors.orangeAccent,
          title: s.t('聊天与账号备份', 'Account & Vault Backup'),
          subtitle: s.t('换机前生成备份，避免账号丢失', 'Export encrypted recovery bundle'),
          selected: wide && _desktopSection == 'backup',
          onTap: () => setState(() {
            if (wide) {
              _desktopSection = 'backup';
              _showBackupSection = true;
            } else {
              _showBackupSection = !_showBackupSection;
            }
          }),
        ),
      ],
    );

    final securityPanel = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '设置锁屏密码',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('settings-pin-input'),
            controller: _pinCtrl,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: acct.hasPin
                  ? s.t('输入当前锁屏密码（修改/关闭/应急密码必填）', 'Current PIN (required)')
                  : s.t('设置 4 位以上锁屏密码', 'Set 4+ character PIN'),
              isDense: true,
            ),
          ),
          if (acct.hasPin) ...[
            const SizedBox(height: 8),
            TextField(
              key: const Key('settings-new-pin-input'),
              controller: _newPinCtrl,
              obscureText: true,
              enableSuggestions: false,
              autocorrect: false,
              decoration: InputDecoration(
                labelText: s.t('输入 4 位以上新锁屏密码', 'New 4+ character PIN'),
                isDense: true,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                key: const Key('settings-set-pin-btn'),
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final targetAccountId = acct.accountId;
                        final String nextPin;
                        final String? curPin;
                        if (acct.hasPin) {
                          curPin = _pinCtrl.text.trim();
                          nextPin = _newPinCtrl.text.trim();
                          if (curPin.isEmpty || nextPin.isEmpty) return;
                        } else {
                          curPin = null;
                          nextPin = _pinCtrl.text.trim();
                          if (nextPin.isEmpty) return;
                        }
                        _pinCtrl.clear();
                        _newPinCtrl.clear();
                        await ctrl.setPinCode(nextPin, currentPin: curPin);
                        if (mounted &&
                            ctrl.errorMessage == null &&
                            ctrl.activeAccount?.accountId == targetAccountId &&
                            (ctrl.activeAccount?.hasPin ?? false)) {
                          unawaited(
                            widget.store.mediaBridge.saveBiometricPin(
                              accountId: targetAccountId,
                              pin: nextPin,
                            ),
                          );
                        }
                      },
                child: Text(
                  acct.hasPin
                      ? s.t('修改密码', 'Change PIN')
                      : s.t('开启锁屏密码', 'Enable PIN Lock'),
                ),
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
                              widget.store.mediaBridge.clearBiometricPin(
                                accountId: targetAccountId,
                              ),
                            );
                          }
                        },
                  child: Text(widget.store.strings.t('关闭密码', 'Disable PIN')),
                ),
                OutlinedButton.icon(
                  key: const Key('settings-lock-now-btn'),
                  onPressed: ctrl.busy ? null : ctrl.lockCurrentAccount,
                  icon: const Icon(Icons.lock_outline, size: 16),
                  label: Text(widget.store.strings.t('立即锁屏', 'Lock Now')),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          WeChatSwitchRow(
            key: const Key('settings-screen-privacy-switch'),
            title: '防截屏隐私保护',
            subtitle: '开启后防止他人截屏或在后台预览聊天画面',
            value: widget.store.screenPrivacyEnabled,
            onChanged: widget.store.setScreenPrivacyEnabled,
          ),
          const SizedBox(height: 12),
          Text(
            s.t('陌生人私聊防骚扰策略', 'Anti-Spam DM Policy'),
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: pal.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: WeChatSegmentedControl<String>(
              key: const Key('settings-dm-policy-segmented'),
              selected: ctrl.dmPolicy,
              options: [
                WeChatSegmentOption(
                  value: 'requests',
                  label: s.t('消息请求箱', 'Requests'),
                ),
                WeChatSegmentOption(
                  value: 'everyone',
                  label: s.t('允许所有人', 'Everyone'),
                ),
                WeChatSegmentOption(
                  value: 'contacts_only',
                  label: s.t('仅联系人', 'Contacts Only'),
                ),
              ],
              onChanged: (v) => unawaited(ctrl.setDmPolicy(v)),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            s.t('NIP-13 防垃圾算力门槛 (PoW)', 'NIP-13 Anti-Spam PoW Difficulty'),
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: pal.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: WeChatSegmentedControl<int>(
              key: const Key('settings-nip13-pow-segmented'),
              selected: ctrl.nip13MinPow,
              options: [
                WeChatSegmentOption(value: 0, label: s.t('关闭', 'Off')),
                const WeChatSegmentOption(value: 8, label: '8 bits'),
                const WeChatSegmentOption(value: 12, label: '12 bits'),
                const WeChatSegmentOption(value: 16, label: '16 bits'),
              ],
              onChanged: (v) => unawaited(ctrl.setNip13MinPow(v)),
            ),
          ),
          if (acct.hasPin) ...[
            const SizedBox(height: 14),
            Divider(height: 1, color: pal.divider),
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(
                  Icons.warning_amber_rounded,
                  size: 16,
                  color: WeChatColors.orangeAccent,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    s.t('应急安全密码 (Duress PIN)', 'Emergency Duress PIN'),
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: pal.textPrimary,
                    ),
                  ),
                ),
                if (ctrl.hasDuressPin)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: pal.chipSelectedBg,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      s.t('已开启', 'Active'),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: pal.chipSelectedText,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              s.t(
                '在锁屏输入独立应急密码时，可静默清空敏感数据或进入空白伪装空间（先在上方填写主密码验证）。',
                'Entering a separate Duress PIN on the lock screen silently wipes local data or opens an empty decoy vault (enter your primary PIN above to authorize).',
              ),
              style: TextStyle(fontSize: 12, color: pal.textSecondary),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('settings-duress-pin-input'),
                    controller: _duressPinCtrl,
                    obscureText: true,
                    enableSuggestions: false,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: s.t(
                        '设置应急密码（须与主密码不同）',
                        'Set Duress PIN (distinct from primary)',
                      ),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                WeChatSegmentedControl<String>(
                  key: const Key('settings-duress-action-segmented'),
                  selected: _duressAction,
                  options: [
                    WeChatSegmentOption(
                      value: 'wipe',
                      label: s.t('静默擦除', 'Wipe'),
                    ),
                    WeChatSegmentOption(
                      value: 'decoy',
                      label: s.t('伪装空间', 'Decoy'),
                    ),
                  ],
                  onChanged: (v) => setState(() => _duressAction = v),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton(
                  key: const Key('settings-set-duress-pin-btn'),
                  onPressed: ctrl.busy
                      ? null
                      : () async {
                          final primary = _pinCtrl.text.trim();
                          final duress = _duressPinCtrl.text.trim();
                          if (primary.isEmpty || duress.length < 4) return;
                          _pinCtrl.clear();
                          _duressPinCtrl.clear();
                          final ok = await ctrl.setDuressPin(
                            primaryPin: primary,
                            duressPin: duress,
                            action: _duressAction,
                          );
                          if (mounted && ok) {
                            showCopiedToast(
                              s.t('应急密码已生效', 'Duress PIN enabled'),
                            );
                          }
                        },
                  child: Text(s.t('保存应急密码', 'Save Duress PIN')),
                ),
                if (ctrl.hasDuressPin)
                  OutlinedButton(
                    key: const Key('settings-clear-duress-pin-btn'),
                    onPressed: ctrl.busy
                        ? null
                        : () async {
                            final primary = _pinCtrl.text.trim();
                            if (primary.isEmpty) return;
                            _pinCtrl.clear();
                            await ctrl.clearDuressPin(primary);
                          },
                    child: Text(s.t('清除应急密码', 'Clear Duress PIN')),
                  ),
              ],
            ),
          ],
        ],
      ),
    );

    final devicesPanel = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '已登录设备与扫码同步',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
              ),
              TextButton(
                onPressed: ctrl.busy ? null : ctrl.refreshPairedDevices,
                child: Text(widget.store.strings.t('刷新', 'Refresh')),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (acct.isNostr)
            WeChatSwitchRow(
              key: const Key('personal-sync-toggle'),
              title: s.t(
                '加密同步草稿、收藏与已读位置',
                'Sync drafts, stars and read positions',
              ),
              subtitle: s.t(
                '请先在两端互扫配对码并分别开启。仅同步联网后的新变动。',
                'Exchange pairing codes and enable on both devices. New online changes only.',
              ),
              value: _personalSync ?? false,
              onChanged: _personalSync == null || _savingSync
                  ? null
                  : (value) async {
                      setState(() => _savingSync = true);
                      try {
                        await ctrl.setPersonalSyncEnabled(value);
                        if (mounted && _loadedForAccountId == acct.accountId) {
                          setState(() => _personalSync = value);
                        }
                      } on Exception {
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                s.t(
                                  '同步设置保存失败',
                                  'Could not save sync preference',
                                ),
                              ),
                            ),
                          );
                        }
                      } finally {
                        if (mounted && _loadedForAccountId == acct.accountId) {
                          setState(() => _savingSync = false);
                        }
                      }
                    },
            ),
          FilledButton.icon(
            key: const Key('settings-export-device-pair-btn'),
            onPressed: ctrl.busy
                ? null
                : () async {
                    String? currentPin;
                    if (acct.hasPin) {
                      currentPin = await showDialog<String>(
                        context: context,
                        builder: (ctx) =>
                            DialogResourceScope<TextEditingController>(
                              create: TextEditingController.new,
                              dispose: (c) {
                                c.clear();
                                c.dispose();
                              },
                              builder: (ctx, pCtrl) => WeChatDialog(
                                title: s.t(
                                  '验证锁屏密码以导出设备密钥',
                                  'Confirm PIN to Export Device Keys',
                                ),
                                icon: Icons.verified_user_outlined,
                                content: TextField(
                                  key: const Key('pair-export-pin-confirm'),
                                  controller: pCtrl,
                                  obscureText: true,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  autofocus: true,
                                  decoration: InputDecoration(
                                    labelText: s.t(
                                      '输入当前锁屏密码',
                                      'Enter current PIN',
                                    ),
                                    isDense: true,
                                  ),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx),
                                    child: Text(s.t('取消', 'Cancel')),
                                  ),
                                  FilledButton(
                                    key: const Key(
                                      'pair-export-pin-confirm-btn',
                                    ),
                                    onPressed: () =>
                                        Navigator.pop(ctx, pCtrl.text.trim()),
                                    child: Text(s.t('确认', 'Confirm')),
                                  ),
                                ],
                              ),
                            ),
                      );
                      if (!mounted ||
                          currentPin == null ||
                          currentPin.isEmpty) {
                        return;
                      }
                    }
                    await ctrl.exportMlsDevicePairing(currentPin: currentPin);
                  },
            icon: const Icon(Icons.qr_code_2, size: 18),
            label: Text(
              widget.store.strings.t(
                '生成新设备登录二维码',
                'Generate Device Pairing QR',
              ),
            ),
          ),
          if (ctrl.lastDevicePairingToken != null) ...[
            const SizedBox(height: 14),
            Center(
              child: Column(
                children: [
                  QrCodeView(
                    key: const Key('device-pairing-qr-matrix'),
                    data: ctrl.lastDevicePairingToken!,
                    size: 190,
                  ),
                  if (ctrl.lastDevicePairingCode != null &&
                      ctrl.lastDevicePairingCode!.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Container(
                      key: const Key('device-pairing-code-badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: pal.surfaceSubtle,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: pal.cardBorder),
                      ),
                      child: Text(
                        '${s.t("独立配对口令（不内置于二维码）：", "Out-of-band pairing code: ")}${ctrl.lastDevicePairingCode!}',
                        style: WeChatTypography.mono(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: pal.textPrimary,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    alignment: WrapAlignment.center,
                    children: [
                      OutlinedButton.icon(
                        key: const Key('copy-device-pair-token-btn'),
                        onPressed: () =>
                            widget.store.mediaBridge.copySensitiveToClipboard(
                              ctrl.lastDevicePairingToken!,
                            ),
                        icon: const Icon(Icons.copy, size: 16),
                        label: Text(
                          widget.store.strings.t(
                            '复制加密配对载荷',
                            'Copy Encrypted Bundle',
                          ),
                        ),
                      ),
                      TextButton(
                        key: const Key('clear-device-pair-token-btn'),
                        onPressed: ctrl.clearLastDevicePairingToken,
                        child: Text(s.t('隐藏并清除', 'Hide & Clear')),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            key: const Key('settings-pair-code-input'),
            controller: _pairCodeAcceptCtrl,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: s.t(
                '输入另一台设备显示的独立配对口令',
                'Enter Out-of-Band Pairing Code',
              ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('settings-pair-token-input'),
                  controller: _pairAcceptCtrl,
                  enableSuggestions: false,
                  autocorrect: false,
                  decoration: InputDecoration(
                    labelText: widget.store.strings.t(
                      '输入另一台设备的加密配对载荷',
                      'Enter Encrypted Pairing Bundle',
                    ),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.outlined(
                key: const Key('scan-device-pair-qr-btn'),
                tooltip: widget.store.strings.t('扫码同步', 'Scan to Pair'),
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final targetAccountId = acct.accountId;
                        final raw = await showQrScannerOrPasteDialog(
                          context: context,
                          store: widget.store,
                          title: '扫描登录二维码',
                        );
                        if (mounted &&
                            raw != null &&
                            raw.isNotEmpty &&
                            !ctrl.isAccountLocked &&
                            ctrl.activeAccount?.accountId == targetAccountId) {
                          final code = _pairCodeAcceptCtrl.text.trim();
                          _pairCodeAcceptCtrl.clear();
                          await ctrl.acceptMlsDevicePairing(
                            raw,
                            passphrase: code,
                          );
                        }
                      },
                icon: const Icon(Icons.qr_code_scanner),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('settings-accept-device-pair-btn'),
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final v = _pairAcceptCtrl.text.trim();
                        final code = _pairCodeAcceptCtrl.text.trim();
                        if (v.isEmpty) return;
                        _pairAcceptCtrl.clear();
                        _pairCodeAcceptCtrl.clear();
                        await ctrl.acceptMlsDevicePairing(v, passphrase: code);
                      },
                child: Text(widget.store.strings.t('确认同步', 'Confirm Sync')),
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
                title: Text(dev.label),
                subtitle: Text(dev.current ? '当前正在使用' : dev.platform),
                trailing: dev.current
                    ? const Text(
                        '本机',
                        style: TextStyle(color: WeChatColors.brandGreen),
                      )
                    : dev.revoked
                    ? const Text(
                        '已退出',
                        style: TextStyle(color: WeChatColors.textHint),
                      )
                    : TextButton(
                        key: Key('revoke-local-device-${dev.deviceId}'),
                        onPressed: ctrl.busy
                            ? null
                            : () => ctrl.revokeLocalPairedDevice(dev.deviceId),
                        child: Text(
                          widget.store.strings.t('退出该设备', 'Revoke Device'),
                        ),
                      ),
              ),
            for (final dev in ctrl.serviceDevices)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.devices_other_outlined),
                title: Text(dev.label),
                subtitle: Text(dev.platform),
                trailing: dev.current
                    ? const Text(
                        '本机',
                        style: TextStyle(color: WeChatColors.brandGreen),
                      )
                    : dev.revoked
                    ? Text(widget.store.strings.t('已退出', 'Signed Out'))
                    : TextButton(
                        onPressed: ctrl.busy
                            ? null
                            : () => ctrl.revokeAuxiliaryDevice(dev.deviceId),
                        child: Text(
                          widget.store.strings.t('退出该设备', 'Revoke Device'),
                        ),
                      ),
              ),
          ],
        ],
      ),
    );

    final backupPanel = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '生成账号安全备份',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          const Text(
            '请设置一个容易记住的备份密码，换手机时输入该密码即可完整找回账号。',
            style: TextStyle(fontSize: 12.5, color: WeChatColors.textSecondary),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('settings-backup-passphrase'),
            controller: _backupPassCtrl,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: widget.store.strings.t(
                '设置备份保护密码',
                'Backup Encryption Passphrase',
              ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const Key('settings-export-backup-btn'),
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final pass = _backupPassCtrl.text;
                        if (pass.isEmpty) return;
                        String? currentPin;
                        if (acct.hasPin) {
                          currentPin = await showDialog<String>(
                            context: context,
                            builder: (ctx) =>
                                DialogResourceScope<TextEditingController>(
                                  create: TextEditingController.new,
                                  dispose: (c) {
                                    c.clear();
                                    c.dispose();
                                  },
                                  builder: (ctx, pCtrl) => WeChatDialog(
                                    title: s.t(
                                      '验证当前锁屏密码以导出备份',
                                      'Verify PIN to Export Backup',
                                    ),
                                    icon: Icons.verified_user_outlined,
                                    content: TextField(
                                      key: const Key(
                                        'backup-export-pin-confirm',
                                      ),
                                      controller: pCtrl,
                                      obscureText: true,
                                      enableSuggestions: false,
                                      autocorrect: false,
                                      autofocus: true,
                                      decoration: InputDecoration(
                                        labelText: s.t(
                                          '输入当前锁屏密码',
                                          'Enter current PIN',
                                        ),
                                        isDense: true,
                                      ),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () => Navigator.pop(ctx),
                                        child: Text(s.t('取消', 'Cancel')),
                                      ),
                                      FilledButton(
                                        key: const Key(
                                          'backup-export-pin-confirm-btn',
                                        ),
                                        onPressed: () => Navigator.pop(
                                          ctx,
                                          pCtrl.text.trim(),
                                        ),
                                        child: Text(s.t('确认', 'Confirm')),
                                      ),
                                    ],
                                  ),
                                ),
                          );
                          if (!mounted ||
                              currentPin == null ||
                              currentPin.isEmpty) {
                            return;
                          }
                        }
                        _backupPassCtrl.clear();
                        await ctrl.exportBackup(pass, currentPin: currentPin);
                      },
                icon: const Icon(Icons.save_alt, size: 18),
                label: Text(widget.store.strings.t('生成备份', 'Export Backup')),
              ),
              OutlinedButton.icon(
                key: const Key('settings-sweep-expired-btn'),
                onPressed: ctrl.busy ? null : ctrl.sweepExpiredMessages,
                icon: const Icon(Icons.cleaning_services_outlined, size: 17),
                label: Text(
                  widget.store.strings.t('清理已到期消息', 'Sweep Expired Messages'),
                ),
              ),
            ],
          ),
          if (ctrl.lastBackup != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: pal.surfaceSubtle,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '备份已生成！请点击下方按钮复制并妥善保存：',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: WeChatColors.brandGreen,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.icon(
                        key: const Key('copy-backup-bundle-btn'),
                        onPressed: () =>
                            widget.store.mediaBridge.copySensitiveToClipboard(
                              ctrl.lastBackup!.encryptedBundle,
                            ),
                        icon: const Icon(Icons.copy, size: 16),
                        label: Text(
                          widget.store.strings.t(
                            '复制完整账号备份',
                            'Copy Full Backup',
                          ),
                        ),
                      ),
                      if (ctrl.lastBackup!.ncryptsec != null)
                        OutlinedButton.icon(
                          key: const Key('copy-ncryptsec-btn'),
                          onPressed: () =>
                              widget.store.mediaBridge.copySensitiveToClipboard(
                                ctrl.lastBackup!.ncryptsec!,
                              ),
                          icon: const Icon(Icons.key_outlined, size: 16),
                          label: Text(
                            widget.store.strings.t(
                              '复制加密账号密钥',
                              'Copy Encrypted Key',
                            ),
                          ),
                        ),
                      TextButton(
                        key: const Key('clear-backup-bundle-btn'),
                        onPressed: ctrl.clearLastBackup,
                        child: Text(s.t('隐藏并清除', 'Hide & Clear')),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );

    Widget buildGroup2Cells({required bool wide}) => WeChatCellGroup(
      children: [
        WeChatCell(
          key: const Key('settings-add-account-btn'),
          icon: Icons.switch_account_rounded,
          iconColor: WeChatColors.blueAccent,
          title: s.t('添加或切换其他账号', 'Add or Switch Account'),
          onTap: widget.onAddAnotherAccount,
        ),
        WeChatCell(
          key: const Key('me-advanced-network-cell'),
          icon: Icons.settings_ethernet_rounded,
          iconColor: WeChatColors.indigoAccent,
          title: s.t('网络与服务器', 'Network & Relays'),
          subtitle: wide
              ? (ctrl.proxyUrl.isNotEmpty
                    ? s.t('已启用代理', 'Proxy Active')
                    : s.t('默认自动连接', 'Auto Connect'))
              : _showAdvancedNetwork
              ? s.t('点击收起高级节点设置', 'Tap to collapse')
              : s.t('默认自动连接', 'Auto Connect'),
          selected: wide && _desktopSection == 'network',
          expanded: !wide && _showAdvancedNetwork,
          onTap: () => setState(() {
            if (wide) {
              _desktopSection = 'network';
              _showAdvancedNetwork = true;
            } else {
              _showAdvancedNetwork = !_showAdvancedNetwork;
            }
          }),
        ),
      ],
    );

    final asrStatus = widget.store.asrStatus;
    final asrDownloading = widget.store.isDownloadingAsrModel;
    final asrDownloadProgress = widget.store.asrDownloadProgress;
    final asrFeedback = widget.store.asrDownloadFeedback;
    final activeAsrModel = widget.store.offlineAsrModel;
    final isSenseVoiceActive = activeAsrModel == SenseVoiceSmallSpec.modelId;
    final activeAsrReady = isSenseVoiceActive
        ? (asrStatus?.isSenseVoiceReady ?? false)
        : (asrStatus?.isReady ?? false);
    final activeAsrInstalled = isSenseVoiceActive
        ? (asrStatus?.hasSenseVoiceModel ?? false)
        : (asrStatus?.hasModel ?? false);
    final generalVoiceSubtitle = asrDownloading
        ? s.t(
            '正在后台下载离线语音包 (${(asrDownloadProgress * 100).round()}%)',
            'Downloading voice pack (${(asrDownloadProgress * 100).round()}%)',
          )
        : activeAsrReady
        ? s.t(
            '离线语音转文字已就绪 · 图片画质与常规偏好',
            'Offline voice-to-text ready · Media & general preferences',
          )
        : s.t(
            '离线语音转文字、图片画质与消息偏好',
            'Offline voice-to-text, image quality & general preferences',
          );

    Widget buildUtilityCells({required bool wide}) => WeChatCellGroup(
      children: [
        WeChatCell(
          key: const Key('me-general-voice-cell'),
          icon: Icons.graphic_eq_rounded,
          iconColor: WeChatColors.brandGreen,
          title: s.t('语音与通用', 'General & Voice'),
          subtitle: generalVoiceSubtitle,
          selected: wide && _desktopSection == 'general',
          expanded: !wide && _showGeneralVoiceSection,
          onTap: () {
            setState(() {
              if (wide) {
                _desktopSection = 'general';
                _showGeneralVoiceSection = true;
              } else {
                _showGeneralVoiceSection = !_showGeneralVoiceSection;
              }
            });
            unawaited(widget.store.refreshAsrStatus());
          },
        ),
        WeChatCell(
          key: const Key('me-favorites-cell'),
          icon: Icons.star_rounded,
          iconColor: pal.meshAmber,
          title: s.t('收藏与提醒', 'Favorites & Reminders'),
          subtitle: s.t(
            '${ctrl.starredMessageIds.length} 条收藏 · ${ctrl.scheduledReminders.length + ctrl.dueReminders.length} 个提醒',
            '${ctrl.starredMessageIds.length} starred · ${ctrl.scheduledReminders.length + ctrl.dueReminders.length} reminder(s)',
          ),
          selected: wide && _desktopSection == 'favorites',
          expanded: !wide && _showFavoritesSection,
          onTap: () {
            setState(() {
              if (wide) {
                _desktopSection = 'favorites';
                _showFavoritesSection = true;
              } else {
                _showFavoritesSection = !_showFavoritesSection;
              }
            });
            if (wide || _showFavoritesSection) {
              unawaited(_refreshFavorites());
            }
          },
        ),
        WeChatCell(
          key: const Key('me-storage-cell'),
          icon: Icons.storage_rounded,
          iconColor: pal.accent,
          title: s.t('存储空间与缓存', 'Storage & Cache'),
          subtitle: s.t(
            '查看各会话媒体占用并一键清理缓存',
            'Inspect per-chat media cache and reclaim space',
          ),
          selected: wide && _desktopSection == 'storage',
          expanded: !wide && _showStorageSection,
          onTap: () {
            setState(() {
              if (wide) {
                _desktopSection = 'storage';
                _showStorageSection = true;
              } else {
                _showStorageSection = !_showStorageSection;
              }
            });
            if (wide || _showStorageSection) {
              unawaited(_refreshStorageBreakdown());
            }
          },
        ),
      ],
    );

    final favQuery = _favoritesSearchCtrl.text.trim().toLowerCase();
    final visibleStarred = favQuery.isEmpty
        ? _allStarred
        : _allStarred
              .where((m) {
                final convTitle =
                    ctrl.allConversations
                        .where((c) => c.conversationId == m.conversationId)
                        .map(ctrl.displayTitleForConversation)
                        .firstOrNull ??
                    '';
                return m.displayText.toLowerCase().contains(favQuery) ||
                    convTitle.toLowerCase().contains(favQuery);
              })
              .toList(growable: false);
    final upcomingReminders = ctrl.scheduledReminders;

    final favoritesPanel = WeChatPanel(
      key: const Key('me-favorites-panel'),
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.star_rounded, size: 18, color: pal.meshAmber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  s.t(
                    '全部收藏消息 (${_allStarred.length})',
                    'All Starred Messages (${_allStarred.length})',
                  ),
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: pal.textPrimary,
                  ),
                ),
              ),
              TextButton(
                onPressed: _loadingFavorites ? null : _refreshFavorites,
                child: Text(s.t('刷新', 'Refresh')),
              ),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('favorites-search-input'),
            controller: _favoritesSearchCtrl,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              hintText: s.t('搜索收藏内容或会话名…', 'Search starred messages…'),
              prefixIcon: const Icon(Icons.search_rounded, size: 18),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          if (_loadingFavorites)
            const LinearProgressIndicator()
          else if (visibleStarred.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                s.t(
                  '暂无收藏消息，在聊天中长按或右键消息点击「收藏」即可集中保存。',
                  'No starred messages yet. Long-press any message in a chat to star it.',
                ),
                style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
              ),
            )
          else
            for (final m in visibleStarred.take(30))
              InkWell(
                key: Key('global-star-item-${m.messageId}'),
                borderRadius: BorderRadius.circular(8),
                onTap: () async {
                  await ctrl.selectConversation(m.conversationId);
                  widget.onJumpToChats?.call();
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 8,
                    horizontal: 6,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              m.displayText,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                color: pal.textPrimary,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${ctrl.allConversations.where((c) => c.conversationId == m.conversationId).map(ctrl.displayTitleForConversation).firstOrNull ?? m.conversationId} · ${WeChatFormatters.formatChatTimestamp(m.createdAtMs, isEnglish: s.isEnglish)}',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: pal.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: pal.textHint,
                      ),
                    ],
                  ),
                ),
              ),
          const SizedBox(height: 12),
          Divider(height: 1, thickness: 0.6, color: pal.divider),
          const SizedBox(height: 12),
          Row(
            children: [
              Icon(Icons.alarm_rounded, size: 18, color: pal.accent),
              const SizedBox(width: 8),
              Text(
                s.t(
                  '定时消息提醒 (${upcomingReminders.length})',
                  'Scheduled Reminders (${upcomingReminders.length})',
                ),
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: pal.textPrimary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (upcomingReminders.isEmpty)
            Text(
              s.t(
                '当前没有待触发的提醒，长按任意消息可设置稍后提醒。',
                'No scheduled reminders. Long-press a message to schedule one.',
              ),
              style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
            )
          else
            for (final r in upcomingReminders)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 5),
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        onTap: () async {
                          await ctrl.selectConversation(r.conversationId);
                          widget.onJumpToChats?.call();
                        },
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              ctrl.allConversations
                                      .where(
                                        (c) =>
                                            c.conversationId ==
                                            r.conversationId,
                                      )
                                      .map(ctrl.displayTitleForConversation)
                                      .firstOrNull ??
                                  r.conversationId,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w500,
                                color: pal.textPrimary,
                              ),
                            ),
                            Text(
                              '${s.t("提醒时间：", "Due: ")}${DateTime.fromMillisecondsSinceEpoch(r.dueMs).toString().substring(0, 16)}',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: pal.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    TextButton(
                      key: Key('cancel-reminder-${r.messageId}'),
                      onPressed: () =>
                          unawaited(ctrl.cancelReminderById(r.messageId)),
                      child: Text(s.t('取消', 'Cancel')),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );

    final totalCachedBytes = _storageRows.fold<int>(
      0,
      (sum, r) => sum + r.cachedBytes,
    );
    final storagePanel = WeChatPanel(
      key: const Key('me-storage-panel'),
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.storage_rounded, size: 18, color: pal.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('本地已下载媒体缓存', 'Local Media Cache'),
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: pal.textPrimary,
                      ),
                    ),
                    Text(
                      WeChatFormatters.formatBytes(totalCachedBytes),
                      key: const Key('storage-total-bytes'),
                      style: TextStyle(
                        fontSize: 12.5,
                        color: pal.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              TextButton(
                onPressed: _loadingStorage ? null : _refreshStorageBreakdown,
                child: Text(s.t('重新计算', 'Recalculate')),
              ),
              FilledButton.tonalIcon(
                key: const Key('storage-clean-all-btn'),
                onPressed: _cleaningStorage || totalCachedBytes == 0
                    ? null
                    : () => unawaited(_cleanMediaCache()),
                icon: const Icon(Icons.cleaning_services_outlined, size: 15),
                label: Text(s.t('一键清理', 'Clean All')),
              ),
            ],
          ),
          if (_loadingStorage || _cleaningStorage) ...[
            const SizedBox(height: 8),
            const LinearProgressIndicator(),
          ],
          if (_storageFeedback != null) ...[
            const SizedBox(height: 8),
            Text(
              _storageFeedback!,
              key: const Key('storage-feedback-text'),
              style: TextStyle(fontSize: 12, color: pal.accent),
            ),
          ],
          const SizedBox(height: 10),
          if (!_loadingStorage && _storageRows.isEmpty)
            Text(
              s.t(
                '当前没有已缓存的加密图片、语音或文件副本。',
                'No downloaded media cache files stored locally.',
              ),
              style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
            )
          else
            for (final row in _storageRows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            ctrl.displayTitleForConversation(row.conversation),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w500,
                              color: pal.textPrimary,
                            ),
                          ),
                          Text(
                            '${row.cachedCount} ${s.t("个文件", "file(s)")} · ${WeChatFormatters.formatBytes(row.cachedBytes)}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: pal.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    OutlinedButton(
                      key: Key(
                        'storage-clean-conv-${row.conversation.conversationId}',
                      ),
                      onPressed: _cleaningStorage
                          ? null
                          : () => unawaited(
                              _cleanMediaCache(
                                conversationId: row.conversation.conversationId,
                              ),
                            ),
                      child: Text(s.t('清理', 'Clean')),
                    ),
                  ],
                ),
              ),
          const SizedBox(height: 10),
          Divider(height: 1, thickness: 0.6, color: pal.divider),
          const SizedBox(height: 10),
          Row(
            children: [
              Icon(Icons.graphic_eq_rounded, size: 17, color: pal.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  (asrStatus?.hasSenseVoiceModel ?? false)
                      ? s.t(
                          '轻量极速语音包已安装 (${SenseVoiceSmallSpec.sizeLabel})',
                          'Fast Voice Pack Installed (${SenseVoiceSmallSpec.sizeLabel})',
                        )
                      : s.t(
                          '轻量极速语音包未下载 (0 B)',
                          'Fast Voice Pack Not Installed (0 B)',
                        ),
                  style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
                ),
              ),
              if (asrStatus?.hasSenseVoiceModel ?? false)
                TextButton(
                  onPressed: () => unawaited(
                    _deleteCohereModel(modelId: SenseVoiceSmallSpec.modelId),
                  ),
                  child: Text(s.t('移除', 'Remove')),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(Icons.graphic_eq_rounded, size: 17, color: pal.accent),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  (asrStatus?.hasModel ?? false)
                      ? s.t(
                          '高清多语语音包已安装 (${CohereTranscribeNanoSpec.sizeLabel})',
                          'HQ Multilingual Voice Pack Installed (${CohereTranscribeNanoSpec.sizeLabel})',
                        )
                      : s.t(
                          '高清多语语音包未下载 (0 B)',
                          'HQ Multilingual Voice Pack Not Installed (0 B)',
                        ),
                  style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
                ),
              ),
              if (asrStatus?.hasModel ?? false)
                TextButton(
                  onPressed: () => unawaited(
                    _deleteCohereModel(
                      modelId: CohereTranscribeNanoSpec.modelId,
                    ),
                  ),
                  child: Text(s.t('移除', 'Remove')),
                ),
            ],
          ),
        ],
      ),
    );

    final generalVoicePanel = WeChatPanel(
      key: const Key('me-general-voice-panel'),
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            key: const Key('settings-cohere-nano-card'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: pal.surfaceSubtle,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: pal.cardBorder, width: 0.7),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.graphic_eq_rounded, size: 18, color: pal.accent),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.t('离线语音转文字', 'Offline Voice-to-Text'),
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: pal.textPrimary,
                            ),
                          ),
                          Text(
                            isSenseVoiceActive
                                ? s.t(
                                    '轻量极速 · 228 MB · 推荐手机（普通话/粤语/英/日/韩）',
                                    'Fast & Compact · 228 MB · Mobile recommended (ZH/YUE/EN/JA/KO)',
                                  )
                                : s.t(
                                    '高清多语 · 339 MB · 推荐电脑（支持 14 种语言）',
                                    'High Accuracy · 339 MB · Desktop recommended (14 languages)',
                                  ),
                            style: TextStyle(
                              fontSize: 11.5,
                              color: pal.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2.5,
                      ),
                      decoration: BoxDecoration(
                        color: activeAsrReady
                            ? pal.chipSelectedBg
                            : pal.surface,
                        borderRadius: BorderRadius.circular(5),
                        border: Border.all(color: pal.cardBorder, width: 0.6),
                      ),
                      child: Text(
                        activeAsrReady
                            ? s.t('已就绪', 'Ready')
                            : activeAsrInstalled
                            ? s.t('已下载', 'Downloaded')
                            : s.t('未下载', 'Not Installed'),
                        key: const Key('settings-cohere-nano-status-badge'),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: activeAsrReady
                              ? pal.accent
                              : pal.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: WeChatSegmentedControl<String>(
                    key: const Key('settings-asr-model-segmented'),
                    selected: activeAsrModel,
                    onChanged: (next) {
                      widget.store.setOfflineAsrModel(next);
                    },
                    options: [
                      WeChatSegmentOption(
                        value: SenseVoiceSmallSpec.modelId,
                        label: s.t('轻量极速', 'Fast (228M)'),
                      ),
                      WeChatSegmentOption(
                        value: CohereTranscribeNanoSpec.modelId,
                        label: s.t('高清多语', 'HQ (339M)'),
                      ),
                    ],
                  ),
                ),
                if (Platform.isLinux) ...[
                  const SizedBox(height: 6),
                  WeChatSwitchRow(
                    key: const Key('auto-transcribe-ac'),
                    title: s.t('接电时自动转写', 'Auto-transcribe on AC power'),
                    subtitle: s.t(
                      '仅当前加密会话中新收到并已下载的非限时语音',
                      'New downloaded, non-expiring voice notes in the open chat only',
                    ),
                    value: widget.store.autoTranscribe,
                    onChanged: widget.store.setAutoTranscribe,
                  ),
                ],
                if (asrDownloading) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: LinearProgressIndicator(
                          value: asrDownloadProgress > 0
                              ? asrDownloadProgress
                              : null,
                          color: pal.accent,
                          backgroundColor: pal.divider,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${(asrDownloadProgress * 100).round()}%',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: pal.textSecondary,
                          fontFeatures: WeChatTypography.tabular,
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (asrDownloading)
                      OutlinedButton.icon(
                        key: const Key('settings-asr-cancel-download-btn'),
                        onPressed: widget.store.cancelAsrModelDownload,
                        icon: const Icon(Icons.close_rounded, size: 15),
                        label: Text(s.t('取消下载', 'Cancel Download')),
                      )
                    else if (!activeAsrInstalled)
                      OutlinedButton.icon(
                        key: Key(
                          isSenseVoiceActive
                              ? 'settings-sensevoice-download-btn'
                              : 'settings-cohere-download-btn',
                        ),
                        onPressed: () => unawaited(_downloadCohereModel()),
                        icon: const Icon(Icons.download_rounded, size: 15),
                        label: Text(
                          s.t(
                            '下载语音包 (${isSenseVoiceActive ? SenseVoiceSmallSpec.sizeLabel : CohereTranscribeNanoSpec.sizeLabel})',
                            'Download Voice Pack (${isSenseVoiceActive ? SenseVoiceSmallSpec.sizeLabel : CohereTranscribeNanoSpec.sizeLabel})',
                          ),
                        ),
                      )
                    else
                      OutlinedButton.icon(
                        key: Key(
                          isSenseVoiceActive
                              ? 'settings-sensevoice-delete-btn'
                              : 'settings-cohere-delete-btn',
                        ),
                        onPressed: () => unawaited(_deleteCohereModel()),
                        icon: const Icon(
                          Icons.delete_outline_rounded,
                          size: 15,
                        ),
                        label: Text(s.t('删除语音包', 'Remove Pack')),
                      ),
                    TextButton(
                      key: const Key('settings-cohere-refresh-btn'),
                      onPressed: () => unawaited(_refreshCohereStatus()),
                      child: Text(s.t('重新检测', 'Re-check')),
                    ),
                    TextButton(
                      key: const Key('settings-asr-tech-details-toggle'),
                      onPressed: () => setState(
                        () => _showAsrTechDetails = !_showAsrTechDetails,
                      ),
                      child: Text(
                        _showAsrTechDetails
                            ? s.t('收起详情', 'Hide Details')
                            : s.t('技术详情', 'Details'),
                      ),
                    ),
                  ],
                ),
                if (_showAsrTechDetails) ...[
                  const SizedBox(height: 6),
                  Text(
                    isSenseVoiceActive
                        ? '${SenseVoiceSmallSpec.displayName} · ${SenseVoiceSmallSpec.fileName} (${SenseVoiceSmallSpec.runtimeEngine}, librelaychat_sherpa)'
                        : '${CohereTranscribeNanoSpec.displayName} · ${CohereTranscribeNanoSpec.fileName} (${CohereTranscribeNanoSpec.runtimeEngine}, librelaychat_crispasr)',
                    key: const Key('settings-asr-tech-details-text'),
                    style: WeChatTypography.mono(
                      fontSize: 11,
                      color: pal.textHint,
                    ),
                  ),
                ],
                if (asrFeedback != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    asrFeedback,
                    style: TextStyle(fontSize: 11.5, color: pal.accent),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  s.t(
                    '发送图片画质（自动隐藏位置信息）',
                    'Image Quality (location always stripped)',
                  ),
                  style: TextStyle(fontSize: 13, color: pal.textPrimary),
                ),
              ),
              WeChatSegmentedControl<String>(
                key: const Key('settings-image-quality-segmented'),
                selected: widget.store.imageQuality,
                options: [
                  WeChatSegmentOption(
                    value: 'standard',
                    label: s.t('省流', 'Standard'),
                  ),
                  WeChatSegmentOption(
                    value: 'original',
                    label: s.t('原图', 'Original'),
                  ),
                ],
                onChanged: widget.store.setImageQuality,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Divider(height: 1, thickness: 0.6, color: pal.divider),
          const SizedBox(height: 8),
          WeChatSwitchRow(
            key: const Key('settings-unified-dual-plane-switch'),
            title: s.t('有网 / 附近无网自动切换', 'Auto-Switch Online & Nearby Offline'),
            subtitle: s.t(
              '断网时自动切到身边无网直连，同一好友消息自动合并在一个聊天窗口',
              'Merge online and nearby chats per contact and fail over automatically',
            ),
            value: ctrl.unifiedDualPlaneEnabled,
            onChanged: ctrl.setUnifiedDualPlaneEnabled,
          ),
          if (WeChatPlatform.isDesktop()) ...[
            const SizedBox(height: 8),
            WeChatSwitchRow(
              key: const Key('settings-tray-switch'),
              title: s.t('关闭窗口最小化到后台', 'Minimize to Tray on Close'),
              subtitle: s.t(
                '关闭桌面主窗口时保持后台在线并同步标题未读数',
                'Keep sync alive in background when closing window',
              ),
              value: widget.store.minimizeToTray,
              onChanged: widget.store.setMinimizeToTray,
            ),
          ],
        ],
      ),
    );

    final advancedNetworkPanel = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '自定义消息与通话服务器（普通用户保持默认即可）',
            style: TextStyle(fontSize: 13, color: WeChatColors.textSecondary),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('settings-relays'),
            controller: _relaysCtrl,
            decoration: InputDecoration(
              labelText: widget.store.strings.t(
                '主消息服务器地址',
                'Primary Relay URLs',
              ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('settings-dm-relays'),
            controller: _dmRelaysCtrl,
            decoration: InputDecoration(
              labelText: widget.store.strings.t(
                '私聊收件服务器地址',
                'DM Inbox Relay URLs',
              ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('settings-blossom-url'),
            controller: _blossomCtrl,
            decoration: InputDecoration(
              labelText: widget.store.strings.t(
                '图片与文件传输服务地址',
                'Media Storage (Blossom) URL',
              ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('settings-service-url'),
            controller: _serviceCtrl,
            decoration: InputDecoration(
              labelText: widget.store.strings.t(
                '通知与同步辅助服务地址',
                'Auxiliary Sync & Push Service URL',
              ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('settings-call-url'),
            controller: _callCtrl,
            decoration: InputDecoration(
              labelText: s.t('语音视频通话服务地址', 'Call Admission Server URL'),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('settings-socks5-proxy-input'),
                  controller: _proxyCtrl,
                  decoration: InputDecoration(
                    labelText: s.t(
                      'Tor / SOCKS5 代理（选填）',
                      'Tor / SOCKS5 Proxy (optional)',
                    ),
                    hintText: 'socks5h://127.0.0.1:9050',
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: const Key('settings-proxy-tor-preset-btn'),
                onPressed: () => setState(
                  () => _proxyCtrl.text = 'socks5h://127.0.0.1:9050',
                ),
                child: const Text('Tor'),
              ),
              const SizedBox(width: 6),
              FilledButton(
                key: const Key('settings-save-proxy-btn'),
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final ok = await ctrl.saveProxyUrl(_proxyCtrl.text);
                        if (mounted && ok) {
                          showCopiedToast(
                            _proxyCtrl.text.trim().isEmpty
                                ? s.t('已关闭代理', 'Proxy disabled')
                                : s.t('代理配置已保存', 'Proxy saved'),
                          );
                        }
                      },
                child: Text(s.t('应用代理', 'Apply')),
              ),
              const SizedBox(width: 6),
              OutlinedButton(
                key: const Key('settings-test-proxy-btn'),
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final res = await ctrl.testSocks5Proxy(
                          _proxyCtrl.text.trim(),
                        );
                        if (mounted && res != null) {
                          showCopiedToast(
                            !res.configured
                                ? s.t('未配置代理地址', 'No proxy configured')
                                : res.reachable
                                ? s.t(
                                    '代理连通正常 (${res.rttMs}ms)',
                                    'Proxy reachable (${res.rttMs} ms)',
                                  )
                                : s.t(
                                    '无法连接代理节点（请确认 Orbot/Tor 已启动）',
                                    'Proxy unreachable — check Orbot / Tor daemon',
                                  ),
                          );
                        }
                      },
                child: Text(s.t('测速', 'Test')),
              ),
            ],
          ),
          if (ctrl.lastProxyTest != null && ctrl.lastProxyTest!.configured)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                ctrl.lastProxyTest!.reachable
                    ? s.t(
                        '✓ SOCKS5 握手成功 · ${ctrl.lastProxyTest!.rttMs}ms (${ctrl.lastProxyTest!.proxyUrl})',
                        '✓ SOCKS5 reachable · ${ctrl.lastProxyTest!.rttMs} ms (${ctrl.lastProxyTest!.proxyUrl})',
                      )
                    : s.t(
                        '✗ 无法连接 ${ctrl.lastProxyTest!.proxyUrl}',
                        '✗ Unreachable: ${ctrl.lastProxyTest!.proxyUrl}',
                      ),
                style: TextStyle(
                  fontSize: 12,
                  color: ctrl.lastProxyTest!.reachable
                      ? WeChatColors.brandGreen
                      : WeChatColors.unreadRed,
                ),
              ),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const Key('settings-run-diagnostics-btn'),
                onPressed: ctrl.busy
                    ? null
                    : () => unawaited(ctrl.runDiagnostics()),
                icon: const Icon(Icons.health_and_safety_outlined, size: 16),
                label: Text(s.t('一键连接诊断', 'Run Diagnostics')),
              ),
              if (ctrl.lastDiagnostics != null)
                OutlinedButton.icon(
                  key: const Key('settings-copy-diagnostics-btn'),
                  onPressed: () {
                    Clipboard.setData(
                      ClipboardData(text: ctrl.lastDiagnostics!.rawJson),
                    );
                    showCopiedToast(
                      s.t('已复制脱敏诊断报告', 'Redacted diagnostics copied'),
                    );
                  },
                  icon: const Icon(Icons.copy_rounded, size: 15),
                  label: Text(s.t('复制脱敏报告', 'Copy Redacted Report')),
                ),
              OutlinedButton.icon(
                key: const Key('settings-register-unifiedpush-btn'),
                onPressed: () async {
                  // Require explicit user selection & package/cert pinning before
                  // handing out the UnifiedPush connector token (Alert #6).
                  final distributors = await widget.store.mediaBridge
                      .listUnifiedPushDistributors();
                  if (!mounted || !context.mounted) return;
                  if (distributors.isEmpty) {
                    showCopiedToast(
                      s.t(
                        '未检测到可用的 UnifiedPush 推送分发器',
                        'No UnifiedPush distributors detected on device',
                      ),
                    );
                    return;
                  }
                  final chosen = await showDialog<String>(
                    context: context,
                    builder: (ctx) => WeChatDialog(
                      title: s.t(
                        '选择并信任 UnifiedPush 分发器',
                        'Choose & Pin UnifiedPush Distributor',
                      ),
                      icon: Icons.notifications_active_outlined,
                      content: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            s.t(
                              '仅向你明确信任的推送服务分发连接令牌（核对包名与签名摘要）：',
                              'Only pin a distributor you trust (verify package and signing digest):',
                            ),
                            style: TextStyle(
                              fontSize: 12.5,
                              color: WeChatColors.of(ctx).textSecondary,
                            ),
                          ),
                          const SizedBox(height: 10),
                          for (final d in distributors)
                            ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(
                                (d['label'] ?? d['package'] ?? '').toString(),
                              ),
                              subtitle: Text(
                                '${d['package']} · SHA256:${d['signing_sha256_prefix']}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: WeChatTypography.mono(fontSize: 11),
                              ),
                              trailing: d['pinned'] == true
                                  ? const Icon(
                                      Icons.verified_outlined,
                                      size: 16,
                                      color: WeChatColors.brandGreen,
                                    )
                                  : null,
                              onTap: () =>
                                  Navigator.pop(ctx, d['package']?.toString()),
                            ),
                        ],
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: Text(s.t('取消', 'Cancel')),
                        ),
                      ],
                    ),
                  );
                  if (!mounted || chosen == null || chosen.isEmpty) return;
                  final ok = await widget.store.mediaBridge.registerUnifiedPush(
                    distributorPackage: chosen,
                  );
                  if (mounted) {
                    showCopiedToast(
                      ok
                          ? s.t(
                              '已固定分发器 $chosen 并请求后台唤醒注册',
                              'Pinned distributor $chosen for UnifiedPush',
                            )
                          : s.t(
                              '分发器注册失败，请重试',
                              'UnifiedPush registration failed',
                            ),
                    );
                  }
                },
                icon: const Icon(Icons.notifications_active_outlined, size: 15),
                label: Text(s.t('后台推送唤醒', 'UnifiedPush Wake')),
              ),
              OutlinedButton.icon(
                key: const Key('settings-battery-opt-btn'),
                onPressed: () => unawaited(
                  widget.store.mediaBridge.requestIgnoreBatteryOptimizations(),
                ),
                icon: const Icon(Icons.battery_saver_rounded, size: 15),
                label: Text(s.t('电池保活设置', 'Battery Optimization')),
              ),
            ],
          ),
          if (ctrl.lastDiagnostics != null)
            Container(
              key: const Key('settings-diagnostics-card'),
              margin: const EdgeInsets.only(top: 10),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: pal.surfaceSubtle,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: pal.divider, width: 0.7),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    s.t(
                      '系统与网络诊断结果（不含任何私钥或聊天内容）',
                      'Diagnostics (Zero Secrets / Zero Message Data)',
                    ),
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: pal.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '• Vault: ${ctrl.lastDiagnostics!.vaultOk ? "OK" : "ERROR"} · PIN=${ctrl.lastDiagnostics!.hasPin} · Duress=${ctrl.lastDiagnostics!.hasDuressPin}\n'
                    '• Proxy: ${ctrl.lastDiagnostics!.proxy.configured ? (ctrl.lastDiagnostics!.proxy.reachable ? "Reachable (${ctrl.lastDiagnostics!.proxy.rttMs}ms)" : "Unreachable") : "Direct"}\n'
                    '• Relays: ${ctrl.lastDiagnostics!.relays.where((r) => r["connected"] == true).length}/${ctrl.lastDiagnostics!.relays.length} connected · Blossom=${ctrl.lastDiagnostics!.blossomConfigured}\n'
                    '• Mesh: ${ctrl.lastDiagnostics!.meshEnabled ? ctrl.lastDiagnostics!.meshMode : "off"} · UDP=${ctrl.lastDiagnostics!.meshUdpBound} · Peers=${ctrl.lastDiagnostics!.meshNearbyPeers}',
                    style: WeChatTypography.mono(
                      fontSize: 11.5,
                      height: 1.45,
                      color: pal.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton(
                key: const Key('settings-save-endpoints-btn'),
                onPressed: ctrl.busy ? null : _saveEndpoints,
                child: Text(
                  widget.store.strings.t('保存服务器设置', 'Save Endpoints'),
                ),
              ),
              if (ctrl.pendingOutboxCount > 0)
                OutlinedButton(
                  key: const Key('settings-flush-outbox-btn'),
                  onPressed: ctrl.busy ? null : ctrl.flushPendingOutbox,
                  child: Text(
                    s.t(
                      '重发待发消息 (${ctrl.pendingOutboxCount})',
                      'Retry Pending (${ctrl.pendingOutboxCount})',
                    ),
                  ),
                ),
              OutlinedButton(
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final svc = _serviceCtrl.text.trim();
                        if (svc.isEmpty) return;
                        final targetAccountId = acct.accountId;
                        final found = await ctrl.discoverBootstrapRelays(svc);
                        if (mounted &&
                            found.isNotEmpty &&
                            ctrl.activeAccount?.accountId == targetAccountId) {
                          _relaysCtrl.text = found.join(', ');
                          _dmRelaysCtrl.text = found.join(', ');
                        }
                      },
                child: Text(
                  widget.store.strings.t('获取推荐节点', 'Discover Relays'),
                ),
              ),
              OutlinedButton.icon(
                key: const Key('settings-scan-provision-btn'),
                onPressed: ctrl.busy
                    ? null
                    : () async {
                        final raw = await showQrScannerOrPasteDialog(
                          context: context,
                          store: widget.store,
                          title: widget.store.strings.scanProvisionBtn,
                          hintText: 'relaychat://provision?relays=wss://…&service=https://…',
                        );
                        if (!mounted || !context.mounted || raw == null) {
                          return;
                        }
                        final bundle = ProvisioningBundle.tryParse(raw);
                        if (bundle == null) {
                          showCopiedToast(
                            s.t('无效的服务器配置二维码', 'Invalid provisioning QR'),
                          );
                          return;
                        }
                        if (!context.mounted) return;
                        final review = await showProvisioningReviewDialog(
                          context: context,
                          store: widget.store,
                          bundle: bundle,
                          currentEndpoints: ctrl.endpoints,
                        );
                        if (!mounted || !review.confirmed) return;
                        final ok = await ctrl.applyProvisioningUri(
                          raw,
                          currentPin: review.currentPin,
                        );
                        if (mounted && ok) {
                          final ep = ctrl.endpoints;
                          _relaysCtrl.text = ep.relays.join(', ');
                          _dmRelaysCtrl.text = ep.dmRelays.join(', ');
                          _blossomCtrl.text = ep.blossomUrl;
                          _serviceCtrl.text = ep.serviceUrl;
                          _callCtrl.text = ep.callUrl;
                          showCopiedToast('已应用服务器一键配置');
                        }
                      },
                icon: const Icon(Icons.qr_code_scanner_rounded, size: 16),
                label: Text(widget.store.strings.scanProvisionBtn),
              ),
              OutlinedButton.icon(
                key: const Key('settings-export-provision-btn'),
                onPressed: () {
                  final bundle = ProvisioningBundle(
                    relays: _parseList(_relaysCtrl.text),
                    dmRelays: _parseList(_dmRelaysCtrl.text),
                    blossomUrl: _blossomCtrl.text.trim(),
                    serviceUrl: _serviceCtrl.text.trim(),
                    callUrl: _callCtrl.text.trim(),
                    label: acct.title,
                  );
                  setState(() => _exportedProvisionUri = bundle.toUri());
                },
                icon: const Icon(Icons.qr_code_2_rounded, size: 16),
                label: Text(widget.store.strings.exportProvisionBtn),
              ),
              if (acct.isNostr) ...[
                OutlinedButton(
                  onPressed: ctrl.busy
                      ? null
                      : () => ctrl.registerDeviceSession(),
                  child: Text(
                    ctrl.deviceSessionRegistered ? '在线通知已连接' : '连接在线通知服务',
                  ),
                ),
                OutlinedButton(
                  key: const Key('settings-publish-nip65-btn'),
                  onPressed: ctrl.busy
                      ? null
                      : () {
                          final urls = _parseList(_relaysCtrl.text);
                          ctrl.publishNip65RelayPolicy([
                            for (final u in urls)
                              RelayPolicyEntry(url: u, read: true, write: true),
                          ]);
                        },
                  child: Text(
                    widget.store.strings.t('同步服务器设置到云端', 'Publish Relay List'),
                  ),
                ),
              ],
              if (acct.isNostr && _serviceCtrl.text.trim().isNotEmpty) ...[
                OutlinedButton(
                  key: const Key('settings-sync-prefs-btn'),
                  onPressed: ctrl.busy
                      ? null
                      : () => ctrl.saveSyncedPreferences({
                          'theme': widget.store.themeMode.name,
                          'locale': widget.store.localePreference,
                          'courier_opt_in': ctrl.mesh.courierEnabled,
                        }),
                  child: Text(
                    widget.store.strings.t('同步使用偏好', 'Sync Preferences'),
                  ),
                ),
                OutlinedButton(
                  key: const Key('settings-submit-diag-btn'),
                  onPressed: ctrl.busy
                      ? null
                      : () async {
                          final recent = RelayChatDiagnosticsLog.shared
                              .recentEntries(limit: 20);
                          final summary = 'RelayChat v1.9 client health ok';
                          final entries = [
                            'mesh=${ctrl.mesh.mode}',
                            'asr=${widget.store.offlineAsrModel}',
                            ...recent,
                          ];
                          await ctrl.submitDiagnosticBundle(
                            summary: summary,
                            entries: entries,
                          );
                          final dsn = _glitchtipDsnCtrl.text.trim();
                          if (dsn.isNotEmpty) {
                            final proxyOn = ctrl.proxyUrl.trim().isNotEmpty;
                            final ok =
                                await RelayChatDiagnosticsLog.sendSentryEvent(
                                  dsn: dsn,
                                  summary: summary,
                                  entries: entries,
                                  proxyActive: proxyOn,
                                );
                            if (mounted) {
                              setState(() {
                                _sentryFeedback = ok
                                    ? s.t(
                                        '已发送脱敏诊断事件到自建 GlitchTip / Sentry',
                                        'Sent scrubbed event to GlitchTip / Sentry',
                                      )
                                    : proxyOn
                                    ? s.t(
                                        '已启用 Tor/SOCKS5 代理，已阻止直连 Sentry 以防泄露 IP',
                                        'Blocked direct Sentry upload while Tor/SOCKS5 proxy is active',
                                      )
                                    : s.t(
                                        'DSN 发送失败，请检查地址与网络',
                                        'Failed to reach GlitchTip / Sentry DSN',
                                      );
                              });
                            }
                          }
                        },
                  child: Text(s.t('发送脱敏诊断日志', 'Submit Scrubbed Diagnostics')),
                ),
              ],
              const SizedBox(height: 10),
              WeChatSwitchRow(
                key: const Key('settings-crash-opt-in-switch'),
                title: s.t(
                  '启用自建原生崩溃上报（默认关闭）',
                  'Enable Self-Hosted Native Crash Capture (Off by Default)',
                ),
                subtitle: s.t(
                  '仅发送到你下方填写的自建 GlitchTip / Sentry，支持捕获 Android NDK 与 ANR',
                  'Sends strictly scrubbed events to your DSN below (captures NDK/ANR)',
                ),
                value: widget.store.crashReportingOptIn,
                onChanged: (enabled) async {
                  final dsn = _glitchtipDsnCtrl.text.trim();
                  if (enabled &&
                      RelayChatDiagnosticsLog.parseSelfHostedDsn(dsn) == null) {
                    setState(() {
                      _sentryFeedback = s.t(
                        '请先填写有效的 https:// 自建 GlitchTip / Sentry DSN',
                        'Enter a valid https:// self-hosted GlitchTip / Sentry DSN first',
                      );
                    });
                    return;
                  }
                  await widget.store.setCrashReportingConfig(
                    optIn: enabled,
                    dsn: dsn,
                  );
                  if (mounted) {
                    setState(() {
                      _sentryFeedback = enabled
                          ? s.t(
                              '已保存并启用脱敏崩溃上报',
                              'Saved & enabled scrubbed crash reporting',
                            )
                          : s.t('已关闭崩溃上报', 'Crash reporting disabled');
                    });
                  }
                },
              ),
              const SizedBox(height: 6),
              TextField(
                key: const Key('settings-sentry-dsn-input'),
                controller: _glitchtipDsnCtrl,
                decoration: InputDecoration(
                  labelText: s.t(
                    '自建 GlitchTip / Sentry DSN（可选，默认关闭）',
                    'Self-hosted GlitchTip / Sentry DSN (optional, off by default)',
                  ),
                  hintText: 'https://<key>@glitchtip.example.org/1',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  OutlinedButton(
                    key: const Key('settings-save-sentry-dsn-btn'),
                    onPressed: () async {
                      final dsn = _glitchtipDsnCtrl.text.trim();
                      if (dsn.isNotEmpty &&
                          RelayChatDiagnosticsLog.parseSelfHostedDsn(dsn) ==
                              null) {
                        setState(() {
                          _sentryFeedback = s.t(
                            'DSN 格式无效，仅允许 https://（或本机回环测试）',
                            'Invalid DSN format (must be https://)',
                          );
                        });
                        return;
                      }
                      await widget.store.setCrashReportingConfig(
                        optIn:
                            dsn.isNotEmpty && widget.store.crashReportingOptIn,
                        dsn: dsn,
                      );
                      if (mounted) {
                        setState(() {
                          _sentryFeedback = s.t(
                            '已加密保存 DSN 设置',
                            'DSN saved securely',
                          );
                        });
                      }
                    },
                    child: Text(s.t('保存 DSN', 'Save DSN')),
                  ),
                  OutlinedButton(
                    key: const Key('settings-test-sentry-btn'),
                    onPressed: _testingSentry
                        ? null
                        : () async {
                            final dsn = _glitchtipDsnCtrl.text.trim();
                            if (RelayChatDiagnosticsLog.parseSelfHostedDsn(
                                  dsn,
                                ) ==
                                null) {
                              setState(() {
                                _sentryFeedback = s.t(
                                  '请先填写有效的 https:// DSN',
                                  'Enter a valid https:// DSN first',
                                );
                              });
                              return;
                            }
                            setState(() {
                              _testingSentry = true;
                              _sentryFeedback = null;
                            });
                            final proxyOn = ctrl.proxyUrl.trim().isNotEmpty;
                            final ok =
                                await RelayChatDiagnosticsLog.sendSentryEvent(
                                  dsn: dsn,
                                  summary: 'RelayChat GlitchTip/Sentry connectivity test',
                                  entries: const ['connectivity_test=ok'],
                                  proxyActive: proxyOn,
                                );
                            if (mounted) {
                              setState(() {
                                _testingSentry = false;
                                _sentryFeedback = ok
                                    ? s.t(
                                        '测试连接成功，服务端已接收',
                                        'Connection test succeeded',
                                      )
                                    : proxyOn
                                    ? s.t(
                                        '已启用 Tor/SOCKS5 代理，已阻止直连 Sentry 以防泄露 IP',
                                        'Blocked direct Sentry test while Tor/SOCKS5 proxy is active',
                                      )
                                    : s.t(
                                        '测试连接失败，请检查 DSN 与网络',
                                        'Connection test failed',
                                      );
                              });
                            }
                          },
                    child: Text(
                      _testingSentry
                          ? s.t('测试中…', 'Testing…')
                          : s.t('测试连接', 'Test DSN'),
                    ),
                  ),
                  OutlinedButton.icon(
                    key: const Key('settings-export-diag-btn'),
                    onPressed: () async {
                      final path = await RelayChatDiagnosticsLog.shared
                          .exportSanitizedBundle(
                            summary: 'Manual sanitized diagnostics export',
                            extraLines: [
                              'mesh=${ctrl.mesh.mode}',
                              'asr=${widget.store.offlineAsrModel}',
                              'relays=${ctrl.endpoints.relays.length}',
                            ],
                          );
                      if (mounted) {
                        setState(() {
                          _sentryFeedback = path != null
                              ? s.t(
                                  '已导出脱敏诊断文件：$path',
                                  'Exported sanitized diagnostics: $path',
                                )
                              : s.t('导出诊断文件失败', 'Failed to export diagnostics');
                        });
                      }
                    },
                    icon: const Icon(Icons.file_download_outlined, size: 15),
                    label: Text(s.t('导出脱敏日志', 'Export Scrubbed Log')),
                  ),
                ],
              ),
              if (_sentryFeedback != null) ...[
                const SizedBox(height: 6),
                Text(
                  _sentryFeedback!,
                  key: const Key('settings-sentry-feedback'),
                  style: TextStyle(fontSize: 12, color: pal.accent),
                ),
              ],
            ],
          ),
          if (_exportedProvisionUri != null) ...[
            const SizedBox(height: 14),
            Center(
              child: Column(
                children: [
                  QrCodeView(
                    key: const Key('provision-export-qr'),
                    data: _exportedProvisionUri!,
                    size: 176,
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: () {
                      Clipboard.setData(
                        ClipboardData(text: _exportedProvisionUri!),
                      );
                      showCopiedToast(
                        s.t('已复制服务器配置链接', 'Provisioning URI copied'),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded, size: 15),
                    label: Text(s.t('复制配置链接', 'Copy Provisioning Link')),
                  ),
                ],
              ),
            ),
          ],
          if (acct.isNostr && _serviceCtrl.text.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const Key('settings-push-token-input'),
                    controller: _pushTokenCtrl,
                    enableSuggestions: false,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: widget.store.strings.t(
                        '系统消息推送标识',
                        'Push Notification Token',
                      ),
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
                          final currentDev =
                              ctrl.serviceDevices
                                  .where((d) => d.current)
                                  .firstOrNull ??
                              ctrl.localDevices
                                  .where((d) => d.current)
                                  .firstOrNull;
                          final devPlatform = currentDev?.platform ?? '';
                          final pushPlatform =
                              const {'fcm', 'apns'}.contains(devPlatform)
                              ? devPlatform
                              : Platform.isIOS
                              ? 'apns'
                              : 'fcm';
                          await ctrl.registerPushToken(
                            deviceId: currentDev?.deviceId ?? 'primary-device',
                            platform: pushPlatform,
                            token: tok,
                          );
                        },
                  child: Text(widget.store.strings.t('开启推送', 'Enable Push')),
                ),
              ],
            ),
          ],
        ],
      ),
    );

    final themeCard = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: WeChatColors.indigoAccent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Icon(
                  pal.isDark
                      ? Icons.dark_mode_rounded
                      : Icons.light_mode_rounded,
                  color: Colors.white,
                  size: 16.5,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  s.appearanceTheme,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: pal.textPrimary,
                  ),
                ),
              ),
              Flexible(
                flex: 0,
                child: WeChatSegmentedControl<ThemeMode>(
                  key: const Key('me-theme-segmented'),
                  options: [
                    WeChatSegmentOption(
                      value: ThemeMode.light,
                      label: s.themeLight,
                    ),
                    WeChatSegmentOption(
                      value: ThemeMode.dark,
                      label: s.themeDark,
                    ),
                    WeChatSegmentOption(
                      value: ThemeMode.system,
                      label: s.themeSystem,
                    ),
                  ],
                  selected: widget.store.themeMode,
                  onChanged: widget.store.setThemeMode,
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Divider(height: 0.6, thickness: 0.6, color: pal.divider),
          ),
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: pal.accent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Icon(
                  Icons.palette_outlined,
                  color: Colors.white,
                  size: 16.5,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  s.t('主题风格', 'Style'),
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: pal.textPrimary,
                  ),
                ),
              ),
              Flexible(
                flex: 0,
                child: WeChatSegmentedControl<RelayChatVisualStyle>(
                  key: const Key('me-visual-style-segmented'),
                  options: [
                    for (final st in RelayChatVisualStyle.values)
                      WeChatSegmentOption<RelayChatVisualStyle>(
                        value: st,
                        label: st.shortLabel(isEnglish: s.isEnglish),
                      ),
                  ],
                  selected: widget.store.visualStyle,
                  onChanged: widget.store.setVisualStyle,
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Divider(height: 0.6, thickness: 0.6, color: pal.divider),
          ),
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: WeChatColors.blueAccent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Icon(
                  Icons.translate_rounded,
                  color: Colors.white,
                  size: 16.5,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  s.languageLabel,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: pal.textPrimary,
                  ),
                ),
              ),
              Flexible(
                flex: 0,
                child: WeChatSegmentedControl<String>(
                  key: const Key('me-locale-segmented'),
                  options: [
                    WeChatSegmentOption(value: 'zh', label: s.langZh),
                    WeChatSegmentOption(value: 'en', label: s.langEn),
                    WeChatSegmentOption(value: 'system', label: s.langSystem),
                  ],
                  selected: widget.store.localePreference,
                  onChanged: widget.store.setLocalePreference,
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Divider(height: 0.6, thickness: 0.6, color: pal.divider),
          ),
          Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: WeChatColors.orangeAccent,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Icon(
                  Icons.text_fields_rounded,
                  color: Colors.white,
                  size: 16.5,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  s.t('字体大小', 'Font Size'),
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: pal.textPrimary,
                  ),
                ),
              ),
              Flexible(
                flex: 0,
                child: WeChatSegmentedControl<double>(
                  key: const Key('me-font-scale-segmented'),
                  options: [
                    WeChatSegmentOption(value: 1.0, label: s.t('标准', 'Normal')),
                    WeChatSegmentOption(value: 1.15, label: s.t('大号', 'Large')),
                    WeChatSegmentOption(value: 1.3, label: s.t('特大', 'XL')),
                  ],
                  selected: widget.store.fontScale >= 1.25
                      ? 1.3
                      : widget.store.fontScale >= 1.1
                      ? 1.15
                      : 1.0,
                  onChanged: widget.store.setFontScale,
                ),
              ),
            ],
          ),
        ],
      ),
    );

    final logoutCard = Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      decoration: BoxDecoration(
        color: pal.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: pal.cardBorder, width: 0.8),
        boxShadow: pal.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const Key('settings-logout-btn'),
          onTap: ctrl.busy
              ? null
              : () => ctrl.logoutCurrentAccount(eraseLocalData: false),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Center(
              child: Text(
                s.t('退出登录', 'Sign Out'),
                style: TextStyle(
                  fontSize: 15.5,
                  color: pal.textPrimary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final wipeCard = Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      decoration: BoxDecoration(
        color: pal.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: pal.cardBorder, width: 0.8),
        boxShadow: pal.cardShadow,
      ),
      clipBehavior: Clip.antiAlias,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: const Key('settings-wipe-btn'),
          onTap: ctrl.busy
              ? null
              : () async {
                  final targetAccountId = acct.accountId;
                  final confirmed = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => WeChatDialog(
                      key: const Key('confirm-wipe-account-dialog'),
                      title: '确认清空本机账号数据？',
                      icon: Icons.warning_amber_rounded,
                      iconColor: WeChatColors.unreadRed,
                      maxWidth: 410,
                      content: Text(
                        '清空后，本机保存的「${acct.title}」聊天记录与账号信息将被永久删除。建议先在「聊天与账号备份」中生成备份。',
                        style: const TextStyle(
                          fontSize: 14,
                          height: 1.5,
                          color: WeChatColors.textSecondary,
                        ),
                      ),
                      actions: [
                        TextButton(
                          key: const Key('cancel-wipe-account-btn'),
                          onPressed: () => Navigator.pop(ctx, false),
                          child: Text(widget.store.strings.t('取消', 'Cancel')),
                        ),
                        FilledButton(
                          key: const Key('confirm-wipe-account-btn'),
                          style: FilledButton.styleFrom(
                            backgroundColor: WeChatColors.unreadRed,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: () => Navigator.pop(ctx, true),
                          child: Text(
                            widget.store.strings.t('确认清空', 'Confirm Wipe'),
                          ),
                        ),
                      ],
                    ),
                  );
                  if (confirmed != true ||
                      !mounted ||
                      ctrl.activeAccount?.accountId != targetAccountId) {
                    return;
                  }
                  unawaited(
                    widget.store.mediaBridge.clearBiometricPin(
                      accountId: targetAccountId,
                    ),
                  );
                  unawaited(widget.store.mediaBridge.scrubAllPickedTempFiles());
                  RelayChatDiagnosticsLog.shared.purgeAll();
                  await ctrl.logoutCurrentAccount(eraseLocalData: true);
                },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Center(
              child: Text(
                s.t('清空本机账号与聊天记录', 'Erase Local Account & Data'),
                style: const TextStyle(
                  fontSize: 15,
                  color: WeChatColors.unreadRed,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final desktopOverviewCard = Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      decoration: BoxDecoration(
        color: pal.surface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: pal.cardBorder, width: 0.7),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(26, 24, 26, 20),
            color: pal.surface,
            child: Row(
              children: [
                Container(
                  padding: EdgeInsets.zero,
                  decoration: const BoxDecoration(),
                  child: WeChatAvatar(
                    label: acct.title,
                    seed: acct.accountId,
                    imagePath: widget.store.avatarPath,
                    size: 70,
                  ),
                ),
                const SizedBox(width: 18),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        acct.title,
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                          color: pal.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        s.t(
                          '账号状态：${widget.store.userStatus ?? '正常使用中'}',
                          'Status: ${widget.store.userStatus ?? 'Active'}',
                        ),
                        style: TextStyle(
                          fontSize: 13.5,
                          color: pal.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 3.5,
                            ),
                            decoration: BoxDecoration(
                              color: pal.chipSelectedBg,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.verified_user_rounded,
                                  size: 13.5,
                                  color: WeChatColors.brandGreen,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  s.t(
                                    '端到端隐私保护已开启',
                                    'End-to-End Encryption Active',
                                  ),
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: pal.chipSelectedText,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 3.5,
                            ),
                            decoration: BoxDecoration(
                              color: pal.surfaceSubtle,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              acct.hasPin
                                  ? s.t('锁屏密码已开启', 'Vault PIN Active')
                                  : s.t('未设置锁屏密码', 'No PIN Set'),
                              style: TextStyle(
                                fontSize: 12,
                                color: pal.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Divider(height: 0.6, thickness: 0.6, color: pal.divider),
          Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t('快捷安全管理', 'Quick Security Actions'),
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: pal.textSecondary,
                  ),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    FilledButton.icon(
                      onPressed: () => setState(() {
                        _desktopSection = 'security';
                        _showSecuritySection = true;
                      }),
                      icon: const Icon(Icons.lock_outline_rounded, size: 17),
                      label: Text(
                        acct.hasPin
                            ? s.t('管理锁屏密码', 'Manage Vault PIN')
                            : s.t('设置锁屏密码', 'Set Vault PIN'),
                      ),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => setState(() {
                        _desktopSection = 'devices';
                        _showDevicesSection = true;
                      }),
                      icon: const Icon(Icons.devices_rounded, size: 17),
                      label: Text(s.t('扫码同步新设备', 'Link New Device')),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => setState(() {
                        _desktopSection = 'backup';
                        _showBackupSection = true;
                      }),
                      icon: const Icon(Icons.cloud_done_outlined, size: 17),
                      label: Text(s.t('生成换机备份', 'Export Vault Backup')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );

    Widget buildOverviewStatCard({
      required IconData icon,
      required Color accent,
      required String label,
      required String value,
      required String hint,
      required VoidCallback onTap,
    }) {
      return Container(
        decoration: BoxDecoration(
          color: pal.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: pal.cardBorder, width: 0.9),
          boxShadow: pal.cardShadow,
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: accent.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(icon, size: 20, color: accent),
                      ),
                      const Spacer(),
                      Icon(
                        Icons.chevron_right_rounded,
                        size: 18,
                        color: pal.textHint,
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Text(
                    label,
                    style: TextStyle(fontSize: 12.5, color: pal.textSecondary),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    value,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: pal.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    hint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: pal.textHint),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    final totalDevices =
        (ctrl.localDevices.length + ctrl.serviceDevices.length) == 0
        ? 1
        : ctrl.localDevices.length + ctrl.serviceDevices.length;
    final relayCount = ctrl.endpoints.relays.length;

    final desktopOverviewGrid = Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: buildOverviewStatCard(
                  icon: Icons.verified_user_rounded,
                  accent: WeChatColors.brandGreen,
                  label: s.t('锁屏与隐私保护', 'Lock & Screen Privacy'),
                  value: acct.hasPin
                      ? s.t('锁屏密码已开启', 'Vault PIN Active')
                      : s.t('未设置锁屏密码', 'No PIN Set'),
                  hint: widget.store.screenPrivacyEnabled
                      ? s.t('防偷窥与端到端加密已生效', 'Screen privacy & E2EE active')
                      : s.t('可随时设置应用锁', 'Set an app PIN anytime'),
                  onTap: () => setState(() {
                    _desktopSection = 'security';
                    _showSecuritySection = true;
                  }),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: buildOverviewStatCard(
                  icon: Icons.devices_rounded,
                  accent: WeChatColors.blueAccent,
                  label: s.t('多设备同步', 'Multi-Device Sync'),
                  value: s.t(
                    '已连接 $totalDevices 台设备',
                    '$totalDevices device(s) linked',
                  ),
                  hint: s.t(
                    '支持面对面扫码同步手机与电脑',
                    'Pair phones and desktops via QR',
                  ),
                  onTap: () => setState(() {
                    _desktopSection = 'devices';
                    _showDevicesSection = true;
                  }),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: buildOverviewStatCard(
                  icon: Icons.cloud_done_rounded,
                  accent: WeChatColors.orangeAccent,
                  label: s.t('换机与账号备份', 'Account & Vault Backup'),
                  value: ctrl.lastBackup != null
                      ? s.t('已生成最新备份', 'Backup Ready')
                      : s.t('随时一键加密导出', 'One-Tap Encrypted Export'),
                  hint: s.t(
                    '换手机时输入保护密码即可完整找回',
                    'Restore full account on any new device',
                  ),
                  onTap: () => setState(() {
                    _desktopSection = 'backup';
                    _showBackupSection = true;
                  }),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: buildOverviewStatCard(
                  icon: Icons.hub_rounded,
                  accent: WeChatColors.indigoAccent,
                  label: s.t('消息与网络节点', 'Network & Relays'),
                  value: relayCount > 0
                      ? s.t(
                          '已配置 $relayCount 个节点',
                          '$relayCount relay(s) configured',
                        )
                      : s.t('自动优化连接', 'Auto-Optimized'),
                  hint: s.t(
                    '联网自动中继 · 断网自动无网直连',
                    'Cloud relays online · BLE/LAN offline',
                  ),
                  onTap: () => setState(() {
                    _desktopSection = 'network';
                    _showAdvancedNetwork = true;
                  }),
                ),
              ),
            ],
          ),
        ],
      ),
    );

    final desktopTitle = switch (_desktopSection) {
      'profile' => s.t('编辑个人资料', 'Edit Profile'),
      'security' => s.t('账号与锁屏安全', 'Security & Vault Lock'),
      'devices' => s.t('登录设备管理', 'Linked Devices'),
      'backup' => s.t('聊天与账号备份', 'Account & Vault Backup'),
      'network' => s.t('网络与服务器设置（高级）', 'Network, Relays & Proxy'),
      'general' => s.t('语音与通用', 'General & Voice'),
      'favorites' => s.t('收藏与提醒', 'Favorites & Reminders'),
      'storage' => s.t('存储空间与缓存', 'Storage & Cache'),
      _ => s.t('个人资料与账号安全', 'Profile & Security'),
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide =
            constraints.maxWidth >= WeChatLayout.desktopSplitBreakpoint;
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
                      Container(
                        height: WeChatLayout.desktopHeaderHeight,
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: BoxDecoration(
                          color: pal.surface,
                          border: Border(
                            bottom: BorderSide(color: pal.divider, width: 0.8),
                          ),
                        ),
                        child: Row(
                          children: [
                            Text(
                              s.tabMe,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: pal.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: ListView(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          children: [
                            buildHeroProfileCard(wide: true),
                            ?accountSwitcher,
                            buildGroup1Cells(wide: true),
                            buildGroup2Cells(wide: true),
                            buildUtilityCells(wide: true),
                            logoutCard,
                            wipeCard,
                          ],
                        ),
                      ),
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
                              desktopTitle,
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
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 700),
                            child: ListView(
                              padding: const EdgeInsets.fromLTRB(
                                12,
                                18,
                                12,
                                28,
                              ),
                              children: [
                                if (_desktopSection == 'profile' &&
                                    acct.isNostr)
                                  profileEditPanel
                                else if (_desktopSection == 'security')
                                  securityPanel
                                else if (_desktopSection == 'devices')
                                  devicesPanel
                                else if (_desktopSection == 'backup')
                                  backupPanel
                                else if (_desktopSection == 'network')
                                  advancedNetworkPanel
                                else if (_desktopSection == 'general')
                                  generalVoicePanel
                                else if (_desktopSection == 'favorites')
                                  favoritesPanel
                                else if (_desktopSection == 'storage')
                                  storagePanel
                                else ...[
                                  desktopOverviewCard,
                                  themeCard,
                                  desktopOverviewGrid,
                                  if (ctrl.lastBackup != null) backupPanel,
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }

        // Mobile view: render each expandable section panel immediately
        // beneath its own cell with a smooth rotating chevron so tapping
        // never opens a disconnected panel further down the list.
        final styleLabel = switch (widget.store.visualStyle) {
          RelayChatVisualStyle.pineTeal => s.t('松墨', 'Pine'),
          RelayChatVisualStyle.signalCobalt => s.t('钴蓝', 'Cobalt'),
          RelayChatVisualStyle.warmPaper => s.t('宣纸', 'Paper'),
        };
        final localeLabel = switch (widget.store.localePreference) {
          'en' => 'English',
          'system' => s.t('系统', 'System'),
          _ => '中文',
        };
        return ColoredBox(
          color: pal.canvasBg,
          child: ListView(
            addAutomaticKeepAlives: false,
            scrollCacheExtent: const ScrollCacheExtent.pixels(240),
            padding: const EdgeInsets.only(top: 10, bottom: 28),
            children: [
              buildHeroProfileCard(wide: false),
              if (_showProfileEdit && acct.isNostr) profileEditPanel,
              ?accountSwitcher,
              WeChatCellGroup(
                children: [
                  WeChatCell(
                    key: const Key('me-general-voice-cell'),
                    icon: Icons.graphic_eq_rounded,
                    iconColor: WeChatColors.brandGreen,
                    title: s.t('语音与通用', 'General & Voice'),
                    subtitle: generalVoiceSubtitle,
                    expanded: _showGeneralVoiceSection,
                    onTap: () {
                      setState(
                        () => _showGeneralVoiceSection =
                            !_showGeneralVoiceSection,
                      );
                      if (_showGeneralVoiceSection) {
                        unawaited(widget.store.refreshAsrStatus());
                      }
                    },
                  ),
                ],
              ),
              if (_showGeneralVoiceSection) generalVoicePanel,
              WeChatCellGroup(
                children: [
                  WeChatCell(
                    key: const Key('me-appearance-cell'),
                    icon: Icons.palette_outlined,
                    iconColor: WeChatColors.indigoAccent,
                    title: s.t('外观与语言', 'Appearance & Language'),
                    valueText: '$styleLabel · $localeLabel',
                    expanded: _showAppearanceSection,
                    onTap: () => setState(
                      () => _showAppearanceSection = !_showAppearanceSection,
                    ),
                  ),
                ],
              ),
              if (_showAppearanceSection) themeCard,
              WeChatCellGroup(
                children: [
                  WeChatCell(
                    key: const Key('me-security-cell'),
                    icon: Icons.lock_outline_rounded,
                    iconColor: WeChatColors.brandGreen,
                    title: s.t('账号与锁屏安全', 'Security & Vault Lock'),
                    valueText: acct.hasPin
                        ? s.t('锁屏已开启', 'PIN Enabled')
                        : s.t('未设置密码', 'No PIN'),
                    expanded: _showSecuritySection,
                    onTap: () => setState(
                      () => _showSecuritySection = !_showSecuritySection,
                    ),
                  ),
                ],
              ),
              if (_showSecuritySection) securityPanel,
              WeChatCellGroup(
                children: [
                  WeChatCell(
                    key: const Key('me-devices-cell'),
                    icon: Icons.devices_rounded,
                    iconColor: WeChatColors.blueAccent,
                    title: s.t('登录设备管理', 'Linked Devices'),
                    subtitle: s.t(
                      '扫码同步手机或电脑登录',
                      'Pair another phone or desktop via QR',
                    ),
                    expanded:
                        _showDevicesSection ||
                        ctrl.lastDevicePairingToken != null,
                    onTap: () => setState(
                      () => _showDevicesSection = !_showDevicesSection,
                    ),
                  ),
                ],
              ),
              if (_showDevicesSection || ctrl.lastDevicePairingToken != null)
                devicesPanel,
              WeChatCellGroup(
                children: [
                  WeChatCell(
                    key: const Key('me-backup-cell'),
                    icon: Icons.cloud_done_rounded,
                    iconColor: WeChatColors.orangeAccent,
                    title: s.t('聊天与账号备份', 'Account & Vault Backup'),
                    subtitle: s.t(
                      '换机前生成备份，避免账号丢失',
                      'Export encrypted recovery bundle',
                    ),
                    expanded: _showBackupSection || ctrl.lastBackup != null,
                    onTap: () => setState(
                      () => _showBackupSection = !_showBackupSection,
                    ),
                  ),
                ],
              ),
              if (_showBackupSection || ctrl.lastBackup != null) backupPanel,
              buildGroup2Cells(wide: false),
              if (_showAdvancedNetwork) advancedNetworkPanel,
              WeChatCellGroup(
                children: [
                  WeChatCell(
                    key: const Key('me-favorites-cell'),
                    icon: Icons.star_rounded,
                    iconColor: pal.meshAmber,
                    title: s.t('收藏与提醒', 'Favorites & Reminders'),
                    subtitle: s.t(
                      '${ctrl.starredMessageIds.length} 条收藏 · ${ctrl.scheduledReminders.length + ctrl.dueReminders.length} 个提醒',
                      '${ctrl.starredMessageIds.length} starred · ${ctrl.scheduledReminders.length + ctrl.dueReminders.length} reminder(s)',
                    ),
                    expanded: _showFavoritesSection,
                    onTap: () {
                      setState(
                        () => _showFavoritesSection = !_showFavoritesSection,
                      );
                      if (_showFavoritesSection) {
                        unawaited(_refreshFavorites());
                      }
                    },
                  ),
                ],
              ),
              if (_showFavoritesSection) favoritesPanel,
              WeChatCellGroup(
                children: [
                  WeChatCell(
                    key: const Key('me-storage-cell'),
                    icon: Icons.storage_rounded,
                    iconColor: pal.accent,
                    title: s.t('存储空间与缓存', 'Storage & Cache'),
                    subtitle: s.t(
                      '查看各会话媒体占用并一键清理缓存',
                      'Inspect per-chat media cache and reclaim space',
                    ),
                    expanded: _showStorageSection,
                    onTap: () {
                      setState(
                        () => _showStorageSection = !_showStorageSection,
                      );
                      if (_showStorageSection) {
                        unawaited(_refreshStorageBreakdown());
                      }
                    },
                  ),
                ],
              ),
              if (_showStorageSection) storagePanel,
              logoutCard,
              wipeCard,
            ],
          ),
        );
      },
    );
  }
}
