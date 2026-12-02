import 'package:material_ui/material_ui.dart';
import 'package:relaychat_core/relaychat_core.dart';

/// Authentic WeChat (微信) color palette and surface tokens.
abstract final class WeChatColors {
  static const Color brandGreen = Color(0xFF07C160);
  static const Color brandGreenDark = Color(0xFF06AD56);
  static const Color outgoingBubble = Color(0xFF95EC69);
  static const Color incomingBubble = Color(0xFFFFFFFF);
  static const Color canvasBg = Color(0xFFEDEDED);
  static const Color chromeBg = Color(0xFFF7F7F7);
  static const Color desktopRailBg = Color(0xFF2E2E2E);
  static const Color desktopRailIcon = Color(0xFF979797);
  static const Color listSelectedBg = Color(0xFFDEDEDE);
  static const Color pinnedRowBg = Color(0xFFF3F3F3);
  static const Color cellBg = Color(0xFFFFFFFF);
  static const Color divider = Color(0xFFE5E5E5);
  static const Color textPrimary = Color(0xFF191919);
  static const Color textSecondary = Color(0xFF7F7F7F);
  static const Color textHint = Color(0xFFB2B2B2);
  static const Color unreadRed = Color(0xFFFA5151);
  static const Color linkBlue = Color(0xFF576B95);
  static const Color orangeAccent = Color(0xFFFA9D3B);
  static const Color blueAccent = Color(0xFF10AEFF);
  static const Color indigoAccent = Color(0xFF6467F0);

  static const List<Color> avatarPalette = <Color>[
    Color(0xFF07C160),
    Color(0xFF10AEFF),
    Color(0xFFFA9D3B),
    Color(0xFF6467F0),
    Color(0xFF00B578),
    Color(0xFFFF6146),
  ];

  static Color avatarColorFor(String seed) {
    if (seed.isEmpty) return brandGreen;
    var hash = 0;
    for (final rune in seed.runes) {
      hash = ((hash * 31) + rune) & 0x7fffffff;
    }
    return avatarPalette[hash % avatarPalette.length];
  }
}

/// Builds the WeChat-inspired Material theme with CJK/Emoji font fallback.
ThemeData buildWeChatTheme({required List<String> fontFallback}) {
  final scheme = ColorScheme.fromSeed(
    seedColor: WeChatColors.brandGreen,
    brightness: Brightness.light,
  ).copyWith(
    primary: WeChatColors.brandGreen,
    onPrimary: Colors.white,
    primaryContainer: WeChatColors.outgoingBubble,
    onPrimaryContainer: WeChatColors.textPrimary,
    secondary: WeChatColors.linkBlue,
    surface: WeChatColors.cellBg,
    onSurface: WeChatColors.textPrimary,
    surfaceContainerLowest: WeChatColors.cellBg,
    surfaceContainerLow: WeChatColors.chromeBg,
    surfaceContainer: WeChatColors.canvasBg,
    surfaceContainerHigh: WeChatColors.cellBg,
    outlineVariant: WeChatColors.divider,
    error: WeChatColors.unreadRed,
  );

  final base = ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    fontFamily: 'Roboto',
    fontFamilyFallback: fontFallback,
    scaffoldBackgroundColor: WeChatColors.canvasBg,
    dividerColor: WeChatColors.divider,
  );

  return base.copyWith(
    iconTheme: const IconThemeData(color: WeChatColors.textPrimary, size: 22),
    appBarTheme: AppBarTheme(
      backgroundColor: WeChatColors.canvasBg,
      foregroundColor: WeChatColors.textPrimary,
      iconTheme: const IconThemeData(color: WeChatColors.textPrimary, size: 22),
      actionsIconTheme: const IconThemeData(
        color: WeChatColors.textPrimary,
        size: 22,
      ),
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: true,
      titleTextStyle: TextStyle(
        color: WeChatColors.textPrimary,
        fontSize: 17,
        fontWeight: FontWeight.w600,
        fontFamily: 'Roboto',
        fontFamilyFallback: fontFallback,
      ),
    ),
    cardTheme: CardThemeData(
      color: WeChatColors.cellBg,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: WeChatColors.brandGreen,
        foregroundColor: Colors.white,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        textStyle: TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w500,
          fontFamily: 'Roboto',
          fontFamilyFallback: fontFallback,
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: WeChatColors.textPrimary,
        side: const BorderSide(color: WeChatColors.divider),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
        textStyle: TextStyle(
          fontSize: 14,
          fontFamily: 'Roboto',
          fontFamilyFallback: fontFallback,
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        textStyle: TextStyle(
          fontSize: 14,
          fontFamily: 'Roboto',
          fontFamilyFallback: fontFallback,
        ),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: WeChatColors.cellBg,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(color: WeChatColors.divider),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(color: WeChatColors.divider),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(6),
        borderSide: const BorderSide(
          color: WeChatColors.brandGreen,
          width: 1.4,
        ),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: WeChatColors.cellBg,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: const Color(0xFF4C4C4C),
      surfaceTintColor: Colors.transparent,
      textStyle: TextStyle(
        color: Colors.white,
        fontSize: 14,
        fontFamily: 'Roboto',
        fontFamilyFallback: fontFallback,
      ),
      labelTextStyle: WidgetStatePropertyAll(
        TextStyle(
          color: Colors.white,
          fontSize: 14,
          fontFamily: 'Roboto',
          fontFamilyFallback: fontFallback,
        ),
      ),
      iconColor: WeChatColors.textPrimary,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: const Color(0xFF353535),
      contentTextStyle: const TextStyle(color: Colors.white, fontSize: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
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
    this.backgroundColor,
    this.size = 44,
    this.unreadCount = 0,
    this.badgeKey,
    this.showMutedRedDot = false,
  });

  final String label;
  final String? seed;
  final IconData? icon;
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
    final bg = backgroundColor ?? WeChatColors.avatarColorFor(seed ?? label);
    final box = Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(size * 0.14),
      ),
      child: icon != null
          ? Icon(icon, color: Colors.white, size: size * 0.52)
          : Text(
              _initial(),
              style: TextStyle(
                color: Colors.white,
                fontSize: size * 0.42,
                fontWeight: FontWeight.w600,
                height: 1.0,
              ),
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
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Classic WeChat white cell group with subtle hairline dividers.
class WeChatCellGroup extends StatelessWidget {
  const WeChatCellGroup({
    super.key,
    required this.children,
    this.header,
    this.margin = const EdgeInsets.only(bottom: 8),
    this.borderRadius = 0,
  });

  final List<Widget> children;
  final String? header;
  final EdgeInsetsGeometry margin;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: margin,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (header != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              child: Text(
                header!,
                style: const TextStyle(
                  fontSize: 12.5,
                  color: WeChatColors.textSecondary,
                ),
              ),
            ),
          Material(
            color: WeChatColors.cellBg,
            borderRadius: borderRadius > 0
                ? BorderRadius.circular(borderRadius)
                : null,
            clipBehavior: borderRadius > 0 ? Clip.antiAlias : Clip.none,
            child: Column(
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  children[i],
                  if (i < children.length - 1)
                    const Padding(
                      padding: EdgeInsets.only(left: 56),
                      child: Divider(
                        height: 0.6,
                        thickness: 0.6,
                        color: WeChatColors.divider,
                      ),
                    ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// White WeChat expansion panel backed by a real [Material] surface so nested
/// [ListTile], [SwitchListTile], and [CheckboxListTile] widgets render ink
/// splashes cleanly without ColoredBox assertions.
class WeChatPanel extends StatelessWidget {
  const WeChatPanel({
    super.key,
    required this.child,
    this.margin = const EdgeInsets.only(bottom: 8),
    this.padding = const EdgeInsets.all(16),
  });

  final Widget child;
  final EdgeInsetsGeometry margin;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: margin,
      child: Material(
        color: WeChatColors.cellBg,
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

/// Single WeChat list row with colored rounded-square icon, title, trailing
/// value, and right chevron.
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
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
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
                child: Icon(icon, color: Colors.white, size: 17),
              ),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 16,
                      color: WeChatColors.textPrimary,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: WeChatColors.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (valueText != null && valueText!.isNotEmpty)
              Flexible(
                child: Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: Text(
                    valueText!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      color: WeChatColors.textSecondary,
                    ),
                  ),
                ),
              ),
            if (trailing != null) ...[
              const SizedBox(width: 8),
              trailing!,
            ],
            if (showChevron && onTap != null) ...[
              const SizedBox(width: 4),
              const Icon(
                Icons.chevron_right,
                size: 20,
                color: WeChatColors.textHint,
              ),
            ],
          ],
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

  static String formatChatTimestamp(int? epochMs) {
    if (epochMs == null || epochMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final period = dt.hour < 12 ? '上午' : (dt.hour < 18 ? '下午' : '晚上');
    final sameDay =
        dt.year == now.year && dt.month == now.month && dt.day == now.day;
    if (sameDay) return '$period $hh:$mm';
    final yesterday = now.subtract(const Duration(days: 1));
    if (dt.year == yesterday.year &&
        dt.month == yesterday.month &&
        dt.day == yesterday.day) {
      return '昨天 $hh:$mm';
    }
    return '${dt.month}月${dt.day}日 $hh:$mm';
  }

  static const Map<String, String> _cjkInitialMap = <String, String>{
    '阿': 'A', '艾': 'A', '安': 'A',
    '白': 'B', '包': 'B', '毕': 'B', '边': 'B', '卜': 'B',
    '蔡': 'C', '曹': 'C', '岑': 'C', '常': 'C', '陈': 'C', '程': 'C', '崔': 'C',
    '戴': 'D', '邓': 'D', '丁': 'D', '董': 'D', '杜': 'D', '段': 'D',
    '范': 'F', '方': 'F', '冯': 'F', '傅': 'F', '付': 'F',
    '高': 'G', '葛': 'G', '龚': 'G', '顾': 'G', '郭': 'G',
    '韩': 'H', '郝': 'H', '何': 'H', '贺': 'H', '侯': 'H', '胡': 'H', '户': 'H', '黄': 'H',
    '吉': 'J', '纪': 'J', '季': 'J', '贾': 'J', '江': 'J', '姜': 'J', '蒋': 'J', '金': 'J',
    '康': 'K', '柯': 'K', '孔': 'K',
    '赖': 'L', '兰': 'L', '老': 'L', '雷': 'L', '黎': 'L', '李': 'L', '梁': 'L', '廖': 'L',
    '林': 'L', '刘': 'L', '龙': 'L', '卢': 'L', '陆': 'L', '路': 'L', '吕': 'L', '罗': 'L',
    '马': 'M', '毛': 'M', '孟': 'M', '米': 'M', '莫': 'M', '穆': 'M',
    '倪': 'N', '聂': 'N', '宁': 'N', '牛': 'N',
    '欧': 'O',
    '潘': 'P', '庞': 'P', '裴': 'P', '彭': 'P',
    '戚': 'Q', '齐': 'Q', '钱': 'Q', '乔': 'Q', '秦': 'Q', '覃': 'Q', '邱': 'Q', '裘': 'Q',
    '任': 'R', '饶': 'R', '阮': 'R',
    '邵': 'S', '沈': 'S', '施': 'S', '石': 'S', '史': 'S', '宋': 'S', '苏': 'S', '孙': 'S',
    '谭': 'T', '汤': 'T', '唐': 'T', '陶': 'T', '田': 'T', '童': 'T',
    '万': 'W', '汪': 'W', '王': 'W', '韦': 'W', '魏': 'W', '温': 'W', '文': 'W', '翁': 'W', '吴': 'W', '武': 'W',
    '夏': 'X', '向': 'X', '肖': 'X', '萧': 'X', '小': 'X', '谢': 'X', '熊': 'X', '徐': 'X', '许': 'X', '薛': 'X',
    '严': 'Y', '闫': 'Y', '杨': 'Y', '姚': 'Y', '叶': 'Y', '易': 'Y', '殷': 'Y', '尹': 'Y', '尤': 'Y', '于': 'Y', '余': 'Y', '俞': 'Y', '袁': 'Y', '岳': 'Y',
    '曾': 'Z', '翟': 'Z', '詹': 'Z', '张': 'Z', '章': 'Z', '赵': 'Z', '郑': 'Z', '钟': 'Z', '周': 'Z', '朱': 'Z', '庄': 'Z', '邹': 'Z',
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
  }) {
    if (myExternalId != null &&
        myExternalId.isNotEmpty &&
        externalId == myExternalId) {
      return '我';
    }
    for (final p in peers) {
      if (p.externalId == externalId || p.peerId == externalId) {
        if (p.displayName.trim().isNotEmpty) return p.displayName.trim();
      }
    }
    return '好友 ${clipRunes(externalId, 6)}';
  }

  static String conversationTypeLabel(ConversationSummary conv) {
    if (conv.isMarmotGroup || conv.kind == 'group') return '群聊';
    if (conv.kind == 'channel') {
      return (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
          ? '附近频道'
          : '公共频道';
    }
    if (conv.plane == 'relaymesh' || conv.plane == 'bitchat') {
      return '附近直连';
    }
    return '私聊';
  }

  static String conversationSubtitle(
    ConversationSummary conv,
    List<MessageItem> timeline,
  ) {
    if (timeline.isNotEmpty) {
      final last = timeline.last;
      if (last.isRedacted) return '撤回了一条消息';
      if (last.attachments.isNotEmpty) {
        final first = last.attachments.first;
        if (first.isAudio) {
          final dur = first.formattedDuration;
          return '[语音] ${dur.isNotEmpty ? dur : ""}'.trim();
        }
        if (first.isImage) return '[图片]';
        return '[文件] ${first.fileName}';
      }
      final body = last.displayText.trim();
      if (body.isNotEmpty) return body;
    }
    return switch (conv.kind) {
      'group' => '群聊已创建，点击开始聊天',
      'channel' =>
        (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
            ? '附近广播频道'
            : '公共讨论频道',
      _ =>
        (conv.plane == 'relaymesh' || conv.plane == 'bitchat')
            ? '无网面对面直连'
            : '端到端隐私保护',
    };
  }

  static String formatTimeShort(int? epochMs) {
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
      return '昨天';
    }
    return '${dt.month}月${dt.day}日';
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
    final tileSize = (size - pad * 2 - gap * (cols - 1)) / cols;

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

    final box = Container(
      width: size,
      height: size,
      padding: const EdgeInsets.all(pad),
      decoration: BoxDecoration(
        color: const Color(0xFFDDDEE0),
        borderRadius: BorderRadius.circular(size * 0.14),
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
                          borderRadius: BorderRadius.circular(2.2),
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
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Authentic WeChat speech bubble (`#FFFFFF` incoming / `#95EC69` outgoing)
/// with the signature horizontal triangular beak pointing toward the avatar.
class WeChatBubbleContainer extends StatelessWidget {
  const WeChatBubbleContainer({
    super.key,
    required this.outgoing,
    required this.child,
    this.color,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
  });

  final bool outgoing;
  final Widget child;
  final Color? color;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final fill =
        color ??
        (outgoing ? WeChatColors.outgoingBubble : WeChatColors.incomingBubble);
    return CustomPaint(
      painter: _WeChatBubblePainter(outgoing: outgoing, color: fill),
      child: Padding(
        padding: EdgeInsets.only(
          left: outgoing ? 0 : 5,
          right: outgoing ? 5 : 0,
        ),
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

class _WeChatBubblePainter extends CustomPainter {
  const _WeChatBubblePainter({required this.outgoing, required this.color});

  final bool outgoing;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    const beakW = 5.0;
    const radius = Radius.circular(6);
    final bodyRect = outgoing
        ? Rect.fromLTWH(0, 0, (size.width - beakW).clamp(0.0, size.width), size.height)
        : Rect.fromLTWH(beakW, 0, (size.width - beakW).clamp(0.0, size.width), size.height);

    canvas.drawRRect(RRect.fromRectAndRadius(bodyRect, radius), paint);

    if (size.height >= 24 && size.width > beakW + 4) {
      final topY = 13.0.clamp(6.0, size.height - 12.0);
      final path = Path();
      if (outgoing) {
        final x = size.width - beakW;
        path
          ..moveTo(x - 0.5, topY)
          ..lineTo(size.width, topY + 5.0)
          ..lineTo(x - 0.5, topY + 10.0)
          ..close();
      } else {
        path
          ..moveTo(beakW + 0.5, topY)
          ..lineTo(0, topY + 5.0)
          ..lineTo(beakW + 0.5, topY + 10.0)
          ..close();
      }
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _WeChatBubblePainter oldDelegate) =>
      oldDelegate.outgoing != outgoing || oldDelegate.color != color;
}

/// Color-coded WeChat file badge (`PDF`, `DOC`, `XLS`, `PPT`, `ZIP`, `FILE`).
class WeChatFileTypeBadge extends StatelessWidget {
  const WeChatFileTypeBadge({
    super.key,
    required this.fileName,
    this.isImage = false,
    this.size = 42,
  });

  final String fileName;
  final bool isImage;
  final double size;

  (String, Color) _resolveType() {
    if (isImage) return ('IMG', const Color(0xFF00B578));
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.pdf')) return ('PDF', const Color(0xFFF45448));
    if (lower.endsWith('.doc') || lower.endsWith('.docx')) {
      return ('W', const Color(0xFF2B7CD3));
    }
    if (lower.endsWith('.xls') ||
        lower.endsWith('.xlsx') ||
        lower.endsWith('.csv')) {
      return ('X', const Color(0xFF1D9F5B));
    }
    if (lower.endsWith('.ppt') || lower.endsWith('.pptx')) {
      return ('P', const Color(0xFFE85A34));
    }
    if (lower.endsWith('.zip') ||
        lower.endsWith('.7z') ||
        lower.endsWith('.tar') ||
        lower.endsWith('.gz')) {
      return ('ZIP', const Color(0xFF7E57C2));
    }
    if (lower.endsWith('.txt') || lower.endsWith('.md')) {
      return ('TXT', const Color(0xFF576B95));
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
          fontSize: badgeText.length <= 2 ? size * 0.38 : size * 0.28,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.3,
        ),
      ),
    );
  }
}

/// Compact WeChat filter pill used in single-row inbox/contact filter bars.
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
    return Material(
      color: selected ? const Color(0xFFE0F5EA) : Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 13,
                  color: selected
                      ? WeChatColors.brandGreen
                      : WeChatColors.textSecondary,
                ),
                const SizedBox(width: 3),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected
                      ? WeChatColors.brandGreenDark
                      : WeChatColors.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

