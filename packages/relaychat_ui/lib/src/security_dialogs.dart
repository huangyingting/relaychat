import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

/// Checks whether any resolved endpoint in [bundle] points at a loopback host
/// (including `localhost.`, `*.localhost`, `[0:0:0:0:0:0:0:1]`, `[::ffff:127.0.0.1]`).
bool provisioningHasMobileLoopback(ProvisioningBundle bundle) {
  final ep = bundle.toEndpointConfig();
  return ep.relays.any(ProvisioningBundle.isLoopbackUrl) ||
      ep.dmRelays.any(ProvisioningBundle.isLoopbackUrl) ||
      ProvisioningBundle.isLoopbackUrl(ep.blossomUrl) ||
      ProvisioningBundle.isLoopbackUrl(ep.serviceUrl) ||
      ProvisioningBundle.isLoopbackUrl(ep.callUrl);
}

/// Shared high-security server provisioning confirmation dialog used across
/// Settings QR scan, Onboarding QR scan, and OS deep links (Round-3 #3):
/// - Rejects loopback endpoints on Android & iOS
/// - Renders resolved `toEndpointConfig()` side-by-side against current endpoints
///   (highlighting changed/wiped fields and implicit `service -> blossom/call` inheritance)
/// - Shows a high-friction banner when embedded inside an invite deep link
/// - Requires primary PIN re-authentication whenever the active account has a PIN.
///
/// Returns `({bool confirmed, String? currentPin})` where `confirmed == true`
/// means the user explicitly approved the exact diff (and entered PIN if required).
Future<({bool confirmed, String? currentPin})> showProvisioningReviewDialog({
  required BuildContext context,
  required RelayChatStore store,
  required ProvisioningBundle bundle,
  EndpointConfig? currentEndpoints,
  bool isEmbeddedInInvite = false,
  String? extraInviteSummary,
  bool requirePinIfConfigured = true,
}) async {
  final s = store.strings;
  if (!kIsWeb &&
      (Platform.isAndroid || Platform.isIOS) &&
      provisioningHasMobileLoopback(bundle)) {
    return (confirmed: false, currentPin: null);
  }
  final resolved = bundle.toEndpointConfig();
  final cur = currentEndpoints;
  final acct = store.controller.activeAccount;
  final needsPin = requirePinIfConfigured && (acct?.hasPin == true);

  String fmtList(List<String> items) =>
      items.isEmpty ? s.t('（空 / 清除）', '(empty / cleared)') : items.join('\n');
  String fmtOne(String val) =>
      val.trim().isEmpty ? s.t('（空 / 清除）', '(empty / cleared)') : val.trim();

  final rows =
      <
        ({
          String label,
          String before,
          String after,
          bool changed,
          String? note,
        })
      >[
        (
          label: s.t('消息节点 (Relays)', 'Relays'),
          before: cur == null ? '' : fmtList(cur.relays),
          after: fmtList(resolved.relays),
          changed:
              cur != null && cur.relays.join(',') != resolved.relays.join(','),
          note: null,
        ),
        (
          label: s.t('私聊节点 (DM Relays)', 'DM Relays'),
          before: cur == null ? '' : fmtList(cur.dmRelays),
          after: fmtList(resolved.dmRelays),
          changed:
              cur != null &&
              cur.dmRelays.join(',') != resolved.dmRelays.join(','),
          note: bundle.dmRelays.isEmpty && bundle.relays.isNotEmpty
              ? s.t('继承自消息节点', 'Inherited from relays')
              : null,
        ),
        (
          label: s.t('服务地址 (Service)', 'Service URL'),
          before: cur == null ? '' : fmtOne(cur.serviceUrl),
          after: fmtOne(resolved.serviceUrl),
          changed: cur != null && cur.serviceUrl.trim() != resolved.serviceUrl,
          note: null,
        ),
        (
          label: s.t('媒体服务 (Blossom)', 'Media / Blossom URL'),
          before: cur == null ? '' : fmtOne(cur.blossomUrl),
          after: fmtOne(resolved.blossomUrl),
          changed: cur != null && cur.blossomUrl.trim() != resolved.blossomUrl,
          note: bundle.blossomUrl.isEmpty && bundle.serviceUrl.isNotEmpty
              ? s.t('隐式继承自 Service 地址', 'Implicitly inherited from Service URL')
              : null,
        ),
        (
          label: s.t('通话服务 (Call / SFU)', 'Call / SFU URL'),
          before: cur == null ? '' : fmtOne(cur.callUrl),
          after: fmtOne(resolved.callUrl),
          changed: cur != null && cur.callUrl.trim() != resolved.callUrl,
          note: bundle.callUrl.isEmpty && bundle.serviceUrl.isNotEmpty
              ? s.t('隐式继承自 Service 地址', 'Implicitly inherited from Service URL')
              : null,
        ),
      ];

  final result = await showDialog<({bool confirmed, String? currentPin})>(
    context: context,
    builder: (ctx) => DialogResourceScope<TextEditingController>(
      create: TextEditingController.new,
      dispose: (c) {
        c.clear();
        c.dispose();
      },
      builder: (ctx, pinCtrl) {
        final pal = WeChatColors.of(ctx);
        return WeChatDialog(
          key: const Key('deeplink-confirm-dialog'),
          title: isEmbeddedInInvite
              ? s.t('高风险：邀请链接包含服务器覆盖', 'High Risk: Invite Overwrites Servers')
              : s.t('核对服务器配置变更', 'Verify Server Configuration Changes'),
          icon: isEmbeddedInInvite
              ? Icons.warning_amber_rounded
              : Icons.dns_outlined,
          iconColor: isEmbeddedInInvite
              ? WeChatColors.unreadRed
              : WeChatColors.orangeAccent,
          maxWidth: 460,
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (isEmbeddedInInvite) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: pal.bannerWarnBg,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: WeChatColors.unreadRed),
                      ),
                      child: Text(
                        s.t(
                          '警告：此邀请链接将同时替换您的全部服务器地址！如果来源不可信，攻击者可能借此劫持通话、媒体上传与中继流量。',
                          'WARNING: This invite link will overwrite ALL your server endpoints! Untrusted links can hijack calls, uploads, and relay traffic.',
                        ),
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: WeChatColors.unreadRed,
                          height: 1.4,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (extraInviteSummary != null &&
                      extraInviteSummary.isNotEmpty) ...[
                    Text(
                      extraInviteSummary,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: pal.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  for (final row in rows) ...[
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 8),
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(
                        color: pal.surfaceSubtle,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: row.changed
                              ? WeChatColors.orangeAccent.withValues(alpha: 0.6)
                              : pal.cardBorder,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  row.label,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    color: pal.textPrimary,
                                  ),
                                ),
                              ),
                              if (row.changed)
                                Text(
                                  s.t('将被替换', 'CHANGED'),
                                  style: const TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    color: WeChatColors.orangeAccent,
                                  ),
                                ),
                            ],
                          ),
                          if (row.note != null) ...[
                            const SizedBox(height: 2),
                            Text(
                              row.note!,
                              style: const TextStyle(
                                fontSize: 11,
                                color: WeChatColors.orangeAccent,
                              ),
                            ),
                          ],
                          if (cur != null && row.changed) ...[
                            const SizedBox(height: 3),
                            Text(
                              '${s.t("原配置：", "Current: ")}${row.before}',
                              style: WeChatTypography.mono(
                                fontSize: 11,
                                color: pal.textSecondary,
                              ),
                            ),
                          ],
                          const SizedBox(height: 2),
                          Text(
                            '${cur != null ? s.t("新配置：", "New: ") : ""}${row.after}',
                            style: WeChatTypography.mono(
                              fontSize: 11.5,
                              color: row.changed
                                  ? pal.textPrimary
                                  : pal.textSecondary,
                              fontWeight: row.changed
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (needsPin) ...[
                    const SizedBox(height: 4),
                    TextField(
                      key: const Key('provision-pin-confirm'),
                      controller: pinCtrl,
                      obscureText: true,
                      enableSuggestions: false,
                      autocorrect: false,
                      decoration: InputDecoration(
                        labelText: s.t(
                          '输入当前锁屏密码以确认更改服务器',
                          'Enter current PIN to confirm server overwrite',
                        ),
                        isDense: true,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.pop(ctx, (confirmed: false, currentPin: null)),
              child: Text(s.t('取消', 'Cancel')),
            ),
            FilledButton(
              key: const Key('deeplink-confirm-btn'),
              style: isEmbeddedInInvite
                  ? FilledButton.styleFrom(
                      backgroundColor: WeChatColors.unreadRed,
                      foregroundColor: Colors.white,
                    )
                  : null,
              onPressed: () {
                final pin = needsPin ? pinCtrl.text.trim() : null;
                if (needsPin && (pin == null || pin.isEmpty)) return;
                Navigator.pop(ctx, (confirmed: true, currentPin: pin));
              },
              child: Text(s.t('确认替换服务器', 'Confirm Server Change')),
            ),
          ],
        );
      },
    ),
  );
  return result ?? (confirmed: false, currentPin: null);
}

/// Multi-step verification dialog before trusting a peer whose cryptographic
/// identity key unexpectedly changed (`trust == 'changed'`, Round-3 #5).
/// Displays full key fingerprint & 60-digit Safety Number and warns explicitly
/// about active MITM / impersonation attacks.
Future<bool> showQuarantineReverifyDialog({
  required BuildContext context,
  required RelayChatStore store,
  required PeerSummary peer,
}) async {
  final s = store.strings;
  final ctrl = store.controller;
  final keyId = (peer.fingerprint != null && peer.fingerprint!.isNotEmpty)
      ? peer.fingerprint!
      : peer.externalId;
  final safetyNumber = await ctrl.loadSafetyNumberForPeer(
    peer.externalId,
    plane: peer.plane,
  );
  if (!context.mounted) return false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (ctx) {
      final pal = WeChatColors.of(ctx);
      return WeChatDialog(
        key: const Key('quarantine-reverify-dialog'),
        title: s.t(
          '安全警报：对端密钥已发生变更',
          'Security Alert: Peer Identity Key Changed',
        ),
        icon: Icons.gpp_maybe_rounded,
        iconColor: WeChatColors.unreadRed,
        maxWidth: 440,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: pal.bannerWarnBg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: WeChatColors.unreadRed),
              ),
              child: Text(
                s.t(
                  '「${peer.displayName}」的加密密钥指纹与历史记录不一致！这可能是中间人冒充攻击，也可能是对方重装/更换了手机。在通过当面扫码或独立通话核对以下指纹前，切勿点击信任。',
                  '"${peer.displayName}" presented a DIFFERENT cryptographic key! This may indicate an active MITM impersonation attack or a reinstalled device. Verify the fingerprint below out-of-band before trusting.',
                ),
                style: const TextStyle(
                  fontSize: 12.5,
                  color: WeChatColors.unreadRed,
                  fontWeight: FontWeight.w600,
                  height: 1.45,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              s.t('新身份指纹：', 'New Key Fingerprint:'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: pal.textSecondary,
              ),
            ),
            const SizedBox(height: 4),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: pal.surfaceSubtle,
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                keyId,
                style: WeChatTypography.mono(
                  fontSize: 11.5,
                  color: pal.textPrimary,
                ),
              ),
            ),
            if (safetyNumber != null && safetyNumber.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                s.t('60 位安全核验码：', '60-Digit Safety Number:'),
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: pal.textSecondary,
                ),
              ),
              const SizedBox(height: 4),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: pal.surfaceSubtle,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: SelectableText(
                  safetyNumber,
                  style: WeChatTypography.mono(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: pal.textPrimary,
                  ),
                ),
              ),
            ],
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(s.t('暂不信任（保持隔离）', 'Keep Quarantined')),
          ),
          OutlinedButton(
            key: const Key('quarantine-reverify-confirm-btn'),
            style: OutlinedButton.styleFrom(
              foregroundColor: WeChatColors.unreadRed,
              side: const BorderSide(color: WeChatColors.unreadRed),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(s.t('已线下核对指纹，重新信任', 'Fingerprint Verified, Trust Key')),
          ),
        ],
      );
    },
  );
  return confirmed == true;
}
