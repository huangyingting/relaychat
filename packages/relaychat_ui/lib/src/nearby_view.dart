import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'lora_serial_panel.dart';
import 'offline_map.dart';
import 'qr_code_view.dart';
import 'security_dialogs.dart';
import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

/// WeChat-style `发现` (Discover) screen: one-switch nearby offline chat,
/// clean QR business card, nearby people list, and collapsed advanced options.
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
  final _loraEncodeCtrl = TextEditingController();
  final _loraIngestCtrl = TextEditingController();
  LoraEncodedFrame? _lastLoraFrame;
  bool _bindNostrInQr = true;
  bool _showQrPanel = false;
  bool _showAdvancedMesh = false;
  bool _shownMeshPermissionRationale = false;
  String? _loadedAccountId;
  Map<String, dynamic>? _radio;
  Future<void> _radioStatus() async {
    final status = await widget.store.bleBridge.getBleRadioStatus();
    if (mounted) setState(() => _radio = status);
  }

  @override
  void dispose() {
    _verifyQrInputCtrl.clear();
    _peerUdpCtrl.dispose();
    _verifyQrInputCtrl.dispose();
    _loraEncodeCtrl.dispose();
    _loraIngestCtrl.dispose();
    super.dispose();
  }

  List<String> _parsePeers() => _peerUdpCtrl.text
      .split(RegExp(r'[\s,]+'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);

  Future<void> _openSosBroadcastDialog(BuildContext context) async {
    final s = widget.store.strings;
    final ctrl = widget.store.controller;
    double? gpsAccuracyM;
    final payload = await showDialog<(String, double?, double?, double?)?>(
      context: context,
      builder: (ctx) =>
          DialogResourceScope<
            (
              TextEditingController,
              TextEditingController,
              TextEditingController,
            )
          >(
            create: () => (
              TextEditingController(),
              TextEditingController(),
              TextEditingController(),
            ),
            dispose: (r) {
              r.$1.dispose();
              r.$2.dispose();
              r.$3.dispose();
            },
            builder: (ctx, ctrls) {
              final (noteCtrl, latCtrl, lonCtrl) = ctrls;
              return WeChatDialog(
                key: const Key('sos-broadcast-dialog'),
                title: s.t('发送 SOS 紧急求救广播', 'Send SOS Emergency Broadcast'),
                icon: Icons.sos_rounded,
                iconColor: WeChatColors.unreadRed,
                maxWidth: 420,
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      s.t(
                        '将通过附近蓝牙/局域网多跳广播签名求救信息（可选附上离线经纬度坐标）：',
                        'Broadcasts a signed multi-hop SOS alert to nearby BLE/LAN peers (optional offline coordinates):',
                      ),
                      style: TextStyle(
                        fontSize: 13,
                        color: WeChatColors.of(ctx).textSecondary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const Key('sos-note-input'),
                      controller: noteCtrl,
                      decoration: InputDecoration(
                        labelText: s.t('紧急情况说明', 'Emergency note'),
                        hintText: s.t(
                          '例如：需要饮用水或医疗援助',
                          'e.g. Need medical assistance',
                        ),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const Key('sos-lat-input'),
                            controller: latCtrl,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                              signed: true,
                            ),
                            decoration: InputDecoration(
                              labelText: s.t('纬度（可选）', 'Latitude (opt)'),
                              hintText: '37.7749',
                              isDense: true,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            key: const Key('sos-lon-input'),
                            controller: lonCtrl,
                            keyboardType: const TextInputType.numberWithOptions(
                              decimal: true,
                              signed: true,
                            ),
                            decoration: InputDecoration(
                              labelText: s.t('经度（可选）', 'Longitude (opt)'),
                              hintText: '-122.4194',
                              isDense: true,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        key: const Key('sos-gps-btn'),
                        icon: const Icon(Icons.my_location_rounded, size: 16),
                        label: Text(
                          s.t('获取离线 GPS 坐标', 'Fill Offline GPS'),
                          style: const TextStyle(fontSize: 12.5),
                        ),
                        onPressed: () async {
                          final loc = await widget.store.mediaBridge
                              .getOfflineLocation();
                          if (!ctx.mounted) return;
                          if (loc != null) {
                            latCtrl.text = loc.lat.toStringAsFixed(5);
                            lonCtrl.text = loc.lon.toStringAsFixed(5);
                            gpsAccuracyM = loc.accuracyM;
                          } else {
                            ScaffoldMessenger.of(ctx).showSnackBar(
                              SnackBar(
                                content: Text(
                                  s.t(
                                    '无法获取 GPS 定位，可手动填写坐标',
                                    'Offline GPS unavailable; enter coordinates manually',
                                  ),
                                ),
                              ),
                            );
                          }
                        },
                      ),
                    ),
                  ],
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(s.t('取消', 'Cancel')),
                  ),
                  FilledButton.icon(
                    key: const Key('sos-confirm-send-btn'),
                    style: FilledButton.styleFrom(
                      backgroundColor: WeChatColors.unreadRed,
                    ),
                    onPressed: () {
                      final lat = double.tryParse(latCtrl.text.trim());
                      final lon = double.tryParse(lonCtrl.text.trim());
                      Navigator.pop(ctx, (
                        noteCtrl.text.trim(),
                        (lat != null && lon != null) ? lat : null,
                        (lat != null && lon != null) ? lon : null,
                        (lat != null && lon != null) ? gpsAccuracyM : null,
                      ));
                    },
                    icon: const Icon(Icons.sos_rounded, size: 16),
                    label: Text(s.t('立即广播 SOS', 'Broadcast SOS')),
                  ),
                ],
              );
            },
          ),
    );
    if (payload == null || !mounted) return;
    final sent = await ctrl.sendMeshSos(
      note: payload.$1,
      lat: payload.$2,
      lon: payload.$3,
      accuracyM: payload.$4,
    );
    if (mounted && sent != null) {
      widget.onJumpToChats();
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.store.meshPeersListenable,
      widget.store.conversationsListenable,
      widget.store.statusListenable,
    ]),
    builder: (context, _) => _buildContent(context),
  );

  Widget _buildContent(BuildContext context) {
    final s = widget.store.strings;
    final pal = WeChatColors.of(context);
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    final acctId = acct?.accountId;
    if (_loadedAccountId != acctId) {
      _loadedAccountId = acctId;
      _verifyQrInputCtrl.clear();
      _peerUdpCtrl.clear();
      _loraEncodeCtrl.clear();
      _loraIngestCtrl.clear();
      _lastLoraFrame = null;
      _showQrPanel = false;
      _showAdvancedMesh = false;
    }
    final mesh = ctrl.mesh;
    final meshPeers = ctrl.peers
        .where((p) => p.plane == 'relaymesh' || p.plane == 'bitchat')
        .toList(growable: false);
    final nearbyTotal = mesh.nearbyPeerCount > meshPeers.length
        ? mesh.nearbyPeerCount
        : meshPeers.length;
    final quarantined = ctrl.quarantinedPeers;
    final showQrDetail =
        _showQrPanel ||
        ctrl.lastMeshQr != null ||
        ctrl.identityBindings.isNotEmpty;

    final quarantineBanner = quarantined.isEmpty
        ? null
        : Container(
            key: const Key('quarantine-alert-card'),
            margin: const EdgeInsets.fromLTRB(12, 4, 12, 10),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: pal.bannerWarnBg,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: pal.bannerWarnBorder),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(
                      Icons.gpp_maybe_rounded,
                      color: WeChatColors.unreadRed,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        s.t(
                          '安全警报：以下节点加密密钥发生突变（可能存在中间人冒充攻击或设备重装），请核对指纹后再决定',
                          'Security Alert: Peer identity keys changed (possible MITM or reinstall). Verify fingerprints first.',
                        ),
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 13.5,
                          color: WeChatColors.unreadRed,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                for (final qp in quarantined)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        WeChatAvatar(label: qp.displayName, size: 36),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                qp.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                              Text(
                                WeChatFormatters.shortId(
                                  qp.fingerprint ?? qp.externalId,
                                ),
                                style: WeChatTypography.mono(
                                  fontSize: 11,
                                  color: pal.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        FilledButton(
                          key: Key('quarantine-block-${qp.peerId}'),
                          style: FilledButton.styleFrom(
                            backgroundColor: WeChatColors.unreadRed,
                            foregroundColor: Colors.white,
                          ),
                          onPressed: ctrl.busy
                              ? null
                              : () => ctrl.resolveQuarantinedPeer(
                                  peerId: qp.peerId,
                                  reverifyAndTrust: false,
                                ),
                          child: Text(widget.store.strings.t('拉黑', 'Block')),
                        ),
                        const SizedBox(width: 6),
                        OutlinedButton(
                          key: Key('quarantine-trust-${qp.peerId}'),
                          onPressed: ctrl.busy
                              ? null
                              : () async {
                                  final ok = await showQuarantineReverifyDialog(
                                    context: context,
                                    store: widget.store,
                                    peer: qp,
                                  );
                                  if (ok && mounted) {
                                    await ctrl.resolveQuarantinedPeer(
                                      peerId: qp.peerId,
                                      reverifyAndTrust: true,
                                    );
                                  }
                                },
                          child: Text(
                            widget.store.strings.t('确认是本人', 'Verify Identity'),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          );

    final primaryCells = WeChatCellGroup(
      children: [
        WeChatCell(
          icon: Icons.wifi_tethering_rounded,
          iconColor: WeChatColors.brandGreen,
          title: s.t('附近无网畅聊', 'Offline Nearby Mesh'),
          subtitle: mesh.enabled
              ? s.t(
                  '已开启 · 附近共有 $nearbyTotal 人',
                  'Active · $nearbyTotal nearby peer(s)',
                )
              : s.t('没网也能和身边人直连', 'Direct BLE/LAN chat without internet'),
          showChevron: false,
          trailing: WeChatSwitch(
            key: const Key('mesh-quick-toggle-switch'),
            value: mesh.enabled,
            onChanged: ctrl.busy
                ? null
                : (on) async {
                    if (on &&
                        (Platform.isAndroid || Platform.isIOS) &&
                        !_shownMeshPermissionRationale) {
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => WeChatDialog(
                          key: const Key('permission-rationale-dialog'),
                          title: s.t('附近无网权限说明', 'Nearby Offline Permission'),
                          icon: Icons.bluetooth_searching_rounded,
                          content: Text(
                            s.t(
                              '开启「附近无网畅聊」需要蓝牙与附近设备权限，仅用于与身边好友加密直连，微联绝不采集或上传位置信息。',
                              'Offline Nearby Mesh uses Bluetooth/Nearby Devices strictly for local encrypted peer-to-peer chat. Location is never tracked or uploaded.',
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: Text(s.t('暂不开启', 'Not Now')),
                            ),
                            FilledButton(
                              key: const Key(
                                'permission-rationale-confirm-btn',
                              ),
                              onPressed: () => Navigator.pop(ctx, true),
                              child: Text(s.t('知道了，继续', 'Continue')),
                            ),
                          ],
                        ),
                      );
                      if (ok != true || !mounted) return;
                      _shownMeshPermissionRationale = true;
                    }
                    await widget.store.setMeshMode(
                      on ? 'foreground' : 'off',
                      peerUdpAddrs: _parsePeers(),
                    );
                  },
          ),
        ),
        WeChatCell(
          key: const Key('open-nearby-public-channel'),
          icon: Icons.groups_rounded,
          iconColor: WeChatColors.orangeAccent,
          title: s.t('附近大家聊', 'Nearby Public Channel'),
          subtitle: s.t('进入身边的公开群聊广场', 'Join local broadcast square'),
          onTap: ctrl.busy
              ? null
              : () async {
                  final targetAccountId = ctrl.activeAccount?.accountId;
                  final conv = await ctrl.createConversation(
                    plane: 'relaymesh',
                    cryptoSuite: 'public',
                    kind: 'channel',
                    title: s.t('附近大家聊', 'Nearby Public'),
                  );
                  if (mounted &&
                      conv != null &&
                      ctrl.activeAccount?.accountId == targetAccountId) {
                    widget.onJumpToChats();
                  }
                },
        ),
        WeChatCell(
          key: const Key('walkie-talkie-cell'),
          icon: Icons.record_voice_over_rounded,
          iconColor: WeChatColors.blueAccent,
          title: s.t('对讲机自动外放', 'Walkie-Talkie Auto-Play'),
          subtitle: s.t(
            '收到新语音时自动通过扬声器播放（适合户外/巡检）',
            'Auto-play incoming voice notes on speaker for field use',
          ),
          showChevron: false,
          trailing: WeChatSwitch(
            key: const Key('walkie-talkie-switch'),
            value: widget.store.walkieTalkieEnabled,
            onChanged: (v) => widget.store.setWalkieTalkieEnabled(v),
          ),
        ),
        WeChatCell(
          key: const Key('send-mesh-sos-btn'),
          icon: Icons.sos_rounded,
          iconColor: WeChatColors.unreadRed,
          title: s.t('发送 SOS 紧急求救广播', 'Send SOS Emergency Broadcast'),
          subtitle: s.t(
            '无网环境下向附近多跳广播签名求救与可选坐标',
            'Broadcast signed multi-hop SOS alert + optional offline coordinates',
          ),
          onTap: ctrl.busy ? null : () => _openSosBroadcastDialog(context),
        ),
        WeChatCell(
          key: const Key('discover-offline-map'),
          icon: Icons.map_outlined,
          iconColor: pal.accent,
          title: s.t('离线地图与轨迹', 'Offline map and tracks'),
          subtitle: s.t(
            '本地 GeoJSON / GPX，不上传位置',
            'Local GeoJSON / GPX, no location upload',
          ),
          onTap: () => showOfflineMap(context, widget.store),
        ),
      ],
    );

    final radarBanner = !mesh.enabled
        ? null
        : Container(
            margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: pal.isDark
                  ? const Color(0xFF2A2112)
                  : const Color(0xFFFFF7E6),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: pal.meshAmber.withValues(alpha: 0.45),
                width: 0.7,
              ),
            ),
            child: Row(
              children: [
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: pal.meshAmber,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '附近无网雷达扫描中 · 局域网自动发现已开启 · 附近共有 $nearbyTotal 位微联好友',
                    style: TextStyle(
                      fontSize: 13,
                      color: pal.chipSelectedText,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          );

    final qrActionCells = WeChatCellGroup(
      children: [
        WeChatCell(
          key: const Key('generate-mesh-qr-btn'),
          icon: Icons.qr_code_2_rounded,
          iconColor: WeChatColors.blueAccent,
          title: s.t('我的面对面二维码', 'My Face-to-Face QR Card'),
          subtitle: s.t('让身边的朋友扫一扫添加我', 'Let nearby friends scan to add me'),
          selected: showQrDetail && !_showAdvancedMesh,
          onTap: ctrl.busy
              ? null
              : () async {
                  setState(() => _showQrPanel = true);
                  await ctrl.generateMeshIdentityQr(
                    includeNostrBinding: _bindNostrInQr,
                  );
                },
        ),
        WeChatCell(
          key: const Key('discover-scan-friend-cell'),
          icon: Icons.qr_code_scanner_rounded,
          iconColor: WeChatColors.brandGreen,
          title: s.t('扫一扫加身边好友', 'Scan Nearby Friend QR'),
          subtitle: s.t('扫码或输入口令添加身边好友', 'Scan or paste a friend QR code'),
          onTap: () => setState(() => _showQrPanel = !_showQrPanel),
        ),
      ],
    );

    final qrDetailPanel = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      padding: const EdgeInsets.all(20),
      child: LayoutBuilder(
        builder: (context, panelConstraints) {
          final twoCol =
              panelConstraints.maxWidth >= 540 && ctrl.lastMeshQr != null;
          final qrCard = ctrl.lastMeshQr == null
              ? const SizedBox.shrink()
              : Container(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
                  decoration: BoxDecoration(
                    color: pal.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: pal.cardBorder, width: 0.7),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          WeChatAvatar(
                            label: acct?.title ?? '我',
                            seed: acctId,
                            size: 38,
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  acct?.title ?? '我的名片',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    color: pal.textPrimary,
                                  ),
                                ),
                                Text(
                                  '面对面安全二维码名片',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: pal.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: WeChatColors.cardBorder,
                            width: 0.7,
                          ),
                        ),
                        child: QrCodeView(
                          key: const Key('mesh-identity-qr-matrix'),
                          data: ctrl.lastMeshQr!,
                          size: 162,
                        ),
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        onPressed: () => widget.store.mediaBridge
                            .copySensitiveToClipboard(ctrl.lastMeshQr!),
                        icon: const Icon(Icons.copy, size: 15),
                        label: Text(
                          widget.store.strings.t('复制名片口令', 'Copy Card Code'),
                        ),
                      ),
                    ],
                  ),
                );

          final scanAndBindings = Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '扫码或输入名片口令添加好友',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: WeChatColors.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '当面互扫二维码后，无论有网还是无网都能自动安全互通。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: WeChatColors.textSecondary,
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('verify-mesh-qr-input'),
                      controller: _verifyQrInputCtrl,
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: widget.store.strings.t(
                          '粘贴朋友的名片口令',
                          'Paste Friend Card Code',
                        ),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.outlined(
                    tooltip: widget.store.strings.t('扫一扫二维码', 'Scan QR Code'),
                    onPressed: ctrl.busy
                        ? null
                        : () async {
                            final targetAccountId =
                                ctrl.activeAccount?.accountId;
                            final raw = await showQrScannerOrPasteDialog(
                              context: context,
                              store: widget.store,
                              title: '扫一扫朋友二维码',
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
                  FilledButton(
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
                    child: Text(widget.store.strings.t('确认添加', 'Confirm Add')),
                  ),
                ],
              ),
              if (ctrl.identityBindings.isNotEmpty) ...[
                const Divider(height: 22),
                Text(
                  '已当面互认的好友 (${ctrl.identityBindings.length})',
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: WeChatColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 4),
                for (final b in ctrl.identityBindings)
                  ListTile(
                    key: Key('identity-binding-tile-${b.bindingId}'),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.verified_rounded,
                      color: WeChatColors.brandGreen,
                      size: 18,
                    ),
                    title: Text(
                      '好友账号 ${WeChatFormatters.shortId(b.nostrPubkey)}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      widget.store.strings.t(
                        '已完成当面扫码互认，有网无网自动互通',
                        'Verified in person — auto-bridges online & offline',
                      ),
                    ),
                    trailing: OutlinedButton(
                      key: Key('revoke-binding-${b.bindingId}'),
                      onPressed: ctrl.busy
                          ? null
                          : () => ctrl.revokeIdentityBinding(b.bindingId),
                      child: Text(
                        widget.store.strings.t('解除互认', 'Unlink Identity'),
                      ),
                    ),
                  ),
              ],
            ],
          );

          if (twoCol) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                qrCard,
                const SizedBox(width: 22),
                Expanded(child: scanAndBindings),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (ctrl.lastMeshQr != null) ...[
                Center(child: qrCard),
                const Divider(height: 22),
              ],
              scanAndBindings,
            ],
          );
        },
      ),
    );

    final liveRssiEntries = widget.store.bleBridge.peerRssi.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));

    final nearbyPeopleGroup = WeChatCellGroup(
      header: '身边的人 (${meshPeers.length})',
      children: [
        if (mesh.enabled || liveRssiEntries.isNotEmpty)
          Container(
            key: const Key('nearby-rssi-radar-card'),
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            decoration: BoxDecoration(
              color: pal.surfaceSubtle,
              border: Border(
                bottom: BorderSide(color: pal.divider, width: 0.6),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.radar_rounded,
                      size: 16,
                      color: mesh.enabled ? pal.accent : pal.textSecondary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        mesh.enabled
                            ? '实时近场信号雷达 · ${mesh.mode == 'long_range' ? '优先使用 Coded PHY' : 'BLE / LAN 发现中'}'
                            : '最近发现的近场信号 (${liveRssiEntries.length})',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: pal.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                if (liveRssiEntries.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final entry in liveRssiEntries.take(6))
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: pal.surface,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: pal.cardBorder,
                              width: 0.6,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _RssiSignalBars(rssi: entry.value),
                              const SizedBox(width: 5),
                              Text(
                                '${WeChatFormatters.shortId(entry.key)} · ${entry.value} dBm',
                                style: WeChatTypography.mono(
                                  fontSize: 11,
                                  color: pal.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        if (meshPeers.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 22),
            child: Center(
              child: Text(
                '开启「附近无网畅聊」后，身边打开微联的朋友会显示在这里',
                style: TextStyle(
                  fontSize: 13.5,
                  color: WeChatColors.textSecondary,
                ),
              ),
            ),
          )
        else
          for (final peer in meshPeers)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
                children: [
                  WeChatAvatar(
                    label: peer.displayName,
                    seed: peer.externalId,
                    size: 42,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                peer.displayName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 15.5,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            if (peer.trust == 'verified') ...[
                              const SizedBox(width: 4),
                              const Icon(
                                Icons.verified_rounded,
                                size: 15,
                                color: WeChatColors.brandGreen,
                              ),
                            ],
                          ],
                        ),
                        Row(
                          children: [
                            Text(
                              peer.trust == 'verified' ? '已当面核实' : '在附近',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: pal.textSecondary,
                              ),
                            ),
                            if (widget.store.bleBridge.peerRssi[peer.externalId]
                                case final int rssi) ...[
                              const SizedBox(width: 8),
                              _RssiSignalBars(rssi: rssi),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                  FilledButton(
                    onPressed: ctrl.busy
                        ? null
                        : () async {
                            final targetAccountId =
                                ctrl.activeAccount?.accountId;
                            final conv = await ctrl.createConversation(
                              plane: 'relaymesh',
                              cryptoSuite: 'noise',
                              kind: 'direct',
                              title: peer.displayName,
                              invitees: [peer.externalId],
                            );
                            if (mounted &&
                                conv != null &&
                                ctrl.activeAccount?.accountId ==
                                    targetAccountId) {
                              widget.onJumpToChats();
                            }
                          },
                    child: Text(widget.store.strings.t('发消息', 'Message')),
                  ),
                ],
              ),
            ),
      ],
    );

    final advancedToggleCell = WeChatCellGroup(
      children: [
        WeChatCell(
          key: const Key('discover-advanced-toggle'),
          icon: Icons.tune_rounded,
          iconColor: WeChatColors.indigoAccent,
          title: '更多无网连接选项',
          valueText: _showAdvancedMesh ? '已展开' : '',
          selected: _showAdvancedMesh,
          onTap: () {
            setState(() => _showAdvancedMesh = !_showAdvancedMesh);
            if (_showAdvancedMesh && Platform.isAndroid) {
              unawaited(_radioStatus());
            }
          },
        ),
      ],
    );

    final advancedPanel = WeChatPanel(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 16),
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '无网功耗模式',
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: WeChatSegmentedControl<String>(
              key: const Key('mesh-mode-selector'),
              options: const [
                WeChatSegmentOption(
                  value: 'off',
                  label: '关闭',
                  icon: Icons.power_settings_new_rounded,
                ),
                WeChatSegmentOption(
                  value: 'foreground',
                  label: '极速直连',
                  icon: Icons.bolt_rounded,
                ),
                WeChatSegmentOption(
                  value: 'balanced',
                  label: '日常省电',
                  icon: Icons.eco_outlined,
                ),
                WeChatSegmentOption(
                  value: 'emergency',
                  label: '户外应急',
                  icon: Icons.sos_rounded,
                ),
                WeChatSegmentOption(
                  value: 'long_range',
                  label: '长距',
                  icon: Icons.cell_tower_rounded,
                ),
              ],
              selected: mesh.enabled ? mesh.mode : 'off',
              onChanged: ctrl.busy
                  ? null
                  : (mode) => widget.store.setMeshMode(
                      mode,
                      peerUdpAddrs: _parsePeers(),
                    ),
            ),
          ),
          const SizedBox(height: 12),
          WeChatSwitchRow(
            key: const Key('mesh-wifi-direct-switch'),
            title: 'Wi-Fi Direct / P2P 高带宽通道',
            subtitle: 'Android · 需与附近伙伴约定共享配对口令（≥8 位，双向 HMAC 鉴权）',
            value: widget.store.wifiDirectEnabled,
            onChanged:
                ctrl.busy ||
                    !mesh.enabled ||
                    !Platform.isAndroid ||
                    !widget.store.bleBridge.isSupportedMobilePlatform
                ? null
                : (v) async {
                    var pairingSecret = '';
                    if (v) {
                      final entered = await showDialog<String>(
                        context: context,
                        builder: (ctx) =>
                            DialogResourceScope<TextEditingController>(
                              create: TextEditingController.new,
                              dispose: (c) {
                                c.clear();
                                c.dispose();
                              },
                              builder: (ctx, secretCtrl) => WeChatDialog(
                                title: s.t(
                                  '输入 Wi-Fi Direct 共享配对口令',
                                  'Enter Wi-Fi Direct Pairing Passphrase',
                                ),
                                subtitle: s.t(
                                  '双方输入相同口令（至少 8 位）用于双向 HMAC 鉴权，防止附近未知设备劫持连接',
                                  'Both peers enter the same >=8-char passphrase for mutual HMAC authentication',
                                ),
                                icon: Icons.wifi_tethering_rounded,
                                content: TextField(
                                  key: const Key('wifi-direct-secret-input'),
                                  controller: secretCtrl,
                                  obscureText: true,
                                  enableSuggestions: false,
                                  autocorrect: false,
                                  autofocus: true,
                                  decoration: InputDecoration(
                                    labelText: s.t(
                                      '共享配对口令（至少 8 位）',
                                      'Shared Passphrase (>=8 chars)',
                                    ),
                                    isDense: true,
                                  ),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () {
                                      secretCtrl.clear();
                                      Navigator.pop(ctx);
                                    },
                                    child: Text(s.t('取消', 'Cancel')),
                                  ),
                                  FilledButton(
                                    key: const Key(
                                      'wifi-direct-secret-confirm-btn',
                                    ),
                                    onPressed: () {
                                      final val = secretCtrl.text.trim();
                                      secretCtrl.clear();
                                      Navigator.pop(ctx, val);
                                    },
                                    child: Text(s.t('开启', 'Enable')),
                                  ),
                                ],
                              ),
                            ),
                      );
                      if (!mounted || entered == null || entered.length < 8) {
                        if (mounted &&
                            context.mounted &&
                            entered != null &&
                            entered.length < 8) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                s.t(
                                  '配对口令长度不能少于 8 位',
                                  'Pairing passphrase must be at least 8 characters',
                                ),
                              ),
                            ),
                          );
                        }
                        return;
                      }
                      pairingSecret = entered;
                    }
                    await widget.store.setWifiDirectEnabled(
                      v,
                      pairingSecret: pairingSecret,
                    );
                    if (!mounted) return;
                    await _radioStatus();
                    if (v &&
                        mounted &&
                        context.mounted &&
                        !widget.store.wifiDirectEnabled) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            s.t(
                              '无法启动设备发现，请检查 Wi-Fi 和权限',
                              'Discovery failed. Check Wi-Fi and permissions.',
                            ),
                          ),
                        ),
                      );
                    }
                  },
          ),
          if (Platform.isAndroid)
            TextButton.icon(
              icon: const Icon(Icons.refresh, size: 15),
              onPressed: _radioStatus,
              label: Text(
                '${s.t("刷新已连接设备", "Refresh connections")} · Wi-Fi ${_radio?["wifi_direct_connected_peers"] ?? "–"} · Coded PHY ${_radio?["coded_phy_connected_peers"] ?? "–"}',
              ),
            ),
          const Divider(
            height: 12,
            thickness: 0.6,
            color: WeChatColors.divider,
          ),
          WeChatSwitchRow(
            key: const Key('mesh-courier-switch'),
            title: '顺路帮忙捎带离线消息',
            subtitle: '路过时自动帮断网好友转交加密消息（待转交 ${mesh.courierQueueLen} 条）',
            value: mesh.courierEnabled,
            onChanged: ctrl.busy ? null : ctrl.setMeshCourierOptIn,
          ),
          const Divider(
            height: 12,
            thickness: 0.6,
            color: WeChatColors.divider,
          ),
          WeChatCheckRow(
            title: '二维码名片同时关联我的互联网微联号',
            value: _bindNostrInQr,
            onChanged: (v) => setState(() => _bindNostrInQr = v),
          ),
          const SizedBox(height: 8),
          TextField(
            key: const Key('mesh-udp-peers-input'),
            controller: _peerUdpCtrl,
            decoration: InputDecoration(
              labelText: widget.store.strings.t(
                '局域网直连地址（同一 Wi-Fi 测试选填，如 127.0.0.1:49200）',
                'LAN Peer Addr (optional, e.g. 127.0.0.1:49200)',
              ),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const Key('open-bitchat-compat-channel'),
                onPressed: () async {
                  final conv = await ctrl.createConversation(
                    plane: 'bitchat',
                    cryptoSuite: 'public',
                    kind: 'channel',
                    title: '极简蓝牙广播',
                  );
                  if (mounted && conv != null) {
                    widget.onJumpToChats();
                  }
                },
                icon: const Icon(Icons.bluetooth_audio, size: 17),
                label: Text(
                  widget.store.strings.t(
                    '打开极简蓝牙兼容频道',
                    'Open Lightweight BLE Compat Channel',
                  ),
                ),
              ),
              if (mesh.localUdpAddr != null)
                ActionChip(
                  avatar: const Icon(Icons.copy, size: 15),
                  label: Text(
                    s.t(
                      '本机局域网端口：${mesh.localUdpAddr}',
                      'Local LAN Port: ${mesh.localUdpAddr}',
                    ),
                  ),
                  onPressed: () => Clipboard.setData(
                    ClipboardData(text: mesh.localUdpAddr!),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),
          if (Platform.isLinux) LoraSerialPanel(store: widget.store),
          Container(
            key: const Key('mesh-lora-bridge-panel'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: pal.surfaceSubtle,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: pal.cardBorder, width: 0.7),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.podcasts_rounded,
                      size: 16,
                      color: pal.meshAmber,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'LoRa 手动帧工具（≤220 B）',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: pal.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  '仅编码或导入帧，不会自动发射。Base64 不是加密，发送者未经验证，请勿输入敏感内容。',
                  style: TextStyle(fontSize: 12, color: pal.textSecondary),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('lora-encode-input'),
                        controller: _loraEncodeCtrl,
                        onChanged: (_) => setState(() {}),
                        decoration: InputDecoration(
                          labelText: widget.store.strings.t(
                            '发送内容（${utf8.encode(_loraEncodeCtrl.text.trim()).length}/200 B）',
                            'Payload (${utf8.encode(_loraEncodeCtrl.text.trim()).length}/200 B)',
                          ),
                          hintText: widget.store.strings.t(
                            '输入要编码为 LoRa 帧的短消息或坐标…',
                            'Enter short message or coordinates for LoRa…',
                          ),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      key: const Key('lora-encode-sample-btn'),
                      onPressed:
                          _loraEncodeCtrl.text.trim().isEmpty ||
                              utf8.encode(_loraEncodeCtrl.text.trim()).length >
                                  200
                          ? null
                          : () async {
                              final text = _loraEncodeCtrl.text.trim();
                              final encoded = await ctrl.encodeLoraMessage(
                                text,
                                hopTtl: 4,
                              );
                              if (encoded != null && mounted) {
                                setState(() => _lastLoraFrame = encoded);
                                await Clipboard.setData(
                                  ClipboardData(text: encoded.frameBase64),
                                );
                              }
                            },
                      icon: const Icon(Icons.upload_rounded, size: 15),
                      label: Text(
                        widget.store.strings.t('编码并复制', 'Encode & Copy'),
                      ),
                    ),
                  ],
                ),
                if (_lastLoraFrame != null) ...[
                  const SizedBox(height: 6),
                  Container(
                    key: const Key('lora-encoded-preview'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: pal.surface,
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: pal.cardBorder, width: 0.6),
                    ),
                    child: Text(
                      '已编码 ${_lastLoraFrame!.bytes}B (≤${_lastLoraFrame!.maxBytes}B) · ${_lastLoraFrame!.frameBase64}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: WeChatTypography.mono(
                        fontSize: 10.5,
                        color: pal.textSecondary,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('lora-ingest-input'),
                        controller: _loraIngestCtrl,
                        decoration: InputDecoration(
                          labelText: widget.store.strings.t(
                            '注入接收到的 LoRa Base64 帧',
                            'Ingest Received LoRa Base64 Frame',
                          ),
                          hintText: widget.store.strings.t(
                            '粘贴外接电台收到的 Base64 帧…',
                            'Paste Base64 frame received from radio…',
                          ),
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: const Key('lora-ingest-btn'),
                      onPressed: () async {
                        final b64 = _loraIngestCtrl.text.trim();
                        if (b64.isEmpty) return;
                        final ingested = await ctrl.ingestLoraFrame(b64);
                        if (ingested != null && mounted) {
                          _loraIngestCtrl.clear();
                        }
                      },
                      icon: const Icon(Icons.download_rounded, size: 15),
                      label: Text(
                        widget.store.strings.t('注入时间线', 'Inject to Timeline'),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );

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
                              s.tabDiscover,
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: pal.textPrimary,
                              ),
                            ),
                            const Spacer(),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: mesh.enabled
                                    ? pal.chipSelectedBg
                                    : pal.surfaceSubtle,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 7,
                                    height: 7,
                                    decoration: BoxDecoration(
                                      color: mesh.enabled
                                          ? WeChatColors.brandGreen
                                          : pal.textHint,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    mesh.enabled
                                        ? s.t('雷达扫描中', 'Radar On')
                                        : s.t('雷达未启动', 'Radar Off'),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      color: mesh.enabled
                                          ? pal.chipSelectedText
                                          : pal.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: ListView(
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          children: [
                            ?quarantineBanner,
                            primaryCells,
                            qrActionCells,
                            advancedToggleCell,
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
                              _showAdvancedMesh
                                  ? '更多无网连接选项'
                                  : showQrDetail
                                  ? '面对面二维码名片 · 身边的人'
                                  : '身边的人与无网直连',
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
                            constraints: const BoxConstraints(maxWidth: 740),
                            child: ListView(
                              padding: const EdgeInsets.fromLTRB(
                                12,
                                16,
                                12,
                                24,
                              ),
                              children: [
                                if (showQrDetail)
                                  qrDetailPanel
                                else if (!_showAdvancedMesh)
                                  WeChatPanel(
                                    margin: const EdgeInsets.fromLTRB(
                                      12,
                                      0,
                                      12,
                                      12,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 24,
                                      vertical: 28,
                                    ),
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 48,
                                          height: 48,
                                          decoration: BoxDecoration(
                                            color: WeChatColors.brandGreen,
                                            borderRadius: BorderRadius.circular(
                                              8,
                                            ),
                                          ),
                                          child: const Icon(
                                            Icons.wifi_tethering_rounded,
                                            color: Colors.white,
                                            size: 28,
                                          ),
                                        ),
                                        const SizedBox(width: 16),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                '没网没信号，也能和身边朋友安全畅聊',
                                                style: TextStyle(
                                                  fontSize: 16,
                                                  fontWeight: FontWeight.w700,
                                                  color: pal.textPrimary,
                                                ),
                                              ),
                                              const SizedBox(height: 4),
                                              Text(
                                                '在左侧打开「附近无网畅聊」或点击「我的面对面二维码」，当面互扫即可直接添加好友。',
                                                style: TextStyle(
                                                  fontSize: 13,
                                                  color: pal.textSecondary,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                nearbyPeopleGroup,
                                if (_showAdvancedMesh) advancedPanel,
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

        return ColoredBox(
          color: pal.canvasBg,
          child: ListView(
            addAutomaticKeepAlives: false,
            scrollCacheExtent: const ScrollCacheExtent.pixels(240),
            padding: const EdgeInsets.symmetric(vertical: 10),
            children: [
              ?quarantineBanner,
              primaryCells,
              ?radarBanner,
              qrActionCells,
              if (showQrDetail) qrDetailPanel,
              nearbyPeopleGroup,
              advancedToggleCell,
              if (_showAdvancedMesh) advancedPanel,
            ],
          ),
        );
      },
    );
  }
}

class _RssiSignalBars extends StatelessWidget {
  const _RssiSignalBars({required this.rssi});

  final int rssi;

  @override
  Widget build(BuildContext context) {
    final strength = rssi >= -55
        ? 4
        : rssi >= -70
        ? 3
        : rssi >= -85
        ? 2
        : 1;
    final activeColor = strength >= 3
        ? WeChatColors.brandGreen
        : strength == 2
        ? WeChatColors.orangeAccent
        : WeChatColors.unreadRed;
    final inactiveColor = WeChatColors.of(context).divider;
    return Tooltip(
      message: '蓝牙信号强度 $rssi dBm',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          for (var i = 1; i <= 4; i++)
            Container(
              width: 3,
              height: 4.0 + i * 2.5,
              margin: const EdgeInsets.only(right: 1.5),
              decoration: BoxDecoration(
                color: i <= strength ? activeColor : inactiveColor,
                borderRadius: BorderRadius.circular(1.5),
              ),
            ),
        ],
      ),
    );
  }
}
