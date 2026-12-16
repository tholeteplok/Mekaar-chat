import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Token visual tersentralisasi untuk tema obrolan Mecha (panel armor chamfer).
class MechaThemeTokens {
  MechaThemeTokens._();

  static const Color orangeAccent = Color(0xFFFF7A1A);
  static const Color orangeFill = Color(0xFFC24E00);
  static const Color cyanHud = Color(0xFF00E5FF);
  static const Color cyanLight = Color(0xFF0891B2);

  static const Color incomingDarkBg = Color(0xFF16283C);
  static const Color incomingDarkText = Color(0xFFE6F2FA);
  static const Color incomingDarkBorder = Color(0x5900E5FF);

  static const Color incomingLightBg = Color(0xFFF8FAFC);
  static const Color incomingLightText = Color(0xFF0F172A);
  static const Color incomingLightBorder = Color(0x2E0F172A);

  static const Color outgoingBorder = Color(0x8CFF7A1A);

  static const Color roomGlassDarkBg = Color(0xEE0B1622);
  static const Color roomGlassLightBg = Color(0xEEF1F5F9);

  static const double chamfer = 12.0;
  static const double taillessChamfer = 10.0;
  static const double cardInnerChamfer = 8.0;
  static const double chipChamfer = 6.0;
  static const double composerGlassInset = 2.5;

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

  const MechaChamferBorderPainter({
    this.chamfer = MechaThemeTokens.cardInnerChamfer,
    required this.borderColor,
    this.strokeWidth = 1.0,
    this.fillColor,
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
  }

  @override
  bool shouldRepaint(covariant MechaChamferBorderPainter oldDelegate) {
    return oldDelegate.chamfer != chamfer ||
        oldDelegate.borderColor != borderColor ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.fillColor != fillColor;
  }
}
