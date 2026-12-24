import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/theme_preference.dart';
import '../../../core/constants/theme_resolver.dart';
import '../../../core/constants/typography.dart';
import '../../../core/providers/theme_provider.dart';
import '../../../core/providers/time_tick_provider.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_card_divider.dart';
import '../../../core/widgets/mekaar_icon_badge.dart';
import '../../../core/widgets/mekaar_phone_mockup.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_section_header.dart';
import '../widgets/settings_tiles.dart';

/// Layar Terpisah untuk Pengaturan Tampilan, Tema, dan Tipografi MEKAAR.
class ThemeSettingsScreen extends ConsumerWidget {
  const ThemeSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(timeTickProvider);
    final themeAsync = ref.watch(themePreferenceProvider);
    final currentPref = themeAsync.valueOrNull ?? ThemePreference.auto;
    final previewIsDark = ThemeResolver.isCurrentlyDark(currentPref);

    return MekaarScaffold(
      flat: true,
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SettingsTopBar(title: 'Tampilan & Tema'),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  // Dua kolom bertahan pada lebar ponsel >= 280 dp (termasuk 360 dp & 320 dp);
                  // hanya menumpuk bila lebar < MekaarPhoneMockup.twoColumnMinWidth.
                  final useTwoColumn =
                      constraints.maxWidth >= MekaarPhoneMockup.twoColumnMinWidth;
                  final isCompactPhone = constraints.maxWidth < 400;
                  final outerPad =
                      isCompactPhone ? MekaarSpacing.sm : MekaarSpacing.xl;
                  final columnGap =
                      isCompactPhone ? MekaarSpacing.sm : MekaarSpacing.xl;

                  final infoHeader = _buildThemeStatusHeader(
                    context,
                    currentPref: currentPref,
                    previewIsDark: previewIsDark,
                  );

                  final controlsColumn = Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      infoHeader,
                      SettingsSectionHeader(
                        title: 'Mode Tema',
                        padding: const EdgeInsets.only(
                          left: MekaarSpacing.xs,
                          top: MekaarSpacing.lg,
                          bottom: MekaarSpacing.sm,
                        ),
                      ),
                      _buildThemePreferenceSelector(
                        context,
                        ref,
                        currentPref,
                        isCompactPhone: isCompactPhone,
                      ),
                      const SizedBox(height: MekaarSpacing.md),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: MekaarSpacing.xs,
                        ),
                        child: Text(
                          'Pratinjau di samping memperlihatkan tampilan ruang aplikasi saat mode terpilih aktif.',
                          style: MekaarTypography.bodySM.copyWith(
                            color: MekaarColors.textSecondaryOf(context),
                          ),
                        ),
                      ),
                      const SizedBox(height: MekaarSpacing.xl),
                    ],
                  );

                  final phoneMockup = MekaarPhoneMockup(
                    isDark: previewIsDark,
                    width: MekaarPhoneMockup.defaultFrameWidth,
                    height: MekaarPhoneMockup.defaultFrameHeight,
                    child: _GlobalThemeMockupContent(isDark: previewIsDark),
                  );

                  if (useTwoColumn) {
                    return Padding(
                      padding: EdgeInsets.symmetric(horizontal: outerPad),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.only(
                                top: MekaarSpacing.sm,
                                bottom: MekaarSpacing.xxxl,
                              ),
                              child: controlsColumn,
                            ),
                          ),
                          SizedBox(width: columnGap),
                          Padding(
                            padding: const EdgeInsets.only(
                              top: MekaarSpacing.sm,
                              bottom: MekaarSpacing.lg,
                            ),
                            child: phoneMockup,
                          ),
                        ],
                      ),
                    );
                  }

                  // Ambang fallback eksplisit: lebar < MekaarPhoneMockup.twoColumnMinWidth (280 dp).
                  return Column(
                    children: [
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          outerPad,
                          MekaarSpacing.xs,
                          outerPad,
                          MekaarSpacing.sm,
                        ),
                        child: Center(child: phoneMockup),
                      ),
                      Expanded(
                        child: SingleChildScrollView(
                          padding: EdgeInsets.fromLTRB(
                            outerPad,
                            0,
                            outerPad,
                            MekaarSpacing.xxxl,
                          ),
                          child: controlsColumn,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _modeLabel(ThemePreference pref, bool previewIsDark) {
    switch (pref) {
      case ThemePreference.light:
        return 'Mode Terang';
      case ThemePreference.dark:
        return 'Mode Gelap';
      case ThemePreference.auto:
        return previewIsDark ? 'Otomatis (Gelap)' : 'Otomatis (Terang)';
    }
  }

  String _modeDescription(ThemePreference pref, bool previewIsDark) {
    switch (pref) {
      case ThemePreference.light:
        return 'Kanvas terang bersih sepanjang hari.';
      case ThemePreference.dark:
        return 'Permukaan gelap nyaman untuk mata.';
      case ThemePreference.auto:
        return previewIsDark
            ? 'Mengikuti waktu malam (18.00–06.00).'
            : 'Mengikuti waktu siang (06.00–18.00).';
    }
  }

  Widget _buildThemeStatusHeader(
    BuildContext context, {
    required ThemePreference currentPref,
    required bool previewIsDark,
  }) {
    final badgeBg = AppColors.blue.withValues(alpha: 0.14);
    final label = _modeLabel(currentPref, previewIsDark);
    final desc = _modeDescription(currentPref, previewIsDark);

    return CustomCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.all(MekaarSpacing.md),
      borderRadius: MekaarRadius.card,
      color: MekaarColors.surface2Of(context).withValues(alpha: 0.65),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Wrap(
            spacing: MekaarSpacing.xs,
            runSpacing: MekaarSpacing.xs,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: MekaarSpacing.sm,
                  vertical: MekaarSpacing.xs,
                ),
                decoration: BoxDecoration(
                  color: badgeBg,
                  borderRadius: BorderRadius.circular(MekaarRadius.pill),
                ),
                child: Text(
                  label,
                  style: MekaarTypography.labelSM.copyWith(
                    color: AppColors.blue,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: MekaarSpacing.sm,
                  vertical: MekaarSpacing.xs,
                ),
                decoration: BoxDecoration(
                  color: MekaarColors.surfaceOf(context),
                  borderRadius: BorderRadius.circular(MekaarRadius.pill),
                  border: Border.all(color: MekaarColors.borderOf(context)),
                ),
                child: Text(
                  previewCameraModeLabel(MekaarPreviewCameraMode.full),
                  style: MekaarTypography.caption.copyWith(
                    color: MekaarColors.textSecondaryOf(context),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: MekaarSpacing.sm),
          Text(
            'Pratinjau Tema',
            style: MekaarTypography.headingSM.copyWith(
              color: MekaarColors.textPrimaryOf(context),
            ),
          ),
          const SizedBox(height: MekaarSpacing.xxs),
          Text(
            desc,
            style: MekaarTypography.bodySM.copyWith(
              color: MekaarColors.textSecondaryOf(context),
            ),
          ),
        ],
      ),
    );
  }

  /// Pilihan Mode Tema Utama (3 Pilihan: Otomatis, Terang, Gelap)
  Widget _buildThemePreferenceSelector(
    BuildContext context,
    WidgetRef ref,
    ThemePreference currentPref, {
    required bool isCompactPhone,
  }) {
    final notifier = ref.read(themePreferenceProvider.notifier);

    final options = [
      (
        ThemePreference.auto,
        'Otomatis (Ikuti Jam Device)',
        '06.00–18.00 Terang, 18.00–06.00 Gelap.',
        SolarIconsOutline.clockCircle,
        AppColors.blue,
      ),
      (
        ThemePreference.light,
        'Mode Terang (Light)',
        'Tampilan bersih dan minimalis sepanjang hari.',
        SolarIconsOutline.sun2,
        AppColors.blue,
      ),
      (
        ThemePreference.dark,
        'Mode Gelap (Dark)',
        'Tampilan gelap yang nyaman di mata sepanjang hari.',
        SolarIconsOutline.moon,
        AppColors.blue,
      ),
    ];

    final rowPadH = isCompactPhone ? MekaarSpacing.sm : MekaarSpacing.lg;
    final badgeSize = isCompactPhone ? MekaarSpacing.xxxl : MekaarSizes.avatarMd;
    final iconSize = isCompactPhone ? MekaarSizes.iconSm : MekaarSizes.iconMd;
    final gap = isCompactPhone ? MekaarSpacing.sm : MekaarSpacing.md;

    return SettingsGroupCard(
      margin: EdgeInsets.zero,
      dividerIndent: isCompactPhone ? MekaarSpacing.sm : 56,
      children: List.generate(options.length, (index) {
        final opt = options[index];
        final selected = currentPref == opt.$1;

        return InkWell(
          onTap: () => notifier.setPreference(opt.$1),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: MekaarSizes.touchTargetMin,
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: rowPadH,
                vertical: MekaarSpacing.md,
              ),
              child: Row(
                children: [
                  MekaarIconBadge(
                    icon: opt.$4,
                    color: opt.$5,
                    circle: true,
                    size: badgeSize,
                    iconSize: iconSize,
                    backgroundColor:
                        opt.$5.withValues(alpha: selected ? 0.20 : 0.10),
                  ),
                  SizedBox(width: gap),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          opt.$2,
                          maxLines: isCompactPhone ? 2 : 1,
                          overflow: TextOverflow.ellipsis,
                          style: MekaarTypography.bodySM.copyWith(
                            fontWeight:
                                selected ? FontWeight.bold : FontWeight.w600,
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                        ),
                        const SizedBox(height: MekaarSpacing.xxs),
                        Text(
                          opt.$3,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: MekaarTypography.caption.copyWith(
                            fontWeight: FontWeight.w400,
                            color: MekaarColors.textMutedOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (selected) ...[
                    const SizedBox(width: MekaarSpacing.xs),
                    Icon(
                      SolarIconsBold.checkCircle,
                      color: opt.$5,
                      size: isCompactPhone
                          ? MekaarSizes.iconSm
                          : MekaarSizes.iconLg,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      }),
    );
  }
}

/// Isi statis di dalam mockup ponsel tema global (lebar internal 300 dp).
/// Meniru proporsi tangkapan layar daftar obrolan asli + kartu pengaturan berkelompok
/// serta bilah navigasi bawah berbentuk pill.
class _GlobalThemeMockupContent extends StatelessWidget {
  const _GlobalThemeMockupContent({required this.isDark});

  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final surface = isDark ? AppColors.cardDark : AppColors.cardLight;
    final textPrimary =
        isDark ? MekaarColors.textPrimaryDark : MekaarColors.textPrimaryLight;
    final textSecondary = isDark
        ? MekaarColors.textSecondaryDark
        : MekaarColors.textSecondaryLight;
    final border = isDark ? AppColors.borderDark : AppColors.borderLight;
    final brandColor = isDark ? Colors.white : AppColors.blue;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        MekaarSpacing.lg,
        MekaarSpacing.md,
        MekaarSpacing.lg,
        MekaarSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top Bar: Mekaar wordmark + action icons (meniru daftar obrolan asli)
          Row(
            children: [
              Text(
                'Mekaar',
                style: MekaarTypography.brandHeading(color: brandColor),
              ),
              const Spacer(),
              Icon(MekaarIcons.search, size: MekaarSizes.iconMd, color: textPrimary),
              const SizedBox(width: MekaarSpacing.md),
              Icon(MekaarIcons.archive, size: MekaarSizes.iconMd, color: textPrimary),
              const SizedBox(width: MekaarSpacing.md),
              Icon(
                SolarIconsOutline.scanner,
                size: MekaarSizes.iconMd,
                color: textPrimary,
              ),
            ],
          ),
          const SizedBox(height: MekaarSpacing.lg),

          // Daftar baris obrolan lega (avatar, nama, pratinjau 1 baris, waktu kanan)
          _MockupChatRow(
            initial: 'B',
            name: "Bob's",
            preview: 'Panggilan suara • Tidak dijawab',
            time: '08:48',
            avatarBg: isDark ? AppColors.cardDark : AppColors.borderLight,
            avatarFg: textPrimary,
            textPrimary: textPrimary,
            textSecondary: textSecondary,
          ),
          const SizedBox(height: MekaarSpacing.lg),
          _MockupChatRow(
            initial: 'M',
            name: 'mekaar team',
            preview: 'Ya',
            time: '08:44',
            avatarBg: AppColors.blue.withValues(alpha: isDark ? 0.25 : 0.14),
            avatarFg: AppColors.blue,
            textPrimary: textPrimary,
            textSecondary: textSecondary,
          ),
          const SizedBox(height: MekaarSpacing.lg),
          _MockupChatRow(
            initial: 'A',
            name: 'Alice',
            preview: 'Sudah sampai rumah',
            time: 'Kemarin',
            avatarBg: MekaarColors.safeTeal.withValues(alpha: isDark ? 0.24 : 0.18),
            avatarFg: isDark ? MekaarColors.safeTeal : MekaarColors.safeTealInk,
            textPrimary: textPrimary,
            textSecondary: textSecondary,
          ),

          const SizedBox(height: MekaarSpacing.xxl),

          // Kartu pengaturan berkelompok dengan label di luar kartu
          MekaarSectionHeader(
            title: 'Tampilan',
            titleColor: textSecondary,
            padding: const EdgeInsets.only(
              left: MekaarSpacing.xs,
              bottom: MekaarSpacing.xs,
            ),
          ),
          Container(
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(MekaarRadius.card),
              border: Border.all(color: border, width: 0.8),
            ),
            child: Column(
              children: [
                _MiniSettingRow(
                  label: 'Privasi',
                  textPrimary: textPrimary,
                  textSecondary: textSecondary,
                ),
                const MekaarCardDivider(fullWidth: true),
                _MiniSettingRow(
                  label: 'Notifikasi',
                  textPrimary: textPrimary,
                  textSecondary: textSecondary,
                ),
              ],
            ),
          ),

          const Spacer(),

          // Bilah navigasi bawah pill (meniru tangkapan layar daftar obrolan asli)
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.md,
              vertical: MekaarSpacing.sm,
            ),
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(MekaarRadius.pill),
              border: Border.all(color: border, width: 0.8),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                _MiniNavItem(
                  icon: MekaarIcons.dialogBold,
                  label: 'Pesan',
                  color: AppColors.blue,
                  active: true,
                ),
                _MiniNavItem(
                  icon: SolarIconsOutline.user,
                  label: 'Kontak',
                  color: textSecondary,
                  active: false,
                ),
                _MiniNavItem(
                  icon: MekaarIcons.guardian,
                  label: 'Guardian',
                  color: textSecondary,
                  active: false,
                ),
                _MiniNavItem(
                  icon: SolarIconsOutline.settings,
                  label: 'Pengaturan',
                  color: textSecondary,
                  active: false,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MockupChatRow extends StatelessWidget {
  const _MockupChatRow({
    required this.initial,
    required this.name,
    required this.preview,
    required this.time,
    required this.avatarBg,
    required this.avatarFg,
    required this.textPrimary,
    required this.textSecondary,
  });

  final String initial;
  final String name;
  final String preview;
  final String time;
  final Color avatarBg;
  final Color avatarFg;
  final Color textPrimary;
  final Color textSecondary;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          width: MekaarSizes.avatarLg,
          height: MekaarSizes.avatarLg,
          decoration: BoxDecoration(
            color: avatarBg,
            shape: BoxShape.circle,
          ),
          alignment: Alignment.center,
          child: Text(
            initial,
            style: MekaarTypography.bodyMD.copyWith(
              color: avatarFg,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        const SizedBox(width: MekaarSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MekaarTypography.bodyMD.copyWith(
                        color: textPrimary,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: MekaarSpacing.sm),
                  Text(
                    time,
                    style: MekaarTypography.caption.copyWith(
                      color: textSecondary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: MekaarSpacing.xxs),
              Text(
                preview,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MekaarTypography.bodySM.copyWith(
                  color: textSecondary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _MiniSettingRow extends StatelessWidget {
  const _MiniSettingRow({
    required this.label,
    required this.textPrimary,
    required this.textSecondary,
  });

  final String label;
  final Color textPrimary;
  final Color textSecondary;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: MekaarSpacing.lg,
        vertical: MekaarSpacing.md,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: MekaarTypography.bodySM.copyWith(
              color: textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          Icon(
            SolarIconsOutline.altArrowRight,
            size: MekaarSizes.iconSm,
            color: textSecondary,
          ),
        ],
      ),
    );
  }
}

class _MiniNavItem extends StatelessWidget {
  const _MiniNavItem({
    required this.icon,
    required this.label,
    required this.color,
    required this.active,
  });

  final IconData icon;
  final String label;
  final Color color;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: MekaarSizes.iconMd, color: color),
        const SizedBox(height: MekaarSpacing.xxs),
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: MekaarTypography.caption.copyWith(
            color: color,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
      ],
    );
  }
}