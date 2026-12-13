import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'wechat_theme.dart';

class _WeChatPopoverSelection<T> {
  const _WeChatPopoverSelection(this.value);
  final T value;
}

/// Option model for [WeChatSelectField].
class WeChatSelectOption<T> {
  const WeChatSelectOption({
    required this.value,
    required this.label,
    this.subtitle,
    this.icon,
    this.iconColor,
  });

  final T value;
  final String label;
  final String? subtitle;
  final IconData? icon;
  final Color? iconColor;
}

/// Custom sleek dropdown selector replacing Flutter's default Material
/// `DropdownButtonFormField` with an animated, viewport-clamped popover card,
/// rich option icons/subtitles, emerald selection checkmarks, and crisp CJK
/// vertical alignment.
class WeChatSelectField<T> extends StatefulWidget {
  const WeChatSelectField({
    super.key,
    required this.value,
    required this.options,
    required this.onChanged,
    this.label,
    this.placeholder = '请选择',
    this.enabled = true,
  });

  final T value;
  final List<WeChatSelectOption<T>> options;
  final ValueChanged<T>? onChanged;
  final String? label;
  final String placeholder;
  final bool enabled;

  @override
  State<WeChatSelectField<T>> createState() => _WeChatSelectFieldState<T>();
}

class _WeChatSelectFieldState<T> extends State<WeChatSelectField<T>> {
  final GlobalKey _triggerKey = GlobalKey();
  bool _open = false;
  bool _hovered = false;

  WeChatSelectOption<T>? get _selectedOption {
    for (final opt in widget.options) {
      if (opt.value == widget.value) return opt;
    }
    return widget.options.isEmpty ? null : widget.options.first;
  }

  Future<void> _openPopover() async {
    if (_open ||
        !widget.enabled ||
        widget.onChanged == null ||
        widget.options.isEmpty) {
      return;
    }
    final triggerBox =
        _triggerKey.currentContext?.findRenderObject() as RenderBox?;
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (triggerBox == null || overlayBox == null) return;

    final topLeft = triggerBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    final triggerRect = topLeft & triggerBox.size;
    final screenSize = overlayBox.size;
    final desiredMaxWidth = math.max(
      triggerRect.width,
      math.min(520.0, math.max(240.0, triggerRect.width)),
    );

    setState(() => _open = true);
    final selection = await Navigator.of(context, rootNavigator: false)
        .push<_WeChatPopoverSelection<T>>(
          _WeChatAnchoredPopoverRoute<_WeChatPopoverSelection<T>>(
            anchorRect: triggerRect,
            screenSize: screenSize,
            minWidth: triggerRect.width,
            maxWidth: math.min(520.0, desiredMaxWidth),
            maxHeight: 340,
            childBuilder: (ctx) => _WeChatSelectPopoverCard<T>(
              options: widget.options,
              selectedValue: widget.value,
              onSelect: (val) =>
                  Navigator.of(ctx).pop(_WeChatPopoverSelection<T>(val)),
            ),
          ),
        );
    if (!mounted) return;
    setState(() => _open = false);
    if (selection != null && selection.value != widget.value) {
      widget.onChanged?.call(selection.value);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final current = _selectedOption;
    final interactive = widget.enabled && widget.onChanged != null;
    final borderColor = _open
        ? WeChatColors.brandGreen
        : _hovered && interactive
        ? (pal.isDark ? const Color(0xFF475569) : const Color(0xFFBFC9D6))
        : pal.cardBorder;

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: interactive ? _openPopover : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.label != null && widget.label!.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(left: 2, bottom: 6),
              child: Text(
                widget.label!,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: pal.textSecondary,
                  height: 1.25,
                  leadingDistribution: TextLeadingDistribution.even,
                ),
              ),
            ),
          ],
          MouseRegion(
            cursor: interactive
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            onEnter: (_) {
              if (interactive) setState(() => _hovered = true);
            },
            onExit: (_) {
              if (_hovered) setState(() => _hovered = false);
            },
            child: Semantics(
              button: true,
              enabled: interactive,
              label: widget.label ?? widget.placeholder,
              value: current?.label ?? widget.placeholder,
              child: AnimatedContainer(
                key: _triggerKey,
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 11,
                ),
                decoration: BoxDecoration(
                  color: !interactive
                      ? pal.surfaceSubtle
                      : _open
                      ? pal.surface
                      : _hovered
                      ? pal.surfaceElevated
                      : pal.surfaceSubtle,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: borderColor,
                    width: _open ? 1.5 : 1.0,
                  ),
                  boxShadow: _open
                      ? const [
                          BoxShadow(
                            color: Color(0x1F07C160),
                            blurRadius: 10,
                            spreadRadius: 1,
                          ),
                        ]
                      : null,
                ),
                child: Row(
                  children: [
                    if (current?.icon != null) ...[
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: (current!.iconColor ?? WeChatColors.brandGreen)
                              .withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Icon(
                          current.icon,
                          size: 16,
                          color: current.iconColor ?? WeChatColors.brandGreen,
                        ),
                      ),
                      const SizedBox(width: 10),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            current?.label ?? widget.placeholder,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w500,
                              color: current != null
                                  ? pal.textPrimary
                                  : pal.textHint,
                              height: 1.35,
                              leadingDistribution: TextLeadingDistribution.even,
                            ),
                          ),
                          if (current?.subtitle != null &&
                              current!.subtitle!.isNotEmpty)
                            Text(
                              current.subtitle!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: pal.textSecondary,
                                height: 1.25,
                                leadingDistribution:
                                    TextLeadingDistribution.even,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    AnimatedRotation(
                      turns: _open ? 0.5 : 0.0,
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.easeOutCubic,
                      child: Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 20,
                        color: _open
                            ? WeChatColors.brandGreen
                            : pal.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _WeChatSelectPopoverCard<T> extends StatelessWidget {
  const _WeChatSelectPopoverCard({
    required this.options,
    required this.selectedValue,
    required this.onSelect,
  });

  final List<WeChatSelectOption<T>> options;
  final T selectedValue;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: pal.surfaceElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: pal.cardBorder, width: 0.9),
        boxShadow: pal.elevatedShadow,
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final opt in options)
                _WeChatSelectOptionRow<T>(
                  option: opt,
                  selected: opt.value == selectedValue,
                  onTap: () => onSelect(opt.value),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _WeChatSelectOptionRow<T> extends StatefulWidget {
  const _WeChatSelectOptionRow({
    required this.option,
    required this.selected,
    required this.onTap,
  });

  final WeChatSelectOption<T> option;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_WeChatSelectOptionRow<T>> createState() =>
      _WeChatSelectOptionRowState<T>();
}

class _WeChatSelectOptionRowState<T> extends State<_WeChatSelectOptionRow<T>> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final opt = widget.option;
    final bg = widget.selected
        ? pal.chipSelectedBg
        : _hovered
        ? pal.surfaceSubtle
        : Colors.transparent;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: InkWell(
        onTap: () {
          WeChatPlatform.selectionHaptic();
          widget.onTap();
        },
        borderRadius: BorderRadius.circular(10),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              if (opt.icon != null) ...[
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: (opt.iconColor ?? WeChatColors.brandGreen)
                        .withValues(alpha: widget.selected ? 0.18 : 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(
                    opt.icon,
                    size: 16.5,
                    color: opt.iconColor ?? WeChatColors.brandGreen,
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      opt.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: widget.selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: widget.selected
                            ? pal.chipSelectedText
                            : pal.textPrimary,
                        height: 1.35,
                        leadingDistribution: TextLeadingDistribution.even,
                      ),
                    ),
                    if (opt.subtitle != null && opt.subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 1.5),
                      Text(
                        opt.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: pal.textSecondary,
                          height: 1.3,
                          leadingDistribution: TextLeadingDistribution.even,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (widget.selected) ...[
                const SizedBox(width: 8),
                Container(
                  width: 20,
                  height: 20,
                  decoration: const BoxDecoration(
                    color: WeChatColors.brandGreen,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.check_rounded,
                    size: 13.5,
                    color: Colors.white,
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

/// Custom WeChat / iOS-grade animated toggle switch replacing the chunky
/// Material 3 `Switch`.
class WeChatSwitch extends StatelessWidget {
  const WeChatSwitch({super.key, required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final enabled = onChanged != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: Semantics(
        toggled: value,
        enabled: enabled,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled
              ? () {
                  WeChatPlatform.selectionHaptic();
                  onChanged!(!value);
                }
              : null,
          child: Opacity(
            opacity: enabled ? 1.0 : 0.48,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 210),
              curve: Curves.easeOutCubic,
              width: 46,
              height: 26,
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                gradient: value
                    ? const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          WeChatColors.brandGreenBright,
                          WeChatColors.brandGreen,
                        ],
                      )
                    : null,
                color: value
                    ? null
                    : (pal.isDark
                          ? const Color(0xFF334155)
                          : const Color(0xFFD5DCE5)),
                borderRadius: BorderRadius.circular(13),
                boxShadow: value
                    ? const [
                        BoxShadow(
                          color: Color(0x3307C160),
                          blurRadius: 6,
                          offset: Offset(0, 2),
                        ),
                      ]
                    : null,
              ),
              child: AnimatedAlign(
                duration: const Duration(milliseconds: 210),
                curve: Curves.easeOutCubic,
                alignment: value ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(
                  width: 21,
                  height: 21,
                  decoration: const BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: Color(0x280F172A),
                        blurRadius: 4,
                        offset: Offset(0, 1.5),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Custom switch row replacing Material `SwitchListTile`.
class WeChatSwitchRow extends StatelessWidget {
  const WeChatSwitchRow({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.padding = const EdgeInsets.symmetric(vertical: 8),
  });

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final enabled = onChanged != null;
    return InkWell(
      onTap: enabled
          ? () {
              WeChatPlatform.selectionHaptic();
              onChanged!(!value);
            }
          : null,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: padding,
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w500,
                      color: pal.textPrimary,
                      height: 1.35,
                      leadingDistribution: TextLeadingDistribution.even,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: pal.textSecondary,
                        height: 1.38,
                        leadingDistribution: TextLeadingDistribution.even,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            IgnorePointer(
              child: WeChatSwitch(value: value, onChanged: onChanged),
            ),
          ],
        ),
      ),
    );
  }
}

/// Custom rounded-squircle animated checkbox replacing Material `Checkbox`.
class WeChatCheckbox extends StatelessWidget {
  const WeChatCheckbox({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final enabled = onChanged != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: Semantics(
        checked: value,
        enabled: enabled,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled
              ? () {
                  WeChatPlatform.selectionHaptic();
                  onChanged!(!value);
                }
              : null,
          child: Opacity(
            opacity: enabled ? 1.0 : 0.48,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                gradient: value
                    ? const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          WeChatColors.brandGreenBright,
                          WeChatColors.brandGreen,
                        ],
                      )
                    : null,
                color: value ? null : pal.surface,
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: value
                      ? WeChatColors.brandGreen
                      : (pal.isDark
                            ? const Color(0xFF475569)
                            : const Color(0xFFC5CFD9)),
                  width: value ? 1.2 : 1.4,
                ),
                boxShadow: value
                    ? const [
                        BoxShadow(
                          color: Color(0x2B07C160),
                          blurRadius: 5,
                          offset: Offset(0, 1.5),
                        ),
                      ]
                    : null,
              ),
              child: AnimatedScale(
                scale: value ? 1.0 : 0.4,
                duration: const Duration(milliseconds: 150),
                curve: Curves.easeOutBack,
                child: AnimatedOpacity(
                  opacity: value ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 120),
                  child: const Icon(
                    Icons.check_rounded,
                    size: 14,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Custom checkbox row replacing Material `CheckboxListTile`.
class WeChatCheckRow extends StatelessWidget {
  const WeChatCheckRow({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.highlightedCard = false,
  });

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final bool highlightedCard;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final enabled = onChanged != null;
    final content = Row(
      children: [
        IgnorePointer(
          child: WeChatCheckbox(value: value, onChanged: onChanged),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: pal.textPrimary,
                  height: 1.35,
                  leadingDistribution: TextLeadingDistribution.even,
                ),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle!,
                  style: TextStyle(
                    fontSize: 12,
                    color: pal.textSecondary,
                    height: 1.35,
                    leadingDistribution: TextLeadingDistribution.even,
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );

    return InkWell(
      onTap: enabled
          ? () {
              WeChatPlatform.selectionHaptic();
              onChanged!(!value);
            }
          : null,
      borderRadius: BorderRadius.circular(10),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: highlightedCard
            ? const EdgeInsets.symmetric(horizontal: 12, vertical: 10)
            : const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
        decoration: highlightedCard
            ? BoxDecoration(
                color: value ? pal.chipSelectedBg : pal.surfaceSubtle,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: value ? const Color(0x6607C160) : pal.cardBorder,
                ),
              )
            : null,
        child: content,
      ),
    );
  }
}

/// Option item for [WeChatSegmentedControl].
class WeChatSegmentOption<T> {
  const WeChatSegmentOption({
    required this.value,
    required this.label,
    this.icon,
  });

  final T value;
  final String label;
  final IconData? icon;
}

/// Custom Apple/WeChat-style recessed capsule segmented control replacing
/// Material `SegmentedButton`.
class WeChatSegmentedControl<T> extends StatelessWidget {
  const WeChatSegmentedControl({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
  });

  final List<WeChatSegmentOption<T>> options;
  final T selected;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final enabled = onChanged != null;
    return Opacity(
      opacity: enabled ? 1.0 : 0.55,
      child: Container(
        padding: const EdgeInsets.all(3.5),
        decoration: BoxDecoration(
          color: pal.isDark ? const Color(0xFF10151C) : const Color(0xFFECEFF4),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: pal.cardBorder, width: 0.7),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final opt in options)
              _WeChatSegmentPill<T>(
                option: opt,
                selected: opt.value == selected,
                enabled: enabled,
                onTap: enabled
                    ? () {
                        WeChatPlatform.selectionHaptic();
                        onChanged!(opt.value);
                      }
                    : null,
              ),
          ],
        ),
      ),
    );
  }
}

class _WeChatSegmentPill<T> extends StatelessWidget {
  const _WeChatSegmentPill({
    required this.option,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final WeChatSegmentOption<T> option;
  final bool selected;
  final bool enabled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 7.5),
          decoration: BoxDecoration(
            color: selected ? pal.surfaceElevated : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
            boxShadow: selected
                ? const [
                    BoxShadow(
                      color: Color(0x180F172A),
                      blurRadius: 6,
                      offset: Offset(0, 2),
                    ),
                  ]
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (option.icon != null) ...[
                Icon(
                  option.icon,
                  size: 14.5,
                  color: selected ? WeChatColors.brandGreen : pal.textSecondary,
                ),
                const SizedBox(width: 5),
              ],
              Text(
                option.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? pal.textPrimary : pal.textSecondary,
                  height: 1.25,
                  leadingDistribution: TextLeadingDistribution.even,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Custom refined capsule choice pill replacing Material `ChoiceChip`.
class WeChatChoicePill extends StatefulWidget {
  const WeChatChoicePill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final IconData? icon;

  @override
  State<WeChatChoicePill> createState() => _WeChatChoicePillState();
}

class _WeChatChoicePillState extends State<WeChatChoicePill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final enabled = widget.onTap != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Semantics(
        button: true,
        selected: widget.selected,
        enabled: enabled,
        label: widget.label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled
              ? () {
                  WeChatPlatform.selectionHaptic();
                  widget.onTap!();
                }
              : null,
          child: Opacity(
            opacity: enabled ? 1.0 : 0.52,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(
                horizontal: 12.5,
                vertical: 7,
              ),
              decoration: BoxDecoration(
                color: widget.selected
                    ? pal.chipSelectedBg
                    : _hovered
                    ? pal.surfaceElevated
                    : pal.chipBg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: widget.selected
                      ? const Color(0x8807C160)
                      : pal.cardBorder,
                  width: widget.selected ? 1.15 : 0.9,
                ),
                boxShadow: widget.selected
                    ? const [
                        BoxShadow(
                          color: Color(0x1407C160),
                          blurRadius: 6,
                          offset: Offset(0, 2),
                        ),
                      ]
                    : null,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.icon != null) ...[
                    Icon(
                      widget.icon,
                      size: 15,
                      color: widget.selected
                          ? pal.chipSelectedText
                          : pal.textSecondary,
                    ),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w500,
                      color: widget.selected
                          ? pal.chipSelectedText
                          : pal.textPrimary,
                      height: 1.25,
                      leadingDistribution: TextLeadingDistribution.even,
                    ),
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

/// Action entry for [WeChatPopupMenu].
class WeChatMenuAction<T> {
  const WeChatMenuAction({
    this.key,
    required this.value,
    required this.label,
    this.icon,
    this.isDestructive = false,
    this.selected = false,
    this.dividerBefore = false,
  });

  final Key? key;
  final T value;
  final String label;
  final IconData? icon;
  final bool isDestructive;
  final bool selected;
  final bool dividerBefore;
}

/// Custom modern floating popover menu replacing Material `PopupMenuButton`.
class WeChatPopupMenu<T> extends StatefulWidget {
  const WeChatPopupMenu({
    super.key,
    required this.itemsBuilder,
    required this.onSelected,
    this.child,
    this.icon,
    this.tooltip,
    this.minWidth = 172,
    this.alignRight = true,
  }) : assert(
         child != null || icon != null,
         'Either child or icon must be provided',
       );

  final List<WeChatMenuAction<T>> Function(BuildContext context) itemsBuilder;
  final ValueChanged<T> onSelected;
  final Widget? child;
  final Widget? icon;
  final String? tooltip;
  final double minWidth;
  final bool alignRight;

  @override
  State<WeChatPopupMenu<T>> createState() => _WeChatPopupMenuState<T>();
}

class _WeChatPopupMenuState<T> extends State<WeChatPopupMenu<T>> {
  final GlobalKey _anchorKey = GlobalKey();
  bool _hovered = false;
  bool _open = false;

  Future<void> _showMenu() async {
    if (_open) return;
    final items = widget.itemsBuilder(context);
    if (items.isEmpty) return;

    final anchorBox =
        _anchorKey.currentContext?.findRenderObject() as RenderBox?;
    final overlayBox =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (anchorBox == null || overlayBox == null) return;

    final topLeft = anchorBox.localToGlobal(Offset.zero, ancestor: overlayBox);
    final anchorRect = topLeft & anchorBox.size;

    _open = true;
    try {
      final selection = await Navigator.of(context, rootNavigator: false)
          .push<_WeChatPopoverSelection<T>>(
            _WeChatAnchoredPopoverRoute<_WeChatPopoverSelection<T>>(
              anchorRect: anchorRect,
              screenSize: overlayBox.size,
              minWidth: widget.minWidth,
              maxWidth: 248,
              maxHeight: 380,
              alignRight: widget.alignRight,
              childBuilder: (ctx) => _WeChatMenuPopoverCard<T>(
                items: items,
                onSelect: (val) =>
                    Navigator.of(ctx).pop(_WeChatPopoverSelection<T>(val)),
              ),
            ),
          );
      if (selection != null && mounted) {
        widget.onSelected(selection.value);
      }
    } finally {
      _open = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget trigger;
    if (widget.child != null) {
      trigger = MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: _anchorKey,
          behavior: HitTestBehavior.opaque,
          onTap: _showMenu,
          child: widget.child!,
        ),
      );
    } else {
      trigger = MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          key: _anchorKey,
          behavior: HitTestBehavior.opaque,
          onTap: _showMenu,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: _hovered ? const Color(0x140F172A) : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
            ),
            child: widget.icon!,
          ),
        ),
      );
    }

    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      return Tooltip(message: widget.tooltip!, child: trigger);
    }
    return trigger;
  }
}

class _WeChatMenuPopoverCard<T> extends StatelessWidget {
  const _WeChatMenuPopoverCard({required this.items, required this.onSelect});

  final List<WeChatMenuAction<T>> items;
  final ValueChanged<T> onSelect;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    return Container(
      decoration: BoxDecoration(
        color: pal.surfaceElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: pal.cardBorder, width: 0.9),
        boxShadow: pal.elevatedShadow,
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final item in items) ...[
                if (item.dividerBefore)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Divider(
                      height: 0.8,
                      thickness: 0.8,
                      color: pal.divider,
                    ),
                  ),
                _WeChatMenuRow<T>(
                  item: item,
                  onTap: () => onSelect(item.value),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _WeChatMenuRow<T> extends StatefulWidget {
  const _WeChatMenuRow({required this.item, required this.onTap});

  final WeChatMenuAction<T> item;
  final VoidCallback onTap;

  @override
  State<_WeChatMenuRow<T>> createState() => _WeChatMenuRowState<T>();
}

class _WeChatMenuRowState<T> extends State<_WeChatMenuRow<T>> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    final item = widget.item;
    final fg = item.isDestructive
        ? WeChatColors.unreadRed
        : item.selected
        ? pal.chipSelectedText
        : pal.textPrimary;
    final hoverBg = item.isDestructive
        ? pal.bannerErrorBg
        : item.selected
        ? pal.chipSelectedBg
        : pal.surfaceSubtle;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: InkWell(
        key: item.key,
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(9),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          decoration: BoxDecoration(
            color: _hovered
                ? hoverBg
                : item.selected
                ? pal.chipSelectedBg.withValues(alpha: 0.65)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(9),
          ),
          child: Row(
            children: [
              if (item.icon != null) ...[
                Icon(
                  item.icon,
                  size: 16.5,
                  color: item.isDestructive
                      ? WeChatColors.unreadRed
                      : item.selected
                      ? WeChatColors.brandGreen
                      : pal.textSecondary,
                ),
                const SizedBox(width: 9),
              ],
              Expanded(
                child: Text(
                  item.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: item.selected
                        ? FontWeight.w600
                        : FontWeight.w500,
                    color: fg,
                    height: 1.3,
                    leadingDistribution: TextLeadingDistribution.even,
                  ),
                ),
              ),
              if (item.selected) ...[
                const SizedBox(width: 8),
                const Icon(
                  Icons.check_rounded,
                  size: 16,
                  color: WeChatColors.brandGreen,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Custom flagship modal dialog replacing raw Material `AlertDialog` with a
/// clean header badge, hairline divider, generous breathing room, and refined
/// footer action bar.
class WeChatDialog extends StatelessWidget {
  const WeChatDialog({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.iconColor = WeChatColors.brandGreen,
    required this.content,
    required this.actions,
    this.maxWidth = 440,
    this.showCloseButton = true,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final Color iconColor;
  final Widget content;
  final List<Widget> actions;
  final double maxWidth;
  final bool showCloseButton;

  @override
  Widget build(BuildContext context) {
    final pal = WeChatColors.of(context);
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Container(
          decoration: BoxDecoration(
            color: pal.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: pal.cardBorder, width: 0.9),
            boxShadow: pal.elevatedShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 14, 14),
                child: Row(
                  children: [
                    if (icon != null) ...[
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: iconColor.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(icon, size: 18.5, color: iconColor),
                      ),
                      const SizedBox(width: 11),
                    ],
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: 16.5,
                              fontWeight: FontWeight.w600,
                              color: pal.textPrimary,
                              height: 1.32,
                              leadingDistribution: TextLeadingDistribution.even,
                            ),
                          ),
                          if (subtitle != null && subtitle!.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              subtitle!,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: pal.textSecondary,
                                height: 1.32,
                                leadingDistribution:
                                    TextLeadingDistribution.even,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (showCloseButton)
                      IconButton(
                        tooltip: '关闭',
                        visualDensity: VisualDensity.compact,
                        splashRadius: 18,
                        icon: Icon(
                          Icons.close_rounded,
                          size: 19,
                          color: pal.textHint,
                        ),
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                  ],
                ),
              ),
              Divider(height: 0.8, thickness: 0.8, color: pal.divider),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
                  child: content,
                ),
              ),
              if (actions.isNotEmpty) ...[
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                  decoration: BoxDecoration(
                    color: pal.chromeBg,
                    border: Border(
                      top: BorderSide(color: pal.divider, width: 0.8),
                    ),
                  ),
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 8,
                    runSpacing: 8,
                    children: actions,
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

/// Anchored popover route with smooth fade + scale + slight vertical glide and
/// intelligent viewport clamping (flips above anchor if bottom space is tight).
class _WeChatAnchoredPopoverRoute<T> extends PopupRoute<T> {
  _WeChatAnchoredPopoverRoute({
    required this.anchorRect,
    required this.screenSize,
    required this.minWidth,
    required this.maxWidth,
    required this.maxHeight,
    required this.childBuilder,
    this.alignRight = false,
  });

  final Rect anchorRect;
  final Size screenSize;
  final double minWidth;
  final double maxWidth;
  final double maxHeight;
  final WidgetBuilder childBuilder;
  final bool alignRight;

  @override
  Color? get barrierColor => Colors.transparent;

  @override
  bool get barrierDismissible => true;

  @override
  String? get barrierLabel => '关闭弹出菜单';

  @override
  Duration get transitionDuration => const Duration(milliseconds: 165);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 115);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final safePadding = MediaQuery.paddingOf(context);
    const margin = 12.0;
    const gap = 6.0;

    final viewportWidth = math.max(80.0, screenSize.width - margin * 2);
    final effectiveMaxWidth = math.min(maxWidth, viewportWidth);
    final effectiveMinWidth = math.min(
      math.max(math.min(140.0, effectiveMaxWidth), minWidth),
      effectiveMaxWidth,
    );

    final spaceBelow =
        screenSize.height -
        safePadding.bottom -
        anchorRect.bottom -
        margin -
        gap;
    final spaceAbove = anchorRect.top - safePadding.top - margin - gap;
    final openAbove = spaceBelow < 180 && spaceAbove > spaceBelow;

    final rawAvailHeight = openAbove ? spaceAbove : spaceBelow;
    final availableHeight = math.min(maxHeight, math.max(96.0, rawAvailHeight));

    double? left;
    double? right;
    if (alignRight) {
      final maxRight = math.max(
        margin,
        screenSize.width - margin - effectiveMinWidth,
      );
      right = math.min(
        maxRight,
        math.max(margin, screenSize.width - anchorRect.right),
      );
    } else {
      final maxLeft = math.max(
        margin,
        screenSize.width - margin - effectiveMinWidth,
      );
      left = math.min(maxLeft, math.max(margin, anchorRect.left));
    }

    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );

    return Stack(
      children: [
        Positioned(
          left: left,
          right: right,
          top: openAbove ? null : anchorRect.bottom + gap,
          bottom: openAbove ? screenSize.height - anchorRect.top + gap : null,
          child: FadeTransition(
            opacity: curved,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.95, end: 1.0).animate(curved),
              alignment: openAbove
                  ? (alignRight ? Alignment.bottomRight : Alignment.bottomLeft)
                  : (alignRight ? Alignment.topRight : Alignment.topLeft),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: effectiveMinWidth,
                  maxWidth: effectiveMaxWidth,
                  maxHeight: availableHeight,
                ),
                child: childBuilder(context),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Owns ephemeral dialog resources (such as [TextEditingController] and
/// [FocusNode]) for the full route lifetime—including exit animations—so
/// dialogs dispose deterministically without `Future.delayed` timers.
class DialogResourceScope<T> extends StatefulWidget {
  const DialogResourceScope({
    super.key,
    required this.create,
    required this.dispose,
    required this.builder,
  });

  final T Function() create;
  final void Function(T resource) dispose;
  final Widget Function(BuildContext context, T resource) builder;

  @override
  State<DialogResourceScope<T>> createState() => _DialogResourceScopeState<T>();
}

class _DialogResourceScopeState<T> extends State<DialogResourceScope<T>> {
  late final T _resource = widget.create();

  @override
  void dispose() {
    widget.dispose(_resource);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _resource);
}
