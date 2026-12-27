import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/strings.dart';
import '../constants/typography.dart';
import '../services/haptic_service.dart';
import 'mekaar_bottom_sheet.dart';

/// Sheet terpusat "Syarat Layanan & Privasi" — dipakai bersama oleh
/// `AboutMekaarScreen` dan `LoginScreen` (mode Daftar).
class MekaarTermsSheet {
  MekaarTermsSheet._();

  static void show(BuildContext context) {
    HapticService.trigger(MekaarHapticIntent.selection);
    const icons = [
      SolarIconsOutline.shieldKeyhole,
      SolarIconsOutline.forbiddenCircle,
      SolarIconsOutline.keySquare,
      SolarIconsOutline.clockCircle,
      SolarIconsOutline.usersGroupTwoRounded,
    ];
    final items = MekaarCopy.termsItems;
    final terms = [
      for (var i = 0; i < items.length; i++)
        (icon: icons[i], title: items[i].title, desc: items[i].desc),
    ];

    MekaarBottomSheet.show(
      context: context,
      title: 'Syarat Layanan & Privasi',
      subtitle: 'Prinsip perlindungan hukum & zero-knowledge Mekaar',
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: MekaarSpacing.xs),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: terms
                      .map(
                        (item) => Padding(
                          padding: const EdgeInsets.only(bottom: MekaarSpacing.md),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                item.icon,
                                size: 20,
                                color: MekaarColors.accentTextOf(ctx),
                              ),
                              const SizedBox(width: MekaarSpacing.sm),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.title,
                                      style: MekaarTypography.bodyMD.copyWith(
                                        fontWeight: FontWeight.w700,
                                        color: MekaarColors.textPrimaryOf(ctx),
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      item.desc,
                                      style: MekaarTypography.bodySM.copyWith(
                                        color: MekaarColors.textSecondaryOf(ctx),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                      .toList(),
                ),
              ),
            ),
            const SizedBox(height: MekaarSpacing.sm),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Mengerti'),
              ),
            ),
            const SizedBox(height: MekaarSpacing.xs),
          ],
        ),
      ),
    );
  }
}
