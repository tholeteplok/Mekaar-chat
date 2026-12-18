import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../constants/mecha_theme_tokens.dart';
import '../constants/pixel_theme_tokens.dart';
import '../constants/typography.dart';
import '../utils/mekaar_text_encoding.dart';

class Avatar extends StatelessWidget {
  final String? initial;
  final String? imageUrl;
  final String? assetPath;
  final double size;
  final bool isGuardian;
  final Color? backgroundColor;
  final bool useCrayonStyle;
  final Object? heroTag;
  final bool showReticle;
  final bool showPixelFrame;

  const Avatar({
    super.key,
    this.initial,
    this.imageUrl,
    this.assetPath,
    this.size = 48,
    this.isGuardian = false,
    this.backgroundColor,
    this.useCrayonStyle = true,
    this.heroTag,
    this.showReticle = false,
    this.showPixelFrame = false,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final innerSize = isGuardian ? size - 4 : size;
    final letter = MekaarTextEncoding.firstGrapheme(initial, fallback: '?');

    Widget avatarChild;

    if (assetPath != null && assetPath!.isNotEmpty) {
      final cacheDim = (innerSize * MediaQuery.devicePixelRatioOf(context))
          .round();
      avatarChild = ClipRRect(
        borderRadius: BorderRadius.circular(size),
        child: Image.asset(
          assetPath!,
          fit: BoxFit.cover,
          width: innerSize,
          height: innerSize,
          cacheWidth: cacheDim > 0 ? cacheDim : null,
          cacheHeight: cacheDim > 0 ? cacheDim : null,
          errorBuilder: (context, error, stackTrace) =>
              _buildInitialWidget(context, letter, innerSize, isDark),
        ),
      );
    } else if (imageUrl != null && imageUrl!.isNotEmpty) {
      final cacheDim = (innerSize * MediaQuery.devicePixelRatioOf(context))
          .round();
      avatarChild = ClipRRect(
        borderRadius: BorderRadius.circular(size),
        child: Image.network(
          imageUrl!,
          fit: BoxFit.cover,
          width: innerSize,
          height: innerSize,
          cacheWidth: cacheDim > 0 ? cacheDim : null,
          cacheHeight: cacheDim > 0 ? cacheDim : null,
          errorBuilder: (context, error, stackTrace) =>
              _buildInitialWidget(context, letter, innerSize, isDark),
        ),
      );
    } else {
      avatarChild = _buildInitialWidget(context, letter, innerSize, isDark);
    }

    final BoxDecoration boxDecoration;
    final hasCustomImage =
        (assetPath != null && assetPath!.isNotEmpty) ||
        (imageUrl != null && imageUrl!.isNotEmpty);
    if (useCrayonStyle && !hasCustomImage) {
      final circleBg = isDark
          ? const Color(0xFF152641)
          : const Color(0xFFFFFDF8);
      final circleBorder = isDark
          ? const Color(0x33CBD5E1)
          : const Color(0x261E293B);

      boxDecoration = BoxDecoration(
        shape: BoxShape.circle,
        color: backgroundColor ?? circleBg,
        border: Border.all(color: circleBorder, width: 1.0),
      );
    } else {
      final avatarColor = backgroundColor ?? _getAvatarColor(initial);
      boxDecoration = BoxDecoration(shape: BoxShape.circle, color: avatarColor);
    }

    final coreWidget = Container(
      width: innerSize,
      height: innerSize,
      decoration: boxDecoration,
      clipBehavior: Clip.antiAlias,
      child: ClipOval(child: avatarChild),
    );

    final Widget result;
    if (isGuardian) {
      result = Container(
        width: size,
        height: size,
        padding: const EdgeInsets.all(2),
        decoration: const BoxDecoration(
          shape: BoxShape.circle,
          color: MekaarColors.guardianTeal,
        ),
        child: coreWidget,
      );
    } else {
      result = coreWidget;
    }

    final Widget framedResult = showReticle
        ? SizedBox(
            width: size + 6,
            height: size + 6,
            child: CustomPaint(
              key: const Key('mecha_avatar_reticle'),
              painter: _MechaReticlePainter(
                avatarSize: size,
                isDark: isDark,
              ),
              child: Center(child: result),
            ),
          )
        : showPixelFrame
        ? SizedBox(
            key: const Key('pixel_avatar_frame'),
            width: size + 4,
            height: size + 4,
            child: ClipPath(
              clipper: const _PixelSteppedAvatarClipper(),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: isDark
                      ? PixelThemeTokens.peach
                      : PixelThemeTokens.plum,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(2),
                  child: ClipPath(
                    clipper: const _PixelSteppedAvatarClipper(inner: true),
                    child: result,
                  ),
                ),
              ),
            ),
          )
        : result;

    final heroChild = Material(
      type: MaterialType.transparency,
      child: framedResult,
    );

    if (heroTag != null) {
      return Hero(
        tag: heroTag!,
        flightShuttleBuilder: (
          flightContext,
          animation,
          flightDirection,
          fromHeroContext,
          toHeroContext,
        ) {
          final Hero toHero = toHeroContext.widget as Hero;
          return Material(
            type: MaterialType.transparency,
            child: toHero.child,
          );
        },
        child: heroChild,
      );
    }

    return heroChild;
  }

  Widget _buildInitialWidget(
    BuildContext context,
    String letter,
    double innerSize,
    bool isDark,
  ) {
    if (!useCrayonStyle) {
      final avatarColor = backgroundColor ?? _getAvatarColor(initial);
      final inkColor = _inkFor(avatarColor);
      return Center(
        child: Text(
          letter,
          style: TextStyle(
            color: inkColor,
            fontSize: innerSize * 0.42,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
    }

    // Pola Inisial Profil MEKAAR: Font Baloo 2, warna tenang agar fokus tetap di username/display name
    final initialColor = isDark
        ? const Color(0xFF94A3B8) // Slate 400
        : const Color(0xFF64748B); // Slate 500

    return Center(
      child: Text(
        letter,
        textAlign: TextAlign.center,
        style: MekaarTypography.profileInitial(
          fontSize: innerSize * 0.52,
          color: initialColor,
        ),
      ),
    );
  }

  /// Tinta inisial dipilih dari luminansi latar agar kontras selalu memadai
  /// (putih di atas warning/success hanya ≈2:1).
  Color _inkFor(Color bg) {
    return bg.computeLuminance() > 0.5 ? AppColors.darkBlue : Colors.white;
  }

  Color _getAvatarColor(String? text) {
    if (text == null || text.isEmpty) return AppColors.blue;
    final colors = [
      AppColors.blue,
      MekaarColors.guardianTeal,
      MekaarColors.info,
      MekaarColors.success,
      MekaarColors.warning,
      MekaarColors.purple,
      MekaarColors.pink,
    ];
    final index = text.codeUnits.fold(0, (prev, element) => prev + element);
    return colors[index.abs() % colors.length];
  }
}

/// Painter cincin reticle Mecha di luar avatar: 4 busur dengan celah 24°,
/// potongan atas oranye `#FF7A1A`, tiga potongan lain ikut warna cincin
/// (terang navy, gelap putih armor).
class _MechaReticlePainter extends CustomPainter {
  final double avatarSize;
  final bool isDark;

  const _MechaReticlePainter({
    required this.avatarSize,
    required this.isDark,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = avatarSize / 2 + 3.0;
    final rect = Rect.fromCircle(center: center, radius: radius);

    const gapRad = 24.0 * math.pi / 180.0;
    const sweepRad = (math.pi / 2) - gapRad; // 66° per busur

    final orangePaint = Paint()
      ..color = MechaThemeTokens.orangeMicro
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.butt;

    final ringPaint = Paint()
      ..color = isDark ? MechaThemeTokens.armorWhite : MechaThemeTokens.navy
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.butt;

    // Empat busur berpusat di atas (-90°), kanan (0°), bawah (90°), kiri (180°).
    const centers = [
      -math.pi / 2, // Atas (orangeMicro)
      0.0, // Kanan (warna cincin)
      math.pi / 2, // Bawah (warna cincin)
      math.pi, // Kiri (warna cincin)
    ];

    for (var i = 0; i < centers.length; i++) {
      final start = centers[i] - sweepRad / 2;
      canvas.drawArc(
        rect,
        start,
        sweepRad,
        false,
        i == 0 ? orangePaint : ringPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MechaReticlePainter oldDelegate) {
    return oldDelegate.avatarSize != avatarSize || oldDelegate.isDark != isDark;
  }
}

class _PixelSteppedAvatarClipper extends CustomClipper<Path> {
  final bool inner;
  const _PixelSteppedAvatarClipper({this.inner = false});

  @override
  Path getClip(Size size) {
    return PixelThemeTokens.buildSteppedPath(size);
  }

  @override
  bool shouldReclip(covariant _PixelSteppedAvatarClipper oldClipper) =>
      oldClipper.inner != inner;
}
