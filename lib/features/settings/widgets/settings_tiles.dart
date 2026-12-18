import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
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
    super.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
  });
}

/// Hairline divider halus konsisten untuk daftar pengaturan tanpa kartu.
class SettingsDivider extends StatelessWidget {
  const SettingsDivider({super.key, this.indent = 78});

  final double indent;

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      thickness: 0.8,
      indent: indent,
      endIndent: 0,
      color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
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
    this.padding = const EdgeInsets.only(left: 20, right: 20, top: 22, bottom: 6),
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
    required this.icon,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.iconColor,
    this.iconBgColor,
    this.isDestructive = false,
  });

  final IconData icon;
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
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
          child: Row(
            children: [
              // Icon Badge dengan background tint lembut & padding proporsional tipis
              MekaarIconBadge(
                circle: true,
                size: 38,
                iconSize: 22,
                icon: icon,
                color: effectiveIconColor,
                backgroundColor: effectiveIconBgColor,
              ),
              const SizedBox(width: 14),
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
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: isDestructive
                              ? MekaarColors.errorTextOf(context)
                              : MekaarColors.textPrimaryOf(context),
                        ),
                      ),
                      if (subtitle != null && subtitle!.isNotEmpty) ...[
                        const SizedBox(height: 2),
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
              const SizedBox(width: 12),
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
    );
  }
}

/// Widget terpusat untuk item navigasi (menu item) di halaman Pengaturan.
/// Menggunakan semantic MekaarColors tanpa hardcoded color.
class SettingsNavTile extends StatelessWidget {
  const SettingsNavTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    required this.onTap,
    this.iconColor,
    this.iconBgColor,
    this.valueText,
    this.trailing,
    this.isDestructive = false,
  });

  final IconData icon;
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
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(
          children: [
            // Icon Badge dengan background tint lembut & padding proporsional tipis
            MekaarIconBadge(
              circle: true,
              size: 38,
              iconSize: 22,
              icon: icon,
              color: effectiveIconColor,
              backgroundColor: effectiveIconBgColor,
            ),
            const SizedBox(width: 14),
            // Title & Subtitle
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: MekaarTypography.bodyMD.copyWith(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: isDestructive
                          ? MekaarColors.sosRed
                          : MekaarColors.textPrimaryOf(context),
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 2),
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
            const SizedBox(width: 8),
            // Trailing status & arrow squircle
            if (trailing != null)
              trailing!
            else ...[
              if (valueText != null && valueText!.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Text(
                    valueText!,
                    style: MekaarTypography.bodySM.copyWith(
                      fontSize: 13,
                      color: MekaarColors.textMutedOf(context),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              Icon(
                SolarIconsOutline.altArrowRight,
                size: 18,
                color: MekaarColors.textMutedOf(context),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
