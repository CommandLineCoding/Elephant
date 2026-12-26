import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:mobile/themes/app_themes.dart';
import 'package:mobile/widgets/ui/surfaces.dart';

/// Small label above a group of rows.
class SectionLabel extends StatelessWidget {
  final String text;
  final Widget? trailing;

  const SectionLabel(this.text, {super.key, this.trailing});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Insets.page + 4,
        Insets.xl,
        Insets.page,
        Insets.sm,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: context.text.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// A card holding a column of rows separated by hairlines.
class Section extends StatelessWidget {
  final List<Widget> children;
  final EdgeInsetsGeometry margin;

  const Section({
    super.key,
    required this.children,
    this.margin = const EdgeInsets.symmetric(horizontal: Insets.page),
  });

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (int i = 0; i < children.length; i++) {
      rows.add(children[i]);
      if (i < children.length - 1) {
        rows.add(
          Divider(indent: 56, endIndent: 0, color: context.tokens.hairline),
        );
      }
    }
    return Padding(
      padding: margin,
      child: Panel(
        child: Material(
          type: MaterialType.transparency,
          child: Column(mainAxisSize: MainAxisSize.min, children: rows),
        ),
      ),
    );
  }
}

/// Settings-style row: icon, title, optional subtitle and trailing widget.
/// The icon is neutral unless it carries meaning (a status, or a destructive
/// action).
class ElephantTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool destructive;
  final Color? iconColor;
  final bool showChevron;

  const ElephantTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.destructive = false,
    this.iconColor,
    this.showChevron = true,
  });

  @override
  Widget build(BuildContext context) {
    final color = destructive
        ? context.colors.error
        : (iconColor ?? context.colors.onSurfaceVariant);
    final chevron = showChevron && onTap != null && trailing == null;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: Insets.lg,
          vertical: 14,
        ),
        child: LayoutBuilder(
          builder: (context, box) => Row(
            children: [
              Icon(icon, size: 22, color: color),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: context.text.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w500,
                        color: destructive ? context.colors.error : null,
                      ),
                    ),
                    if (subtitle != null) ...[
                      const SizedBox(height: 2),
                      Text(subtitle!, style: context.text.bodySmall),
                    ],
                  ],
                ),
              ),
              // Sits at its natural width against the right edge, but never
              // takes more than 40% of the row, so with large text a tag
              // ellipsizes instead of pushing the row off screen.
              if (trailing != null) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: box.maxWidth * 0.4),
                  child: trailing!,
                ),
              ],
              if (chevron)
                Icon(
                  Icons.chevron_right_rounded,
                  size: 22,
                  color: context.colors.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Heading block at the top of a settings page: a small icon, a title and a
/// paragraph, laid out on the page rather than in a card.
class PageIntro extends StatelessWidget {
  final IconData icon;
  final String title;
  final String body;

  const PageIntro({
    super.key,
    required this.icon,
    required this.title,
    required this.body,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Insets.page + 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 26, color: context.colors.onSurface),
          const SizedBox(height: Insets.lg),
          Text(title, style: context.text.headlineSmall),
          const SizedBox(height: Insets.sm),
          Text(
            body,
            style: context.text.bodyMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}

/// Centered illustration-style placeholder for empty lists.
class EmptyState extends StatelessWidget {
  final IconData icon;

  /// A line drawing from `assets/illustrations/`, shown instead of [icon] and
  /// tinted from the theme.
  final String? illustration;
  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  /// A quieter second choice, below the main action.
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  const EmptyState({
    super.key,
    required this.icon,
    this.illustration,
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
    this.secondaryLabel,
    this.onSecondary,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      // Scrolls when it doesn't fit: landscape, or large text.
      child: SingleChildScrollView(
        primary: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (illustration != null)
                SvgPicture.asset(
                  illustration!,
                  width: 160,
                  height: 104,
                  excludeFromSemantics: true,
                  colorFilter: ColorFilter.mode(
                    context.colors.onSurfaceVariant,
                    BlendMode.srcIn,
                  ),
                )
              else
                Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: context.colors.surfaceContainerHigh,
                  ),
                  child: Icon(
                    icon,
                    size: 30,
                    color: context.colors.onSurfaceVariant,
                  ),
                ),
              const SizedBox(height: Insets.xl),
              Text(
                title,
                style: context.text.titleLarge,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Insets.sm),
              Text(
                message,
                textAlign: TextAlign.center,
                style: context.text.bodyMedium?.copyWith(
                  color: context.colors.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
              if (actionLabel != null && onAction != null) ...[
                const SizedBox(height: Insets.xl),
                SizedBox(
                  width: 220,
                  child: FilledButton(
                    onPressed: onAction,
                    child: Text(actionLabel!),
                  ),
                ),
              ],
              if (secondaryLabel != null && onSecondary != null) ...[
                const SizedBox(height: Insets.sm),
                TextButton(
                  onPressed: onSecondary,
                  child: Text(secondaryLabel!),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact rounded label, e.g. "Admin" or "Verified".
class TagPill extends StatelessWidget {
  final String label;
  final Color? color;
  final IconData? icon;

  const TagPill(this.label, {super.key, this.color, this.icon});

  @override
  Widget build(BuildContext context) {
    final c = color ?? context.colors.primary;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: c),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: context.text.labelMedium?.copyWith(
                color: c,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Unread counter in the accent colour.
class UnreadBadge extends StatelessWidget {
  final int count;

  /// A muted chat's count is grey, so it doesn't ask for attention.
  final bool muted;

  const UnreadBadge(this.count, {super.key, this.muted = false});

  @override
  Widget build(BuildContext context) {
    if (muted) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        constraints: const BoxConstraints(minWidth: 10),
        decoration: BoxDecoration(
          color: context.colors.onSurfaceVariant.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(99),
        ),
        child: Text(
          count > 99 ? '99+' : '$count',
          textAlign: TextAlign.center,
          style: context.text.labelMedium?.copyWith(
            color: context.colors.surface,
            fontWeight: FontWeight.w700,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      );
    }
    return AccentBox(
      borderRadius: BorderRadius.circular(99),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 10),
        child: Text(
          count > 99 ? '99+' : '$count',
          textAlign: TextAlign.center,
          style: context.text.labelMedium?.copyWith(
            color: context.tokens.onAccent,
            fontWeight: FontWeight.w700,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}

/// Search field for list headers.
class SearchField extends StatelessWidget {
  final TextEditingController controller;
  final String hint;
  final ValueChanged<String>? onChanged;
  final bool autofocus;
  final FocusNode? focusNode;

  const SearchField({
    super.key,
    required this.controller,
    required this.hint,
    this.onChanged,
    this.autofocus = false,
    this.focusNode,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        return TextField(
          controller: controller,
          focusNode: focusNode,
          autofocus: autofocus,
          onChanged: onChanged,
          textInputAction: TextInputAction.search,
          decoration: InputDecoration(
            hintText: hint,
            prefixIcon: const Icon(Icons.search_rounded),
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(vertical: 12),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(Radii.md),
              borderSide: BorderSide(color: context.tokens.hairline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(Radii.md),
              borderSide: BorderSide(color: context.tokens.hairline),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(Radii.md),
              borderSide: BorderSide(
                color: context.colors.onSurfaceVariant,
                width: 1.4,
              ),
            ),
            suffixIcon: value.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Clear search',
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () {
                      controller.clear();
                      onChanged?.call('');
                    },
                  ),
          ),
        );
      },
    );
  }
}
