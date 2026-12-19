import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../constants/candy_theme_tokens.dart';
import '../../constants/eco_theme_tokens.dart';
import '../../constants/mecha_theme_tokens.dart';
import '../../constants/neuro_theme_tokens.dart';
import '../../constants/pixel_theme_tokens.dart';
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

    // 3b. Lukis kilau glossy Candy Pop di belakang teks (tanpa blur latar)
    if (!spec.isDeleted &&
        spec.shapeType == BubbleShapeType.candyRounded &&
        isMe) {
      _paintCandyGloss(canvas, path, size);
    }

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
    if (spec.shapeType == BubbleShapeType.solarLeafBox) {
      return _buildSolarPath(size);
    }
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
    switch (spec.shapeType) {
      case BubbleShapeType.mechaChamfered:
        return MechaThemeTokens.buildChamferPath(
          size,
          chamfer: MechaThemeTokens.taillessChamfer,
        );
      case BubbleShapeType.pixelSteppedVoxel:
        return PixelThemeTokens.buildSteppedPath(size);
      case BubbleShapeType.comicBox:
        return Path()
          ..addRRect(
            RRect.fromRectAndRadius(
              Offset.zero & size,
              const Radius.circular(12.0),
            ),
          );
      case BubbleShapeType.neuroClay:
        return Path()
          ..addRRect(
            RRect.fromRectAndRadius(
              Offset.zero & size,
              const Radius.circular(NeuroThemeTokens.taillessRadius),
            ),
          );
      case BubbleShapeType.solarLeafBox:
        return EcoThemeTokens.buildLeafPath(size, isMe: false);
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
  // 3. NEURO UI: Sudut bubble 24 dp, sudut paruh bawah 6 dp
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildNeuroPath(Size size) {
    final maxR = math.min(size.width / 2, size.height / 2);
    final r = Radius.circular(math.min(NeuroThemeTokens.bubbleRadius, maxR));
    final tailR =
        Radius.circular(math.min(NeuroThemeTokens.tailCornerRadius, maxR));
    final borderRadius = isMe
        ? BorderRadius.only(
            topLeft: r,
            topRight: r,
            bottomLeft: r,
            bottomRight: tailR,
          )
        : BorderRadius.only(
            topLeft: r,
            topRight: r,
            bottomLeft: tailR,
            bottomRight: r,
          );
    return Path()..addRRect(borderRadius.toRRect(Offset.zero & size));
  }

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
  // 5. PIXEL COZY: Stepped 2/4 dp + Paruh Voxel (Keluar kanan bawah, Masuk kiri atas)
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildPixelVoxelPath(Size size) {
    final w = size.width;
    final h = size.height;
    final tailW = math.min(6.0, w / 4);
    final tailH = math.min(8.0, h * 0.45);
    final o = math.min(PixelThemeTokens.outerStep, math.min((w - tailW) / 3, h / 3));
    final i = math.min(PixelThemeTokens.innerStep, o / 2);

    final path = Path();
    if (!isMe) {
      // Masuk: paruh kiri atas (0,0 -> tailW, tailH), sudut TR/BL/BR stepped 2/4 dp
      path
        ..moveTo(0, 0)
        ..lineTo(w - o, 0)
        ..lineTo(w - o, i)
        ..lineTo(w - i, i)
        ..lineTo(w - i, o)
        ..lineTo(w, o)
        ..lineTo(w, h - o)
        ..lineTo(w - i, h - o)
        ..lineTo(w - i, h - i)
        ..lineTo(w - o, h - i)
        ..lineTo(w - o, h)
        ..lineTo(tailW + o, h)
        ..lineTo(tailW + o, h - i)
        ..lineTo(tailW + i, h - i)
        ..lineTo(tailW + i, h - o)
        ..lineTo(tailW, h - o)
        ..lineTo(tailW, tailH)
        ..lineTo(tailW - 2, tailH)
        ..lineTo(tailW - 2, math.max(0.0, tailH - 2))
        ..lineTo(2, math.max(0.0, tailH - 2))
        ..lineTo(2, math.max(0.0, tailH - 4))
        ..lineTo(0, math.max(0.0, tailH - 4))
        ..close();
    } else {
      // Keluar: paruh kanan bawah (w, h), sudut TL/TR/BL stepped 2/4 dp
      final bodyR = w - tailW;
      path
        ..moveTo(0, o)
        ..lineTo(i, o)
        ..lineTo(i, i)
        ..lineTo(o, i)
        ..lineTo(o, 0)
        ..lineTo(bodyR - o, 0)
        ..lineTo(bodyR - o, i)
        ..lineTo(bodyR - i, i)
        ..lineTo(bodyR - i, o)
        ..lineTo(bodyR, o)
        ..lineTo(bodyR, math.max(o, h - tailH))
        ..lineTo(bodyR + 2, math.max(o, h - tailH))
        ..lineTo(bodyR + 2, math.max(o, h - math.max(0.0, tailH - 2)))
        ..lineTo(w - 2, math.max(o, h - math.max(0.0, tailH - 2)))
        ..lineTo(w - 2, math.max(o, h - math.max(0.0, tailH - 4)))
        ..lineTo(w, h - math.max(0.0, tailH - 4))
        ..lineTo(w, h)
        ..lineTo(o, h)
        ..lineTo(o, h - i)
        ..lineTo(i, h - i)
        ..lineTo(i, h - o)
        ..lineTo(0, h - o)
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
  // 7. SOLAR PUNK: Daun diagonal (4 dp lancip, 20 dp melengkung, tanpa paruh)
  // ──────────────────────────────────────────────────────────────────────────
  Path _buildSolarPath(Size size) =>
      EcoThemeTokens.buildLeafPath(size, isMe: isMe);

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
  // LUKIS KILAU GLOSSY CANDY POP (TANPA BLUR LATAR)
  // ──────────────────────────────────────────────────────────────────────────
  void _paintCandyGloss(Canvas canvas, Path path, Size size) {
    final glossRect = Rect.fromLTWH(0, 0, size.width, size.height * 0.48);
    final glossPaint = Paint()
      ..style = PaintingStyle.fill
      ..shader = CandyThemeTokens.glossSheenGradient.createShader(glossRect);
    canvas.save();
    canvas.clipPath(path);
    canvas.drawRect(glossRect, glossPaint);
    canvas.restore();
  }

  // ──────────────────────────────────────────────────────────────────────────
  // LUKIS INSET DEBOSS (NEUROMORPHISM INSET)
  // ──────────────────────────────────────────────────────────────────────────
  void _paintInsetDeboss(Canvas canvas, Path path, Size size) {
    final darkColor = spec.debossDarkColor ?? const Color(0x33000000);
    final lightColor = spec.debossLightColor ?? const Color(0x22FFFFFF);

    canvas.save();
    canvas.clipPath(path);

    // Inset Dark Shadow di top-left (arah cahaya dari kiri atas)
    final darkPaint = Paint()
      ..color = darkColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 7.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5.5);

    canvas.save();
    canvas.translate(4.0, 4.0);
    canvas.drawPath(path, darkPaint);
    canvas.restore();

    // Inset Light Highlight di bottom-right
    final lightPaint = Paint()
      ..color = lightColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 7.0
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 5.5);

    canvas.save();
    canvas.translate(-4.0, -4.0);
    canvas.drawPath(path, lightPaint);
    canvas.restore();

    canvas.restore();
  }

  // ──────────────────────────────────────────────────────────────────────────
  // LUKIS BORDERS (BEVEL 3D, MECHA ACCENT, ATAU SOLID BORDER)
  // ──────────────────────────────────────────────────────────────────────────
  void _paintBorders(Canvas canvas, Path path, Size size) {
    // 1. Pixel Cozy: Band highlight/shadow 3 dp di tepi atas/bawah + border piksel 2 dp
    if (spec.shapeType == BubbleShapeType.pixelSteppedVoxel) {
      final w = size.width;
      final h = size.height;
      final bevel = spec.voxelBevel;
      if (bevel != null && h > bevel.width * 2) {
        canvas.save();
        canvas.clipPath(path);
        canvas.drawRect(
          Rect.fromLTWH(0, 0, w, bevel.width),
          Paint()..color = bevel.highlightColor,
        );
        canvas.drawRect(
          Rect.fromLTWH(0, h - bevel.width, w, bevel.width),
          Paint()..color = bevel.shadowColor,
        );
        canvas.restore();
      }
      final outlineColor = spec.border?.top.color ?? PixelThemeTokens.plum;
      final outlineWidth = spec.border?.top.width ?? PixelThemeTokens.borderWidth;
      canvas.drawPath(
        path,
        Paint()
          ..color = outlineColor
          ..strokeWidth = outlineWidth
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.square,
      );
      return;
    }

    // 2. Mecha Style: Panel dalam keluar + garis tepi panel + segmen aksen merah tepi bawah
    if (spec.shapeType == BubbleShapeType.mechaChamfered) {
      if (spec.isDeleted) {
        final side = spec.border?.top;
        canvas.drawPath(
          path,
          Paint()
            ..color = side?.color ??
                (isDark ? const Color(0xFF475569) : const Color(0xFFCBD5E1))
            ..strokeWidth = side?.width ?? 1.0
            ..style = PaintingStyle.stroke,
        );
        return;
      }
      final w = size.width;
      final h = size.height;
      final isTailless = spec.tailType == BubbleTailType.none;
      final chamferTarget =
          isTailless ? MechaThemeTokens.taillessChamfer : MechaThemeTokens.chamfer;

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
              ..color = isDark
                  ? MechaThemeTokens.armorWhiteInner
                  : MechaThemeTokens.navyInner
              ..style = PaintingStyle.fill,
          );
        }
        canvas.drawPath(
          path,
          Paint()
            ..color = isDark
                ? MechaThemeTokens.armorWhite
                : MechaThemeTokens.navy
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

      // Garis aksen merah tepi bawah (kedua tema, keluar dan masuk)
      if (w > 4 && h > 2) {
        final segW = math.min(56.0, w * 0.45);
        final cx = w / 2;
        final redPaint = Paint()
          ..color = MechaThemeTokens.redAccent
          ..strokeWidth = 2.0
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.square;
        canvas.drawLine(
          Offset(cx - segW / 2, h - 1.0),
          Offset(cx + segW / 2, h - 1.0),
          redPaint,
        );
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

    // 2b. Neuro UI: Tepi kaca-es 4 dp gradien (tanpa BackdropFilter).
    //     Jalur pesan terhapus tetap memakai warna abu-abu netral dari spec.
    if (spec.shapeType == BubbleShapeType.neuroClay && !spec.isDeleted) {
      final rimStroke = NeuroThemeTokens.rimWidth;
      final rimPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = rimStroke
        ..shader = NeuroThemeTokens.rimGradient(isDark: isDark)
            .createShader(Offset.zero & size);
      canvas.save();
      canvas.clipPath(path);
      canvas.drawPath(path, rimPaint);
      canvas.restore();
      return;
    }

    // 3. Border Standar (Comic Art 2px hitam, Candy 2dp stiker, Solar 1.5dp)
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
