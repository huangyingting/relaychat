import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'store.dart';

/// Full-screen PIN & Biometric App Lock Gate protecting encrypted SQLite vaults.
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
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'RelayChat · 加密保险箱已锁定',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            tooltip: '切换 / 新增账户',
            onPressed: widget.onAddAnotherAccount,
            icon: const Icon(Icons.person_add_alt),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Card(
            margin: const EdgeInsets.all(24),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircleAvatar(
                    radius: 32,
                    backgroundColor: theme.colorScheme.primaryContainer,
                    child: Icon(
                      Icons.lock_person_outlined,
                      size: 34,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    acct?.title ?? '本地加密账户',
                    style: theme.textTheme.titleLarge,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '本地 SQLite 数据库主密钥受 Argon2id PIN 保护，请输入应用锁口令解锁会话。',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 16),
                  if (ctrl.accounts.length > 1) ...[
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final item in ctrl.accounts)
                          ChoiceChip(
                            selected: item.accountId == acct?.accountId,
                            label: Text(item.title),
                            onSelected: (_) =>
                                ctrl.switchAccount(item.accountId),
                          ),
                      ],
                    ),
                    const SizedBox(height: 16),
                  ],
                  if (cooldownSec > 0)
                    Padding(
                      key: const Key('pin-cooldown-banner'),
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        '多次输入错误，请等待 ${cooldownSec}s 后再试',
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    )
                  else if (ctrl.errorMessage != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        ctrl.errorMessage!,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                  TextField(
                    key: const Key('pin-unlock-input'),
                    controller: _pinCtrl,
                    enabled: cooldownSec == 0 && !ctrl.busy,
                    obscureText: true,
                    enableSuggestions: false,
                    autocorrect: false,
                    onSubmitted: (_) => _unlockWithPin(),
                    decoration: const InputDecoration(
                      labelText: '应用锁 PIN / 口令',
                      prefixIcon: Icon(Icons.password_outlined),
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          key: const Key('pin-unlock-btn'),
                          onPressed:
                              ctrl.busy || cooldownSec > 0 ? null : _unlockWithPin,
                          icon: const Icon(Icons.lock_open),
                          label: Text(
                            cooldownSec > 0
                                ? '冷却中 (${cooldownSec}s)'
                                : '解锁加密库',
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.outlined(
                        tooltip: '生物识别解锁 (FaceID / 指纹)',
                        onPressed: ctrl.busy || cooldownSec > 0
                            ? null
                            : _tryBiometricUnlock,
                        icon: const Icon(Icons.fingerprint),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
