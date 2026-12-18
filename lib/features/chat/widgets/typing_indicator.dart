import 'package:flutter/material.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/comic_theme_tokens.dart';
import '../../../core/constants/mecha_theme_tokens.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/pixel_theme_tokens.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/shadows.dart';
import '../../../core/widgets/comic_theme_widgets.dart';

/// Indikator "sedang mengetik" bergaya tiga titik memantul, tampil
/// sebagai bubble kecil di sisi kiri (seperti pesan masuk).
class TypingIndicator extends StatefulWidget {
  final Color? dotColor;
  final bool isComic;
  final bool isMecha;
  final bool isPixel;
  const TypingIndicator({
    super.key,
    this.dotColor,
    this.isComic = false,
    this.isMecha = false,
    this.isPixel = false,
  });

  @override
  State<TypingIndicator> createState() => _TypingIndicatorState();
}

class _TypingIndicatorState extends State<TypingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: MekaarMotion.loop,
  );
  bool? _animationsDisabled;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final animationsDisabled = MediaQuery.disableAnimationsOf(context);
    if (_animationsDisabled == animationsDisabled) return;
    _animationsDisabled = animationsDisabled;
    if (animationsDisabled) {
      _controller.stop();
      _controller.value = 0;
    } else {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.isPixel) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final border = isDark ? PixelThemeTokens.peach : PixelThemeTokens.plum;
      final bg = isDark ? PixelThemeTokens.plumMid : PixelThemeTokens.cream;
      return Semantics(
        label: 'Sedang mengetik',
        child: ExcludeSemantics(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                vertical: MekaarSpacing.xs,
                horizontal: MekaarSpacing.lg,
              ),
              child: ClipPath(
                clipper: const _PixelTypingClipper(),
                child: DecoratedBox(
                  decoration: BoxDecoration(color: border),
                  child: Padding(
                    padding: const EdgeInsets.all(2),
                    child: ClipPath(
                      clipper: const _PixelTypingClipper(),
                      child: DecoratedBox(
                        decoration: BoxDecoration(color: bg),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: AnimatedBuilder(
                            animation: _controller,
                            builder: (context, _) => CustomPaint(
                              key: const ValueKey('pixel_typing_blocks'),
                              size: const Size(46, 16),
                              painter: _PixelTypingBlocksPainter(
                                progress: _controller.value,
                                borderColor: border,
                              ),
                            ),
                          ),
                        ),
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

    if (widget.isMecha) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      return Semantics(
        label: 'Sedang mengetik',
        child: ExcludeSemantics(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                vertical: MekaarSpacing.xs,
                horizontal: MekaarSpacing.lg,
              ),
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, _) => CustomPaint(
                  key: const ValueKey('mecha_typing_robot'),
                  size: const Size(48, 48),
                  painter: _MechaTypingRobotPainter(
                    progress: _controller.value,
                    isDark: isDark,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    if (widget.isComic) {
      final comicPalette = MekaarComicPalette.of(context);
      return Semantics(
        label: 'Sedang mengetik',
        child: ExcludeSemantics(
          child: Align(
            alignment: Alignment.centerLeft,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                vertical: MekaarSpacing.xs,
                horizontal: MekaarSpacing.lg,
              ),
              child: ComicThoughtCloud(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: List.generate(
                    3,
                    (i) => _dot(i, overrideColor: comicPalette.thoughtDotColor),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Semantics(
      label: 'Sedang mengetik',
      child: ExcludeSemantics(
        child: Align(
          alignment: Alignment.centerLeft,
          child: Container(
            margin: const EdgeInsets.symmetric(
              vertical: MekaarSpacing.xs,
              horizontal: MekaarSpacing.lg,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: MekaarColors.surfaceOf(context),
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(16),
                topRight: Radius.circular(16),
                bottomLeft: Radius.circular(4),
                bottomRight: Radius.circular(16),
              ),
              border: Border.all(
                color: AppColors.blue.withValues(alpha: 0.12),
                width: 0.8,
              ),
              boxShadow: MekaarShadows.bubble,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: List.generate(3, (i) => _dot(i)),
            ),
          ),
        ),
      ),
    );
  }

  Widget _dot(int index, {Color? overrideColor}) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, child) {
        final t = (_controller.value - index * 0.2) % 1.0;
        final bounce = t < 0.5 ? (t * 2) : (2 - t * 2);
        return Container(
          width: 7,
          height: 7,
          margin: const EdgeInsets.symmetric(horizontal: 2),
          transform: Matrix4.translationValues(0, -3 * bounce, 0),
          decoration: BoxDecoration(
            color: (overrideColor ?? widget.dotColor ?? AppColors.blue)
                .withValues(alpha: 0.5 + 0.5 * bounce),
            shape: BoxShape.circle,
          ),
        );
      },
    );
  }
}

/// Robot mengetik Mecha: kepala chamfer 8 dp ukuran 48x40, antena titik di atas,
/// dan dua mata cyan jari-jari 3 dp yang berkedip bergantian.
class _MechaTypingRobotPainter extends CustomPainter {
  final double progress;
  final bool isDark;

  const _MechaTypingRobotPainter({
    required this.progress,
    required this.isDark,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final bg = isDark
        ? MechaThemeTokens.incomingDarkBg
        : MechaThemeTokens.armorWhite;
    final faceBg = isDark
        ? MechaThemeTokens.robotFaceDark
        : MechaThemeTokens.armorWhiteInner;
    const navy = MechaThemeTokens.navy;
    final cyan = isDark ? MechaThemeTokens.cyanHud : MechaThemeTokens.cyanLight;

    // Antena titik di atas kepala (y: 0..8)
    final antennaPaint = Paint()
      ..color = navy
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(24, 3), const Offset(24, 8), antennaPaint);
    canvas.drawCircle(
      const Offset(24, 3),
      2.5,
      Paint()..color = MechaThemeTokens.orangeMicro,
    );

    // Kepala panel chamfer 8 dp ukuran 48x40 (y: 8..48)
    const headTop = 8.0;
    const headSize = Size(48, 40);
    final headPath = MechaThemeTokens.buildChamferPath(
      headSize,
      chamfer: MechaThemeTokens.cardInnerChamfer,
    ).shift(const Offset(0, headTop));

    canvas.drawPath(
      headPath,
      Paint()
        ..color = bg
        ..style = PaintingStyle.fill,
    );
    canvas.drawPath(
      headPath,
      Paint()
        ..color = navy
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );

    // Pelat wajah di dalam kepala
    final facePath = MechaThemeTokens.buildChamferPath(
      const Size(36, 24),
      chamfer: 5.0,
    ).shift(const Offset(6, headTop + 8));
    canvas.drawPath(
      facePath,
      Paint()
        ..color = faceBg
        ..style = PaintingStyle.fill,
    );

    // Mata kiri tertutup pada paruh pertama, mata kanan pada paruh kedua;
    // pada progress == 0 (termasuk disableAnimations), keduanya terbuka.
    final leftClosed = progress >= 0.05 && progress < 0.45;
    final rightClosed = progress > 0.55 && progress < 0.95;

    final eyeFill = Paint()..color = cyan;
    final eyeLine = Paint()
      ..color = cyan
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;

    const leftCenter = Offset(17, headTop + 20);
    const rightCenter = Offset(31, headTop + 20);

    if (leftClosed) {
      canvas.drawLine(
        leftCenter - const Offset(3, 0),
        leftCenter + const Offset(3, 0),
        eyeLine,
      );
    } else {
      canvas.drawCircle(leftCenter, 3.0, eyeFill);
    }

    if (rightClosed) {
      canvas.drawLine(
        rightCenter - const Offset(3, 0),
        rightCenter + const Offset(3, 0),
        eyeLine,
      );
    } else {
      canvas.drawCircle(rightCenter, 3.0, eyeFill);
    }
  }

  @override
  bool shouldRepaint(covariant _MechaTypingRobotPainter oldDelegate) {
    return oldDelegate.progress != progress || oldDelegate.isDark != isDark;
  }
}

class _PixelTypingClipper extends CustomClipper<Path> {
  const _PixelTypingClipper();

  @override
  Path getClip(Size size) {
    return PixelThemeTokens.buildSteppedPath(size, steppedTopLeft: false);
  }

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}

/// Indikator mengetik "blok yang disusun": 3 blok voxel (Sage, Terracotta, Peach)
/// jatuh berurutan dengan langkah diskret. Aman saat reduce-motion (progress == 0).
class _PixelTypingBlocksPainter extends CustomPainter {
  final double progress;
  final Color borderColor;

  const _PixelTypingBlocksPainter({
    required this.progress,
    required this.borderColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    // Garis landasan tipis
    canvas.drawRect(
      Rect.fromLTWH(3, 14, 40, 1.5),
      Paint()..color = borderColor.withValues(alpha: 0.28),
    );

    void drawBlock({
      required double x,
      required double phaseOffset,
      required Color fill,
      required Color hi,
      required Color lo,
    }) {
      // Hitung offset vertikal diskret saat animasi aktif
      double dy = 0.0;
      if (progress > 0) {
        final local = (progress - phaseOffset) % 1.0;
        if (local < 0.25) {
          dy = -3.0 + (local / 0.25) * 3.0;
        } else if (local < 0.35) {
          dy = 1.0;
        }
      }
      final top = 6.0 + dy;
      canvas.drawRect(
        Rect.fromLTWH(x, top, 10, 8),
        Paint()..color = PixelThemeTokens.plum,
      );
      canvas.drawRect(
        Rect.fromLTWH(x + 1, top + 1, 8, 6),
        Paint()..color = fill,
      );
      canvas.drawRect(
        Rect.fromLTWH(x + 1, top + 1, 8, 1.5),
        Paint()..color = hi,
      );
      canvas.drawRect(
        Rect.fromLTWH(x + 1, top + 5.5, 8, 1.5),
        Paint()..color = lo,
      );
    }

    drawBlock(
      x: 5,
      phaseOffset: 0.0,
      fill: PixelThemeTokens.sage,
      hi: PixelThemeTokens.sageHi,
      lo: PixelThemeTokens.sageLo,
    );
    drawBlock(
      x: 18,
      phaseOffset: 0.20,
      fill: PixelThemeTokens.terracotta,
      hi: PixelThemeTokens.terracottaHi,
      lo: PixelThemeTokens.terracottaLo,
    );
    drawBlock(
      x: 31,
      phaseOffset: 0.40,
      fill: PixelThemeTokens.peach,
      hi: PixelThemeTokens.cream,
      lo: PixelThemeTokens.peachDeep,
    );
  }

  @override
  bool shouldRepaint(covariant _PixelTypingBlocksPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.borderColor != borderColor;
}
