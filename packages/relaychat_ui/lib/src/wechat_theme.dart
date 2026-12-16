import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

import 'ui_asset_cache.dart';

/// Platform-native interaction and icon helpers across Android, iOS, Linux,
/// macOS, and Windows.
abstract final class WeChatPlatform {
  static bool isApple([TargetPlatform? platform]) {
    final p = platform ?? defaultTargetPlatform;
    return p == TargetPlatform.iOS || p == TargetPlatform.macOS;
  }

  static bool isMobile([TargetPlatform? platform]) {
    final p = platform ?? defaultTargetPlatform;
    return p == TargetPlatform.android || p == TargetPlatform.iOS;
  }

  static bool isDesktop([TargetPlatform? platform]) => !isMobile(platform);

  static IconData backIcon([TargetPlatform? platform]) => isApple(platform)
      ? Icons.arrow_back_ios_new_rounded
      : Icons.arrow_back_rounded;

  static void selectionHaptic() {
    if (isMobile()) {
      unawaited(HapticFeedback.selectionClick());
    }
  }

  static void lightImpactHaptic() {
    if (isMobile()) {
      unawaited(HapticFeedback.lightImpact());
    }
  }
}

/// RelayChat's three switchable, shadow-free signature visual identities.
enum RelayChatVisualStyle {
  /// Calm Pine Teal & soft stone canvas — secure encrypted radio aesthetic.
  pineTeal('pine_teal', '静谧松墨', 'Pine Teal', '松墨', 'Pine', Color(0xFF0F766E)),

  /// Modern Electric Cobalt & crisp neutral surfaces — international clarity.
  signalCobalt(
    'signal_cobalt',
    '曜石信号',
    'Signal Cobalt',
    '钴蓝',
    'Cobalt',
    Color(0xFF2563EB),
  ),

  /// Warm Parchment & Deep Olive — calm editorial VoxBar-family aesthetic.
  warmPaper(
    'warm_paper',
    '宣纸暖墨',
    'Warm Paper',
    '宣纸',
    'Paper',
    Color(0xFF4A6B18),
  );

  const RelayChatVisualStyle(
    this.storageKey,
    this.labelZh,
    this.labelEn,
    this.shortLabelZh,
    this.shortLabelEn,
    this.swatchColor,
  );

  final String storageKey;
  final String labelZh;
  final String labelEn;
  final String shortLabelZh;
  final String shortLabelEn;
  final Color swatchColor;

  String label({required bool isEnglish}) => isEnglish ? labelEn : labelZh;
  String shortLabel({required bool isEnglish}) =>
      isEnglish ? shortLabelEn : shortLabelZh;

  static RelayChatVisualStyle fromStorageKey(String? raw) => switch (raw) {
    'signal_cobalt' => RelayChatVisualStyle.signalCobalt,
    'warm_paper' => RelayChatVisualStyle.warmPaper,
    _ => RelayChatVisualStyle.pineTeal,
  };
}

/// Adaptive Light / Dark surface & brand palette resolved via [ThemeExtension].
@immutable
class WeChatSurfaceColors extends ThemeExtension<WeChatSurfaceColors> {
  const WeChatSurfaceColors({
    required this.style,
    required this.isDark,
    required this.accent,
    required this.accentDark,
    required this.meshAmber,
    required this.railBg,
    required this.railBorder,
    required this.railIcon,
    required this.railActiveBg,
    required this.replyChipBg,
    required this.canvasBg,
    required this.chromeBg,
    required this.surface,
    required this.surfaceSubtle,
    required this.surfaceElevated,
    required this.divider,
    required this.cardBorder,
    required this.textPrimary,
    required this.textSecondary,
    required this.textHint,
    required this.listSelectedBg,
    required this.pinnedRowBg,
    required this.incomingBubble,
    required this.outgoingBubbleTop,
    required this.outgoingBubbleBottom,
    required this.outgoingText,
    required this.heroGradient,
    required this.backdropGradient,
    required this.chipBg,
    required this.chipSelectedBg,
    required this.chipSelectedText,
    required this.bannerErrorBg,
    required this.bannerWarnBg,
    required this.bannerWarnBorder,
    required this.cardShadow,
    required this.elevatedShadow,
  });

  final RelayChatVisualStyle style;
  final bool isDark;
  final Color accent;
  final Color accentDark;
  final Color meshAmber;
  final Color railBg;
  final Color railBorder;
  final Color railIcon;
  final Color railActiveBg;
  final Color replyChipBg;
  final Color canvasBg;
  final Color chromeBg;
  final Color surface;
  final Color surfaceSubtle;
  final Color surfaceElevated;
  final Color divider;
  final Color cardBorder;
  final Color textPrimary;
  final Color textSecondary;
  final Color textHint;
  final Color listSelectedBg;
  final Color pinnedRowBg;
  final Color incomingBubble;
  final Color outgoingBubbleTop;
  final Color outgoingBubbleBottom;
  final Color outgoingText;
  final List<Color> heroGradient;
  final List<Color> backdropGradient;
  final Color chipBg;
  final Color chipSelectedBg;
  final Color chipSelectedText;
  final Color bannerErrorBg;
  final Color bannerWarnBg;
  final Color bannerWarnBorder;
  final List<BoxShadow> cardShadow;
  final List<BoxShadow> elevatedShadow;

  static const Color _meshAmberLight = Color(0xFFD97706);
  static const Color _meshAmberDark = Color(0xFFF59E0B);

  static const List<BoxShadow> _lightPopoverShadow = <BoxShadow>[
    BoxShadow(color: Color(0x14000000), blurRadius: 12, offset: Offset(0, 4)),
  ];
  static const List<BoxShadow> _darkPopoverShadow = <BoxShadow>[
    BoxShadow(color: Color(0x40000000), blurRadius: 14, offset: Offset(0, 4)),
  ];

  // === 1. Pine Teal (静谧松墨 — Default Signature Identity) ===
  static const WeChatSurfaceColors pineTealLight = WeChatSurfaceColors(
    style: RelayChatVisualStyle.pineTeal,
    isDark: false,
    accent: Color(0xFF0F766E),
    accentDark: Color(0xFF0B5D57),
    meshAmber: _meshAmberLight,
    railBg: Color(0xFFEFEFEA),
    railBorder: Color(0xFFE2E2DC),
    railIcon: Color(0xFF6B706E),
    railActiveBg: Color(0xFFDCEEEB),
    replyChipBg: Color(0xFFE8E8E3),
    canvasBg: Color(0xFFF6F6F4),
    chromeBg: Color(0xFFFAFAF8),
    surface: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFF1F1EE),
    surfaceElevated: Color(0xFFFFFFFF),
    divider: Color(0xFFE6E5E0),
    cardBorder: Color(0xFFE4E3DD),
    textPrimary: Color(0xFF171A19),
    textSecondary: Color(0xFF676D6B),
    textHint: Color(0xFF9EA4A1),
    listSelectedBg: Color(0xFFE8EFEA),
    pinnedRowBg: Color(0xFFF3F4F1),
    incomingBubble: Color(0xFFFFFFFF),
    outgoingBubbleTop: Color(0xFFD8F0EA),
    outgoingBubbleBottom: Color(0xFFD8F0EA),
    outgoingText: Color(0xFF122B27),
    heroGradient: <Color>[Color(0xFFFFFFFF), Color(0xFFFFFFFF)],
    backdropGradient: <Color>[Color(0xFFF6F6F4), Color(0xFFF6F6F4)],
    chipBg: Color(0xFFF1F1EE),
    chipSelectedBg: Color(0xFFDDF2EE),
    chipSelectedText: Color(0xFF0B5D57),
    bannerErrorBg: Color(0xFFFFF1F0),
    bannerWarnBg: Color(0xFFFFF7E6),
    bannerWarnBorder: Color(0xFFF3D19E),
    cardShadow: <BoxShadow>[],
    elevatedShadow: _lightPopoverShadow,
  );

  static const WeChatSurfaceColors pineTealDark = WeChatSurfaceColors(
    style: RelayChatVisualStyle.pineTeal,
    isDark: true,
    accent: Color(0xFF14B8A6),
    accentDark: Color(0xFF0D9488),
    meshAmber: _meshAmberDark,
    railBg: Color(0xFF151717),
    railBorder: Color(0xFF242828),
    railIcon: Color(0xFF838C8B),
    railActiveBg: Color(0xFF193230),
    replyChipBg: Color(0xFF222626),
    canvasBg: Color(0xFF111313),
    chromeBg: Color(0xFF171919),
    surface: Color(0xFF1B1E1E),
    surfaceSubtle: Color(0xFF232727),
    surfaceElevated: Color(0xFF262B2B),
    divider: Color(0xFF272C2C),
    cardBorder: Color(0xFF2E3434),
    textPrimary: Color(0xFFE9ECEB),
    textSecondary: Color(0xFF8F9997),
    textHint: Color(0xFF5D6665),
    listSelectedBg: Color(0xFF1D302E),
    pinnedRowBg: Color(0xFF1F2323),
    incomingBubble: Color(0xFF242828),
    outgoingBubbleTop: Color(0xFF134E4A),
    outgoingBubbleBottom: Color(0xFF134E4A),
    outgoingText: Color(0xFFF0FDFA),
    heroGradient: <Color>[Color(0xFF1B1E1E), Color(0xFF1B1E1E)],
    backdropGradient: <Color>[Color(0xFF111313), Color(0xFF111313)],
    chipBg: Color(0xFF232727),
    chipSelectedBg: Color(0xFF163835),
    chipSelectedText: Color(0xFF5EEAD4),
    bannerErrorBg: Color(0xFF2E1818),
    bannerWarnBg: Color(0xFF2B2214),
    bannerWarnBorder: Color(0xFF5C471C),
    cardShadow: <BoxShadow>[],
    elevatedShadow: _darkPopoverShadow,
  );

  // === 2. Signal Cobalt (曜石信号 — Modern International Clarity) ===
  static const WeChatSurfaceColors signalCobaltLight = WeChatSurfaceColors(
    style: RelayChatVisualStyle.signalCobalt,
    isDark: false,
    accent: Color(0xFF2563EB),
    accentDark: Color(0xFF1D4ED8),
    meshAmber: _meshAmberLight,
    railBg: Color(0xFFEEF1F6),
    railBorder: Color(0xFFE0E5EE),
    railIcon: Color(0xFF647084),
    railActiveBg: Color(0xFFDCE8FD),
    replyChipBg: Color(0xFFE8ECF2),
    canvasBg: Color(0xFFF7F8FA),
    chromeBg: Color(0xFFFBFCFD),
    surface: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFF0F2F6),
    surfaceElevated: Color(0xFFFFFFFF),
    divider: Color(0xFFE4E7EE),
    cardBorder: Color(0xFFE2E6EE),
    textPrimary: Color(0xFF141821),
    textSecondary: Color(0xFF626C7D),
    textHint: Color(0xFF9AA3B2),
    listSelectedBg: Color(0xFFE8F0FE),
    pinnedRowBg: Color(0xFFF2F5FA),
    incomingBubble: Color(0xFFECEFF4),
    outgoingBubbleTop: Color(0xFF2563EB),
    outgoingBubbleBottom: Color(0xFF2563EB),
    outgoingText: Color(0xFFFFFFFF),
    heroGradient: <Color>[Color(0xFFFFFFFF), Color(0xFFFFFFFF)],
    backdropGradient: <Color>[Color(0xFFF7F8FA), Color(0xFFF7F8FA)],
    chipBg: Color(0xFFF0F2F6),
    chipSelectedBg: Color(0xFFE4EDFE),
    chipSelectedText: Color(0xFF1D4ED8),
    bannerErrorBg: Color(0xFFFFF1F0),
    bannerWarnBg: Color(0xFFFFF7E6),
    bannerWarnBorder: Color(0xFFF3D19E),
    cardShadow: <BoxShadow>[],
    elevatedShadow: _lightPopoverShadow,
  );

  static const WeChatSurfaceColors signalCobaltDark = WeChatSurfaceColors(
    style: RelayChatVisualStyle.signalCobalt,
    isDark: true,
    accent: Color(0xFF3B82F6),
    accentDark: Color(0xFF2563EB),
    meshAmber: _meshAmberDark,
    railBg: Color(0xFF14171D),
    railBorder: Color(0xFF232833),
    railIcon: Color(0xFF818CA0),
    railActiveBg: Color(0xFF1B2B4B),
    replyChipBg: Color(0xFF212631),
    canvasBg: Color(0xFF101217),
    chromeBg: Color(0xFF151820),
    surface: Color(0xFF1A1E27),
    surfaceSubtle: Color(0xFF232834),
    surfaceElevated: Color(0xFF262C3A),
    divider: Color(0xFF262C38),
    cardBorder: Color(0xFF2E3544),
    textPrimary: Color(0xFFECEFF5),
    textSecondary: Color(0xFF8E99AD),
    textHint: Color(0xFF5D677B),
    listSelectedBg: Color(0xFF1D2B47),
    pinnedRowBg: Color(0xFF1E232E),
    incomingBubble: Color(0xFF242A36),
    outgoingBubbleTop: Color(0xFF2563EB),
    outgoingBubbleBottom: Color(0xFF2563EB),
    outgoingText: Color(0xFFFFFFFF),
    heroGradient: <Color>[Color(0xFF1A1E27), Color(0xFF1A1E27)],
    backdropGradient: <Color>[Color(0xFF101217), Color(0xFF101217)],
    chipBg: Color(0xFF232834),
    chipSelectedBg: Color(0xFF1B2C4E),
    chipSelectedText: Color(0xFF93C5FD),
    bannerErrorBg: Color(0xFF2E1818),
    bannerWarnBg: Color(0xFF2B2214),
    bannerWarnBorder: Color(0xFF5C471C),
    cardShadow: <BoxShadow>[],
    elevatedShadow: _darkPopoverShadow,
  );

  // === 3. Warm Paper & Olive (宣纸暖墨 — Calm Editorial / VoxBar Family) ===
  static const WeChatSurfaceColors warmPaperLight = WeChatSurfaceColors(
    style: RelayChatVisualStyle.warmPaper,
    isDark: false,
    accent: Color(0xFF4A6B18),
    accentDark: Color(0xFF3A5412),
    meshAmber: _meshAmberLight,
    railBg: Color(0xFFEFEFE7),
    railBorder: Color(0xFFE3E2D7),
    railIcon: Color(0xFF706E64),
    railActiveBg: Color(0xFFE3ECD2),
    replyChipBg: Color(0xFFEAE8DF),
    canvasBg: Color(0xFFF7F6F1),
    chromeBg: Color(0xFFFAF9F5),
    surface: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFF1F0E9),
    surfaceElevated: Color(0xFFFFFFFF),
    divider: Color(0xFFE6E4DB),
    cardBorder: Color(0xFFE4E2D8),
    textPrimary: Color(0xFF1A1A17),
    textSecondary: Color(0xFF66655C),
    textHint: Color(0xFF9B998E),
    listSelectedBg: Color(0xFFEAEFD9),
    pinnedRowBg: Color(0xFFF3F2EB),
    incomingBubble: Color(0xFFFFFFFF),
    outgoingBubbleTop: Color(0xFFE6EED6),
    outgoingBubbleBottom: Color(0xFFE6EED6),
    outgoingText: Color(0xFF1E2B11),
    heroGradient: <Color>[Color(0xFFFFFFFF), Color(0xFFFFFFFF)],
    backdropGradient: <Color>[Color(0xFFF7F6F1), Color(0xFFF7F6F1)],
    chipBg: Color(0xFFF1F0E9),
    chipSelectedBg: Color(0xFFE6EED6),
    chipSelectedText: Color(0xFF3A5412),
    bannerErrorBg: Color(0xFFFFF1F0),
    bannerWarnBg: Color(0xFFFFF7E6),
    bannerWarnBorder: Color(0xFFF3D19E),
    cardShadow: <BoxShadow>[],
    elevatedShadow: _lightPopoverShadow,
  );

  static const WeChatSurfaceColors warmPaperDark = WeChatSurfaceColors(
    style: RelayChatVisualStyle.warmPaper,
    isDark: true,
    accent: Color(0xFF8EB144),
    accentDark: Color(0xFF749630),
    meshAmber: _meshAmberDark,
    railBg: Color(0xFF171714),
    railBorder: Color(0xFF282823),
    railIcon: Color(0xFF8B897E),
    railActiveBg: Color(0xFF293319),
    replyChipBg: Color(0xFF24241F),
    canvasBg: Color(0xFF131311),
    chromeBg: Color(0xFF181815),
    surface: Color(0xFF1D1D1A),
    surfaceSubtle: Color(0xFF252520),
    surfaceElevated: Color(0xFF282822),
    divider: Color(0xFF2B2B25),
    cardBorder: Color(0xFF32322B),
    textPrimary: Color(0xFFF0EFEA),
    textSecondary: Color(0xFF98968B),
    textHint: Color(0xFF66645B),
    listSelectedBg: Color(0xFF28301B),
    pinnedRowBg: Color(0xFF21211D),
    incomingBubble: Color(0xFF262621),
    outgoingBubbleTop: Color(0xFF2E4016),
    outgoingBubbleBottom: Color(0xFF2E4016),
    outgoingText: Color(0xFFF3F7EB),
    heroGradient: <Color>[Color(0xFF1D1D1A), Color(0xFF1D1D1A)],
    backdropGradient: <Color>[Color(0xFF131311), Color(0xFF131311)],
    chipBg: Color(0xFF252520),
    chipSelectedBg: Color(0xFF2A3618),
    chipSelectedText: Color(0xFFB5D66B),
    bannerErrorBg: Color(0xFF2E1818),
    bannerWarnBg: Color(0xFF2B2214),
    bannerWarnBorder: Color(0xFF5C471C),
    cardShadow: <BoxShadow>[],
    elevatedShadow: _darkPopoverShadow,
  );

  static const WeChatSurfaceColors light = pineTealLight;
  static const WeChatSurfaceColors dark = pineTealDark;

  static WeChatSurfaceColors forStyle(
    RelayChatVisualStyle style,
    Brightness brightness,
  ) {
    final isDark = brightness == Brightness.dark;
    return switch (style) {
      RelayChatVisualStyle.pineTeal => isDark ? pineTealDark : pineTealLight,
      RelayChatVisualStyle.signalCobalt =>
        isDark ? signalCobaltDark : signalCobaltLight,
      RelayChatVisualStyle.warmPaper => isDark ? warmPaperDark : warmPaperLight,
    };
  }

  @override
  WeChatSurfaceColors copyWith({
    RelayChatVisualStyle? style,
    bool? isDark,
    Color? accent,
    Color? accentDark,
  }) => WeChatSurfaceColors(
    style: style ?? this.style,
    isDark: isDark ?? this.isDark,
    accent: accent ?? this.accent,
    accentDark: accentDark ?? this.accentDark,
    meshAmber: meshAmber,
    railBg: railBg,
    railBorder: railBorder,
    railIcon: railIcon,
    railActiveBg: railActiveBg,
    replyChipBg: replyChipBg,
    canvasBg: canvasBg,
    chromeBg: chromeBg,
    surface: surface,
    surfaceSubtle: surfaceSubtle,
    surfaceElevated: surfaceElevated,
    divider: divider,
    cardBorder: cardBorder,
    textPrimary: textPrimary,
    textSecondary: textSecondary,
    textHint: textHint,
    listSelectedBg: listSelectedBg,
    pinnedRowBg: pinnedRowBg,
    incomingBubble: incomingBubble,
    outgoingBubbleTop: outgoingBubbleTop,
    outgoingBubbleBottom: outgoingBubbleBottom,
    outgoingText: outgoingText,
    heroGradient: heroGradient,
    backdropGradient: backdropGradient,
    chipBg: chipBg,
    chipSelectedBg: chipSelectedBg,
    chipSelectedText: chipSelectedText,
    bannerErrorBg: bannerErrorBg,
    bannerWarnBg: bannerWarnBg,
    bannerWarnBorder: bannerWarnBorder,
    cardShadow: cardShadow,
    elevatedShadow: elevatedShadow,
  );

  @override
  WeChatSurfaceColors lerp(
    covariant ThemeExtension<WeChatSurfaceColors>? other,
    double t,
  ) {
    if (other is! WeChatSurfaceColors) return this;
    return t < 0.5 ? this : other;
  }
}

/// Lightweight Latin-first cross-platform typography tokens (SIL OFL 1.1).
///
/// Primary Latin & numeric UI uses bundled [Inter] (400/500/600, ~1.2 MB) and
/// technical text uses bundled [JetBrainsMono] (400, ~268 KB), while Chinese
/// glyphs fall back directly to each OS's crisp native typeface (`PingFang SC`
/// on Apple, `HarmonyOS Sans SC`/`MiSans`/`Noto Sans CJK SC` on Android,
/// `Microsoft YaHei UI` on Windows, `Noto Sans CJK SC` on Linux) — keeping the
/// repository and app bundles lean (~1.5 MB total).
abstract final class WeChatTypography {
  static const Locale zhCnLocale = Locale('zh', 'CN');

  /// Explicit package-qualified family names keep bundled fonts resolvable
  /// without prefixing system fonts (such as `PingFang SC` or Emoji) in
  /// [TextStyle.fontFamilyFallback].
  static const String sansFamily = 'packages/relaychat_ui/Inter';
  static const String monoFamily = 'packages/relaychat_ui/JetBrainsMono';

  static const List<FontFeature> tabular = <FontFeature>[
    FontFeature.tabularFigures(),
  ];

  static String primaryFontFamily([TargetPlatform? platform]) => sansFamily;

  static List<String> platformFontFallback([TargetPlatform? platform]) {
    return switch (platform ?? defaultTargetPlatform) {
      TargetPlatform.macOS || TargetPlatform.iOS => const <String>[
        'PingFang SC',
        'Hiragino Sans GB',
        'Apple Color Emoji',
        'Noto Color Emoji',
      ],
      TargetPlatform.windows => const <String>[
        'Microsoft YaHei UI',
        'Microsoft YaHei',
        'Segoe UI Emoji',
        'Noto Color Emoji',
      ],
      TargetPlatform.android => const <String>[
        'HarmonyOS Sans SC',
        'MiSans',
        'Noto Sans CJK SC',
        'Noto Sans SC',
        'Noto Color Emoji',
      ],
      TargetPlatform.linux || TargetPlatform.fuchsia => const <String>[
        'Noto Sans CJK SC',
        'Source Han Sans SC',
        'WenQuanYi Micro Hei',
        'Noto Color Emoji',
      ],
    };
  }

  static TextStyle mono({
    double fontSize = 12,
    FontWeight fontWeight = FontWeight.w400,
    double? height,
    Color? color,
    double? letterSpacing,
    TargetPlatform? platform,
  }) => TextStyle(
    fontFamily: monoFamily,
    fontFamilyFallback: platformFontFallback(platform),
    fontSize: fontSize,
    fontWeight: fontWeight,
    height: height,
    color: color,
    letterSpacing: letterSpacing,
    fontFeatures: tabular,
  );
}

/// Refined flagship WeChat-inspired color palette, gradients, and elevation tokens.
abstract final class WeChatColors {
  static WeChatSurfaceColors of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<WeChatSurfaceColors>() ??
        (theme.brightness == Brightness.dark
            ? WeChatSurfaceColors.dark
            : WeChatSurfaceColors.light);
  }

  static const Color brandGreen = Color(0xFF0F766E);
  static const Color brandGreenBright = Color(0xFF14B8A6);
  static const Color brandGreenDark = Color(0xFF0B5D57);
  static const Color meshAmber = Color(0xFFD97706);
  static const Color outgoingBubble = Color(0xFFD8F0EA);
  static const Color outgoingBubbleTop = Color(0xFFD8F0EA);
  static const Color outgoingBubbleBottom = Color(0xFFD8F0EA);
  static const Color incomingBubble = Color(0xFFFFFFFF);
  static const Color canvasBg = Color(0xFFF6F6F4);
  static const Color chromeBg = Color(0xFFFAFAF8);
  static const Color desktopRailBg = Color(0xFFEFEFEA);
  static const Color desktopRailBgBottom = Color(0xFFEFEFEA);
  static const Color desktopRailIcon = Color(0xFF6B706E);
  static const Color listSelectedBg = Color(0xFFE8EFEA);
  static const Color pinnedRowBg = Color(0xFFF3F4F1);
  static const Color cellBg = Color(0xFFFFFFFF);
  static const Color divider = Color(0xFFE6E5E0);
  static const Color cardBorder = Color(0xFFE4E3DD);
  static const Color textPrimary = Color(0xFF171A19);
  static const Color textSecondary = Color(0xFF676D6B);
  static const Color textHint = Color(0xFF9EA4A1);
  static const Color unreadRed = Color(0xFFEA4335);
  static const Color linkBlue = Color(0xFF3B669C);
  static const Color orangeAccent = Color(0xFFD97706);
  static const Color blueAccent = Color(0xFF2563EB);
  static const Color indigoAccent = Color(0xFF5B5CE6);

  /// Flat WeChat 4.0 surface hierarchy: zero drop shadows on inline cards.
  static const List<BoxShadow> cardShadow = <BoxShadow>[];

  /// Restrained shadow reserved strictly for floating popovers & modal dialogs.
  static const List<BoxShadow> elevatedShadow = <BoxShadow>[
    BoxShadow(color: Color(0x14000000), blurRadius: 12, offset: Offset(0, 4)),
  ];

  static const List<Color> avatarPalette = <Color>[
    Color(0xFF0BB860),
    Color(0xFF2589FF),
    Color(0xFFF5922E),
    Color(0xFF6C63FF),
    Color(0xFF0EA5A4),
    Color(0xFFEF5A52),
  ];

  static const List<(Color, Color)> avatarGradients = <(Color, Color)>[
    (Color(0xFF16D372), Color(0xFF059E50)),
    (Color(0xFF45A2FF), Color(0xFF1D6FE2)),
    (Color(0xFFFFB24A), Color(0xFFEC7A1C)),
    (Color(0xFF847BFF), Color(0xFF544CE6)),
    (Color(0xFF22C6BD), Color(0xFF0A8F8D)),
    (Color(0xFFFF7A6B), Color(0xFFE0453E)),
  ];

  static int _seedHash(String seed) {
    if (seed.isEmpty) return 0;
    var hash = 0;
    for (final rune in seed.runes) {
      hash = ((hash * 31) + rune) & 0x7fffffff;
    }
    return hash;
  }

  static Color avatarColorFor(String seed) =>
      avatarPalette[_seedHash(seed) % avatarPalette.length];

  static LinearGradient avatarGradientFor(String seed, {Color? baseColor}) {
    if (baseColor != null) {
      final hsl = HSLColor.fromColor(baseColor);
      final light = hsl
          .withLightness((hsl.lightness + 0.08).clamp(0.0, 0.92))
          .toColor();
      final dark = hsl
          .withLightness((hsl.lightness - 0.07).clamp(0.08, 1.0))
          .toColor();
      return LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [light, dark],
      );
    }
    final (start, end) =
        avatarGradients[_seedHash(seed) % avatarGradients.length];
    return LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [start, end],
    );
  }
}

/// Shared desktop & responsive layout geometry so switching across all four
/// primary tabs keeps both horizontal and vertical seams pixel-locked.
abstract final class WeChatLayout {
  static const double desktopSplitBreakpoint = 780;
  static const double desktopMasterWidth = 324;
  static const double desktopHeaderHeight = 58;
  static const double desktopGroupDrawerWidth = 320;
  static const double chatReadingMaxWidth = 860;
}

/// Builds the WeChat-inspired Material theme with platform-native Simplified
/// Chinese typography, balanced CJK line-heights, optical vertical centering,
/// adaptive Light / Dark surfaces, sleek desktop scrollbars, and Emoji fallback.
ThemeData buildWeChatTheme({
  List<String>? fontFallback,
  TargetPlatform? targetPlatform,
  Brightness brightness = Brightness.light,
  RelayChatVisualStyle visualStyle = RelayChatVisualStyle.pineTeal,
}) {
  final isDark = brightness == Brightness.dark;
  final pal = WeChatSurfaceColors.forStyle(visualStyle, brightness);
  final primaryFont = WeChatTypography.primaryFontFamily(targetPlatform);
  final effectiveFallback = <String>[
    ...?fontFallback,
    for (final f in WeChatTypography.platformFontFallback(targetPlatform))
      if (fontFallback == null || !fontFallback.contains(f)) f,
  ];

  TextStyle cjkStyle({
    required double fontSize,
    FontWeight fontWeight = FontWeight.w400,
    double height = 1.42,
    double letterSpacing = 0.0,
    Color? color,
  }) => TextStyle(
    fontFamily: primaryFont,
    fontFamilyFallback: effectiveFallback,
    locale: WeChatTypography.zhCnLocale,
    fontSize: fontSize,
    fontWeight: fontWeight,
    height: height,
    letterSpacing: letterSpacing,
    color: color ?? pal.textPrimary,
    leadingDistribution: TextLeadingDistribution.even,
  );

  final scheme =
      ColorScheme.fromSeed(
        seedColor: pal.accent,
        brightness: brightness,
      ).copyWith(
        primary: pal.accent,
        onPrimary: Colors.white,
        primaryContainer: pal.chipSelectedBg,
        onPrimaryContainer: pal.textPrimary,
        secondary: isDark ? const Color(0xFF7FA6E0) : WeChatColors.linkBlue,
        surface: pal.surface,
        onSurface: pal.textPrimary,
        surfaceContainerLowest: pal.surface,
        surfaceContainerLow: pal.chromeBg,
        surfaceContainer: pal.canvasBg,
        surfaceContainerHigh: pal.surfaceElevated,
        outlineVariant: pal.divider,
        error: WeChatColors.unreadRed,
      );

  final base = ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: primaryFont,
    fontFamilyFallback: effectiveFallback,
    scaffoldBackgroundColor: pal.canvasBg,
    dividerColor: pal.divider,
    extensions: <ThemeExtension<dynamic>>[pal],
  );

  final cjkTextTheme = base.textTheme
      .apply(
        fontFamily: primaryFont,
        fontFamilyFallback: effectiveFallback,
        bodyColor: pal.textPrimary,
        displayColor: pal.textPrimary,
      )
      .copyWith(
        headlineSmall: cjkStyle(
          fontSize: 21,
          fontWeight: FontWeight.w600,
          height: 1.30,
          letterSpacing: -0.35,
        ),
        titleLarge: cjkStyle(
          fontSize: 18,
          fontWeight: FontWeight.w600,
          height: 1.32,
          letterSpacing: -0.25,
        ),
        titleMedium: cjkStyle(
          fontSize: 15.5,
          fontWeight: FontWeight.w600,
          height: 1.35,
          letterSpacing: -0.15,
        ),
        titleSmall: cjkStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          height: 1.35,
          letterSpacing: -0.05,
        ),
        bodyLarge: cjkStyle(
          fontSize: 15,
          fontWeight: FontWeight.w400,
          height: 1.48,
          letterSpacing: 0.0,
        ),
        bodyMedium: cjkStyle(
          fontSize: 14,
          fontWeight: FontWeight.w400,
          height: 1.46,
          letterSpacing: 0.0,
        ),
        bodySmall: cjkStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w400,
          height: 1.42,
          letterSpacing: 0.0,
          color: pal.textSecondary,
        ),
        labelLarge: cjkStyle(
          fontSize: 14,
          fontWeight: FontWeight.w500,
          height: 1.28,
          letterSpacing: 0.0,
        ),
        labelMedium: cjkStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
          height: 1.25,
          letterSpacing: 0.0,
          color: pal.textSecondary,
        ),
        labelSmall: cjkStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w500,
          height: 1.22,
          letterSpacing: 0.0,
          color: pal.textHint,
        ),
      );

  return base.copyWith(
    textTheme: cjkTextTheme,
    primaryTextTheme: cjkTextTheme,
    iconTheme: IconThemeData(color: pal.textPrimary, size: 22),
    appBarTheme: AppBarTheme(
      backgroundColor: pal.chromeBg,
      foregroundColor: pal.textPrimary,
      iconTheme: IconThemeData(color: pal.textPrimary, size: 22),
      actionsIconTheme: IconThemeData(color: pal.textPrimary, size: 22),
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: true,
      systemOverlayStyle: isDark
          ? SystemUiOverlayStyle.light.copyWith(
              statusBarColor: Colors.transparent,
              systemNavigationBarColor: Colors.transparent,
            )
          : SystemUiOverlayStyle.dark.copyWith(
              statusBarColor: Colors.transparent,
              systemNavigationBarColor: Colors.transparent,
            ),
      titleTextStyle: cjkStyle(
        fontSize: 17,
        fontWeight: FontWeight.w600,
        height: 1.3,
        letterSpacing: 0.0,
      ),
    ),
    cardTheme: CardThemeData(
      color: pal.surface,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: pal.accent,
        foregroundColor: Colors.white,
        elevation: 0,
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: cjkStyle(
          fontSize: 14.5,
          fontWeight: FontWeight.w600,
          height: 1.25,
          letterSpacing: 0.0,
          color: Colors.white,
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: pal.textPrimary,
        backgroundColor: pal.surface,
        side: BorderSide(color: pal.cardBorder),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: cjkStyle(
          fontSize: 14,
          fontWeight: FontWeight.w500,
          height: 1.25,
          letterSpacing: 0.0,
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: pal.textSecondary,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: cjkStyle(
          fontSize: 14,
          fontWeight: FontWeight.w500,
          height: 1.25,
          letterSpacing: 0.0,
          color: pal.textSecondary,
        ),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: pal.surfaceSubtle,
      hoverColor: pal.surfaceElevated,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      labelStyle: cjkStyle(
        fontSize: 13.5,
        fontWeight: FontWeight.w500,
        height: 1.3,
        color: pal.textSecondary,
      ),
      hintStyle: cjkStyle(fontSize: 13.5, height: 1.35, color: pal.textHint),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: pal.cardBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: pal.cardBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide(color: pal.accent, width: 1.4),
      ),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbVisibility: const WidgetStatePropertyAll<bool>(false),
      thickness: const WidgetStatePropertyAll<double>(6),
      radius: const Radius.circular(6),
      thumbColor: WidgetStateProperty.resolveWith<Color>(
        (states) => states.contains(WidgetState.hovered)
            ? pal.textHint.withValues(alpha: 0.65)
            : pal.textHint.withValues(alpha: 0.35),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: const WidgetStatePropertyAll<Color>(Colors.white),
      trackColor: WidgetStateProperty.resolveWith<Color>(
        (states) => states.contains(WidgetState.selected)
            ? pal.accent
            : (isDark ? const Color(0xFF3A3A3A) : const Color(0xFFD8D8D8)),
      ),
      trackOutlineColor: const WidgetStatePropertyAll<Color>(
        Colors.transparent,
      ),
      trackOutlineWidth: const WidgetStatePropertyAll<double>(0),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF2B3544) : const Color(0xFF1F242D),
        borderRadius: BorderRadius.circular(8),
      ),
      textStyle: cjkStyle(
        fontSize: 12,
        fontWeight: FontWeight.w500,
        height: 1.25,
        color: Colors.white,
      ),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: pal.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 18,
      shadowColor: const Color(0x280F172A),
      titleTextStyle: cjkStyle(
        fontSize: 16.5,
        fontWeight: FontWeight.w600,
        height: 1.32,
      ),
      contentTextStyle: cjkStyle(
        fontSize: 14,
        height: 1.48,
        color: pal.textSecondary,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: pal.surfaceElevated,
      surfaceTintColor: Colors.transparent,
      elevation: 14,
      shadowColor: const Color(0x240F172A),
      textStyle: cjkStyle(fontSize: 13.5, fontWeight: FontWeight.w500),
      labelTextStyle: WidgetStatePropertyAll(
        cjkStyle(fontSize: 13.5, fontWeight: FontWeight.w500),
      ),
      iconColor: pal.textPrimary,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: pal.cardBorder, width: 0.9),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: isDark
          ? const Color(0xFF232C3A)
          : const Color(0xFF1F242D),
      contentTextStyle: cjkStyle(
        fontSize: 13.5,
        fontWeight: FontWeight.w500,
        color: Colors.white,
      ),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
  );
}

/// Signature WeChat rounded-square avatar (`borderRadius: 6`) with optional
/// top-right red unread badge.
class WeChatAvatar extends StatelessWidget {
  const WeChatAvatar({
    super.key,
    required this.label,
    this.seed,
    this.icon,
    this.imagePath,
    this.backgroundColor,
    this.size = 44,
    this.unreadCount = 0,
    this.badgeKey,
    this.showMutedRedDot = false,
  });

  final String label;
  final String? seed;
  final IconData? icon;
  final String? imagePath;
  final Color? backgroundColor;
  final double size;
  final int unreadCount;
  final Key? badgeKey;
  final bool showMutedRedDot;

  String _initial() {
    final trimmed = label.trim().replaceFirst(RegExp(r'^\[[^\]]+\]\s*'), '');
    if (trimmed.isEmpty) return '微';
    for (final rune in trimmed.runes) {
      final ch = String.fromCharCode(rune);
      if (ch.trim().isNotEmpty && ch != '#') {
        return ch.toUpperCase();
      }
    }
    return '微';
  }

  @override
  Widget build(BuildContext context) {
    final fillColor =
        backgroundColor ?? WeChatColors.avatarColorFor(seed ?? label);
    final radius = BorderRadius.circular((size * 0.14).clamp(4.0, 8.0));
    final rawPath = imagePath;
    final hasPath = rawPath != null && rawPath.isNotEmpty;
    final vaultB64 = (rawPath != null && rawPath.startsWith('vault-b64:'))
        ? rawPath.substring('vault-b64:'.length)
        : null;
    final memoryPhoto = vaultB64 != null
        ? UiAssetCache.shared.thumbnailImage('vault-avatar', vaultB64)
        : null;

    Widget buildFallback() => icon != null
        ? Icon(icon, color: Colors.white, size: size * 0.50)
        : Text(
            _initial(),
            style: TextStyle(
              color: Colors.white,
              fontSize: size * 0.42,
              fontWeight: FontWeight.w600,
              height: 1.0,
            ),
          );

    Widget buildBox(BuildContext ctx, bool hasPhoto) {
      final ImageProvider? provider =
          memoryPhoto ??
          (hasPhoto && rawPath != null ? FileImage(File(rawPath)) : null);
      final showPhoto = provider != null;
      // Only subscribe to MediaQuery DPR and enable GPU Clip.antiAlias when
      // actually rasterizing a photo; text/icon initials need zero stencil clip.
      final decodePx = showPhoto
          ? (size * MediaQuery.devicePixelRatioOf(ctx)).round().clamp(48, 256)
          : 0;
      return Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: fillColor, borderRadius: radius),
        clipBehavior: showPhoto ? Clip.antiAlias : Clip.none,
        child: showPhoto
            ? Image(
                image: ResizeImage(
                  provider,
                  width: decodePx,
                  height: decodePx,
                  policy: ResizeImagePolicy.fit,
                ),
                width: size,
                height: size,
                filterQuality: FilterQuality.low,
                gaplessPlayback: true,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) {
                  if (vaultB64 == null && rawPath != null) {
                    UiAssetCache.shared.markFileMissing(rawPath);
                  }
                  return buildFallback();
                },
              )
            : buildFallback(),
      );
    }

    final box = memoryPhoto != null
        ? buildBox(context, true)
        : hasPath
        ? ValueListenableBuilder<int>(
            valueListenable: UiAssetCache.shared.fileAvailabilityListenable,
            builder: (ctx, _, _) => buildBox(
              ctx,
              UiAssetCache.shared.isFilePresent(
                rawPath,
                assumePresentUntilVerified: true,
              ),
            ),
          )
        : buildBox(context, false);

    if (unreadCount <= 0) return box;

    if (showMutedRedDot) {
      return Stack(
        clipBehavior: Clip.none,
        children: [
          box,
          Positioned(
            right: -3,
            top: -3,
            child: Container(
              key: badgeKey,
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: WeChatColors.unreadRed,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.2),
              ),
            ),
          ),
        ],
      );
    }

    final text = unreadCount > 99 ? '99+' : '$unreadCount';
    return Stack(
      clipBehavior: Clip.none,
      children: [
        box,
        Positioned(
          right: -6,
          top: -6,
          child: Container(
            key: badgeKey,
            constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: WeChatColors.unreadRed,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white, width: 1.2),
            ),
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                height: 1.1,
                leadingDistribution: TextLeadingDistribution.even,
                fontFeatures: WeChatTypography.tabular,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Elevated rounded white card group with crisp hairline borders and soft
/// ambient depth.
class WeChatCellGroup extends StatelessWidget {
  const WeChatCellGroup({
    super.key,
    required this.children,
    this.header,
    this.margin = const EdgeInsets.fromLTRB(12, 0, 12, 10),
    this.borderRadius = 8,
  });

  final List<Widget> children;
  final String? header;
  final EdgeInsetsGeometry margin;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final radius = borderRadius > 0
        ? BorderRadius.circular(borderRadius)
        : null;
    return Padding(
      padding: margin,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (header != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
              child: Text(
                header!,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 0.3,
                  color: pal.textSecondary,
                ),
              ),
            ),
          Container(
            decoration: BoxDecoration(
              color: pal.surface,
              borderRadius: radius,
              border: borderRadius > 0
                  ? Border.all(color: pal.cardBorder, width: 0.8)
                  : null,
              boxShadow: borderRadius > 0 ? pal.cardShadow : null,
            ),
            child: Material(
              color: Colors.transparent,
              borderRadius: radius,
              clipBehavior: borderRadius > 0 ? Clip.antiAlias : Clip.none,
              child: Column(
                children: [
                  for (var i = 0; i < children.length; i++) ...[
                    children[i],
                    if (i < children.length - 1)
                      Padding(
                        padding: const EdgeInsets.only(left: 58),
                        child: Divider(
                          height: 0.6,
                          thickness: 0.6,
                          color: pal.divider,
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Elevated rounded expansion panel backed by a real [Material] surface
/// so nested interactive rows and custom controls render ink splashes cleanly.
class WeChatPanel extends StatelessWidget {
  const WeChatPanel({
    super.key,
    required this.child,
    this.margin = const EdgeInsets.fromLTRB(12, 0, 12, 10),
    this.padding = const EdgeInsets.all(16),
    this.borderRadius = 8,
  });

  final Widget child;
  final EdgeInsetsGeometry margin;
  final EdgeInsetsGeometry padding;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final radius = BorderRadius.circular(borderRadius);
    return Padding(
      padding: margin,
      child: Container(
        decoration: BoxDecoration(
          color: pal.surface,
          borderRadius: radius,
          border: Border.all(color: pal.cardBorder, width: 0.8),
          boxShadow: pal.cardShadow,
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }
}

/// Single refined list row with gradient squircle icon, title, trailing value,
/// and right chevron (rotates smoothly when [expanded] is provided).
class WeChatCell extends StatelessWidget {
  const WeChatCell({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.iconColor = WeChatColors.brandGreen,
    this.leading,
    this.valueText,
    this.trailing,
    this.showChevron = true,
    this.selected = false,
    this.expanded = false,
    this.onTap,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final Color iconColor;
  final Widget? leading;
  final String? valueText;
  final Widget? trailing;
  final bool showChevron;
  final bool selected;
  final bool expanded;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    return Ink(
      color: selected ? pal.listSelectedBg : Colors.transparent,
      child: InkWell(
        onTap: onTap == null
            ? null
            : () {
                WeChatPlatform.selectionHaptic();
                onTap!();
              },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13.5),
          child: Row(
            children: [
              if (leading != null) ...[
                leading!,
                const SizedBox(width: 12),
              ] else if (icon != null) ...[
                Container(
                  width: 28,
                  height: 28,
                  decoration: BoxDecoration(
                    color: iconColor,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Icon(icon, color: Colors.white, size: 16.5),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                        height: 1.35,
                        leadingDistribution: TextLeadingDistribution.even,
                        color: pal.textPrimary,
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.38,
                          leadingDistribution: TextLeadingDistribution.even,
                          color: pal.textSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (valueText != null && valueText!.isNotEmpty)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: Text(
                      valueText!,
                      textAlign: TextAlign.end,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        height: 1.35,
                        leadingDistribution: TextLeadingDistribution.even,
                        color: pal.textSecondary,
                      ),
                    ),
                  ),
                ),
              if (trailing != null) ...[const SizedBox(width: 8), trailing!],
              if (showChevron && onTap != null) ...[
                const SizedBox(width: 4),
                AnimatedRotation(
                  turns: expanded ? 0.25 : 0.0,
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  child: Icon(
                    Icons.chevron_right_rounded,
                    size: 20,
                    color: expanded ? pal.accent : pal.textHint,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Consumer-friendly formatting helpers that keep raw protocol jargon hidden.
abstract final class WeChatFormatters {
  static String clipRunes(String value, int maxRunes, {bool ellipsis = false}) {
    final runes = value.runes;
    if (runes.length <= maxRunes) return value;
    final prefix = String.fromCharCodes(runes.take(maxRunes));
    return ellipsis ? '$prefix…' : prefix;
  }

  static String shortId(String raw) {
    final v = raw.trim();
    if (v.isEmpty) return '未设置';
    if (v.contains('@')) return v;
    // Strip raw cryptographic prefixes like npub1 / nsec1 for consumer friendliness
    final cleaned = v.startsWith('npub1')
        ? v.substring(5)
        : v.startsWith('nsec1')
        ? v.substring(5)
        : v;
    final runes = cleaned.runes.toList(growable: false);
    if (runes.length <= 12) return 'wx_$cleaned';
    final head = String.fromCharCodes(runes.take(6));
    final tail = String.fromCharCodes(runes.skip(runes.length - 4));
    return 'wx_${head}_$tail';
  }

  static String formatChatTimestamp(int? epochMs, {bool isEnglish = false}) {
    if (epochMs == null || epochMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final period = isEnglish
        ? (dt.hour < 12 ? 'AM' : 'PM')
        : (dt.hour < 12 ? '上午' : (dt.hour < 18 ? '下午' : '晚上'));
    final sameDay =
        dt.year == now.year && dt.month == now.month && dt.day == now.day;
    if (sameDay) return '$period $hh:$mm';
    final yesterday = now.subtract(const Duration(days: 1));
    if (dt.year == yesterday.year &&
        dt.month == yesterday.month &&
        dt.day == yesterday.day) {
      return isEnglish ? 'Yesterday $hh:$mm' : '昨天 $hh:$mm';
    }
    return isEnglish
        ? '${dt.month}/${dt.day} $hh:$mm'
        : '${dt.month}月${dt.day}日 $hh:$mm';
  }

  static const Map<String, String> _cjkInitialMap = <String, String>{
    '阿': 'A',
    '艾': 'A',
    '安': 'A',
    '白': 'B',
    '包': 'B',
    '毕': 'B',
    '边': 'B',
    '卜': 'B',
    '蔡': 'C',
    '曹': 'C',
    '岑': 'C',
    '常': 'C',
    '陈': 'C',
    '程': 'C',
    '崔': 'C',
    '戴': 'D',
    '邓': 'D',
    '丁': 'D',
    '董': 'D',
    '杜': 'D',
    '段': 'D',
    '范': 'F',
    '方': 'F',
    '冯': 'F',
    '傅': 'F',
    '付': 'F',
    '高': 'G',
    '葛': 'G',
    '龚': 'G',
    '顾': 'G',
    '郭': 'G',
    '韩': 'H',
    '郝': 'H',
    '何': 'H',
    '贺': 'H',
    '侯': 'H',
    '胡': 'H',
    '户': 'H',
    '黄': 'H',
    '吉': 'J',
    '纪': 'J',
    '季': 'J',
    '贾': 'J',
    '江': 'J',
    '姜': 'J',
    '蒋': 'J',
    '金': 'J',
    '康': 'K',
    '柯': 'K',
    '孔': 'K',
    '赖': 'L',
    '兰': 'L',
    '老': 'L',
    '雷': 'L',
    '黎': 'L',
    '李': 'L',
    '梁': 'L',
    '廖': 'L',
    '林': 'L',
    '刘': 'L',
    '龙': 'L',
    '卢': 'L',
    '陆': 'L',
    '路': 'L',
    '吕': 'L',
    '罗': 'L',
    '马': 'M',
    '毛': 'M',
    '孟': 'M',
    '米': 'M',
    '莫': 'M',
    '穆': 'M',
    '倪': 'N',
    '聂': 'N',
    '宁': 'N',
    '牛': 'N',
    '欧': 'O',
    '潘': 'P',
    '庞': 'P',
    '裴': 'P',
    '彭': 'P',
    '戚': 'Q',
    '齐': 'Q',
    '钱': 'Q',
    '乔': 'Q',
    '秦': 'Q',
    '覃': 'Q',
    '邱': 'Q',
    '裘': 'Q',
    '任': 'R',
    '饶': 'R',
    '阮': 'R',
    '邵': 'S',
    '沈': 'S',
    '施': 'S',
    '石': 'S',
    '史': 'S',
    '宋': 'S',
    '苏': 'S',
    '孙': 'S',
    '谭': 'T',
    '汤': 'T',
    '唐': 'T',
    '陶': 'T',
    '田': 'T',
    '童': 'T',
    '万': 'W',
    '汪': 'W',
    '王': 'W',
    '韦': 'W',
    '魏': 'W',
    '温': 'W',
    '文': 'W',
    '翁': 'W',
    '吴': 'W',
    '武': 'W',
    '夏': 'X',
    '向': 'X',
    '肖': 'X',
    '萧': 'X',
    '小': 'X',
    '谢': 'X',
    '熊': 'X',
    '徐': 'X',
    '许': 'X',
    '薛': 'X',
    '严': 'Y',
    '闫': 'Y',
    '杨': 'Y',
    '姚': 'Y',
    '叶': 'Y',
    '易': 'Y',
    '殷': 'Y',
    '尹': 'Y',
    '尤': 'Y',
    '于': 'Y',
    '余': 'Y',
    '俞': 'Y',
    '袁': 'Y',
    '岳': 'Y',
    '曾': 'Z',
    '翟': 'Z',
    '詹': 'Z',
    '张': 'Z',
    '章': 'Z',
    '赵': 'Z',
    '郑': 'Z',
    '钟': 'Z',
    '周': 'Z',
    '朱': 'Z',
    '庄': 'Z',
    '邹': 'Z',
  };

  static String contactIndexLetter(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return '#';
    final first = String.fromCharCode(trimmed.runes.first);
    final upper = first.toUpperCase();
    if (RegExp(r'^[A-Z]$').hasMatch(upper)) return upper;
    return _cjkInitialMap[first] ?? '#';
  }

  static String peerDisplayName(
    String externalId,
    Iterable<PeerSummary> peers, {
    String? myExternalId,
    AccountSummary? myAccount,
    bool isEnglish = false,
  }) {
    if (myAccount != null && myAccount.ownsExternalId(externalId)) {
      return isEnglish ? 'Me' : '我';
    }
    if (myExternalId != null &&
        myExternalId.isNotEmpty &&
        externalId == myExternalId) {
      return isEnglish ? 'Me' : '我';
    }
    for (final p in peers) {
      if (p.externalId == externalId || p.peerId == externalId) {
        if (p.displayName.trim().isNotEmpty) return p.displayName.trim();
      }
    }
    return isEnglish
        ? 'Peer ${clipRunes(externalId, 6)}'
        : '好友 ${clipRunes(externalId, 6)}';
  }

  static String conversationTypeLabel(
    ConversationSummary conv, {
    bool isEnglish = false,
  }) {
    if (conv.isMarmotGroup || conv.kind == 'group') {
      return isEnglish ? 'Group' : '群聊';
    }
    if (conv.kind == 'channel') {
      return (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
          ? (isEnglish ? 'Nearby Channel' : '附近频道')
          : (isEnglish ? 'Public Channel' : '公共频道');
    }
    if (conv.plane == 'relaymesh' || conv.plane == 'bitchat') {
      return isEnglish ? 'Nearby Direct' : '附近直连';
    }
    return isEnglish ? 'Private DM' : '私聊';
  }

  static String conversationSubtitle(
    ConversationSummary conv,
    List<MessageItem> timeline, {
    bool isEnglish = false,
  }) {
    if (timeline.isNotEmpty) {
      final last = timeline.last;
      if (last.isRedacted) {
        return isEnglish ? 'Message retracted' : '撤回了一条消息';
      }
      if (last.attachments.isNotEmpty) {
        final first = last.attachments.first;
        if (first.isAudio) {
          final dur = first.formattedDuration;
          final tag = isEnglish ? '[Voice]' : '[语音]';
          return '$tag ${dur.isNotEmpty ? dur : ""}'.trim();
        }
        if (first.isImage) return isEnglish ? '[Image]' : '[图片]';
        return '${isEnglish ? "[File]" : "[文件]"} ${first.fileName}';
      }
      final body = last.displayText.trim();
      if (body.isNotEmpty) {
        final sos = SosBroadcastCard.tryParse(body);
        if (sos != null) {
          return isEnglish
              ? '[SOS] ${sos.note.isNotEmpty ? sos.note : "Emergency Broadcast"}'
              : '[SOS 求救] ${sos.note.isNotEmpty ? sos.note : "紧急求救广播"}';
        }
        final loc = OfflineLocationCard.tryParse(body);
        if (loc != null) {
          final label = loc.label.isNotEmpty ? loc.label : loc.formattedCoords;
          return isEnglish ? '[Location] $label' : '[位置] $label';
        }
        final actionCard = ApprovalActionCard.tryParse(body);
        if (actionCard != null) {
          return isEnglish
              ? '[Approval] ${actionCard.title}'
              : '[审批] ${actionCard.title}';
        }
        final poll = EncryptedPollCard.tryParse(body);
        if (poll != null) {
          return isEnglish
              ? '[Poll] ${poll.question}'
              : '[投票] ${poll.question}';
        }
        if (PollVotePayload.tryParse(body) != null) {
          return isEnglish ? '[Voted in poll]' : '[参与了投票]';
        }
        return body;
      }
    }
    return switch (conv.kind) {
      'group' => isEnglish ? 'Encrypted group ready' : '群聊已创建，点击开始聊天',
      'channel' =>
        (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
            ? (isEnglish ? 'Offline nearby broadcast' : '附近广播频道')
            : (isEnglish ? 'Public discussion channel' : '公共讨论频道'),
      _ =>
        (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
            ? (isEnglish ? 'Offline direct mesh' : '无网面对面直连')
            : (isEnglish ? 'End-to-end encrypted' : '端到端隐私保护'),
    };
  }

  static String formatTimeShort(int? epochMs, {bool isEnglish = false}) {
    if (epochMs == null || epochMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
    final now = DateTime.now();
    final sameDay =
        dt.year == now.year && dt.month == now.month && dt.day == now.day;
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    if (sameDay) return '$hh:$mm';
    final yesterday = now.subtract(const Duration(days: 1));
    if (dt.year == yesterday.year &&
        dt.month == yesterday.month &&
        dt.day == yesterday.day) {
      return isEnglish ? 'Yesterday' : '昨天';
    }
    return isEnglish ? '${dt.month}/${dt.day}' : '${dt.month}月${dt.day}日';
  }

  static String formatCountdown(int expiresAtMs, {bool isEnglish = false}) {
    final remSec =
        ((expiresAtMs - DateTime.now().millisecondsSinceEpoch) / 1000).ceil();
    if (remSec <= 0) return isEnglish ? 'Expiring' : '即将销毁';
    if (remSec < 60) return '${remSec}s';
    final mins = remSec ~/ 60;
    final secs = remSec % 60;
    if (mins < 60) {
      return isEnglish ? '${mins}m ${secs}s' : '$mins分$secs秒';
    }
    final hrs = mins ~/ 60;
    final remM = mins % 60;
    return isEnglish ? '${hrs}h ${remM}m' : '$hrs小时$remM分';
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// Authentic WeChat composite 4-grid / 9-grid group mosaic avatar (`九宫格群头像`).
class WeChatGroupMosaicAvatar extends StatelessWidget {
  const WeChatGroupMosaicAvatar({
    super.key,
    required this.memberLabels,
    this.memberSeeds = const <String>[],
    required this.fallbackLabel,
    this.fallbackSeed,
    this.size = 46,
    this.unreadCount = 0,
    this.badgeKey,
    this.showMutedRedDot = false,
  });

  final List<String> memberLabels;
  final List<String> memberSeeds;
  final String fallbackLabel;
  final String? fallbackSeed;
  final double size;
  final int unreadCount;
  final Key? badgeKey;
  final bool showMutedRedDot;

  String _initialOf(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '友';
    for (final rune in trimmed.runes) {
      final ch = String.fromCharCode(rune);
      if (ch.trim().isNotEmpty && ch != '#') return ch.toUpperCase();
    }
    return '友';
  }

  @override
  Widget build(BuildContext context) {
    if (memberLabels.length < 2) {
      return WeChatAvatar(
        label: fallbackLabel,
        seed: fallbackSeed,
        icon: Icons.groups_rounded,
        size: size,
        unreadCount: unreadCount,
        badgeKey: badgeKey,
        showMutedRedDot: showMutedRedDot,
      );
    }

    final items = memberLabels.take(9).toList(growable: false);
    final cols = items.length <= 4 ? 2 : 3;
    const gap = 2.0;
    const pad = 3.0;
    const borderWidth = 0.7;
    final inner = size - borderWidth * 2 - pad * 2 - gap * (cols - 1);
    final tileSize = (inner / cols).floorToDouble();

    final rows = <List<int>>[];
    final rem = items.length % cols;
    var cursor = 0;
    if (rem != 0) {
      rows.add(List<int>.generate(rem, (i) => i));
      cursor = rem;
    }
    while (cursor < items.length) {
      final end = (cursor + cols).clamp(0, items.length);
      rows.add(List<int>.generate(end - cursor, (i) => cursor + i));
      cursor = end;
    }

    final pal = WeChatColors.of(context);
    final box = Container(
      width: size,
      height: size,
      padding: const EdgeInsets.all(pad),
      decoration: BoxDecoration(
        color: pal.isDark ? const Color(0xFF2B2B2B) : const Color(0xFFDFDFDF),
        borderRadius: BorderRadius.circular((size * 0.14).clamp(4.0, 8.0)),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          for (var r = 0; r < rows.length; r++) ...[
            if (r > 0) const SizedBox(height: gap),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var c = 0; c < rows[r].length; c++) ...[
                  if (c > 0) const SizedBox(width: gap),
                  Builder(
                    builder: (_) {
                      final idx = rows[r][c];
                      final lbl = items[idx];
                      final seed = idx < memberSeeds.length
                          ? memberSeeds[idx]
                          : '$lbl#$idx';
                      return Container(
                        width: tileSize,
                        height: tileSize,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: WeChatColors.avatarColorFor(seed),
                          borderRadius: BorderRadius.circular(2.5),
                        ),
                        child: Text(
                          _initialOf(lbl),
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: tileSize * 0.56,
                            fontWeight: FontWeight.w600,
                            height: 1.0,
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );

    if (unreadCount <= 0) return box;
    if (showMutedRedDot) {
      return Stack(
        clipBehavior: Clip.none,
        children: [
          box,
          Positioned(
            right: -3,
            top: -3,
            child: Container(
              key: badgeKey,
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: WeChatColors.unreadRed,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 1.2),
              ),
            ),
          ),
        ],
      );
    }
    final text = unreadCount > 99 ? '99+' : '$unreadCount';
    return Stack(
      clipBehavior: Clip.none,
      children: [
        box,
        Positioned(
          right: -6,
          top: -6,
          child: Container(
            key: badgeKey,
            constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: WeChatColors.unreadRed,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: Colors.white, width: 1.2),
            ),
            child: Text(
              text,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                height: 1.1,
                leadingDistribution: TextLeadingDistribution.even,
                fontFeatures: WeChatTypography.tabular,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// RelayChat's signature flat asymmetric speech bubble (12 / 12 / 3 / 12 px),
/// zero drop shadows and crisp hairline edge for instant brand recognition.
class WeChatBubbleContainer extends StatelessWidget {
  const WeChatBubbleContainer({
    super.key,
    required this.outgoing,
    required this.child,
    this.color,
    this.padding = const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
  });

  final bool outgoing;
  final Widget child;
  final Color? color;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final fill =
        color ?? (outgoing ? pal.outgoingBubbleTop : pal.incomingBubble);
    final borderRadius = outgoing
        ? const BorderRadius.only(
            topLeft: Radius.circular(12),
            topRight: Radius.circular(12),
            bottomLeft: Radius.circular(12),
            bottomRight: Radius.circular(3),
          )
        : const BorderRadius.only(
            topLeft: Radius.circular(12),
            topRight: Radius.circular(12),
            bottomLeft: Radius.circular(3),
            bottomRight: Radius.circular(12),
          );
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: fill,
        borderRadius: borderRadius,
        border: (!outgoing && !pal.isDark && fill == pal.surface)
            ? Border.all(color: pal.cardBorder, width: 0.6)
            : null,
      ),
      child: child,
    );
  }
}

/// Color-coded gradient file badge (`PDF`, `DOC`, `XLS`, `PPT`, `ZIP`, `FILE`).
class WeChatFileTypeBadge extends StatelessWidget {
  const WeChatFileTypeBadge({
    super.key,
    required this.fileName,
    this.isImage = false,
    this.size = 44,
  });

  final String fileName;
  final bool isImage;
  final double size;

  (String, Color) _resolveType() {
    if (isImage) return ('IMG', const Color(0xFF0BB860));
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.pdf')) return ('PDF', const Color(0xFFEF4E44));
    if (lower.endsWith('.doc') || lower.endsWith('.docx')) {
      return ('W', const Color(0xFF257AF0));
    }
    if (lower.endsWith('.xls') ||
        lower.endsWith('.xlsx') ||
        lower.endsWith('.csv')) {
      return ('X', const Color(0xFF16A358));
    }
    if (lower.endsWith('.ppt') || lower.endsWith('.pptx')) {
      return ('P', const Color(0xFFEA5C30));
    }
    if (lower.endsWith('.zip') ||
        lower.endsWith('.7z') ||
        lower.endsWith('.tar') ||
        lower.endsWith('.gz')) {
      return ('ZIP', const Color(0xFF7B57E8));
    }
    if (lower.endsWith('.txt') || lower.endsWith('.md')) {
      return ('TXT', const Color(0xFF4A6FA5));
    }
    return ('文件', WeChatColors.orangeAccent);
  }

  @override
  Widget build(BuildContext context) {
    final (badgeText, bgColor) = _resolveType();
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        badgeText,
        style: TextStyle(
          color: Colors.white,
          fontSize: badgeText.length <= 2 ? size * 0.36 : size * 0.27,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.2,
        ),
      ),
    );
  }
}

/// Refined segmented filter pill used in inbox and contact filter strips.
class WeChatFilterPill extends StatelessWidget {
  const WeChatFilterPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    return Material(
      color: selected ? pal.chipSelectedBg : Colors.transparent,
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () {
          WeChatPlatform.selectionHaptic();
          onTap();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: selected
                ? Border.all(color: const Color(0x4807C160), width: 0.8)
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 13,
                  color: selected ? pal.chipSelectedText : pal.textSecondary,
                ),
                const SizedBox(width: 3),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? pal.chipSelectedText : pal.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
