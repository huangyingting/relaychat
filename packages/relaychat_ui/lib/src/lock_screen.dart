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

  @override
  void dispose() {
    _pinCtrl.dispose();
    super.dispose();
  }

  Future<void> _unlockWithPin() async {
    final pin = _pinCtrl.text.trim();
    if (pin.isEmpty) return;
    _pinCtrl.clear();
    await widget.store.controller.unlockCurrentAccount(pin);
  }

  Future<void> _tryBiometricUnlock() async {
    final pin = await widget.store.mediaBridge.authenticateBiometricPin(
      accountId: widget.store.controller.activeAccount?.accountId ?? '',
    );
    if (pin != null && pin.isNotEmpty) {
      await widget.store.controller.unlockCurrentAccount(pin);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.store.controller;
    final acct = ctrl.activeAccount;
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
                  if (ctrl.errorMessage != null)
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
                    obscureText: true,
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
                          onPressed: ctrl.busy ? null : _unlockWithPin,
                          icon: const Icon(Icons.lock_open),
                          label: const Text('解锁加密库'),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.outlined(
                        tooltip: '生物识别解锁 (FaceID / 指纹)',
                        onPressed: ctrl.busy ? null : _tryBiometricUnlock,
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
