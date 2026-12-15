import 'package:flutter/foundation.dart';

/// Lightweight zero-codegen bilingual localization (`zh` Simplified Chinese &
/// `en` English) for RelayChat (`微联`). Defaults to `'zh'` to preserve authentic
/// WeChat-style Chinese UX and switches instantaneously when changed in Me.
class RelayChatStrings {
  const RelayChatStrings._({required this.isEnglish});

  final bool isEnglish;

  static RelayChatStrings forPreference(String pref) {
    if (pref == 'en') return const RelayChatStrings._(isEnglish: true);
    if (pref == 'zh') return const RelayChatStrings._(isEnglish: false);
    final sysLang = PlatformDispatcher.instance.locale.languageCode
        .toLowerCase();
    return RelayChatStrings._(isEnglish: sysLang == 'en');
  }

  String t(String zh, String en) => isEnglish ? en : zh;

  String get appTitle => t('微联', 'RelayChat');
  String get tabChats => t('消息', 'Chats');
  String get tabContacts => t('通讯录', 'Contacts');
  String get tabDiscover => t('发现', 'Discover');
  String get tabMe => t('我', 'Me');
  String get refresh => t('刷新', 'Refresh');
  String get lockScreen => t('锁定屏幕', 'Lock Vault');
  String get booting => t('正在安全启动微联…', 'Starting RelayChat securely…');
  String get welcomeTitle => t('欢迎使用微联', 'Welcome to RelayChat');
  String get welcomeSubtitle => t(
    '像微信一样简单 · 私密安全 · 没网也能聊',
    'Simple · End-to-End Private · Works Offline',
  );
  String get startUsing => t('开始使用', 'Get Started');
  String get appearanceTheme => t('外观主题', 'Appearance');
  String get themeLight => t('浅色', 'Light');
  String get themeDark => t('深色', 'Dark');
  String get themeSystem => t('系统', 'System');
  String get languageLabel => t('语言 / Language', 'Language');
  String get langZh => '中文';
  String get langEn => 'English';
  String get langSystem => t('系统', 'Auto');
  String get relayConnected => t('节点已连接', 'Relays online');
  String get relayConnecting => t('正在连接节点…', 'Connecting relays…');
  String get relayOffline => t('离线模式', 'Offline mode');
  String get draftPrefix => t('[草稿] ', '[Draft] ');
  String get mentionBadge => t('[有人@我] ', '[Mentioned] ');
  String get holdToTalkHint =>
      t('松开发送 · 上滑取消', 'Release to send · Slide up to cancel');
  String get releaseToCancel => t('松开手取消发送', 'Release to cancel');
  String get scanProvisionBtn => t('扫码一键配置服务器', 'Scan Server Provision QR');
  String get exportProvisionBtn => t('导出配置二维码', 'Export Config QR');

  /// Translates low-level Rust/FFI engine errors into localized, consumer-friendly
  /// messages so end users never see raw codes like `Engine error: relay_rejected`.
  String friendlyError(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return trimmed;
    final lower = trimmed.toLowerCase();
    if (lower.contains('relay_rejected') ||
        lower.contains('network_unavailable')) {
      return t(
        '当前离线或消息节点暂不可达，消息已保存在本机队列，恢复联网后将自动重试。',
        'Offline or relays unreachable. Message saved locally and will retry automatically when back online.',
      );
    }
    if (lower.contains('delivery_unknown')) {
      return t(
        '节点确认超时，消息可能已发出或将在联网后自动补发。',
        'Relay confirmation timed out. The message may still deliver or retry automatically.',
      );
    }
    if (lower.contains('invalid_pin')) {
      return t('密码不正确，请重试。', 'Incorrect PIN. Please try again.');
    }
    if (lower.contains('rate_limited') || lower.contains('resource_limit')) {
      return t(
        '操作过于频繁，请稍后再试。',
        'Too many attempts. Please wait a moment and try again.',
      );
    }
    if (lower.contains('invalid_recipient')) {
      return t(
        '无法发送：对方微联号无效或已加入黑名单。',
        'Cannot send: recipient ID is invalid or blocked.',
      );
    }
    if (lower.contains('identity_changed')) {
      return t(
        '对方设备密钥已变更，请先在「通讯录」核实后再发送。',
        'Contact identity changed. Verify them in Contacts before sending.',
      );
    }
    if (lower.contains('account_locked')) {
      return t(
        '隐私空间已锁定，请先输入密码解锁。',
        'Vault is locked. Unlock with your PIN first.',
      );
    }
    if (lower.contains('permission_required') ||
        lower.contains('unauthorized')) {
      return t('权限不足，无法执行此操作。', 'Permission required for this action.');
    }
    if (lower.contains('payload_too_large')) {
      return t(
        '内容超过当前通道大小限制。',
        'Message or file exceeds the channel size limit.',
      );
    }
    if (lower.contains('recipient_not_ready')) {
      return t(
        '对方尚未准备好接收安全群邀请，请让对方先上线。',
        'Recipient is not ready for encrypted group admission yet.',
      );
    }
    if (lower.contains('invalid_relay')) {
      return t(
        '服务器地址无效，请在设置中检查网络配置。',
        'Invalid server URL. Check Network settings.',
      );
    }
    if (lower.contains('crypto_failure')) {
      return t(
        '端到端加密校验未通过，请重试。',
        'Encryption verification failed. Please retry.',
      );
    }
    if (lower.contains('upload_cancelled')) {
      return t(
        '上传已停止，重新选择同一文件可续传。',
        'Upload stopped. Select the same file to resume.',
      );
    }
    if (lower.contains('session_closed')) {
      return t(
        '当前会话已切换，请返回列表后重试。',
        'Session changed. Return to Chats and retry.',
      );
    }
    if (lower.startsWith('engine error:')) {
      return t(
        '操作暂未成功，请稍后重试。',
        'Action could not be completed. Please try again.',
      );
    }
    return trimmed;
  }
}
