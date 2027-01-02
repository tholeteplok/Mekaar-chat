import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../constants/comic_theme_tokens.dart';
import '../constants/dimensions.dart';
import '../constants/motion.dart';
import '../constants/typography.dart';
import 'animations.dart';
import 'avatar.dart';
import 'mekaar_expanded_hit_target.dart';

/// Factory dekorasi panel komik dengan garis tepi tegas dan hard offset shadow (blur 0).
class ComicPanelDecoration {
  ComicPanelDecoration._();

  static BoxDecoration panel({
    required Color backgroundColor,
    required Color borderColor,
    required Color shadowColor,
    double borderWidth = MekaarComicMetrics.borderWidth,
    BorderRadius? borderRadius,
    Offset shadowOffset = MekaarComicMetrics.shadowOffset,
  }) {
    return BoxDecoration(
      color: backgroundColor,
      borderRadius:
          borderRadius ?? BorderRadius.circular(MekaarComicMetrics.panelRadius),
      border: Border.all(color: borderColor, width: borderWidth),
      boxShadow: [
        BoxShadow(
          color: shadowColor,
          offset: shadowOffset,
          blurRadius: 0,
        ),
      ],
    );
  }
}

/// Bingkai potret kotak berbingkai tinta untuk avatar grup maupun masthead komik.
class ComicPortraitFrame extends StatelessWidget {
  final String? initial;
  final String? imageUrl;
  final double size;
  final bool isGuardian;
  final Color? backgroundColor;
  final Object? heroTag;
  final Widget? child;
  final VoidCallback? onTap;

  const ComicPortraitFrame({
    super.key,
    this.initial,
    this.imageUrl,
    this.size = MekaarComicMetrics.portraitSize,
    this.isGuardian = false,
    this.backgroundColor,
    this.heroTag,
    this.child,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = MekaarComicPalette.of(context);
    final innerSize = (size - (MekaarComicMetrics.borderWidth * 2)).clamp(
      12.0,
      double.infinity,
    );
    final innerRadius = math.max(
      2.0,
      MekaarComicMetrics.panelRadius - MekaarComicMetrics.borderWidth,
    );

    final content =
        child ??
        Avatar(
          initial: initial,
          imageUrl: imageUrl,
          size: innerSize,
          isGuardian: isGuardian,
          backgroundColor: backgroundColor ?? palette.narrationBg,
          heroTag: heroTag,
        );

    final frame = Container(
      width: size,
      height: size,
      decoration: ComicPanelDecoration.panel(
        backgroundColor: backgroundColor ?? palette.narrationBg,
        borderColor: palette.mastheadBorder,
        shadowColor: palette.hardShadow,
        shadowOffset: MekaarComicMetrics.smallShadowOffset,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(innerRadius),
        child: Center(child: content),
      ),
    );

    if (onTap == null) return frame;
    return Semantics(
      button: true,
      excludeSemantics: true,
      label: initial != null ? 'Buka profil $initial' : 'Buka profil',
      onTap: onTap,
      child: MekaarFocusable(
        borderRadius: BorderRadius.circular(10),
        onActivate: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            child: Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: frame,
            ),
          ),
        ),
      ),
    );
  }
}

/// Kotak narasi komik kuning untuk pemisah tanggal serta pesan sistem/E2EE.
class ComicNarrationBox extends StatelessWidget {
  final String text;
  final Widget? leading;
  final bool isSystemVariant;
  final EdgeInsetsGeometry? padding;

  const ComicNarrationBox({
    super.key,
    required this.text,
    this.leading,
    this.isSystemVariant = false,
    this.padding,
  });

  @override
  Widget build(BuildContext context) {
    final palette = MekaarComicPalette.of(context);
    final bgColor = isSystemVariant ? palette.systemBg : palette.narrationBg;
    final textColor = isSystemVariant
        ? palette.systemText
        : palette.narrationText;

    return Container(
      padding:
          padding ??
          const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.md,
            vertical: MekaarSpacing.xs + 2,
          ),
      decoration: ComicPanelDecoration.panel(
        backgroundColor: bgColor,
        borderColor: palette.narrationBorder,
        shadowColor: palette.hardShadow,
        borderWidth: MekaarComicMetrics.mediaBorderWidth,
        borderRadius: BorderRadius.circular(MekaarComicMetrics.narrationRadius),
        shadowOffset: MekaarComicMetrics.smallShadowOffset,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (leading != null) ...[
            leading!,
            const SizedBox(width: MekaarSpacing.xs + 2),
          ],
          Flexible(
            child: Text(
              text.toUpperCase(),
              textAlign: TextAlign.center,
              style: MekaarTypography.comicDisplay(
                fontSize: isSystemVariant ? 11.5 : 12.0,
                color: textColor,
                letterSpacing: 1.0,
                height: 1.25,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Panel kutipan balas bergaya "KILAS BALIK" untuk Tema Comic v2.
class ComicFlashbackQuote extends StatelessWidget {
  final String senderName;
  final String previewText;
  final VoidCallback? onTap;
  final String chipLabel;

  const ComicFlashbackQuote({
    super.key,
    required this.senderName,
    required this.previewText,
    this.onTap,
    this.chipLabel = 'KILAS BALIK',
  });

  @override
  Widget build(BuildContext context) {
    final palette = MekaarComicPalette.of(context);

    final body = Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: double.infinity,
          margin: const EdgeInsets.only(top: MekaarSpacing.sm),
          padding: const EdgeInsets.fromLTRB(
            MekaarSpacing.sm + 2,
            MekaarSpacing.md,
            MekaarSpacing.sm + 2,
            MekaarSpacing.sm,
          ),
          decoration: BoxDecoration(
            color: palette.flashbackBg,
            borderRadius: BorderRadius.circular(MekaarComicMetrics.narrationRadius),
            border: Border.all(
              color: palette.flashbackBorder,
              width: MekaarComicMetrics.smallBorderWidth,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                senderName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MekaarTypography.comicDisplay(
                  fontSize: 11.5,
                  color: palette.flashbackName,
                  letterSpacing: 0.6,
                  height: 1.2,
                ),
              ),
              const SizedBox(height: MekaarSpacing.xxs),
              Text(
                previewText,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: MekaarTypography.bodySM.copyWith(
                  color: palette.flashbackText,
                  fontSize: 12.5,
                  height: 1.3,
                ),
              ),
            ],
          ),
        ),
        Positioned(
          top: 0,
          left: MekaarSpacing.sm,
          child: ExcludeSemantics(
            child: Transform.rotate(
              angle: MekaarComicMetrics.nameplateTiltRad,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: MekaarSpacing.xs + 2,
                  vertical: MekaarSpacing.xxs,
                ),
                decoration: BoxDecoration(
                  color: palette.narrationBg,
                  borderRadius: BorderRadius.circular(MekaarRadius.xxs),
                  border: Border.all(
                    color: palette.narrationBorder,
                    width: 1.2,
                  ),
                ),
                child: Text(
                  chipLabel,
                  style: MekaarTypography.comicDisplay(
                    fontSize: 9.5,
                    color: palette.narrationText,
                    letterSpacing: 0.8,
                    height: 1.1,
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );

    if (onTap == null) return body;
    return Semantics(
      button: true,
      excludeSemantics: true,
      label: 'Lihat pesan yang dibalas dari $senderName',
      onTap: onTap,
      child: MekaarFocusable(
        borderRadius: BorderRadius.circular(MekaarComicMetrics.narrationRadius),
        onActivate: onTap,
        child: GestureDetector(onTap: onTap, child: body),
      ),
    );
  }
}

/// Lencana starburst poligon 12-titik untuk reaksi emoji Tema Comic v2.
class ComicStarburstBadge extends StatefulWidget {
  final String emoji;
  final int count;
  final bool showCount;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const ComicStarburstBadge({
    super.key,
    required this.emoji,
    required this.count,
    this.showCount = true,
    this.onTap,
    this.onLongPress,
  });

  @override
  State<ComicStarburstBadge> createState() => _ComicStarburstBadgeState();
}

class _ComicStarburstBadgeState extends State<ComicStarburstBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: MekaarMotion.pop,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.reduceMotion) {
      _ctrl.value = 1.0;
    } else if (!_ctrl.isAnimating && _ctrl.value == 0.0) {
      _ctrl.forward();
    }
  }

  @override
  void didUpdateWidget(covariant ComicStarburstBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.count != widget.count) {
      if (context.reduceMotion) {
        _ctrl.value = 1.0;
      } else {
        _ctrl.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = MekaarComicPalette.of(context);
    final curved = CurvedAnimation(parent: _ctrl, curve: MekaarMotion.bounce);

    final badge = CustomPaint(
      painter: _ComicStarburstPainter(
        fillColor: palette.starburstFill,
        borderColor: palette.starburstBorder,
        strokeWidth: MekaarComicMetrics.starburstStrokeWidth,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: MekaarSpacing.md,
          vertical: MekaarSpacing.xs + 2,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.emoji, style: const TextStyle(fontSize: 12)),
            if (widget.showCount) ...[
              const SizedBox(width: MekaarSpacing.xxs + 1),
              Text(
                '${widget.count}',
                style: MekaarTypography.comicDisplay(
                  fontSize: 11.5,
                  color: palette.starburstText,
                  letterSpacing: 0.4,
                  height: 1.0,
                ),
              ),
            ],
          ],
        ),
      ),
    );

    final scaledBadge = context.reduceMotion
        ? badge
        : ScaleTransition(
            scale: Tween<double>(begin: 0.4, end: 1.0).animate(curved),
            child: badge,
          );

    return Semantics(
      button: true,
      excludeSemantics: true,
      label: 'Reaksi ${widget.emoji}, ${widget.count}',
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: MekaarFocusable(
        enabled: widget.onTap != null || widget.onLongPress != null,
        borderRadius: BorderRadius.circular(14),
        onActivate: widget.onTap ?? widget.onLongPress,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: 48,
              minHeight: 48,
            ),
            child: Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: scaledBadge,
            ),
          ),
        ),
      ),
    );
  }
}

class _ComicStarburstPainter extends CustomPainter {
  final Color fillColor;
  final Color borderColor;
  final double strokeWidth;

  const _ComicStarburstPainter({
    required this.fillColor,
    required this.borderColor,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    const points = 12;
    final totalVertices = points * 2;
    final cx = size.width / 2;
    final cy = size.height / 2;
    final outerRx = size.width / 2;
    final outerRy = size.height / 2;
    final innerRx = outerRx * 0.78;
    final innerRy = outerRy * 0.74;

    final path = Path();
    for (var i = 0; i < totalVertices; i++) {
      final angle = (i * math.pi) / points - (math.pi / 2);
      final isOuter = i.isEven;
      final rx = isOuter ? outerRx : innerRx;
      final ry = isOuter ? outerRy : innerRy;
      final x = cx + math.cos(angle) * rx;
      final y = cy + math.sin(angle) * ry;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    path.close();

    final fillPaint = Paint()
      ..color = fillColor
      ..style = PaintingStyle.fill;
    final strokePaint = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeJoin = StrokeJoin.miter;

    canvas.drawPath(path, fillPaint);
    canvas.drawPath(path, strokePaint);
  }

  @override
  bool shouldRepaint(covariant _ComicStarburstPainter oldDelegate) {
    return oldDelegate.fillColor != fillColor ||
        oldDelegate.borderColor != borderColor ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}

/// Kontainer awan pikiran bergaya komik lengkap dengan 2 titik jejak di kiri bawah.
class ComicThoughtCloud extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry? padding;

  const ComicThoughtCloud({
    super.key,
    required this.child,
    this.padding,
  });

  @override
  Widget build(BuildContext context) {
    final palette = MekaarComicPalette.of(context);

    return Padding(
      padding: const EdgeInsets.only(
        left: MekaarSpacing.md,
        bottom: MekaarSpacing.sm,
      ),
      child: CustomPaint(
        painter: _ComicThoughtCloudPainter(
          fillColor: palette.thoughtCloudBg,
          borderColor: palette.thoughtCloudBorder,
          strokeWidth: MekaarComicMetrics.mediaBorderWidth,
        ),
        child: Padding(
          padding:
              padding ??
              const EdgeInsets.symmetric(
                horizontal: MekaarSpacing.lg,
                vertical: MekaarSpacing.md,
              ),
          child: child,
        ),
      ),
    );
  }
}

class _ComicThoughtCloudPainter extends CustomPainter {
  final Color fillColor;
  final Color borderColor;
  final double strokeWidth;

  const _ComicThoughtCloudPainter({
    required this.fillColor,
    required this.borderColor,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final w = size.width;
    final h = size.height;
    final path = Path()
      ..moveTo(w * 0.22, h * 0.85)
      ..quadraticBezierTo(0, h * 0.82, w * 0.04, h * 0.50)
      ..quadraticBezierTo(w * 0.02, h * 0.14, w * 0.28, h * 0.14)
      ..quadraticBezierTo(w * 0.50, -h * 0.04, w * 0.72, h * 0.14)
      ..quadraticBezierTo(w * 0.98, h * 0.14, w * 0.96, h * 0.50)
      ..quadraticBezierTo(w, h * 0.84, w * 0.76, h * 0.85)
      ..quadraticBezierTo(w * 0.50, h * 0.96, w * 0.22, h * 0.85)
      ..close();

    final fillPaint = Paint()
      ..color = fillColor
      ..style = PaintingStyle.fill;
    final strokePaint = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;

    canvas.drawPath(path, fillPaint);
    canvas.drawPath(path, strokePaint);

    final bigTrailCenter = Offset(2, h + 1);
    const bigTrailRadius = 4.0;
    canvas.drawCircle(bigTrailCenter, bigTrailRadius, fillPaint);
    canvas.drawCircle(bigTrailCenter, bigTrailRadius, strokePaint);

    final smallTrailCenter = Offset(-6, h + 7);
    const smallTrailRadius = 2.5;
    canvas.drawCircle(smallTrailCenter, smallTrailRadius, fillPaint);
    canvas.drawCircle(smallTrailCenter, smallTrailRadius, strokePaint);
  }

  @override
  bool shouldRepaint(covariant _ComicThoughtCloudPainter oldDelegate) {
    return oldDelegate.fillColor != fillColor ||
        oldDelegate.borderColor != borderColor ||
        oldDelegate.strokeWidth != strokeWidth;
  }
}

/// Papan nama pengirim grup komik miring -1.5° dengan warna deterministik.
class ComicNameplate extends StatelessWidget {
  final String senderName;
  final String senderKey;
  final VoidCallback? onTap;

  const ComicNameplate({
    super.key,
    required this.senderName,
    required this.senderKey,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = MekaarColors.isDarkContext(context);
    final palette = MekaarComicPalette.fromBrightness(isDark: isDark);
    final colors = MekaarComicPalette.nameplateColorsFor(
      senderKey,
      isDark: isDark,
    );

    final nameplate = Transform.rotate(
      angle: MekaarComicMetrics.nameplateTiltRad,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 200),
        padding: const EdgeInsets.symmetric(
          horizontal: MekaarSpacing.sm,
          vertical: MekaarSpacing.xxs + 1,
        ),
        decoration: ComicPanelDecoration.panel(
          backgroundColor: colors.bg,
          borderColor: palette.narrationBorder,
          shadowColor: palette.hardShadow,
          borderWidth: MekaarComicMetrics.smallBorderWidth,
          borderRadius: BorderRadius.circular(MekaarComicMetrics.narrationRadius),
          shadowOffset: MekaarComicMetrics.smallShadowOffset,
        ),
        child: Text(
          senderName.toUpperCase(),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: MekaarTypography.comicDisplay(
            fontSize: 10.5,
            color: colors.text,
            letterSpacing: 0.7,
            height: 1.1,
          ),
        ),
      ),
    );

    if (onTap == null) return nameplate;
    return MekaarExpandedHitTarget(
      enabled: true,
      child: Semantics(
        button: true,
        excludeSemantics: true,
        label: 'Lihat profil $senderName',
        onTap: onTap,
        child: MekaarFocusable(
          borderRadius: BorderRadius.circular(8),
          onActivate: onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: nameplate,
          ),
        ),
      ),
    );
  }
}
