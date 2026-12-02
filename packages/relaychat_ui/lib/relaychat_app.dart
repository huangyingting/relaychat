import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';
import 'package:relaychat_native/relaychat_native.dart';

import 'src/chats_view.dart';
import 'src/contacts_view.dart';
import 'src/lock_screen.dart';
import 'src/nearby_view.dart';
import 'src/onboarding_screen.dart';
import 'src/settings_view.dart';
import 'src/store.dart';

export 'src/lock_screen.dart';
export 'src/qr_code_view.dart';
export 'src/store.dart';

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

Future<String> _resolveVaultDirectory(RelayChatMediaHostBridge mediaBridge) async {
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
  WidgetsFlutterBinding.ensureInitialized();
  runApp(RelayChatRootApp(gatewayOverride: gatewayOverride, dataDir: dataDir));
}

class RelayChatRootApp extends StatefulWidget {
  const RelayChatRootApp({super.key, this.gatewayOverride, this.dataDir});

  final RelayChatEngineGateway? gatewayOverride;
  final String? dataDir;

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
      gw =
          widget.gatewayOverride ??
          await WorkerIsolateEngineGateway.open(
            dataDir: widget.dataDir ?? await _resolveVaultDirectory(mediaBridge),
          );
      ownsGateway = widget.gatewayOverride == null;
      ctrl = RelayChatController(gw);
      store = RelayChatStore(ctrl, mediaBridge: mediaBridge);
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
    final seed = const Color(0xFF0F6B58);
    const cjkEmojiFallback = <String>[
      'Noto Sans CJK SC',
      'PingFang SC',
      'Microsoft YaHei',
      'Droid Sans Fallback',
      'DejaVu Sans',
      'Noto Color Emoji',
    ];
    return MaterialApp(
      title: 'RelayChat',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.light,
        ),
        fontFamilyFallback: cjkEmojiFallback,
        useMaterial3: true,
      ),
      darkTheme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
        ),
        fontFamilyFallback: cjkEmojiFallback,
        useMaterial3: true,
      ),
      home: _bootError != null
          ? Scaffold(
              appBar: AppBar(title: const Text('RelayChat 启动异常')),
              body: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SelectableText('无法加载原生加密引擎：\n$_bootError'),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        key: const Key('boot-retry-btn'),
                        onPressed: () => unawaited(_boot()),
                        icon: const Icon(Icons.refresh),
                        label: const Text('重试加载引擎'),
                      ),
                    ],
                  ),
                ),
              ),
            )
          : _store == null
          ? const Scaffold(body: Center(child: CircularProgressIndicator()))
          : RelayChatAdaptiveShell(store: _store!),
    );
  }
}

/// Adaptive 4-tab Material 3 shell (`聊天 / 附近 / 联系人 / 设置`).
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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      final acct = widget.store.controller.activeAccount;
      if (_addingAccount && acct != null && acct.hasPin && mounted) {
        setState(() => _addingAccount = false);
      }
      unawaited(widget.store.mediaBridge.stopAudioPlayback());
      unawaited(widget.store.controller.handleAppBackgroundedAutoLock());
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.store,
    builder: (context, _) {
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
        1 => NearbyView(
          store: widget.store,
          onJumpToChats: () => setState(() => _tabIndex = 0),
        ),
        2 => ContactsView(
          store: widget.store,
          onJumpToChats: () => setState(() => _tabIndex = 0),
        ),
        _ => SettingsView(
          store: widget.store,
          onAddAnotherAccount: () => setState(() => _addingAccount = true),
        ),
      };

      final bannerText = ctrl.errorMessage ?? ctrl.statusMessage;
      final isError = ctrl.errorMessage != null;
      final incomingCall = ctrl.incomingCall;

      return LayoutBuilder(
        builder: (context, constraints) {
          final useRail = constraints.maxWidth >= 860;
          final compactBar = constraints.maxWidth < 520;
          return Scaffold(
            appBar: AppBar(
              title: Text(
                'RelayChat · ${acct.title}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              actions: [
                if (acct.isRemoteSigner)
                  compactBar
                      ? const Tooltip(
                          message: 'NIP-46 Bunker',
                          child: Padding(
                            padding: EdgeInsets.symmetric(horizontal: 6),
                            child: Icon(Icons.vpn_key_outlined, size: 18),
                          ),
                        )
                      : const Padding(
                          padding: EdgeInsets.only(right: 8),
                          child: Chip(
                            visualDensity: VisualDensity.compact,
                            avatar: Icon(Icons.vpn_key_outlined, size: 16),
                            label: Text('NIP-46 Bunker'),
                          ),
                        ),
                if (ctrl.mesh.enabled)
                  compactBar
                      ? Tooltip(
                          message: 'Mesh: ${ctrl.mesh.mode}',
                          child: const Padding(
                            padding: EdgeInsets.symmetric(horizontal: 6),
                            child: Icon(Icons.radar, size: 18),
                          ),
                        )
                      : Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: Chip(
                            visualDensity: VisualDensity.compact,
                            avatar: const Icon(Icons.radar, size: 16),
                            label: Text('Mesh: ${ctrl.mesh.mode}'),
                          ),
                        ),
                if (acct.hasPin)
                  IconButton(
                    key: const Key('appbar-lock-vault-btn'),
                    tooltip: '立即锁定加密保险箱',
                    onPressed: ctrl.busy ? null : ctrl.lockCurrentAccount,
                    icon: const Icon(Icons.lock_outline),
                  ),
                IconButton(
                  tooltip: '同步最新快照',
                  onPressed: ctrl.busy ? null : ctrl.refreshAll,
                  icon: const Icon(Icons.sync),
                ),
              ],
            ),
            body: Column(
              children: [
                if (incomingCall != null)
                  MaterialBanner(
                    key: const Key('incoming-call-banner'),
                    backgroundColor: Theme.of(context)
                        .colorScheme
                        .tertiaryContainer,
                    leading: Icon(
                      incomingCall.video
                          ? Icons.videocam_outlined
                          : Icons.ring_volume_outlined,
                    ),
                    content: Text(
                      '收到端到端加密${incomingCall.video ? '视频' : '语音'}来电 · '
                      '来自 ${incomingCall.callerPubkey.runes.length > 14 ? '${String.fromCharCodes(incomingCall.callerPubkey.runes.take(14))}…' : incomingCall.callerPubkey}',
                    ),
                    actions: [
                      TextButton(
                        key: const Key('decline-incoming-call-btn'),
                        onPressed: () => ctrl.declineIncomingCall(),
                        child: const Text('拒接'),
                      ),
                      FilledButton.icon(
                        key: const Key('accept-incoming-call-btn'),
                        onPressed: () async {
                          await ctrl.acceptIncomingCall();
                          if (mounted) setState(() => _tabIndex = 0);
                        },
                        icon: const Icon(Icons.call),
                        label: const Text('接听'),
                      ),
                    ],
                  ),
                if (bannerText != null)
                  MaterialBanner(
                    backgroundColor: isError
                        ? Theme.of(context).colorScheme.errorContainer
                        : Theme.of(context).colorScheme.secondaryContainer,
                    content: Text(bannerText),
                    actions: [
                      TextButton(
                        onPressed: ctrl.clearNotifications,
                        child: const Text('知道了'),
                      ),
                    ],
                  ),
                Expanded(
                  child: useRail
                      ? Row(
                          children: [
                            NavigationRail(
                              selectedIndex: _tabIndex,
                              onDestinationSelected: (i) =>
                                  setState(() => _tabIndex = i),
                              labelType: NavigationRailLabelType.all,
                              destinations: [
                                NavigationRailDestination(
                                  icon: ctrl.totalUnreadCount > 0
                                      ? Badge.count(
                                          count: ctrl.totalUnreadCount,
                                          child: const Icon(
                                            Icons.chat_outlined,
                                          ),
                                        )
                                      : const Icon(Icons.chat_outlined),
                                  selectedIcon: ctrl.totalUnreadCount > 0
                                      ? Badge.count(
                                          count: ctrl.totalUnreadCount,
                                          child: const Icon(Icons.chat),
                                        )
                                      : const Icon(Icons.chat),
                                  label: const Text('聊天'),
                                ),
                                const NavigationRailDestination(
                                  icon: Icon(Icons.radar_outlined),
                                  selectedIcon: Icon(Icons.radar),
                                  label: Text('附近'),
                                ),
                                const NavigationRailDestination(
                                  icon: Icon(Icons.contacts_outlined),
                                  selectedIcon: Icon(Icons.contacts),
                                  label: Text('联系人'),
                                ),
                                const NavigationRailDestination(
                                  icon: Icon(Icons.settings_outlined),
                                  selectedIcon: Icon(Icons.settings),
                                  label: Text('设置'),
                                ),
                              ],
                            ),
                            const VerticalDivider(width: 1),
                            Expanded(child: body),
                          ],
                        )
                      : body,
                ),
              ],
            ),
            bottomNavigationBar: useRail
                ? null
                : NavigationBar(
                    selectedIndex: _tabIndex,
                    onDestinationSelected: (i) => setState(() => _tabIndex = i),
                    destinations: [
                      NavigationDestination(
                        icon: ctrl.totalUnreadCount > 0
                            ? Badge.count(
                                count: ctrl.totalUnreadCount,
                                child: const Icon(Icons.chat_outlined),
                              )
                            : const Icon(Icons.chat_outlined),
                        selectedIcon: ctrl.totalUnreadCount > 0
                            ? Badge.count(
                                count: ctrl.totalUnreadCount,
                                child: const Icon(Icons.chat),
                              )
                            : const Icon(Icons.chat),
                        label: '聊天',
                      ),
                      const NavigationDestination(
                        icon: Icon(Icons.radar_outlined),
                        selectedIcon: Icon(Icons.radar),
                        label: '附近',
                      ),
                      const NavigationDestination(
                        icon: Icon(Icons.contacts_outlined),
                        selectedIcon: Icon(Icons.contacts),
                        label: '联系人',
                      ),
                      const NavigationDestination(
                        icon: Icon(Icons.settings_outlined),
                        selectedIcon: Icon(Icons.settings),
                        label: '设置',
                      ),
                    ],
                  ),
          );
        },
      );
    },
  );
}
