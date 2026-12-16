import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_native/relaychat_native.dart';

import 'src/chats_view.dart';
import 'src/cohere_transcribe_nano.dart';
import 'src/contacts_view.dart';
import 'src/crash_diagnostics.dart';
import 'src/lock_screen.dart';
import 'src/nearby_view.dart';
import 'src/onboarding_screen.dart';
import 'src/security_dialogs.dart';
import 'src/settings_view.dart';
import 'src/store.dart';
import 'src/wechat_controls.dart';
import 'src/wechat_theme.dart';

export 'src/cohere_transcribe_nano.dart';
export 'src/crash_diagnostics.dart';
export 'src/l10n.dart';
export 'src/livekit_bridge.dart';
export 'src/lock_screen.dart';
export 'src/qr_code_view.dart';
export 'src/store.dart';
export 'src/ui_asset_cache.dart';
export 'src/wechat_controls.dart';
export 'src/wechat_theme.dart';

String _joinPath(String base, String leaf) {
  final sep = Platform.pathSeparator;
  final trimmed = base.replaceAll(RegExp(r'[/\\]+$'), '');
  return '$trimmed$sep$leaf';
}

String? _sanitizePathCandidate(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  for (var i = 0; i < trimmed.length; i++) {
    if (trimmed.codeUnitAt(i) < 0x20 || trimmed.codeUnitAt(i) == 0x7F) {
      return null;
    }
  }
  final segments = trimmed.split(RegExp(r'[/\\]+'));
  if (segments.contains('..')) return null;
  return trimmed;
}

Future<String> _resolveVaultDirectory(
  RelayChatMediaHostBridge mediaBridge,
) async {
  final envDir = _sanitizePathCandidate(
    const String.fromEnvironment('RELAYCHAT_DATA_DIR'),
  );
  if (envDir != null) return envDir;
  final rtEnv = _sanitizePathCandidate(
    Platform.environment['RELAYCHAT_DATA_DIR'],
  );
  if (rtEnv != null) return rtEnv;

  final hostDir = _sanitizePathCandidate(await mediaBridge.getVaultDirectory());
  if (hostDir != null) {
    return hostDir;
  }

  if (Platform.isAndroid) {
    // Fallback only if host channel is absent; avoid cache subdirectories.
    final tmp = Directory.systemTemp.path;
    final idx = tmp.indexOf('/cache');
    if (idx > 0) {
      return '${tmp.substring(0, idx)}/no_backup/relaychat';
    }
    return '${Directory.systemTemp.parent.path}/files/relaychat';
  }
  if (Platform.isIOS) {
    final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
    return _joinPath(home, 'Library/Application Support/RelayChat');
  }
  if (Platform.isWindows) {
    final appData =
        Platform.environment['APPDATA'] ?? Directory.systemTemp.path;
    return _joinPath(appData, 'RelayChat');
  }
  if (Platform.isMacOS) {
    final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
    return _joinPath(home, 'Library/Application Support/RelayChat');
  }
  final xdg = _sanitizePathCandidate(Platform.environment['XDG_DATA_HOME']);
  if (xdg != null) return _joinPath(xdg, 'relaychat');
  final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
  return _joinPath(home, '.local/share/relaychat');
}

/// Launches the full multi-plane RelayChat application backed by the persistent
/// Worker Isolate FFI bridge (`WorkerIsolateEngineGateway`) and encrypted SQLite vault.
Future<void> runRelayChatApp({
  RelayChatEngineGateway? gatewayOverride,
  String? dataDir,
}) async {
  await runZonedGuarded(
    () async {
      WidgetsFlutterBinding.ensureInitialized();
      RelayChatDiagnosticsLog.installGlobalHandlers();
      runApp(
        RelayChatRootApp(gatewayOverride: gatewayOverride, dataDir: dataDir),
      );
    },
    (Object error, StackTrace stack) {
      RelayChatDiagnosticsLog.shared.recordCrash('run_zoned', error, stack);
    },
  );
}

class RelayChatRootApp extends StatefulWidget {
  const RelayChatRootApp({
    super.key,
    this.gatewayOverride,
    this.dataDir,
    this.cohereNanoServiceOverride,
  });

  final RelayChatEngineGateway? gatewayOverride;
  final String? dataDir;
  final CohereTranscribeNanoService? cohereNanoServiceOverride;

  @override
  State<RelayChatRootApp> createState() => _RelayChatRootAppState();
}

class _RelayChatRootAppState extends State<RelayChatRootApp> {
  RelayChatEngineGateway? _gateway;
  RelayChatController? _controller;
  RelayChatStore? _store;
  String? _bootError;
  bool _ownsGateway = false;
  bool _booting = false;

  @override
  void initState() {
    super.initState();
    // Issue #56: Cap Flutter GPU image texture cache on mobile (48 MiB / 120 images)
    // to reduce memory pressure, GC pauses, and Android LMK / iOS Jetsam kills.
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      final cache = PaintingBinding.instance.imageCache;
      if (cache.maximumSizeBytes > (48 << 20)) {
        cache.maximumSizeBytes = 48 << 20;
      }
      if (cache.maximumSize > 120) {
        cache.maximumSize = 120;
      }
    }
    unawaited(_boot());
  }

  Future<void> _boot() async {
    if (_booting) return;
    _booting = true;
    if (mounted && _bootError != null) {
      setState(() => _bootError = null);
    }
    RelayChatEngineGateway? gw;
    RelayChatController? ctrl;
    RelayChatStore? store;
    var ownsGateway = false;
    try {
      final mediaBridge = RelayChatMediaHostBridge();
      unawaited(mediaBridge.setScreenPrivacy(enabled: true));
      final isMobileHost = !kIsWeb && (Platform.isAndroid || Platform.isIOS);
      final vaultKek = widget.gatewayOverride == null
          ? await mediaBridge.getOrCreateVaultKek()
          : null;
      // Fail-closed on mobile (Alert #10): never write an unwrapped plaintext
      // `vault.key` if the OS hardware Keystore / Keychain KEK is unavailable.
      if (widget.gatewayOverride == null &&
          isMobileHost &&
          (vaultKek == null || vaultKek.trim().isEmpty)) {
        throw StateError(
          'Hardware Keystore/Keychain unavailable; refusing to open unencrypted mobile vault.',
        );
      }
      final vaultDir =
          widget.dataDir ??
          (widget.gatewayOverride == null
              ? await _resolveVaultDirectory(mediaBridge)
              : null);
      if (vaultDir != null) {
        RelayChatDiagnosticsLog.shared.attachStorageDir(vaultDir);
      }
      gw =
          widget.gatewayOverride ??
          await WorkerIsolateEngineGateway.open(
            dataDir: vaultDir!,
            vaultKekBase64: vaultKek,
            requireKek: isMobileHost,
          );
      ownsGateway = widget.gatewayOverride == null;
      ctrl = RelayChatController(gw);
      store = RelayChatStore(
        ctrl,
        mediaBridge: mediaBridge,
        cohereNanoService: widget.cohereNanoServiceOverride,
      );
      await ctrl.initialize();
      if (!mounted) {
        store.dispose();
        await ctrl.dispose();
        if (ownsGateway) await gw.close();
        return;
      }
      setState(() {
        _ownsGateway = ownsGateway;
        _gateway = gw;
        _controller = ctrl;
        _store = store;
      });
    } catch (e) {
      store?.dispose();
      if (ctrl != null) {
        await ctrl.dispose().catchError((Object _) {});
      }
      if (ownsGateway && gw != null) {
        await gw.close().catchError((Object _) {});
      }
      if (mounted) {
        setState(() => _bootError = e.toString());
      }
    } finally {
      _booting = false;
    }
  }

  @override
  void dispose() {
    _store?.dispose();
    unawaited(_controller?.dispose() ?? Future<void>.value());
    if (_ownsGateway) {
      unawaited(_gateway?.close() ?? Future<void>.value());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget buildApp(
      ThemeMode mode,
      RelayChatVisualStyle style,
      double fontScale,
    ) => MaterialApp(
      title: '微联 RelayChat',
      debugShowCheckedModeBanner: false,
      theme: buildWeChatTheme(brightness: Brightness.light, visualStyle: style),
      darkTheme: buildWeChatTheme(
        brightness: Brightness.dark,
        visualStyle: style,
      ),
      themeMode: mode,
      scrollBehavior: const _RelayChatScrollBehavior(),
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        final effective = (mq.textScaler.scale(1.0) * fontScale).clamp(
          0.9,
          1.45,
        );
        return MediaQuery(
          data: mq.copyWith(textScaler: TextScaler.linear(effective)),
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: _bootError != null
          ? Scaffold(
              appBar: AppBar(title: const Text('启动遇到问题')),
              body: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.error_outline,
                        size: 48,
                        color: WeChatColors.unreadRed,
                      ),
                      const SizedBox(height: 12),
                      SelectableText('服务暂时未能启动：\n$_bootError'),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        key: const Key('boot-retry-btn'),
                        onPressed: () => unawaited(_boot()),
                        icon: const Icon(Icons.refresh),
                        label: const Text('重新启动'),
                      ),
                    ],
                  ),
                ),
              ),
            )
          : _store == null
          ? const Scaffold(
              backgroundColor: WeChatColors.canvasBg,
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 30,
                      height: 30,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.8,
                        color: WeChatColors.brandGreen,
                      ),
                    ),
                    SizedBox(height: 14),
                    Text(
                      '正在安全启动微联…',
                      style: TextStyle(
                        fontSize: 13.5,
                        color: WeChatColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : RelayChatAdaptiveShell(store: _store!),
    );

    if (_store == null) {
      return buildApp(ThemeMode.light, RelayChatVisualStyle.pineTeal, 1.0);
    }
    return ListenableBuilder(
      listenable: Listenable.merge([
        _store!.themeModeListenable,
        _store!.visualStyleListenable,
        _store!.fontScaleListenable,
      ]),
      builder: (context, _) =>
          buildApp(_store!.themeMode, _store!.visualStyle, _store!.fontScale),
    );
  }
}

class _RelayChatScrollBehavior extends MaterialScrollBehavior {
  const _RelayChatScrollBehavior();

  @override
  Widget buildOverscrollIndicator(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) {
    if (getPlatform(context) == TargetPlatform.android) {
      return StretchingOverscrollIndicator(
        axisDirection: details.direction,
        clipBehavior: details.decorationClipBehavior ?? Clip.hardEdge,
        child: child,
      );
    }
    return child;
  }
}

/// Authentic WeChat 4-tab shell (`消息 · 通讯录 · 发现 · 我`) with a dark `#2E2E2E`
/// left icon bar on desktop and classic bottom navigation bar on mobile.
class RelayChatAdaptiveShell extends StatefulWidget {
  const RelayChatAdaptiveShell({super.key, required this.store});

  final RelayChatStore store;

  @override
  State<RelayChatAdaptiveShell> createState() => _RelayChatAdaptiveShellState();
}

class _RelayChatAdaptiveShellState extends State<RelayChatAdaptiveShell>
    with WidgetsBindingObserver {
  int _tabIndex = 0;
  bool _addingAccount = false;
  bool _privacyCurtainActive = false;
  StreamSubscription<String>? _deepLinkSub;
  String? _pendingDeepLink;
  bool _deepLinkDialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.store.addListener(_drainPendingDeepLink);
    _deepLinkSub = widget.store.mediaBridge.deepLinks.listen(_handleDeepLink);
    unawaited(_checkInitialDeepLink());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _checkPendingCrashReport();
    });
  }

  void _checkPendingCrashReport() {
    unawaited(() async {
      final crash = await RelayChatDiagnosticsLog.shared
          .takePendingCrashReport();
      if (crash == null || !mounted) return;
      final s = widget.store.strings;
      final errText = (crash['error'] ?? '').toString();
      final src = (crash['source'] ?? 'app').toString();
      final submit = await showDialog<bool>(
        context: context,
        builder: (ctx) => WeChatDialog(
          key: const Key('crash-recovery-dialog'),
          title: s.t('检测到上次异常退出', 'Previous Crash Detected'),
          icon: Icons.bug_report_outlined,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t(
                  '微联默认绝不自动上传日志。你可以选择将脱敏后的错误摘要提交到你的服务器以帮助排查问题：',
                  'RelayChat never uploads logs automatically. You may optionally submit a scrubbed error summary to your server:',
                ),
                style: TextStyle(
                  fontSize: 13,
                  color: WeChatColors.of(ctx).textSecondary,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: WeChatColors.of(ctx).surfaceSubtle,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '[$src] $errText',
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: WeChatTypography.mono(
                    fontSize: 11.5,
                    color: WeChatColors.of(ctx).textPrimary,
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(s.t('忽略', 'Ignore')),
            ),
            FilledButton(
              key: const Key('crash-recovery-submit-btn'),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(s.t('提交脱敏摘要', 'Submit Scrubbed Summary')),
            ),
          ],
        ),
      );
      if (submit == true && mounted) {
        final stack = (crash['stack'] is List)
            ? (crash['stack'] as List).map((e) => e.toString()).toList()
            : const <String>[];
        unawaited(
          widget.store.controller.submitDiagnosticBundle(
            summary: 'Crash [$src]: $errText',
            entries: [
              ...stack,
              ...RelayChatDiagnosticsLog.shared.recentEntries(limit: 12),
            ],
          ),
        );
      }
    }());
  }

  void _drainPendingDeepLink() {
    final uri = _pendingDeepLink;
    if (uri == null || _deepLinkDialogOpen || !mounted) return;
    final acct = widget.store.controller.activeAccount;
    if (acct == null || acct.locked) return;
    _pendingDeepLink = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_handleDeepLink(uri));
      }
    });
  }

  Future<void> _checkInitialDeepLink() async {
    final initial = await widget.store.mediaBridge.getInitialDeepLink();
    if (initial != null && mounted) {
      await _handleDeepLink(initial);
    }
  }

  Future<void> _handleDeepLink(String rawUri) async {
    // Issue #44: Notification tap deep-routing (`relaychat://open?conversation=<id>`).
    final openUri = Uri.tryParse(rawUri.trim());
    if (openUri != null &&
        openUri.scheme.toLowerCase() == 'relaychat' &&
        openUri.host.toLowerCase() == 'open') {
      final convId = openUri.queryParameters['conversation']?.trim() ?? '';
      if (convId.isEmpty || !mounted) return;
      final ctrl = widget.store.controller;
      final acct = ctrl.activeAccount;
      if (acct == null || acct.locked) {
        _pendingDeepLink = rawUri;
        return;
      }
      if (ctrl.allConversations.any((c) => c.conversationId == convId)) {
        setState(() => _tabIndex = 0);
        await ctrl.selectConversation(convId);
      }
      return;
    }
    final parsed = RelayChatDeepLink.tryParse(rawUri);
    if (parsed == null || !mounted) return;
    // Block loopback destinations (including localhost., *.localhost, expanded IPv6
    // [0:0:0:0:0:0:0:1], and IPv4-mapped [::ffff:127.0.0.1]) in external mobile
    // provisioning/invite deep links (Round-2 #6 / Round-3 #3).
    if (!kIsWeb &&
        (Platform.isAndroid || Platform.isIOS) &&
        parsed.provisioning != null &&
        provisioningHasMobileLoopback(parsed.provisioning!)) {
      return;
    }
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    if (acct == null || acct.locked || _deepLinkDialogOpen) {
      // Queue until onboarding finishes or the PIN lock screen is unlocked.
      _pendingDeepLink = rawUri;
      return;
    }
    final s = widget.store.strings;
    _deepLinkDialogOpen = true;
    var confirmed = false;
    String? provPin;
    try {
      if (parsed.provisioning != null) {
        final inviteActionSummary = parsed.kind == DeepLinkKind.invite
            ? (parsed.targetId.isNotEmpty
                  ? s.t(
                      '附加动作：添加好友「${parsed.displayName.isNotEmpty ? parsed.displayName : WeChatFormatters.shortId(parsed.targetId)}」',
                      'Also adds contact "${parsed.displayName.isNotEmpty ? parsed.displayName : WeChatFormatters.shortId(parsed.targetId)}"',
                    )
                  : parsed.channelId.isNotEmpty
                  ? s.t(
                      '附加动作：加入频道「${parsed.displayName.isNotEmpty ? parsed.displayName : parsed.channelId}」',
                      'Also joins channel "${parsed.displayName.isNotEmpty ? parsed.displayName : parsed.channelId}"',
                    )
                  : null)
            : null;
        final review = await showProvisioningReviewDialog(
          context: context,
          store: widget.store,
          bundle: parsed.provisioning!,
          currentEndpoints: ctrl.endpoints,
          isEmbeddedInInvite: parsed.kind == DeepLinkKind.invite,
          extraInviteSummary: inviteActionSummary,
        );
        confirmed = review.confirmed;
        provPin = review.currentPin;
      } else {
        confirmed =
            (await showDialog<bool>(
              context: context,
              builder: (ctx) => WeChatDialog(
                key: const Key('deeplink-confirm-dialog'),
                title: switch (parsed.kind) {
                  DeepLinkKind.provision => s.t(
                    '应用服务器配置',
                    'Apply Server Configuration',
                  ),
                  DeepLinkKind.addContact => s.t(
                    '添加链接中的好友',
                    'Add Contact from Link',
                  ),
                  DeepLinkKind.joinChannel => s.t(
                    '加入公开频道',
                    'Join Public Channel',
                  ),
                  DeepLinkKind.invite => s.t(
                    '接受微联邀请',
                    'Accept RelayChat Invite',
                  ),
                },
                icon: Icons.link_rounded,
                iconColor: WeChatColors.of(ctx).accent,
                content: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: SingleChildScrollView(
                    child: Text(
                      switch (parsed.kind) {
                        DeepLinkKind.provision => '',
                        DeepLinkKind.addContact => s.t(
                          '添加好友「${parsed.displayName.isNotEmpty ? parsed.displayName : WeChatFormatters.shortId(parsed.targetId)}」到通讯录？',
                          'Add contact "${parsed.displayName.isNotEmpty ? parsed.displayName : WeChatFormatters.shortId(parsed.targetId)}"?',
                        ),
                        DeepLinkKind.joinChannel => s.t(
                          '加入公开讨论频道「${parsed.displayName.isNotEmpty ? parsed.displayName : parsed.targetId}」？',
                          'Join public channel "${parsed.displayName.isNotEmpty ? parsed.displayName : parsed.targetId}"?',
                        ),
                        DeepLinkKind.invite
                            when parsed.groupTitle.isNotEmpty &&
                                parsed.targetId.isEmpty =>
                          s.t(
                            '「${parsed.groupTitle}」仅提供群名，不能用于入群。请向管理员索取限时群邀请码。',
                            'A name alone cannot grant admission to ${parsed.groupTitle}. Ask an admin for a timed invite code.',
                          ),
                        DeepLinkKind.invite => s.t(
                          '应用邀请链接：${parsed.targetId.isNotEmpty ? "添加好友「${parsed.displayName.isNotEmpty ? parsed.displayName : WeChatFormatters.shortId(parsed.targetId)}」" : "加入频道「${parsed.displayName.isNotEmpty ? parsed.displayName : parsed.channelId}」"}？',
                          'Accept invite: ${parsed.targetId.isNotEmpty ? "add ${parsed.displayName.isNotEmpty ? parsed.displayName : WeChatFormatters.shortId(parsed.targetId)}" : "join ${parsed.displayName.isNotEmpty ? parsed.displayName : parsed.channelId}"}?',
                        ),
                      },
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.5,
                        color: WeChatColors.of(ctx).textSecondary,
                      ),
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(s.t('取消', 'Cancel')),
                  ),
                  FilledButton(
                    key: const Key('deeplink-confirm-btn'),
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(s.t('确认', 'Confirm')),
                  ),
                ],
              ),
            )) ==
            true;
      }
      if (!confirmed || !mounted || ctrl.isAccountLocked) return;
      switch (parsed.kind) {
        case DeepLinkKind.provision:
          await ctrl.applyProvisioningUri(rawUri, currentPin: provPin);
        case DeepLinkKind.addContact:
          await ctrl.addOrUpdateContact(
            plane: parsed.plane,
            externalId: parsed.targetId,
            name: parsed.displayName.isEmpty ? null : parsed.displayName,
          );
          if (mounted) setState(() => _tabIndex = 1);
        case DeepLinkKind.joinChannel:
          await ctrl.createConversation(
            plane: 'nostr',
            cryptoSuite: 'public',
            kind: 'channel',
            title: parsed.displayName,
            invitees: parsed.targetId.isEmpty ? const [] : [parsed.targetId],
          );
          if (mounted) setState(() => _tabIndex = 0);
        case DeepLinkKind.invite:
          if (parsed.groupTitle.isNotEmpty && parsed.targetId.isEmpty) return;
          if (parsed.provisioning != null) {
            if (!await ctrl.applyProvisioningUri(
              parsed.provisioning!.toUri(),
              currentPin: provPin,
            )) {
              return;
            }
          }
          if (parsed.targetId.isNotEmpty) {
            await ctrl.addOrUpdateContact(
              plane: parsed.plane,
              externalId: parsed.targetId,
              name: parsed.displayName.isEmpty ? null : parsed.displayName,
            );
            await ctrl.createConversation(
              plane: parsed.plane,
              cryptoSuite: parsed.plane == 'relaymesh' ? 'noise' : 'nip17',
              kind: 'direct',
              title: parsed.displayName,
              invitees: [parsed.targetId],
            );
            if (mounted) setState(() => _tabIndex = 0);
          } else if (parsed.channelId.isNotEmpty) {
            await ctrl.createConversation(
              plane: 'nostr',
              cryptoSuite: 'public',
              kind: 'channel',
              title: parsed.displayName,
              invitees: [parsed.channelId],
            );
            if (mounted) setState(() => _tabIndex = 0);
          }
      }
    } finally {
      _deepLinkDialogOpen = false;
      _drainPendingDeepLink();
    }
  }

  @override
  void dispose() {
    widget.store.removeListener(_drainPendingDeepLink);
    unawaited(_deepLinkSub?.cancel() ?? Future<void>.value());
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    widget.store.handleMemoryPressure();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) widget.store.holdMeshPtt(false);
    final shouldShield =
        widget.store.screenPrivacyEnabled && state != AppLifecycleState.resumed;
    if (shouldShield != _privacyCurtainActive && mounted) {
      setState(() => _privacyCurtainActive = shouldShield);
    }
    final isBackgrounded =
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached;
    if (isBackgrounded) {
      final acct = widget.store.controller.activeAccount;
      if (_addingAccount && acct != null && acct.hasPin && mounted) {
        setState(() => _addingAccount = false);
      }
      unawaited(widget.store.mediaBridge.stopAudioPlayback());
      unawaited(widget.store.setAppBackgrounded(true));
      unawaited(widget.store.controller.handleAppBackgroundedAutoLock());
    } else if (state == AppLifecycleState.resumed) {
      unawaited(widget.store.setAppBackgrounded(false));
    }
  }

  Widget _buildDesktopSidebar(
    BuildContext context,
    RelayChatController ctrl,
    AccountSummary acct,
  ) {
    final s = widget.store.strings;
    final health = ctrl.relayHealth;
    final statusDotColor = health.isConnected
        ? WeChatColors.brandGreenBright
        : health.status == 'connecting'
        ? WeChatColors.orangeAccent
        : WeChatColors.desktopRailIcon;
    final statusLabel = health.isConnected
        ? '${s.relayConnected} (${health.connected}/${health.total})'
        : health.status == 'connecting'
        ? s.relayConnecting
        : s.relayOffline;
    final hasQuarantine = ctrl.quarantinedPeers.isNotEmpty;
    final items = <(int, IconData, IconData, String, int, bool)>[
      (
        0,
        Icons.chat_bubble_outline_rounded,
        Icons.chat_bubble_rounded,
        s.tabChats,
        ctrl.totalUnreadCount,
        false,
      ),
      (
        1,
        Icons.contacts_outlined,
        Icons.contacts_rounded,
        s.tabContacts,
        0,
        hasQuarantine,
      ),
      (
        2,
        Icons.explore_outlined,
        Icons.explore_rounded,
        s.tabDiscover,
        0,
        ctrl.mesh.enabled,
      ),
      (
        3,
        Icons.person_outline_rounded,
        Icons.person_rounded,
        s.tabMe,
        0,
        false,
      ),
    ];

    final pal = WeChatColors.of(context);
    return Container(
      width: 68,
      decoration: BoxDecoration(
        color: pal.railBg,
        border: Border(right: BorderSide(color: pal.railBorder, width: 0.7)),
      ),
      child: Material(
        color: Colors.transparent,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 18),
          child: Column(
            children: [
              GestureDetector(
                onTap: () => setState(() => _tabIndex = 3),
                child: Tooltip(
                  key: const Key('desktop-relay-health-tooltip'),
                  message: '${acct.title} · $statusLabel',
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      WeChatAvatar(
                        label: acct.title,
                        seed: acct.accountId,
                        imagePath: widget.store.avatarPath,
                        size: 38,
                      ),
                      Positioned(
                        right: -3,
                        bottom: -3,
                        child: Container(
                          key: const Key('relay-health-dot'),
                          width: 11,
                          height: 11,
                          decoration: BoxDecoration(
                            color: statusDotColor,
                            shape: BoxShape.circle,
                            border: Border.all(color: pal.railBg, width: 1.8),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 22),
              for (final (idx, icon, activeIcon, label, unread, dot) in items)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    vertical: 3,
                    horizontal: 6,
                  ),
                  child: InkWell(
                    key: Key('nav-tab-$idx'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => setState(() => _tabIndex = idx),
                    child: Container(
                      width: 56,
                      height: 50,
                      decoration: BoxDecoration(
                        color: _tabIndex == idx
                            ? pal.railActiveBg
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Icon(
                                _tabIndex == idx ? activeIcon : icon,
                                size: 21.5,
                                color: _tabIndex == idx
                                    ? pal.accent
                                    : pal.railIcon,
                              ),
                              if (unread > 0)
                                Positioned(
                                  right: -8,
                                  top: -5,
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: WeChatColors.unreadRed,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      unread > 99 ? '99+' : '$unread',
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 10,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                )
                              else if (dot)
                                Positioned(
                                  right: -3,
                                  top: -2,
                                  child: Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      color: idx == 2
                                          ? pal.meshAmber
                                          : WeChatColors.unreadRed,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 3),
                          Text(
                            label,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: _tabIndex == idx
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: _tabIndex == idx
                                  ? pal.accent
                                  : pal.railIcon,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              const Spacer(),
              IconButton(
                key: const Key('desktop-theme-toggle-btn'),
                tooltip: Theme.of(context).brightness == Brightness.dark
                    ? s.t('切换浅色模式', 'Switch to Light Mode')
                    : s.t('切换深色模式', 'Switch to Dark Mode'),
                onPressed: () {
                  final next = Theme.of(context).brightness == Brightness.dark
                      ? ThemeMode.light
                      : ThemeMode.dark;
                  widget.store.setThemeMode(next);
                },
                icon: Icon(
                  Theme.of(context).brightness == Brightness.dark
                      ? Icons.light_mode_outlined
                      : Icons.dark_mode_outlined,
                  size: 20,
                  color: pal.railIcon,
                ),
              ),
              if (acct.hasPin)
                IconButton(
                  key: const Key('appbar-lock-vault-btn'),
                  tooltip: s.lockScreen,
                  onPressed: ctrl.busy ? null : ctrl.lockCurrentAccount,
                  icon: Icon(Icons.lock_outline, size: 20, color: pal.railIcon),
                ),
              IconButton(
                tooltip: s.t('刷新消息', 'Refresh Messages'),
                onPressed: (ctrl.busy || ctrl.isSyncing)
                    ? null
                    : ctrl.refreshAll,
                icon: Icon(Icons.sync, size: 20, color: pal.railIcon),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWeChatBottomBar(BuildContext context, RelayChatController ctrl) {
    final s = widget.store.strings;
    final pal = WeChatColors.of(context);
    final hasQuarantine = ctrl.quarantinedPeers.isNotEmpty;
    final items = <(int, IconData, IconData, String, int, bool)>[
      (
        0,
        Icons.chat_bubble_outline_rounded,
        Icons.chat_bubble_rounded,
        s.tabChats,
        ctrl.totalUnreadCount,
        false,
      ),
      (
        1,
        Icons.contacts_outlined,
        Icons.contacts_rounded,
        s.tabContacts,
        0,
        hasQuarantine,
      ),
      (
        2,
        Icons.explore_outlined,
        Icons.explore_rounded,
        s.tabDiscover,
        0,
        ctrl.mesh.enabled,
      ),
      (
        3,
        Icons.person_outline_rounded,
        Icons.person_rounded,
        s.tabMe,
        0,
        false,
      ),
    ];

    return Material(
      color: pal.chromeBg,
      child: Container(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: pal.divider, width: 0.6)),
        ),
        child: SafeArea(
          top: false,
          child: SizedBox(
            height: 60,
            child: Row(
              children: [
                for (final (idx, icon, activeIcon, label, unread, dot) in items)
                  Expanded(
                    child: InkWell(
                      key: Key('nav-tab-$idx'),
                      onTap: () {
                        if (_tabIndex != idx) {
                          WeChatPlatform.selectionHaptic();
                          setState(() => _tabIndex = idx);
                        }
                      },
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: _tabIndex == idx
                                  ? pal.chipSelectedBg
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Icon(
                                  _tabIndex == idx ? activeIcon : icon,
                                  size: 23,
                                  color: _tabIndex == idx
                                      ? pal.accent
                                      : pal.textPrimary,
                                ),
                                if (unread > 0)
                                  Positioned(
                                    right: -10,
                                    top: -5,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: WeChatColors.unreadRed,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Text(
                                        unread > 99 ? '99+' : '$unread',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                  )
                                else if (dot)
                                  Positioned(
                                    right: -3,
                                    top: -2,
                                    child: Container(
                                      width: 8,
                                      height: 8,
                                      decoration: BoxDecoration(
                                        color: idx == 2
                                            ? WeChatColors.brandGreen
                                            : WeChatColors.unreadRed,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            label,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: _tabIndex == idx
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: _tabIndex == idx
                                  ? WeChatColors.brandGreen
                                  : pal.textSecondary,
                            ),
                          ),
                        ],
                      ),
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
  Widget build(
    BuildContext context,
  ) => ValueListenableBuilder<RelayChatShellSlice>(
    valueListenable: widget.store.shellListenable,
    builder: (context, _, _) {
      final ctrl = widget.store.controller;
      final acct = ctrl.activeAccount;
      if (acct == null || _addingAccount) {
        return OnboardingScreen(
          store: widget.store,
          onCancelAddAccount: acct != null
              ? () => setState(() => _addingAccount = false)
              : null,
        );
      }

      if (acct.locked) {
        return RelayChatLockScreen(
          store: widget.store,
          onAddAnotherAccount: () => setState(() => _addingAccount = true),
        );
      }

      final body = switch (_tabIndex) {
        0 => ChatsView(store: widget.store),
        1 => ContactsView(
          store: widget.store,
          onJumpToChats: () => setState(() => _tabIndex = 0),
        ),
        2 => NearbyView(
          store: widget.store,
          onJumpToChats: () => setState(() => _tabIndex = 0),
        ),
        _ => SettingsView(
          store: widget.store,
          onAddAnotherAccount: () => setState(() => _addingAccount = true),
          onJumpToChats: () => setState(() => _tabIndex = 0),
        ),
      };

      final bannerText = ctrl.errorMessage;
      final incomingCall = ctrl.incomingCall;

      final pal = WeChatColors.of(context);
      final overlayStyle = pal.isDark
          ? SystemUiOverlayStyle.light.copyWith(
              statusBarColor: Colors.transparent,
              systemNavigationBarColor: Colors.transparent,
              systemNavigationBarIconBrightness: Brightness.light,
            )
          : SystemUiOverlayStyle.dark.copyWith(
              statusBarColor: Colors.transparent,
              systemNavigationBarColor: Colors.transparent,
              systemNavigationBarIconBrightness: Brightness.dark,
            );

      return Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => widget.store.recordUserActivity(),
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: overlayStyle,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final useRail = constraints.maxWidth >= 860;
              final inMobileChatRoom =
                  !useRail &&
                  _tabIndex == 0 &&
                  ctrl.selectedConversation != null;

              final s = widget.store.strings;
              final mobileTitle = switch (_tabIndex) {
                0 =>
                  ctrl.totalUnreadCount > 0
                      ? '${s.appTitle} (${ctrl.totalUnreadCount})'
                      : s.appTitle,
                1 => s.tabContacts,
                2 => s.tabDiscover,
                _ => s.tabMe,
              };

              final callerName = incomingCall == null
                  ? ''
                  : WeChatFormatters.peerDisplayName(
                      incomingCall.callerPubkey,
                      ctrl.peers,
                      myExternalId: acct.primaryExternalId,
                    );

              final contentStack = Column(
                children: [
                  if (incomingCall != null)
                    Container(
                      key: const Key('incoming-call-banner'),
                      color: const Color(0xFF1F242D),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          WeChatAvatar(
                            label: callerName,
                            seed: incomingCall.callerPubkey,
                            size: 36,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  callerName,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                    fontSize: 15,
                                  ),
                                ),
                                Text(
                                  incomingCall.video
                                      ? s.t(
                                          '邀请你进行视频通话',
                                          'Incoming encrypted video call',
                                        )
                                      : s.t(
                                          '邀请你进行语音通话',
                                          'Incoming encrypted audio call',
                                        ),
                                  style: const TextStyle(
                                    color: Color(0xFFB2B2B2),
                                    fontSize: 12.5,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          TextButton(
                            key: const Key('decline-incoming-call-btn'),
                            style: TextButton.styleFrom(
                              foregroundColor: WeChatColors.unreadRed,
                            ),
                            onPressed: () => ctrl.declineIncomingCall(),
                            child: Text(s.t('挂断', 'Decline')),
                          ),
                          const SizedBox(width: 6),
                          FilledButton.icon(
                            key: const Key('accept-incoming-call-btn'),
                            onPressed: () async {
                              await ctrl.acceptIncomingCall();
                              if (mounted) setState(() => _tabIndex = 0);
                            },
                            icon: const Icon(Icons.call, size: 16),
                            label: Text(s.t('接听', 'Answer')),
                          ),
                        ],
                      ),
                    ),
                  ValueListenableBuilder<int>(
                    valueListenable: widget.store.statusListenable,
                    builder: (context, _, _) {
                      if (!widget.store.isDeviceCompromised) {
                        return const SizedBox.shrink();
                      }
                      return Container(
                        key: const Key('device-compromised-banner'),
                        color: pal.bannerWarnBg,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 6,
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.gpp_maybe_outlined,
                              size: 18,
                              color: WeChatColors.orangeAccent,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                s.t(
                                  '安全警告：检测到设备可能存在 Root/越狱、调试器或注入框架，请谨慎使用敏感密钥。',
                                  'Security warning: Root/jailbreak, debugger, or hooking framework detected on this device.',
                                ),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: pal.textPrimary,
                                ),
                              ),
                            ),
                            TextButton(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed:
                                  widget.store.dismissDeviceSecurityWarning,
                              child: Text(s.t('忽略', 'Dismiss')),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                  if (bannerText != null)
                    Container(
                      color: pal.bannerErrorBg,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 6,
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.info_outline,
                            size: 17,
                            color: WeChatColors.unreadRed,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              s.friendlyError(bannerText),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                color: pal.textPrimary,
                              ),
                            ),
                          ),
                          TextButton(
                            style: TextButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              foregroundColor: Theme.of(context)
                                  .colorScheme
                                  .secondary,
                            ),
                            onPressed: ctrl.clearNotifications,
                            child: Text(s.t('知道了', 'Dismiss')),
                          ),
                        ],
                      ),
                    ),
                  Expanded(child: body),
                ],
              );

              Widget wrapWithPrivacyCurtain(Widget child) {
                if (!_privacyCurtainActive) return child;
                return Stack(
                  children: [
                    child,
                    Positioned.fill(
                      child: AbsorbPointer(
                        child: ColoredBox(
                          key: const Key('app-privacy-curtain'),
                          color: pal.canvasBg,
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.shield_outlined,
                                  size: 42,
                                  color: pal.accent,
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  s.appTitle,
                                  style: TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w700,
                                    color: pal.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  s.t('隐私保护已开启', 'Privacy Shield Active'),
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color: pal.textSecondary,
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
              }

              if (useRail) {
                return wrapWithPrivacyCurtain(
                  Scaffold(
                    backgroundColor: pal.canvasBg,
                    body: Row(
                      children: [
                        _buildDesktopSidebar(context, ctrl, acct),
                        Expanded(child: contentStack),
                      ],
                    ),
                  ),
                );
              }

              final canSystemPop = !inMobileChatRoom && _tabIndex == 0;
              return wrapWithPrivacyCurtain(
                PopScope(
                  canPop: canSystemPop,
                  onPopInvokedWithResult: (didPop, _) {
                    if (didPop) return;
                    if (inMobileChatRoom) {
                      WeChatPlatform.selectionHaptic();
                      unawaited(ctrl.selectConversation(null));
                    } else if (_tabIndex != 0) {
                      WeChatPlatform.selectionHaptic();
                      setState(() => _tabIndex = 0);
                    }
                  },
                  child: Scaffold(
                    backgroundColor: pal.canvasBg,
                    appBar: (inMobileChatRoom || _tabIndex == 3)
                        ? null
                        : AppBar(
                            title: Text(mobileTitle),
                            bottom: PreferredSize(
                              preferredSize: const Size.fromHeight(0.6),
                              child: Divider(
                                height: 0.6,
                                thickness: 0.6,
                                color: pal.divider,
                              ),
                            ),
                            actions: [
                              if (acct.hasPin)
                                IconButton(
                                  key: const Key('appbar-lock-vault-btn'),
                                  tooltip: s.lockScreen,
                                  onPressed: ctrl.busy
                                      ? null
                                      : ctrl.lockCurrentAccount,
                                  icon: const Icon(
                                    Icons.lock_outline,
                                    size: 21,
                                  ),
                                ),
                              IconButton(
                                tooltip: s.refresh,
                                onPressed: (ctrl.busy || ctrl.isSyncing)
                                    ? null
                                    : ctrl.refreshAll,
                                icon: const Icon(Icons.sync, size: 21),
                              ),
                            ],
                          ),
                    body: SafeArea(
                      top: inMobileChatRoom || _tabIndex == 3,
                      bottom: false,
                      child: contentStack,
                    ),
                    bottomNavigationBar: inMobileChatRoom
                        ? null
                        : _buildWeChatBottomBar(context, ctrl),
                  ),
                ),
              );
            },
          ),
        ),
      );
    },
  );
}
