import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';
import '../constants/typography.dart';

/// Banner informasi/peringatan standar MEKAAR — satu bahasa untuk
/// banner Aegis, status trip, peringatan PIN duplikat, dsb.
///
/// Visual default: tint [color] @ 0.10, border @ 0.30, radius `MekaarRadius.md`.
/// Jika [isSolid] bernilai `true` (misalnya banner SOS darurat berprioritas
/// tinggi), latar menggunakan [color] solid dengan ikon putih agar kontras
/// teks putih memenuhi WCAG AA (>= 4.5:1) pada mode terang maupun gelap.
/// Konten teks dipertanggungjawabkan pemanggil (pakai `MekaarTypography`
/// + helper warna `*Of(context)`), banner hanya mengurus bentuk & ritme.
class MekaarBanner extends StatelessWidget {
  /// Warna intent (aksen semantik): `safeTextOf`, `warnAmber`, `sosDeep`,
  /// `accentTextOf`, dst.
  final Color color;

  /// Isi utama banner (teks / kolom teks), sudah ber-styling final.
  final Widget content;

  /// Ikon di kiri; ukuran disarankan 20.
  final IconData? icon;
  final Widget? action;
  final EdgeInsetsGeometry? margin;
  final EdgeInsetsGeometry? padding;

  /// Menjadikan latar banner solid penuh dengan [color] (misal `MekaarColors.sosDeep`)
  /// dan ikon kiri putih alih-alih tint transparan 10%.
  final bool isSolid;

  /// Aksi ketuk pada badan banner (area ikon + konten), terpisah dari [action].
  final VoidCallback? onTap;

  const MekaarBanner({
    super.key,
    required this.color,
    required this.content,
    this.icon,
    this.action,
    this.margin,
    this.padding,
    this.isSolid = false,
    this.onTap,
  });

  /// Banner Mode Offline standar aplikasi MEKAAR
  factory MekaarBanner.offlineMode({
    Key? key,
    EdgeInsetsGeometry? margin,
    String title = 'Mode Offline',
    String subtitle = 'Menampilkan riwayat obrolan tersimpan',
  }) {
    return MekaarBanner(
      key: key,
      color: MekaarColors.warnAmber,
      icon: SolarIconsOutline.cloudCross,
      margin: margin ?? const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      content: Builder(
        builder: (context) {
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final textColor =
              isDark ? const Color(0xFFFFD54F) : const Color(0xFF8D6E00);
          final subColor =
              isDark ? Colors.white.withValues(alpha: 0.7) : const Color(0xFF6D4C00);

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: MekaarTypography.labelLG.copyWith(
                  color: textColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: MekaarTypography.caption.copyWith(
                  color: subColor,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Banner Menghubungkan kembali standar aplikasi MEKAAR
  factory MekaarBanner.reconnecting({
    Key? key,
    EdgeInsetsGeometry? margin,
    String title = 'Menghubungkan',
    String subtitle = 'Menyambungkan kembali ke server...',
  }) {
    return MekaarBanner(
      key: key,
      color: MekaarColors.warnAmber,
      icon: SolarIconsOutline.restart,
      margin: margin ?? const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      content: Builder(
        builder: (context) {
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final textColor =
              isDark ? const Color(0xFFFFD54F) : const Color(0xFF8D6E00);
          final subColor =
              isDark ? Colors.white.withValues(alpha: 0.7) : const Color(0xFF6D4C00);

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: MekaarTypography.labelLG.copyWith(
                  color: textColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: MekaarTypography.caption.copyWith(
                  color: subColor,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// Banner peringatan metadata berkas untuk pratinjau kirim Dokumen (EX-02).
  factory MekaarBanner.documentMetadataWarning({
    Key? key,
    required bool hasVisualMedia,
    VoidCallback? onSendAsMedia,
    EdgeInsetsGeometry? margin,
  }) {
    if (!hasVisualMedia) {
      return MekaarBanner(
        key: key,
        color: MekaarColors.info,
        icon: MekaarIcons.infoOutline,
        margin: margin,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        content: Builder(
          builder: (context) => Text(
            'Berkas dikirim utuh beserta nama dan propertinya (mis. penulis dokumen).',
            style: MekaarTypography.caption.copyWith(
              color: MekaarColors.textPrimaryOf(context),
              fontWeight: FontWeight.w500,
              height: 1.35,
            ),
          ),
        ),
      );
    }

    return MekaarBanner(
      key: key,
      color: MekaarColors.warnAmber,
      icon: MekaarIcons.warningAmberRounded,
      margin: margin,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      content: Builder(
        builder: (context) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Foto/video dikirim utuh',
              style: MekaarTypography.labelLG.copyWith(
                color: MekaarColors.textPrimaryOf(context),
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              'Lokasi GPS, info kamera, dan nama berkas asli ikut terkirim ke penerima.',
              style: MekaarTypography.caption.copyWith(
                color: MekaarColors.textSecondaryOf(context),
                fontWeight: FontWeight.w500,
                height: 1.35,
              ),
            ),
            if (onSendAsMedia != null) ...[
              const SizedBox(height: MekaarSpacing.sm),
              TextButton(
                key: const ValueKey('send_visual_as_media_button'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.sm,
                    vertical: MekaarSpacing.xs,
                  ),
                  minimumSize: const Size(48, 48),
                  tapTargetSize: MaterialTapTargetSize.padded,
                  foregroundColor: MekaarColors.accentTextOf(context),
                ),
                onPressed: onSendAsMedia,
                child: const Text(
                  'Kirim sebagai Foto/Video (metadata dibersihkan)',
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final resolvedPadding = (padding ??
            const EdgeInsets.symmetric(horizontal: 14, vertical: 12))
        .resolve(Directionality.of(context));

    final bodyRow = Row(
      children: [
        if (icon != null) ...[
          Icon(icon, color: isSolid ? Colors.white : color, size: 20),
          const SizedBox(width: MekaarSpacing.md),
        ],
        Expanded(child: content),
      ],
    );

    if (onTap == null) {
      return Container(
        margin: margin ?? const EdgeInsets.only(bottom: MekaarSpacing.md),
        padding: resolvedPadding,
        decoration: BoxDecoration(
          color: isSolid ? color : color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(MekaarRadius.md),
          border: Border.all(
            color: isSolid ? color : color.withValues(alpha: 0.30),
          ),
        ),
        child: Row(
          children: [
            Expanded(child: bodyRow),
            if (action != null) ...[
              const SizedBox(width: MekaarSpacing.sm),
              action!,
            ],
          ],
        ),
      );
    }

    return Container(
      margin: margin ?? const EdgeInsets.only(bottom: MekaarSpacing.md),
      decoration: BoxDecoration(
        color: isSolid ? color : color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(MekaarRadius.md),
        border: Border.all(
          color: isSolid ? color : color.withValues(alpha: 0.30),
        ),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(MekaarRadius.md),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: onTap,
                child: Padding(
                  padding: EdgeInsets.only(
                    left: resolvedPadding.left,
                    top: resolvedPadding.top,
                    bottom: resolvedPadding.bottom,
                    right: action != null
                        ? MekaarSpacing.sm
                        : resolvedPadding.right,
                  ),
                  child: bodyRow,
                ),
              ),
            ),
            if (action != null)
              Padding(
                padding: EdgeInsets.only(
                  top: resolvedPadding.top,
                  bottom: resolvedPadding.bottom,
                  right: resolvedPadding.right,
                ),
                child: action!,
              ),
          ],
        ),
      ),
    );
  }
}
