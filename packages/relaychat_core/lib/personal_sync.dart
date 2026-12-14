import 'src/reactive_controller.dart';

/// Personal sync is local consent, independent of auxiliary service preferences.
extension PersonalSync on RelayChatController {
  Future<bool> personalSyncEnabled() async =>
      await loadLocalSetting('privacy.personal_sync') == '1';

  Future<void> setPersonalSyncEnabled(bool enabled) async {
    final account = activeAccount;
    if (account == null || account.locked) {
      throw StateError('An unlocked account is required.');
    }
    await gateway.putSetting(
      accountId: account.accountId,
      sessionGeneration: account.sessionGeneration,
      name: 'privacy.personal_sync',
      value: enabled ? '1' : '0',
    );
  }
}
