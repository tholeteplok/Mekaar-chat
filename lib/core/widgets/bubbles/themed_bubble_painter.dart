import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../constants/mecha_theme_tokens.dart';
import '../../theme/chat_preset_resolver.dart';

/// Painter tersentralisasi untuk merender bentuk (shape), ekor (tail),
/// border 3D bevel, dan efek bayangan 7 tema obrolan MEKAAR secara 1:1.
class ThemedBubblePainter extends CustomPainter {
  final ChatBubbleSpec spec;
  final bool isMe;
  final bool isSelected;
  final Color? selectionColor;
  final bool isDark;

  const ThemedBubblePainter({
    required this.spec,
    required this.isMe,
    this.isSelected = false,
    this.selectionColor,
    this.isDark = true,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    // 1. Dapatkan Path utama gelembung (termasuk ekor terintegrasi)
    final path = _buildUnifiedPath(size);

    // 2. Lukis Shadows
    _paintShadows(canvas, path, size);

    // 3. Lukis Background (Solid atau Gradient)
    _paintBackground(canvas, path, size);

    // 4. Lukis Inset Deboss (Jika aktif untuk Neumorphism)
    if (spec.hasInsetDeboss) {
      _paintInsetDeboss(canvas, path, size);
    }

    // 5. Lukis Border 3D Bevel (Pixel Minecraft) atau Aksen Vertikal (Mecha) atau Border Standar
    _paintBorders(canvas, path, size);

    // 6. Lukis Highlight Seleksi (Jika pesan sedang dipilih)
    if (isSelected) {
      final selectPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..color = selectionColor ?? const Color(0xFF0284C7);
      canvas.drawPath(path, selectPaint);
    }
  }

  /// Membangun Path terpadu antara badan gelembung dan ekornya
  Path buildUnifiedPath(Size size) => _buildUnifiedPath(size);

  /// Membangun Path terpadu antara badan gelembung dan ekornya
  @visibleForTesting
  Path buildUnifiedPathForTest(Size size) => buildUnifiedPath(size);

  /// Membangun Path terpadu antara badan gelembung dan ekornya
  Path _buildUnifiedPath(Size size) {
    if (spec.tailType == BubbleTailType.none) {
      return _buildTaillessPath(size);
    }
    switch (spec.shapeType) {
      case BubbleShapeType.mechaChamfered:
        return _buildMechaPath(size);
      case BubbleShapeType.pixelSteppedVoxel:
        return _buildPixelVoxelPath(size);
      case BubbleShapeType.comicBox:
        return _buildComicPath(size);
      case BubbleShapeType.neuroClay:
        return _buildNeuroPath(size);
      case BubbleShapeType.candyRounded:
        return _buildCandyPath(size);
      case BubbleShapeType.solarLeafBox:
        return _buildSolarPath(size);
      case BubbleShapeType.roundedPill:
        return _buildMekaarCorePath(size);
    }
  }

  /// Path badan gelembung utuh tanpa ekor/paruh pengirim (untuk kartu non-pesan,
  /// seperti riwayat panggilan), tetap mempertahankan siluet & border tema.
  Path _buildTaillessPath(Size size) {
    final w = size.width;
    final h = size.height;
    switch (spec.shapeType) {
      case BubbleShapeType.mechaChamfered:
        return MechaThemeTokens.buildChamferPath(
          size,
          chamfer: MechaThemeTokens.taillessChamfer,
        );
      case BubbleShapeType.pixelSteppedVoxel:
        return Path()
          ..moveTo(8, 0)
          ..lineTo(w - 8, 0)
          ..lineTo(w - 8, 4)
          ..lineTo(w - 4, 4)
          ..lineTo(w - 4, 8)
          ..lineTo(w, 8)
          ..lineTo(w, h - 8)
          ..lineTo(w - 4, h - 8)
          ..lineTo(w - 4, h - 4)
          ..lineTo(w - 8, h - 4)
          ..lineTo(w - 8, h)
          ..lineTo(8, h)
          ..lineTo(8, h - 4)
          ..lineTo(4, h - 4)
          ..lineTo(4, h - 8)
          ..lineTo(0, h - 8)
          ..lineTo(0, 8)
          ..lineTo(4, 8)
          ..lineTo(4, 4)
          ..lineTo(8, 4)
          ..close();
      case BubbleShapeType.comicBox:
        return Path()
          ..addRRect(
            RRect.fromRectAndRadius(
              Offset.zero & size,
              const Radius.circular(12.0),
            ),
          );
      case BubbleShapeType.neuroClay:
      case BubbleShapeType.solarLeafBox:
        return Path()
          ..addRRect(
            RRect.fromRectAndRadius(
              Offset.zero & size,
              const Radius.circular(16.0),
            ),
          );
      case BubbleShapeType.candyRounded:
        return Path()
          ..addRRect(
            RRect.fromRectAndRadius(
              Offset.zero & size,
              const Radius.circular(18.0),
            ),
          );
      case BubbleShapeType.roundedPill:
        return Path()
          ..addRRect(
            RRect.fromRectAndRadius(
              Offset.zero & size,
              const Radius.circular(14.0),
            ),
          );
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 1. MEKAAR CORE: Top-Corner Swoop (Top-Left / Top-Right) — 1 kontur utuh
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildMekaarCorePath(Size size) {
    final w = size.width;
    final h = size.height;
    final tailW = math.min(8.0, w / 3);
    final bodyW = math.max(0.0, w - tailW);
    final r = math.min(14.0, math.min(bodyW / 2, h / 2));
    final tailH = math.min(8.0, math.max(0.0, h - r));
    final path = Path();

    if (!isMe) {
      // Receiver: satu kontur searah jarum jam dimulai dari ujung paruh top-left
      path
        ..moveTo(0, 0)
        ..lineTo(w - r, 0)
        ..arcToPoint(Offset(w, r), radius: Radius.circular(r), clockwise: true)
        ..lineTo(w, h - r)
        ..arcToPoint(
          Offset(w - r, h),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(tailW + r, h)
        ..arcToPoint(
          Offset(tailW, h - r),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(tailW, tailH)
        ..lineTo(0, 0)
        ..close();
    } else {
      // Sender: satu kontur searah jarum jam dengan paruh di top-right
      path
        ..moveTo(r, 0)
        ..lineTo(w, 0)
        ..lineTo(w - tailW, tailH)
        ..lineTo(w - tailW, h - r)
        ..arcToPoint(
          Offset(w - tailW - r, h),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(r, h)
        ..arcToPoint(
          Offset(0, h - r),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(0, r)
        ..arcToPoint(
          Offset(r, 0),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..close();
    }
    return path;
  }

  /// Helper bersama untuk gelembung berparuh bawah (Comic, Neuro, Solar) — 1 kontur utuh
  Path _buildBottomBeakPath(
    Size size, {
    required double tailW,
    required double tailH,
    required double radius,
  }) {
    final w = size.width;
    final h = size.height;
    final effTailW = math.min(tailW, w / 3);
    final bodyW = math.max(0.0, w - effTailW);
    final r = math.min(radius, math.min(bodyW / 2, h / 2));
    final th = math.min(tailH, math.max(0.0, h - r));
    final path = Path();

    if (!isMe) {
      path
        ..moveTo(effTailW + r, 0)
        ..lineTo(w - r, 0)
        ..arcToPoint(Offset(w, r), radius: Radius.circular(r), clockwise: true)
        ..lineTo(w, h - r)
        ..arcToPoint(
          Offset(w - r, h),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(0, h)
        ..lineTo(effTailW, h - th)
        ..lineTo(effTailW, r)
        ..arcToPoint(
          Offset(effTailW + r, 0),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..close();
    } else {
      path
        ..moveTo(r, 0)
        ..lineTo(w - effTailW - r, 0)
        ..arcToPoint(
          Offset(w - effTailW, r),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(w - effTailW, h - th)
        ..lineTo(w, h)
        ..lineTo(r, h)
        ..arcToPoint(
          Offset(0, h - r),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(0, r)
        ..arcToPoint(
          Offset(r, 0),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..close();
    }
    return path;
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 2. COMIC ART: Corner Beak (Bottom-Left / Bottom-Right)
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildComicPath(Size size) =>
      _buildBottomBeakPath(size, tailW: 10.0, tailH: 10.0, radius: 12.0);

  // ──────────────────────────────────────────────────────────────────────────
  // 3. NEURO UI: Corner Notch (Bottom-Left / Bottom-Right)
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildNeuroPath(Size size) =>
      _buildBottomBeakPath(size, tailW: 10.0, tailH: 10.0, radius: 16.0);

  // ──────────────────────────────────────────────────────────────────────────
  // 4. MECHA STYLE: Panel Armor Chamfer Asimetris (Keluar kanan bawah runcing, Masuk kiri atas runcing)
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildMechaPath(Size size) {
    return MechaThemeTokens.buildChamferPath(
      size,
      chamfer: MechaThemeTokens.chamfer,
      sharpBottomRight: isMe,
      sharpTopLeft: !isMe,
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 5. PIXEL CRAFT: Minecraft Stepped Voxel + 5x5px Voxel Ear — 1 kontur utuh
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildPixelVoxelPath(Size size) {
    const tailW = 6.0;
    final path = Path();
    final w = size.width;
    final h = size.height;
    final earH = math.min(5.0, h);

    if (!isMe) {
      path
        ..moveTo(tailW, 0)
        ..lineTo(w - 8, 0)
        ..lineTo(w - 8, 4)
        ..lineTo(w - 4, 4)
        ..lineTo(w - 4, 8)
        ..lineTo(w, 8)
        ..lineTo(w, h)
        ..lineTo(0, h)
        ..lineTo(0, h - earH)
        ..lineTo(tailW, h - earH)
        ..close();
    } else {
      path
        ..moveTo(0, 8)
        ..lineTo(4, 8)
        ..lineTo(4, 4)
        ..lineTo(8, 4)
        ..lineTo(8, 0)
        ..lineTo(w - tailW, 0)
        ..lineTo(w - tailW, h - earH)
        ..lineTo(w, h - earH)
        ..lineTo(w, h)
        ..lineTo(0, h)
        ..close();
    }
    return path;
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 6. CANDY POP: Playful & Top Teardrop (Half-Circle 10x10px) — 1 kontur utuh
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildCandyPath(Size size) {
    final w = size.width;
    final h = size.height;
    final tailW = math.min(8.0, w / 3);
    final bodyW = math.max(0.0, w - tailW);
    final r = math.min(18.0, math.min(bodyW / 2, h / 2));
    final tearH = math.min(10.0, math.max(2.0, h - r));
    final path = Path();

    if (!isMe) {
      path
        ..moveTo(tailW, 0)
        ..lineTo(w - r, 0)
        ..arcToPoint(Offset(w, r), radius: Radius.circular(r), clockwise: true)
        ..lineTo(w, h - r)
        ..arcToPoint(
          Offset(w - r, h),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(tailW + r, h)
        ..arcToPoint(
          Offset(tailW, h - r),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(tailW, tearH)
        ..arcToPoint(
          Offset(tailW, 0),
          radius: Radius.circular(tearH / 2),
          clockwise: true,
        )
        ..close();
    } else {
      path
        ..moveTo(r, 0)
        ..lineTo(w - tailW, 0)
        ..arcToPoint(
          Offset(w - tailW, tearH),
          radius: Radius.circular(tearH / 2),
          clockwise: true,
        )
        ..lineTo(w - tailW, h - r)
        ..arcToPoint(
          Offset(w - tailW - r, h),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(r, h)
        ..arcToPoint(
          Offset(0, h - r),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..lineTo(0, r)
        ..arcToPoint(
          Offset(r, 0),
          radius: Radius.circular(r),
          clockwise: true,
        )
        ..close();
    }
    return path;
  }

  // ──────────────────────────────────────────────────────────────────────────
  // 7. SOLAR PUNK: Calm Leaf Stem (Diagonal Triangle Stem with 1px border)
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildSolarPath(Size size) =>
      _buildBottomBeakPath(size, tailW: 8.0, tailH: 9.0, radius: 16.0);

  // ──────────────────────────────────────────────────────────────────────────
  // LUKIS SHADOWS & GLOW
  // ──────────────────────────────────────────────────────────────────────────
  void _paintShadows(Canvas canvas, Path path, Size size) {
    if (spec.boxShadow == null || spec.boxShadow!.isEmpty) return;

    for (final shadow in spec.boxShadow!) {
      final shadowPaint = Paint()
        ..color = shadow.color
        ..maskFilter = shadow.blurRadius > 0
            ? MaskFilter.blur(BlurStyle.normal, shadow.blurRadius * 0.57735 + 0.5)
            : null;

      canvas.save();
      canvas.translate(shadow.offset.dx, shadow.offset.dy);
      canvas.drawPath(path, shadowPaint);
      canvas.restore();
    }
  }

  // ──────────────────────────────────────────────────────────────────────────
  // LUKIS BACKGROUND (SOLID / GRADIENT)
  // ──────────────────────────────────────────────────────────────────────────
  void _paintBackground(Canvas canvas, Path path, Size size) {
    final bgPaint = Paint()..style = PaintingStyle.fill;

    if (spec.gradient != null) {
      bgPaint.shader = spec.gradient!.createShader(Offset.zero & size);
    } else {
      bgPaint.color = spec.backgroundColor;
    }

    canvas.drawPath(path, bgPaint);
  }

  // ──────────────────────────────────────────────────────────────────────────
  // LUKIS INSET DEBOSS (NEUROMORPHISM INSET)
  // ──────────────────────────────────────────────────────────────────────────
  void _paintInsetDeboss(Canvas canvas, Path path, Size size) {
    final darkColor = spec.debossDarkColor ?? const Color(0x33000000);
    final lightColor = spec.debossLightColor ?? const Color(0x22FFFFFF);

    canvas.save();
    canvas.clipPath(path);

    // Inset Dark Shadow di top-left
    final darkPaint = Paint()
      ..color = darkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.0);

    canvas.save();
    canvas.translate(1.5, 1.5);
    canvas.drawPath(path, darkPaint);
    canvas.restore();

    // Inset Light Highlight di bottom-right
    final lightPaint = Paint()
      ..color = lightColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.0);

    canvas.save();
    canvas.translate(-1.5, -1.5);
    canvas.drawPath(path, lightPaint);
    canvas.restore();

    canvas.restore();
  }

  // ──────────────────────────────────────────────────────────────────────────
  // LUKIS BORDERS (BEVEL 3D, MECHA ACCENT, ATAU SOLID BORDER)
  // ──────────────────────────────────────────────────────────────────────────
  void _paintBorders(Canvas canvas, Path path, Size size) {
    // 1. Pixel Craft: 3D Beveled Voxel Border (Top/Left highlight, Bottom/Right shadow)
    if (spec.voxelBevel != null) {
      final bevel = spec.voxelBevel!;
      final tailW = spec.tailType == BubbleTailType.none ? 0.0 : 6.0;
      final w = size.width;
      final h = size.height;

      final highlightPaint = Paint()
        ..color = bevel.highlightColor
        ..strokeWidth = bevel.width
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.square;

      final shadowPaint = Paint()
        ..color = bevel.shadowColor
        ..strokeWidth = bevel.width
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.square;

      if (spec.tailType == BubbleTailType.none) {
        final highlightPath = Path()
          ..moveTo(0, h - 8)
          ..lineTo(0, 8)
          ..lineTo(4, 8)
          ..lineTo(4, 4)
          ..lineTo(8, 4)
          ..lineTo(8, 0)
          ..lineTo(w - 8, 0);
        canvas.drawPath(highlightPath, highlightPaint);

        final shadowPath = Path()
          ..moveTo(w - 8, 0)
          ..lineTo(w - 8, 4)
          ..lineTo(w - 4, 4)
          ..lineTo(w - 4, 8)
          ..lineTo(w, 8)
          ..lineTo(w, h - 8)
          ..lineTo(w - 4, h - 8)
          ..lineTo(w - 4, h - 4)
          ..lineTo(w - 8, h - 4)
          ..lineTo(w - 8, h)
          ..lineTo(8, h)
          ..lineTo(8, h - 4)
          ..lineTo(4, h - 4)
          ..lineTo(4, h - 8)
          ..lineTo(0, h - 8);
        canvas.drawPath(shadowPath, shadowPaint);
        return;
      }

      if (!isMe) {
        // Top & Left edges = highlight (mengikuti kontur luar tanpa garis pertemuan)
        final highlightPath = Path()
          ..moveTo(0, h)
          ..lineTo(0, h - 5)
          ..lineTo(tailW, h - 5)
          ..lineTo(tailW, 0)
          ..lineTo(w - 8, 0);
        canvas.drawPath(highlightPath, highlightPaint);

        // Bottom & Right edges = shadow
        final shadowPath = Path()
          ..moveTo(w - 8, 0)
          ..lineTo(w - 8, 4)
          ..lineTo(w - 4, 4)
          ..lineTo(w - 4, 8)
          ..lineTo(w, 8)
          ..lineTo(w, h)
          ..lineTo(0, h);
        canvas.drawPath(shadowPath, shadowPaint);
      } else {
        // Sender: Top & Left = highlight
        final highlightPath = Path()
          ..moveTo(0, h)
          ..lineTo(0, 8)
          ..lineTo(4, 8)
          ..lineTo(4, 4)
          ..lineTo(8, 4)
          ..lineTo(8, 0)
          ..lineTo(w - tailW, 0);
        canvas.drawPath(highlightPath, highlightPaint);

        // Bottom & Right = shadow
        final shadowPath = Path()
          ..moveTo(w - tailW, 0)
          ..lineTo(w - tailW, h - 5)
          ..lineTo(w, h - 5)
          ..lineTo(w, h)
          ..lineTo(0, h);
        canvas.drawPath(shadowPath, shadowPaint);
      }
      return;
    }

    // 2. Mecha Style: Panel dalam keluar + garis tepi panel + aksen cyan HUD tepi bawah + aksen oranye chamfer
    if (spec.shapeType == BubbleShapeType.mechaChamfered) {
      final w = size.width;
      final h = size.height;
      final isTailless = spec.tailType == BubbleTailType.none;
      final chamferTarget =
          isTailless ? MechaThemeTokens.taillessChamfer : MechaThemeTokens.chamfer;
      final c = math.max(0.0, math.min(chamferTarget, math.min(w / 4, h / 4)));

      if (isMe) {
        const inset = MechaThemeTokens.bubbleInnerPanelInset;
        if (w > inset * 2 && h > inset * 2) {
          final innerPath = MechaThemeTokens.buildChamferPath(
            Size(w - inset * 2, h - inset * 2),
            chamfer: math.max(0.0, chamferTarget - inset),
            sharpBottomRight: !isTailless,
          ).shift(const Offset(inset, inset));
          canvas.drawPath(
            innerPath,
            Paint()
              ..color = MechaThemeTokens.outgoingInnerFill
              ..style = PaintingStyle.fill,
          );
        }
        canvas.drawPath(
          path,
          Paint()
            ..color = MechaThemeTokens.orangeAccent
            ..strokeWidth = 1.0
            ..style = PaintingStyle.stroke,
        );
      } else if (spec.border != null && spec.border!.isUniform) {
        final side = spec.border!.top;
        final borderPaint = Paint()
          ..color = side.color
          ..strokeWidth = side.width
          ..style = PaintingStyle.stroke;
        canvas.drawPath(path, borderPaint);
      }

      // Garis aksen cyan HUD tepi bawah (segmen tengah 25%-75% lebar, tebal 2 dp)
      if (w > 4 && h > 2) {
        final cyanPaint = Paint()
          ..color = isDark ? MechaThemeTokens.cyanHud : MechaThemeTokens.cyanLight
          ..strokeWidth = 2.0
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.square;
        canvas.drawLine(
          Offset(w * 0.25, h - 1.0),
          Offset(w * 0.75, h - 1.0),
          cyanPaint,
        );
      }

      // Aksen oranye pada potongan chamfer kiri bawah (dan kanan bawah bila tailless)
      if (c > 0) {
        final orangePaint = Paint()
          ..color = MechaThemeTokens.orangeAccent
          ..strokeWidth = 1.5
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.square;
        canvas.drawLine(
          Offset(0, h - c),
          Offset(c, h),
          orangePaint,
        );
        if (isTailless) {
          canvas.drawLine(
            Offset(w - c, h),
            Offset(w, h - c),
            orangePaint,
          );
        }
      }
      return;
    }

    // 3. Mecha Style Lama: Accent Vertical Line (tetap dipertahankan untuk spec non-mechaChamfered)
    if (spec.accentVerticalBorderColor != null) {
      final accentPaint = Paint()
        ..color = spec.accentVerticalBorderColor!
        ..strokeWidth = spec.accentVerticalBorderWidth ?? 3.0
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round;

      if (!isMe) {
        // Border di sisi kiri
        canvas.drawLine(
          const Offset(1.5, 6),
          Offset(1.5, size.height - 6),
          accentPaint,
        );
      } else {
        // Border di sisi kanan
        canvas.drawLine(
          Offset(size.width - 1.5, 6),
          Offset(size.width - 1.5, size.height - 6),
          accentPaint,
        );
      }
      return;
    }

    // 3. Border Standar (Comic Art 2px hitam, Solar Punk 1px mist)
    if (spec.border != null && spec.border!.isUniform) {
      final side = spec.border!.top;
      final borderPaint = Paint()
        ..color = side.color
        ..strokeWidth = side.width
        ..style = PaintingStyle.stroke;

      canvas.drawPath(path, borderPaint);
    }
  }

  @override
  bool shouldRepaint(covariant ThemedBubblePainter oldDelegate) {
    return oldDelegate.spec != spec ||
        oldDelegate.isMe != isMe ||
        oldDelegate.isSelected != isSelected ||
        oldDelegate.selectionColor != selectionColor;
  }
}
