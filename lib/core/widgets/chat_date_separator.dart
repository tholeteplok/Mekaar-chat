import 'package:flutter/material.dart';
import '../constants/candy_theme_tokens.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/eco_theme_tokens.dart';
import '../constants/mecha_theme_tokens.dart';
import '../constants/neuro_theme_tokens.dart';
import '../constants/pixel_theme_tokens.dart';
import '../constants/typography.dart';
import 'comic_theme_widgets.dart';

/// Pemisah tanggal di tengah chat dengan gaya pill ringan.
/// Menampilkan label kontekstual: "Hari ini", "Kemarin", "Senin, 20 Jul", dll.
class ChatDateSeparator extends StatelessWidget {
  final DateTime date;
  final Color? accentColor;
  final Color? textColor;
  final bool isComic;
  final bool isMecha;
  final bool isPixel;
  final bool isNeuro;
  final bool isCandy;
  final bool isEco;

  const ChatDateSeparator({
    super.key,
    required this.date,
    this.accentColor,
    this.textColor,
    this.isComic = false,
    this.isMecha = false,
    this.isPixel = false,
    this.isNeuro = false,
    this.isCandy = false,
    this.isEco = false,
  });

  String _formatLabel(BuildContext context) {
    final localDate = date.toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final msgDate = DateTime(localDate.year, localDate.month, localDate.day);

    if (msgDate == today) return 'Hari ini';
    if (msgDate == today.subtract(const Duration(days: 1))) return 'Kemarin';

    final diff = today.difference(msgDate).inDays;
    if (diff < 7) {
      const days = ['Senin', 'Selasa', 'Rabu', 'Kamis', 'Jumat', 'Sabtu', 'Minggu'];
      return '${days[msgDate.weekday - 1]}, ${msgDate.day} ${_monthAbbr(msgDate.month)}';
    }

    if (localDate.year == now.year) {
      return '${msgDate.day} ${_monthAbbr(msgDate.month)}';
    }
    return '${msgDate.day} ${_monthAbbr(msgDate.month)} ${msgDate.year}';
  }

  String _monthAbbr(int month) {
    const months = [
      '', 'Jan', 'Feb', 'Mar', 'Apr', 'Mei', 'Jun',
      'Jul', 'Agu', 'Sep', 'Okt', 'Nov', 'Des',
    ];
    return months[month];
  }

  @override
  Widget build(BuildContext context) {
    if (isNeuro) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final txt = NeuroThemeTokens.textPrimary(isDark: isDark);
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
        child: Center(
          child: Container(
            key: const Key('neuro_date_chip'),
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.lg,
              vertical: MekaarSpacing.xs + 2,
            ),
            decoration: BoxDecoration(
              color: NeuroThemeTokens.roomBg(isDark: isDark),
              borderRadius: BorderRadius.circular(MekaarRadius.pill),
              border: Border.all(
                color: NeuroThemeTokens.borderRimFlat(isDark: isDark),
                width: 2.0,
              ),
              boxShadow: [
                BoxShadow(
                  color: isDark
                      ? NeuroThemeTokens.debossDarkDeep
                      : NeuroThemeTokens.debossLightDark,
                  offset: const Offset(-2, -2),
                  blurRadius: 6,
                ),
                BoxShadow(
                  color: isDark
                      ? NeuroThemeTokens.debossDarkHi
                      : NeuroThemeTokens.debossLightHi,
                  offset: const Offset(2, 2),
                  blurRadius: 6,
                ),
              ],
            ),
            child: Text(
              _formatLabel(context),
              style: MekaarTypography.labelSM.copyWith(color: txt),
            ),
          ),
        ),
      );
    }

    if (isCandy) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
        child: Center(
          child: Container(
            key: const Key('candy_date_chip'),
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.lg,
              vertical: MekaarSpacing.xs + 2,
            ),
            decoration: BoxDecoration(
              color: CandyThemeTokens.chipBg(isDark: isDark),
              borderRadius: BorderRadius.circular(MekaarRadius.pill),
              border: Border.all(
                color: CandyThemeTokens.stickerBorder(isDark: isDark),
                width: CandyThemeTokens.stickerBorderWidth,
              ),
            ),
            child: Text(
              _formatLabel(context),
              style: MekaarTypography.labelSM.copyWith(
                color: CandyThemeTokens.textPrimary(isDark: isDark),
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      );
    }

    if (isEco) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
        child: Center(
          child: Container(
            key: const Key('eco_date_chip'),
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.lg,
              vertical: MekaarSpacing.xs + 2,
            ),
            decoration: BoxDecoration(
              color: EcoThemeTokens.chipBg(isDark: isDark),
              borderRadius: BorderRadius.circular(MekaarRadius.pill),
              border: Border.all(
                color: EcoThemeTokens.headerBorder(isDark: isDark),
                width: 1.0,
              ),
            ),
            child: Text(
              _formatLabel(context),
              style: MekaarTypography.labelSM.copyWith(
                color: EcoThemeTokens.chipText(isDark: isDark),
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      );
    }

    if (isComic) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
        child: Center(
          child: ComicNarrationBox(text: _formatLabel(context)),
        ),
      );
    }

    if (isPixel) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final border = isDark ? PixelThemeTokens.peach : PixelThemeTokens.plum;
      final bg = isDark ? PixelThemeTokens.plumMid : PixelThemeTokens.peach;
      final hi = isDark ? PixelThemeTokens.plumHi : PixelThemeTokens.cream;
      final lo = isDark ? PixelThemeTokens.plumDark : PixelThemeTokens.peachDeep;
      final txt = isDark ? PixelThemeTokens.cream : PixelThemeTokens.plum;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
        child: Center(
          child: ClipPath(
            key: const Key('pixel_date_chip'),
            clipper: const _PixelSteppedChipClipper(),
            child: DecoratedBox(
              decoration: BoxDecoration(color: border),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: ClipPath(
                  clipper: const _PixelSteppedChipClipper(),
                  child: DecoratedBox(
                    decoration: BoxDecoration(color: bg),
                    child: IntrinsicWidth(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Container(height: 2, color: hi),
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: MekaarSpacing.lg,
                              vertical: MekaarSpacing.xs,
                            ),
                            child: Text(
                              _formatLabel(context),
                              style: MekaarTypography.labelSM.copyWith(color: txt),
                            ),
                          ),
                          Container(height: 2, color: lo),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (isMecha) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final bg = isDark
          ? MechaThemeTokens.incomingDarkBg
          : MechaThemeTokens.armorWhite;
      final border = isDark
          ? MechaThemeTokens.slateFrame
          : MechaThemeTokens.slateSoft;
      final txt = isDark
          ? MechaThemeTokens.incomingDarkText
          : MechaThemeTokens.navyText;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
        child: Center(
          child: ClipPath(
            clipper: const MechaChamferClipper(
              chamfer: MechaThemeTokens.cardInnerChamfer,
            ),
            child: CustomPaint(
              painter: MechaChamferBorderPainter(
                chamfer: MechaThemeTokens.cardInnerChamfer,
                borderColor: border,
                fillColor: bg,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: MekaarSpacing.lg,
                  vertical: MekaarSpacing.xs + 2,
                ),
                child: Text(
                  _formatLabel(context),
                  style: MekaarTypography.labelSM.copyWith(color: txt),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.lg,
            vertical: MekaarSpacing.xs + 2,
          ),
          decoration: BoxDecoration(
            color: accentColor?.withValues(alpha: 0.15) ??
                MekaarColors.surface2Of(context).withValues(alpha: 0.7),
            border: accentColor != null
                ? Border.all(color: accentColor!.withValues(alpha: 0.3), width: 1)
                : null,
            borderRadius: BorderRadius.circular(MekaarRadius.pill),
          ),
          child: Text(
            _formatLabel(context),
            style: MekaarTypography.labelSM.copyWith(
              color: textColor ?? MekaarColors.textMutedOf(context),
            ),
          ),
        ),
      ),
    );
  }
}

class _PixelSteppedChipClipper extends CustomClipper<Path> {
  const _PixelSteppedChipClipper();

  @override
  Path getClip(Size size) => PixelThemeTokens.buildSteppedPath(size);

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}
