import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Token visual tersentralisasi untuk tema obrolan Mecha (Putih Armor, Navy, Merah Aksen).
class MechaThemeTokens {
  MechaThemeTokens._();

  static const Color armorWhite = Color(0xFFF4F7FA);
  static const Color armorWhiteInner = Color(0xFFE2EAF1);
  static const Color headerLightBg = Color(0xFFEBF0F5);

  static const Color navy = Color(0xFF1D4E6B);
  static const Color navyInner = Color(0xFF173F5C);
  static const Color navyText = Color(0xFF102A43);
  static const Color slateFrame = Color(0xFF334E68);
  static const Color slateSoft = Color(0xFF9FB3C8);
  static const Color slateMuted = Color(0xFF486581);

  static const Color incomingDarkBg = Color(0xFF16283C);
  static const Color incomingDarkInner = Color(0xFF122132);
  static const Color incomingDarkText = Color(0xFFE6F2FA);
  static const Color headerDarkBg = Color(0xFF122030);
  static const Color darkCanvas = Color(0xFF0D1622);

  static const Color redAccent = Color(0xFFE63A2E);
  static const Color orangeMicro = Color(0xFFFF7A1A);
  static const Color cyanHud = Color(0xFF00E5FF);
  static const Color cyanLight = Color(0xFF0891B2);

  static const Color timestampLightOnNavy = Color(0xFFBCCCDC);
  static const Color timestampDarkIncoming = Color(0xFF829AB1);
  static const Color callIconDarkBg = Color(0xFF243B53);
  static const Color robotFaceDark = Color(0xFF0F1E2E);

  static const Color composerGlassLight = Color(0xEBF4F7FA); // armorWhite 92%
  static const Color composerGlassDark = Color(0xDB16283C); // incomingDarkBg 86%

  static const Color headerDividerLight = Color(0x731D4E6B); // navy 45%
  static const Color headerDividerDark = Color(0x59F4F7FA); // armorWhite 35%

  static const double chamfer = 12.0;
  static const double taillessChamfer = 10.0;
  static const double cardInnerChamfer = 8.0;
  static const double chipChamfer = 6.0;
  static const double composerGlassInset = 2.5;
  static const double bubbleInnerPanelInset = composerGlassInset;

  /// Membangun path poligon panel chamfer tertutup tunggal.
  ///
  /// [sharpBottomRight] = true untuk gelembung keluar (sudut kanan bawah runcing).
  /// [sharpTopLeft] = true untuk gelembung masuk (sudut kiri atas runcing).
  /// Jika keduanya false, keempat sudut dipotong chamfer simetris.
  static Path buildChamferPath(
    Size size, {
    double chamfer = MechaThemeTokens.chamfer,
    bool sharpBottomRight = false,
    bool sharpTopLeft = false,
  }) {
    final w = size.width;
    final h = size.height;
    final c = math.max(0.0, math.min(chamfer, math.min(w / 4, h / 4)));
    final path = Path();

    if (sharpTopLeft) {
      path.moveTo(0, 0);
    } else {
      path.moveTo(0, c);
      path.lineTo(c, 0);
    }

    path.lineTo(w - c, 0);
    path.lineTo(w, c);

    if (sharpBottomRight) {
      path.lineTo(w, h);
    } else {
      path.lineTo(w, h - c);
      path.lineTo(w - c, h);
    }

    path.lineTo(c, h);
    path.lineTo(0, h - c);
    path.close();
    return path;
  }

  /// Polyline teknis bersudut untuk garis bawah header Mecha:
  /// acuan lebar 360: (0,1) -> (245,1) -> (253,6) -> (360,6) diskalakan ke [width].
  static Path buildHeaderDividerPath(double width) {
    final sx = width / 360.0;
    return Path()
      ..moveTo(0, 1)
      ..lineTo(245 * sx, 1)
      ..lineTo(253 * sx, 6)
      ..lineTo(width, 6);
  }
}

/// Clipper poligon panel chamfer untuk widget Mecha (chip, kartu, reaksi, komposer).
class MechaChamferClipper extends CustomClipper<Path> {
  final double chamfer;
  final bool sharpBottomRight;
  final bool sharpTopLeft;

  const MechaChamferClipper({
    this.chamfer = MechaThemeTokens.chamfer,
    this.sharpBottomRight = false,
    this.sharpTopLeft = false,
  });

  @override
  Path getClip(Size size) => MechaThemeTokens.buildChamferPath(
    size,
    chamfer: chamfer,
    sharpBottomRight: sharpBottomRight,
    sharpTopLeft: sharpTopLeft,
  );

  @override
  bool shouldReclip(covariant MechaChamferClipper oldClipper) {
    return oldClipper.chamfer != chamfer ||
        oldClipper.sharpBottomRight != sharpBottomRight ||
        oldClipper.sharpTopLeft != sharpTopLeft;
  }
}

/// Painter garis tepi panel chamfer simetris untuk chip, lencana, dan kartu Mecha.
class MechaChamferBorderPainter extends CustomPainter {
  final double chamfer;
  final Color borderColor;
  final double strokeWidth;
  final Color? fillColor;
  final Color? bottomAccentColor;
  final Color? topAccentColor;
  final Color? sideAccentColor;

  const MechaChamferBorderPainter({
    this.chamfer = MechaThemeTokens.cardInnerChamfer,
    required this.borderColor,
    this.strokeWidth = 1.0,
    this.fillColor,
    this.bottomAccentColor,
    this.topAccentColor,
    this.sideAccentColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final path = MechaThemeTokens.buildChamferPath(size, chamfer: chamfer);
    if (fillColor != null) {
      canvas.drawPath(
        path,
        Paint()
          ..color = fillColor!
          ..style = PaintingStyle.fill,
      );
    }
    if (strokeWidth > 0 && borderColor.a > 0) {
      canvas.drawPath(
        path,
        Paint()
          ..color = borderColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth,
      );
    }
    if (topAccentColor != null && size.width > 16) {
      final segW = math.min(48.0, size.width * 0.25);
      final cx = size.width / 2;
      canvas.drawLine(
        Offset(cx - segW / 2, 1.0),
        Offset(cx + segW / 2, 1.0),
        Paint()
          ..color = topAccentColor!
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.butt,
      );
    }
    if (bottomAccentColor != null && size.width > 16) {
      final segW = math.min(56.0, size.width * 0.30);
      final cx = size.width / 2;
      canvas.drawLine(
        Offset(cx - segW / 2, size.height - 1.0),
        Offset(cx + segW / 2, size.height - 1.0),
        Paint()
          ..color = bottomAccentColor!
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.butt,
      );
    }
    if (sideAccentColor != null && size.height > 20) {
      final segH = math.min(20.0, size.height * 0.35);
      final cy = size.height / 2;
      final p = Paint()
        ..color = sideAccentColor!
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.butt;
      canvas.drawLine(Offset(1.0, cy - segH / 2), Offset(1.0, cy + segH / 2), p);
      canvas.drawLine(
        Offset(size.width - 1.0, cy - segH / 2),
        Offset(size.width - 1.0, cy + segH / 2),
        p,
      );
    }
  }

  @override
  bool shouldRepaint(covariant MechaChamferBorderPainter oldDelegate) {
    return oldDelegate.chamfer != chamfer ||
        oldDelegate.borderColor != borderColor ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.fillColor != fillColor ||
        oldDelegate.bottomAccentColor != bottomAccentColor ||
        oldDelegate.topAccentColor != topAccentColor ||
        oldDelegate.sideAccentColor != sideAccentColor;
  }
}

/// Bingkai armor solid chamfer 12 dp + segmen aksen merah atas/bawah + inset tepat 2,5 dp
/// untuk komposer dan bilah sesi suara Mecha.
class MechaComposerFrame extends StatelessWidget {
  final Widget child;
  final BoxConstraints? constraints;
  final double? height;

  const MechaComposerFrame({
    super.key,
    required this.child,
    this.constraints,
    this.height,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final frameColor = isDark
        ? MechaThemeTokens.armorWhite
        : MechaThemeTokens.navy;

    return ClipPath(
      clipper: const MechaChamferClipper(chamfer: MechaThemeTokens.chamfer),
      child: CustomPaint(
        painter: _MechaComposerFramePainter(
          fillColor: frameColor,
          accentColor: MechaThemeTokens.redAccent,
        ),
        child: Container(
          constraints: constraints,
          height: height,
          padding: const EdgeInsets.all(MechaThemeTokens.composerGlassInset),
          child: ClipPath(
            clipper: const MechaChamferClipper(
              chamfer: MechaThemeTokens.taillessChamfer,
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

class _MechaComposerFramePainter extends CustomPainter {
  final Color fillColor;
  final Color accentColor;

  const _MechaComposerFramePainter({
    required this.fillColor,
    required this.accentColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final path = MechaThemeTokens.buildChamferPath(
      size,
      chamfer: MechaThemeTokens.chamfer,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = fillColor
        ..style = PaintingStyle.fill,
    );
    final cx = size.width / 2;
    final topW = math.min(64.0, size.width * 0.25);
    final botW = math.min(56.0, size.width * 0.22);
    final accentPaint = Paint()
      ..color = accentColor
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.butt;
    if (size.width > 24) {
      canvas.drawLine(
        Offset(cx - topW / 2, 1.0),
        Offset(cx + topW / 2, 1.0),
        accentPaint,
      );
      canvas.drawLine(
        Offset(cx - botW / 2, size.height - 1.0),
        Offset(cx + botW / 2, size.height - 1.0),
        accentPaint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _MechaComposerFramePainter oldDelegate) {
    return oldDelegate.fillColor != fillColor ||
        oldDelegate.accentColor != accentColor;
  }
}
