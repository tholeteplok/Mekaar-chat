import 'package:flutter/material.dart';
import '../../../core/constants/candy_theme_tokens.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/comic_theme_tokens.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/eco_theme_tokens.dart';
import '../../../core/constants/mecha_theme_tokens.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/neuro_theme_tokens.dart';
import '../../../core/constants/pixel_theme_tokens.dart';
import '../../../core/constants/typography.dart';
import '../../../core/widgets/comic_theme_widgets.dart';

/// Widget pembatas visual "N pesan belum dibaca" yang disisipkan di atas pesan
/// belum dibaca tertua saat pengguna membuka percakapan.
///
/// Tema default mempertahankan gaya kapsul asli; tema lain menyesuaikan bentuk
/// label dengan bahasa visual/bubble masing-masing preset.
class ChatUnreadDivider extends StatelessWidget {
  final int count;
  final Color? accentColor;
  final bool isComic;
  final bool isMecha;
  final bool isPixel;
  final bool isNeuro;
  final bool isCandy;
  final bool isEco;

  const ChatUnreadDivider({
    super.key,
    required this.count,
    this.accentColor,
    this.isComic = false,
    this.isMecha = false,
    this.isPixel = false,
    this.isNeuro = false,
    this.isCandy = false,
    this.isEco = false,
  });

  String get _label =>
      count <= 1 ? '1 pesan belum dibaca' : '$count pesan belum dibaca';

  @override
  Widget build(BuildContext context) {
    final effectiveAccent = accentColor ?? MekaarColors.accentOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final (Widget chip, Color lineColor, double lineHeight) = _buildThemedChip(
      context,
      effectiveAccent: effectiveAccent,
      isDark: isDark,
    );

    final dividerContent = Semantics(
      label: _label,
      header: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: MekaarSpacing.md),
        child: Row(
          children: [
            Expanded(child: Container(height: lineHeight, color: lineColor)),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: MekaarSpacing.sm),
              child: chip,
            ),
            Expanded(child: Container(height: lineHeight, color: lineColor)),
          ],
        ),
      ),
    );

    if (context.reduceMotion) {
      return dividerContent;
    }

    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0.0, end: 1.0),
      duration: context.motion(MekaarMotion.normal),
      curve: Curves.easeOut,
      builder: (context, value, child) {
        return Opacity(opacity: value, child: child);
      },
      child: dividerContent,
    );
  }

  (Widget, Color, double) _buildThemedChip(
    BuildContext context, {
    required Color effectiveAccent,
    required bool isDark,
  }) {
    if (isComic) {
      final palette = MekaarComicPalette.of(context);
      return (
        ComicNarrationBox(
          key: const Key('comic_unread_chip'),
          text: _label,
        ),
        palette.narrationBorder,
        2.0,
      );
    }

    if (isPixel) {
      final border = isDark ? PixelThemeTokens.peach : PixelThemeTokens.plum;
      final bg = isDark ? PixelThemeTokens.plumMid : PixelThemeTokens.peach;
      final hi = isDark ? PixelThemeTokens.plumHi : PixelThemeTokens.cream;
      final lo = isDark ? PixelThemeTokens.plumDark : PixelThemeTokens.peachDeep;
      final txt = isDark ? PixelThemeTokens.cream : PixelThemeTokens.plum;
      return (
        ClipPath(
          key: const Key('pixel_unread_chip'),
          clipper: const _PixelUnreadChipClipper(),
          child: DecoratedBox(
            decoration: BoxDecoration(color: border),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: ClipPath(
                clipper: const _PixelUnreadChipClipper(),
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
                            horizontal: MekaarSpacing.md,
                            vertical: MekaarSpacing.xs,
                          ),
                          child: Text(
                            _label,
                            style: MekaarTypography.labelSM.copyWith(
                              color: txt,
                              fontWeight: FontWeight.w600,
                            ),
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
        border,
        2.0,
      );
    }

    if (isMecha) {
      final bg = isDark
          ? MechaThemeTokens.incomingDarkBg
          : MechaThemeTokens.armorWhite;
      final border = isDark
          ? MechaThemeTokens.slateFrame
          : MechaThemeTokens.slateSoft;
      final txt = isDark
          ? MechaThemeTokens.incomingDarkText
          : MechaThemeTokens.navyText;
      return (
        ClipPath(
          key: const Key('mecha_unread_chip'),
          clipper: const MechaChamferClipper(
            chamfer: MechaThemeTokens.cardInnerChamfer,
          ),
          child: CustomPaint(
            painter: MechaChamferBorderPainter(
              chamfer: MechaThemeTokens.cardInnerChamfer,
              borderColor: border,
              fillColor: bg,
              bottomAccentColor: MechaThemeTokens.redAccent,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: MekaarSpacing.md,
                vertical: MekaarSpacing.xs + 1,
              ),
              child: Text(
                _label,
                style: MekaarTypography.labelSM.copyWith(
                  color: txt,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
        border,
        1.0,
      );
    }

    if (isNeuro) {
      final textColor = NeuroThemeTokens.textPrimary(isDark: isDark);
      final rim = NeuroThemeTokens.borderRimFlat(isDark: isDark);
      return (
        Container(
          key: const Key('neuro_unread_chip'),
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.md,
            vertical: MekaarSpacing.xs + 1,
          ),
          decoration: BoxDecoration(
            gradient: NeuroThemeTokens.clayGradient(isDark: isDark),
            borderRadius: BorderRadius.circular(NeuroThemeTokens.bubbleRadius),
            border: Border.all(color: rim, width: 1.5),
            boxShadow: NeuroThemeTokens.smallRaisedShadows(isDark: isDark),
          ),
          child: Text(
            _label,
            style: MekaarTypography.labelSM.copyWith(
              color: textColor,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        NeuroThemeTokens.blueSupport.withValues(alpha: isDark ? 0.35 : 0.45),
        1.0,
      );
    }

    if (isCandy) {
      final border = CandyThemeTokens.stickerBorder(isDark: isDark);
      return (
        Container(
          key: const Key('candy_unread_chip'),
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.md,
            vertical: MekaarSpacing.xs + 1,
          ),
          decoration: BoxDecoration(
            color: CandyThemeTokens.chipBg(isDark: isDark),
            borderRadius: BorderRadius.circular(CandyThemeTokens.bubbleRadius),
            border: Border.all(
              color: border,
              width: CandyThemeTokens.stickerBorderWidth,
            ),
          ),
          child: Text(
            _label,
            style: MekaarTypography.labelSM.copyWith(
              color: CandyThemeTokens.textPrimary(isDark: isDark),
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        border,
        1.5,
      );
    }

    if (isEco) {
      final ecoBorderColor = EcoThemeTokens.headerBorder(isDark: isDark);
      return (
        Container(
          key: const Key('eco_unread_chip'),
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.md,
            vertical: MekaarSpacing.xs + 1,
          ),
          decoration: BoxDecoration(
            color: EcoThemeTokens.chipBg(isDark: isDark),
            borderRadius: EcoThemeTokens.leafBorderRadius(isMe: false),
            border: Border.all(
              color: ecoBorderColor,
              width: EcoThemeTokens.borderWidth,
            ),
          ),
          child: Text(
            _label,
            style: MekaarTypography.labelSM.copyWith(
              color: EcoThemeTokens.chipText(isDark: isDark),
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        ecoBorderColor,
        1.0,
      );
    }

    // Default (mekaar): tetap seperti semula
    final lineColor = effectiveAccent.withValues(alpha: isDark ? 0.35 : 0.25);
    final pillBg = isDark
        ? MekaarColors.surface2Of(context).withValues(alpha: 0.9)
        : MekaarColors.surfaceOf(context);
    return (
      Container(
        padding: const EdgeInsets.symmetric(
          horizontal: MekaarSpacing.md,
          vertical: MekaarSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: pillBg,
          borderRadius: BorderRadius.circular(MekaarRadius.pill),
          border: Border.all(
            color: effectiveAccent.withValues(alpha: 0.4),
            width: 1,
          ),
          boxShadow: [
            BoxShadow(
              color: effectiveAccent.withValues(alpha: 0.08),
              blurRadius: 4,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        child: Text(
          _label,
          style: MekaarTypography.labelSM.copyWith(
            color: effectiveAccent,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      lineColor,
      1.0,
    );
  }
}

class _PixelUnreadChipClipper extends CustomClipper<Path> {
  const _PixelUnreadChipClipper();

  @override
  Path getClip(Size size) => PixelThemeTokens.buildSteppedPath(size);

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}
