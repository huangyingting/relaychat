import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'store.dart';
import 'wechat_controls.dart';
import 'wechat_theme.dart';

/// Minimalist WeChat-style lock screen with PIN & biometric unlock.
class RelayChatLockScreen extends StatefulWidget {
  const RelayChatLockScreen({
    super.key,
    required this.store,
    required this.onAddAnotherAccount,
  });

  final RelayChatStore store;
  final VoidCallback onAddAnotherAccount;

  @override
  State<RelayChatLockScreen> createState() => _RelayChatLockScreenState();
}

class _RelayChatLockScreenState extends State<RelayChatLockScreen> {
  final _pinCtrl = TextEditingController();
  int _failedAttempts = 0;
  int _cooldownRemainingSec = 0;
  Timer? _cooldownTimer;
  String? _trackedAccountId;

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _pinCtrl.clear();
    _pinCtrl.dispose();
    super.dispose();
  }

  int _remainingCooldownSeconds() => _cooldownRemainingSec;

  void _startCooldown(Duration duration) {
    _cooldownTimer?.cancel();
    _cooldownRemainingSec = duration.inSeconds.clamp(1, 30);
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_cooldownRemainingSec > 0) {
        _cooldownRemainingSec -= 1;
      }
      if (_cooldownRemainingSec <= 0) {
        _cooldownRemainingSec = 0;
        timer.cancel();
      }
      setState(() {});
    });
  }

  Future<void> _unlockWithPin() async {
    if (_remainingCooldownSeconds() > 0) return;
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId;
    final pin = _pinCtrl.text.trim();
    if (targetAccountId == null || pin.isEmpty) return;
    _pinCtrl.clear();
    await ctrl.unlockCurrentAccount(pin);
    if (!mounted || ctrl.activeAccount?.accountId != targetAccountId) return;
    if (ctrl.isAccountLocked) {
      _failedAttempts += 1;
      if (_failedAttempts >= 3) {
        final shift = (_failedAttempts - 3).clamp(0, 4);
        final seconds = (2 << shift).clamp(2, 30);
        _startCooldown(Duration(seconds: seconds));
      }
      setState(() {});
    } else {
      _failedAttempts = 0;
      _cooldownTimer?.cancel();
      _cooldownRemainingSec = 0;
    }
  }

  Future<void> _tryBiometricUnlock() async {
    if (_remainingCooldownSeconds() > 0) return;
    final ctrl = widget.store.controller;
    final targetAccountId = ctrl.activeAccount?.accountId ?? '';
    if (targetAccountId.isEmpty) return;
    final pin = await widget.store.mediaBridge.authenticateBiometricPin(
      accountId: targetAccountId,
    );
    if (!mounted ||
        pin == null ||
        pin.isEmpty ||
        ctrl.activeAccount?.accountId != targetAccountId) {
      return;
    }
    await ctrl.unlockCurrentAccount(pin);
    if (!mounted || ctrl.activeAccount?.accountId != targetAccountId) return;
    if (ctrl.isAccountLocked) {
      unawaited(
        widget.store.mediaBridge.clearBiometricPin(accountId: targetAccountId),
      );
      _failedAttempts += 1;
      if (_failedAttempts >= 3) {
        final shift = (_failedAttempts - 3).clamp(0, 4);
        final seconds = (2 << shift).clamp(2, 30);
        _startCooldown(Duration(seconds: seconds));
      }
      setState(() {});
    } else {
      _failedAttempts = 0;
      _cooldownTimer?.cancel();
      _cooldownRemainingSec = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
    if (_trackedAccountId != acct?.accountId) {
      _trackedAccountId = acct?.accountId;
      _failedAttempts = 0;
      _cooldownTimer?.cancel();
      _cooldownRemainingSec = 0;
      _pinCtrl.clear();
    }
    final cooldownSec = _remainingCooldownSeconds();

    return Scaffold(
      backgroundColor: WeChatColors.canvasBg,
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFFEAF7F0), Color(0xFFF3F6FA), Color(0xFFF9FAFC)],
          ),
        ),
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 396),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(24),
                        boxShadow: WeChatColors.cardShadow,
                      ),
                      child: WeChatAvatar(
                        label: acct?.title ?? '微联',
                        seed: acct?.accountId,
                        size: 74,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      acct?.title ?? '我的账号',
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.3,
                        color: WeChatColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 6),
                    const Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.lock_outline_rounded,
                          size: 14,
                          color: WeChatColors.textSecondary,
                        ),
                        SizedBox(width: 4),
                        Text(
                          '请输入锁屏密码',
                          style: TextStyle(
                            fontSize: 13.5,
                            color: WeChatColors.textSecondary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 24),
                    Container(
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: const Color(0xFFE6ECF2),
                          width: 0.9,
                        ),
                        boxShadow: WeChatColors.elevatedShadow,
                      ),
                      child: Material(
                        color: Colors.transparent,
                        borderRadius: BorderRadius.circular(20),
                        clipBehavior: Clip.antiAlias,
                        child: Padding(
                          padding: const EdgeInsets.all(22),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (ctrl.accounts.length > 1) ...[
                                Wrap(
                                  alignment: WrapAlignment.center,
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final item in ctrl.accounts)
                                      WeChatChoicePill(
                                        selected:
                                            item.accountId == acct?.accountId,
                                        label: item.title,
                                        icon: Icons.person_outline_rounded,
                                        onTap: ctrl.busy
                                            ? null
                                            : () => ctrl.switchAccount(
                                                item.accountId,
                                              ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 14),
                              ],
                              if (cooldownSec > 0)
                                Padding(
                                  key: const Key('pin-cooldown-banner'),
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: Text(
                                    '密码多次输入有误，请等待 ${cooldownSec}s 后再试',
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: WeChatColors.unreadRed,
                                      fontSize: 13,
                                    ),
                                  ),
                                )
                              else if (ctrl.errorMessage != null)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 12),
                                  child: Text(
                                    ctrl.errorMessage!,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(
                                      color: WeChatColors.unreadRed,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 4,
                                ),
                                decoration: const BoxDecoration(
                                  border: Border(
                                    top: BorderSide(
                                      color: WeChatColors.divider,
                                      width: 0.6,
                                    ),
                                    bottom: BorderSide(
                                      color: WeChatColors.divider,
                                      width: 0.6,
                                    ),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    const SizedBox(
                                      width: 68,
                                      child: Text(
                                        '密码',
                                        style: TextStyle(
                                          fontSize: 16,
                                          color: WeChatColors.textPrimary,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: TextField(
                                        key: const Key('pin-unlock-input'),
                                        controller: _pinCtrl,
                                        enabled: cooldownSec == 0 && !ctrl.busy,
                                        obscureText: true,
                                        enableSuggestions: false,
                                        autocorrect: false,
                                        onSubmitted: (_) => _unlockWithPin(),
                                        style: const TextStyle(fontSize: 16),
                                        decoration: const InputDecoration(
                                          hintText: '填写锁屏密码',
                                          filled: false,
                                          border: InputBorder.none,
                                          enabledBorder: InputBorder.none,
                                          focusedBorder: InputBorder.none,
                                          isDense: true,
                                          contentPadding: EdgeInsets.symmetric(
                                            vertical: 10,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 18),
                              SizedBox(
                                height: 46,
                                child: FilledButton(
                                  key: const Key('pin-unlock-btn'),
                                  onPressed: ctrl.busy || cooldownSec > 0
                                      ? null
                                      : _unlockWithPin,
                                  child: Text(
                                    cooldownSec > 0
                                        ? '请稍候 (${cooldownSec}s)'
                                        : '进入微联',
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        TextButton.icon(
                          key: const Key('biometric-unlock-btn'),
                          style: TextButton.styleFrom(
                            foregroundColor: WeChatColors.linkBlue,
                          ),
                          onPressed: ctrl.busy || cooldownSec > 0
                              ? null
                              : _tryBiometricUnlock,
                          icon: const Icon(Icons.fingerprint, size: 18),
                          label: const Text('指纹 / 面容解锁'),
                        ),
                        const Text(
                          '·',
                          style: TextStyle(color: WeChatColors.textHint),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(
                            foregroundColor: WeChatColors.linkBlue,
                          ),
                          onPressed: ctrl.busy
                              ? null
                              : widget.onAddAnotherAccount,
                          child: const Text('切换账号'),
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
