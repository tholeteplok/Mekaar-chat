import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/mecha_theme_tokens.dart';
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

  const ChatDateSeparator({
    super.key,
    required this.date,
    this.accentColor,
    this.textColor,
    this.isComic = false,
    this.isMecha = false,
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
    if (isComic) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.lg),
        child: Center(
          child: ComicNarrationBox(text: _formatLabel(context)),
        ),
      );
    }

    if (isMecha) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final bg = isDark
          ? MechaThemeTokens.incomingDarkBg
          : MechaThemeTokens.incomingLightBg;
      final border = isDark
          ? MechaThemeTokens.incomingDarkBorder
          : MechaThemeTokens.incomingLightBorder;
      final txt = isDark
          ? MechaThemeTokens.incomingDarkText
          : MechaThemeTokens.incomingLightText;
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
