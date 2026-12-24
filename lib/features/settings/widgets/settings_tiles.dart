import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_card_divider.dart';
import '../../../core/widgets/mekaar_icon_badge.dart';
import '../../../core/widgets/mekaar_section_header.dart';
import '../../../core/widgets/mekaar_top_bar.dart';

/// Header sub-settings terpusat dengan tombol kembali (<) squircle dan judul besar konsisten.
/// Mewarisi [MekaarTopBar] terpusat dari core/widgets.
class SettingsTopBar extends MekaarTopBar {
  const SettingsTopBar({
    super.key,
    required super.title,
    super.subtitle,
    super.onBack,
    super.trailing,
    super.actions,
    super.showBackButton = true,
    super.padding = const EdgeInsets.symmetric(
      horizontal: MekaarSpacing.lg,
      vertical: MekaarSpacing.sm,
    ),
  });
}

/// Kartu kelompok baris pengaturan terpusat.
/// Menggunakan [CustomCard] sebagai wadah tunggal per seksi dengan [MekaarCardDivider]
/// antarbaris, tanpa membuat kartu terpisah untuk setiap baris.
class SettingsGroupCard extends StatelessWidget {
  const SettingsGroupCard({
    super.key,
    required this.children,
    this.margin = const EdgeInsets.symmetric(horizontal: MekaarSpacing.xl),
    this.dividerIndent,
  });

  final List<Widget> children;
  final EdgeInsetsGeometry margin;
  final double? dividerIndent;

  @override
  Widget build(BuildContext context) {
    final items = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      if (i > 0) {
        items.add(MekaarCardDivider(indent: dividerIndent));
      }
      items.add(children[i]);
    }
    return CustomCard(
      margin: margin,
      padding: EdgeInsets.zero,
      borderRadius: MekaarRadius.card,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: items,
      ),
    );
  }
}

/// Hairline divider halus konsisten di dalam kartu pengaturan (berbasis [MekaarCardDivider]).
class SettingsDivider extends StatelessWidget {
  const SettingsDivider({
    super.key,
    this.indent = 56,
    this.endIndent = MekaarSpacing.lg,
  });

  final double indent;
  final double endIndent;

  @override
  Widget build(BuildContext context) {
    return MekaarCardDivider(
      indent: indent,
      endIndent: endIndent,
    );
  }
}

/// Header seksi terpusat dengan tipografi bersih dan proporsional.
/// Mewarisi [MekaarSectionHeader] terpusat dari core/widgets.
class SettingsSectionHeader extends StatelessWidget {
  const SettingsSectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
    this.titleColor,
    this.padding = const EdgeInsets.only(
      left: MekaarSpacing.xl + MekaarSpacing.xs,
      right: MekaarSpacing.xl,
      top: MekaarSpacing.xl,
      bottom: MekaarSpacing.sm,
    ),
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Color? titleColor;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return MekaarSectionHeader(
      title: title,
      subtitle: subtitle,
      trailing: trailing,
      titleColor: titleColor,
      padding: padding,
    );
  }
}

/// Widget terpusat untuk item toggle (switch) di halaman Pengaturan.
/// Menggunakan semantic MekaarColors tanpa hardcoded color.
class SettingsSwitchTile extends StatelessWidget {
  const SettingsSwitchTile({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.iconColor,
    this.iconBgColor,
    this.isDestructive = false,
  });

  final IconData? icon;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;
  final Color? iconColor;
  final Color? iconBgColor;
  final bool isDestructive;

  @override
  Widget build(BuildContext context) {
    final themePrimary = isDestructive
        ? MekaarColors.sosRed
        : MekaarColors.primaryOf(context);

    final effectiveIconColor = isDestructive
        ? MekaarColors.sosRed
        : (iconColor ?? themePrimary);

    final effectiveIconBgColor = isDestructive
        ? MekaarColors.sosRed.withValues(alpha: 0.12)
        : (iconBgColor ?? effectiveIconColor.withValues(alpha: 0.12));

    final semanticLabel = subtitle != null && subtitle!.isNotEmpty
        ? '$title, $subtitle'
        : title;

    final VoidCallback? handleToggleTap = onChanged == null
        ? null
        : () {
            HapticService.trigger(MekaarHapticIntent.selection);
            onChanged!(!value);
          };

    return Semantics(
      toggled: value,
      excludeSemantics: true,
      enabled: onChanged != null,
      label: semanticLabel,
      onTap: handleToggleTap,
      child: InkWell(
        onTap: handleToggleTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: MekaarSizes.touchTargetMin,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.lg,
              vertical: MekaarSpacing.md,
            ),
            child: Row(
              children: [
                if (icon != null) ...[
                  MekaarIconBadge(
                    circle: true,
                    size: MekaarSizes.avatarMd,
                    iconSize: MekaarSizes.iconMd,
                    icon: icon!,
                    color: effectiveIconColor,
                    backgroundColor: effectiveIconBgColor,
                  ),
                  const SizedBox(width: MekaarSpacing.md),
                ],
                // Title & Subtitle
                Expanded(
                  child: ExcludeSemantics(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          style: MekaarTypography.bodyMD.copyWith(
                            fontWeight: FontWeight.w600,
                            color: isDestructive
                                ? MekaarColors.errorTextOf(context)
                                : MekaarColors.textPrimaryOf(context),
                          ),
                        ),
                        if (subtitle != null && subtitle!.isNotEmpty) ...[
                          const SizedBox(height: MekaarSpacing.xxs),
                          Text(
                            subtitle!,
                            style: MekaarTypography.subtitle.copyWith(
                              color: MekaarColors.textSecondaryOf(context),
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: MekaarSpacing.md),
                ExcludeSemantics(
                  child: Switch.adaptive(
                    value: value,
                    onChanged: onChanged == null
                        ? null
                        : (val) {
                            HapticService.trigger(MekaarHapticIntent.selection);
                            onChanged!(val);
                          },
                    activeThumbColor: themePrimary,
                    activeTrackColor: themePrimary.withValues(alpha: 0.35),
                    inactiveThumbColor: MekaarColors.textMutedOf(context),
                    inactiveTrackColor: MekaarColors.surface2Of(context),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Widget terpusat untuk item navigasi (menu item) di halaman Pengaturan.
/// Menggunakan semantic MekaarColors tanpa hardcoded color.
class SettingsNavTile extends StatelessWidget {
  const SettingsNavTile({
    super.key,
    this.icon,
    required this.title,
    this.subtitle,
    required this.onTap,
    this.iconColor,
    this.iconBgColor,
    this.valueText,
    this.trailing,
    this.isDestructive = false,
  });

  final IconData? icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;
  final Color? iconColor;
  final Color? iconBgColor;
  final String? valueText;
  final Widget? trailing;
  final bool isDestructive;

  @override
  Widget build(BuildContext context) {
    final effectiveIconColor = isDestructive
        ? MekaarColors.sosRed
        : (iconColor ?? MekaarColors.accentTextOf(context));

    final effectiveIconBgColor = isDestructive
        ? MekaarColors.sosRed.withValues(alpha: 0.12)
        : (iconBgColor ?? effectiveIconColor.withValues(alpha: 0.12));

    return InkWell(
      onTap: () {
        HapticService.trigger(MekaarHapticIntent.selection);
        onTap();
      },
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: MekaarSizes.touchTargetMin,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.lg,
            vertical: MekaarSpacing.md,
          ),
          child: Row(
            children: [
              if (icon != null) ...[
                MekaarIconBadge(
                  circle: true,
                  size: MekaarSizes.avatarMd,
                  iconSize: MekaarSizes.iconMd,
                  icon: icon!,
                  color: effectiveIconColor,
                  backgroundColor: effectiveIconBgColor,
                ),
                const SizedBox(width: MekaarSpacing.md),
              ],
              // Title & Subtitle
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: MekaarTypography.bodyMD.copyWith(
                        fontWeight: FontWeight.w600,
                        color: isDestructive
                            ? MekaarColors.sosRed
                            : MekaarColors.textPrimaryOf(context),
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: MekaarSpacing.xxs),
                      Text(
                        subtitle!,
                        style: MekaarTypography.subtitle.copyWith(
                          color: MekaarColors.textSecondaryOf(context),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: MekaarSpacing.sm),
              // Trailing status & arrow squircle
              if (trailing != null)
                trailing!
              else ...[
                if (valueText != null && valueText!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(right: MekaarSpacing.sm),
                    child: Text(
                      valueText!,
                      style: MekaarTypography.bodySM.copyWith(
                        color: MekaarColors.textMutedOf(context),
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                Icon(
                  SolarIconsOutline.altArrowRight,
                  size: MekaarSizes.iconSm,
                  color: MekaarColors.textMutedOf(context),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
