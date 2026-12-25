import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/media_attachment_limits.dart';
import '../constants/typography.dart';
import '../services/haptic_service.dart';
import 'mekaar_bottom_sheet.dart';

/// Sheet terpusat "Syarat Layanan & Privasi" — dipakai bersama oleh
/// `AboutMekaarScreen` dan `LoginScreen` (mode Daftar).
class MekaarTermsSheet {
  MekaarTermsSheet._();

  static void show(BuildContext context) {
    HapticService.trigger(MekaarHapticIntent.selection);
    final terms = [
      (
        icon: SolarIconsOutline.shieldKeyhole,
        title: 'Komitmen Zero-Knowledge',
        desc:
            'Server Mekaar tidak pernah menyimpan kunci privat atau memiliki akses dekripsi terhadap pesan, panggilan, dan media Anda.',
      ),
      (
        icon: SolarIconsOutline.forbiddenCircle,
        title: 'Bebas Iklan & Pelacak Komersial',
        desc:
            'Aplikasi beroperasi secara independen tanpa pelacak pihak ketiga, tanpa profil analitik iklan, dan tanpa monetisasi data pribadi.',
      ),
      (
        icon: SolarIconsOutline.keySquare,
        title: 'Kedaulatan Kunci Kriptografi',
        desc:
            'Setiap pasangan kunci enkripsi disimpan secara eksklusif di penyimpanan aman perangkat lokal Anda.',
      ),
      (
        icon: SolarIconsOutline.clockCircle,
        title:
            'Retensi Media Minimal (${MediaAttachmentLimits.serverRetentionDays} Hari)',
        desc:
            'Demi privasi, berkas media terenkripsi pada obrolan dihapus otomatis dari server setelah ${MediaAttachmentLimits.serverRetentionDays} hari. Simpan media penting ke Brankas Berkas agar tetap aman secara lokal di perangkat Anda.',
      ),
      (
        icon: SolarIconsOutline.usersGroupTwoRounded,
        title: 'Etika & Perlindungan Komunitas',
        desc:
            'Aplikasi ditujukan untuk keselamatan pribadi. Dilarang keras menyalahgunakan sistem ini untuk aktivitas ilegal atau pelecehan.',
      ),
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
