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
}
