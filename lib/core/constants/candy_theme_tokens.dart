import 'package:flutter/material.dart';

/// Token desain tersentralisasi untuk tema **Candy Pop** (Pastel Lollipop).
///
/// Seluruh angka warna dan geometri mengikuti Spesifikasi Teknis Tema Candy Pop
/// (verifikasi 19 Desember 2026). Tidak memakai `BackdropFilter` per bubble;
/// kilau glossy adalah gradasi putih tembus cahaya di belakang teks.
class CandyThemeTokens {
  CandyThemeTokens._();

  // ── Palet Terang ───────────────────────────────────────────────────────────
  static const Color roomBgLight = Color(0xFFFFF6F8);
  static const Color incomingBgLight = Color(0xFFFFFFFF);
  static const Color stickerBorderLight = Color(0xFFF9A8D4);
  static const Color textLight = Color(0xFF4A1033);
  static const Color headerBgLight = Color(0xFFFFFFFF);
  static const Color chipBgLight = Color(0xFFFFFFFF);
  static const Color quoteBgLight = Color(0xFFFCE7F3);
  static const Color accentGraphicLight = Color(0xFFEC4899);
  static const Color accentTextLight = Color(0xFFBE185D);
  static const Color timestampOutLight = Color(0xFF6E2E53);
  static const Color timestampInLight = Color(0xFF6E405C);

  // ── Palet Gelap ────────────────────────────────────────────────────────────
  static const Color roomBgDark = Color(0xFF2A0E2F);
  static const Color incomingBgDark = Color(0xFF3B1742);
  static const Color stickerBorderDark = Color(0x73F9A8D4); // alpha ~0.45
  static const Color textDark = Color(0xFFFCE7F3);
  static const Color headerBgDark = Color(0xFF3B1742);
  static const Color chipBgDark = Color(0xFF3B1742);
  static const Color quoteBgDark = Color(0xFF2A0E2F);
  static const Color accentGraphicDark = Color(0xFFF472B6);
  static const Color accentTextDark = Color(0xFFF472B6);
  static const Color timestampOutDark = Color(0xFF6E2E53);
  static const Color timestampInDark = Color(0xFFD5BDD0);

  // ── Palet Bersama ──────────────────────────────────────────────────────────
  static const Color outStart = Color(0xFFFBCFE8);
  static const Color outEnd = Color(0xFFF9A8D4);
  static const Color outText = Color(0xFF4A1033);
  static const Color skyBlue = Color(0xFF7DD3FC);
  static const Color sendIconColor = Color(0xFF4A1033);
  static const Color lemon = Color(0xFFFDE68A);

  // ── Outline indikator mengetik 3 permen (1.5 dp) ───────────────────────────
  static const Color typingPinkFill = Color(0xFFF472B6);
  static const Color typingPinkBorder = Color(0xFFBE185D);
  static const Color typingSkyFill = Color(0xFF7DD3FC);
  static const Color typingSkyBorder = Color(0xFF0369A1);
  static const Color typingLemonFill = Color(0xFFFDE68A);
  static const Color typingLemonBorder = Color(0xFFB45309);
  static const double typingDotBorderWidth = 1.5;

  // ── Geometri ───────────────────────────────────────────────────────────────
  static const double bubbleRadius = 18.0;
  static const double earWidth = 8.0;
  static const double earHeight = 10.0;
  static const double stickerBorderWidth = 2.0;

  // ── Gradien glossy ─────────────────────────────────────────────────────────
  static const LinearGradient outgoingGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [outStart, outEnd],
  );

  static const LinearGradient glossSheenGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [
      Color(0xB8FFFFFF), // 0.72
      Color(0x38FFFFFF), // 0.22
      Color(0x00FFFFFF), // 0.0
    ],
    stops: [0.0, 0.48, 1.0],
  );

  static BorderRadius bubbleBorderRadius({required bool isMe}) {
    const r = Radius.circular(bubbleRadius);
    return isMe
        ? const BorderRadius.only(
            topLeft: r,
            topRight: Radius.zero,
            bottomLeft: r,
            bottomRight: r,
          )
        : const BorderRadius.only(
            topLeft: Radius.zero,
            topRight: r,
            bottomLeft: r,
            bottomRight: r,
          );
  }

  static Color roomBg({required bool isDark}) =>
      isDark ? roomBgDark : roomBgLight;

  static Color incomingBg({required bool isDark}) =>
      isDark ? incomingBgDark : incomingBgLight;

  static Color stickerBorder({required bool isDark}) =>
      isDark ? stickerBorderDark : stickerBorderLight;

  static Color textPrimary({required bool isDark}) =>
      isDark ? textDark : textLight;

  static Color headerBg({required bool isDark}) =>
      isDark ? headerBgDark : headerBgLight;

  static Color chipBg({required bool isDark}) =>
      isDark ? chipBgDark : chipBgLight;

  static Color quoteBg({required bool isDark}) =>
      isDark ? quoteBgDark : quoteBgLight;

  static Color accentGraphic({required bool isDark}) =>
      isDark ? accentGraphicDark : accentGraphicLight;

  static Color accentText({required bool isDark}) =>
      isDark ? accentTextDark : accentTextLight;

  static Color timestamp({required bool isDark, required bool isMe}) {
    if (isMe) return isDark ? timestampOutDark : timestampOutLight;
    return isDark ? timestampInDark : timestampInLight;
  }
}
