import 'package:flutter/material.dart';

/// Token desain tersentralisasi untuk tema **Neuro** (Soft Claymorphic).
///
/// Seluruh angka warna dan geometri mengikuti Spesifikasi Teknis Tema Neuro
/// (basis verifikasi 19 Desember 2026) termasuk token permukaan pelengkap.
/// Dilarang memakai `BackdropFilter` per bubble; kedalaman clay berasal dari
/// kombinasi gradasi 145°, tepi kaca-es 4 dp gradien, dan `BoxShadow` terukur.
class NeuroThemeTokens {
  NeuroThemeTokens._();

  // ── Aksen bersama ──────────────────────────────────────────────────────────
  /// Koral hanya untuk aksen grafis dan tombol kirim padat (bukan teks kecil).
  static const Color coral = Color(0xFFF97279);
  static const Color blueSupport = Color(0xFF83CAE2);
  static const Color coralOnDarkIcon = Color(0xFF102A43);

  // ── Palet Terang ───────────────────────────────────────────────────────────
  static const Color roomBgLight = Color(0xFFD6EBF2);
  static const Color clayLightStart = Color(0xFFEEF7FB);
  static const Color clayLightEnd = Color(0xFFC6D8E6);
  static const Color outLightStart = Color(0xFF2A72A3);
  static const Color outLightEnd = Color(0xFF256A99);
  static const Color outLightText = Color(0xFFFFFFFF);
  static const Color textLight = Color(0xFF173F5C);
  static const Color subtitleLight = Color(0xFF3D5A73);
  static const Color timestampLight = Color(0xFF3D5A73);
  static const Color timestampOutLight = Color(0xFFE2F1F8);
  static const Color quoteInBgLight = Color(0xFFDCEAF1);
  static const Color quoteOutBgLight = Color(0xFF1E5B85);
  static const Color senderNameLight = Color(0xFF9E2B36);
  static const Color rimLightHighlight = Color(0x8CFFFFFF); // alpha ~0.55
  static const Color rimLightShadow = Color(0x4083CAE2); // alpha ~0.25
  static const Color shadowLightDark = Color(0x8C82A8C0); // alpha ~0.55
  static const Color shadowLightHi = Color(0xB8FFFFFF); // alpha ~0.72
  static const Color debossLightDark = Color(0x8082A8C0);
  static const Color debossLightHi = Color(0xC7FFFFFF);
  static const Color outLightDebossDark = Color(0x99102A43);
  static const Color outLightDebossHi = Color(0x5583CAE2);

  // ── Palet Gelap ────────────────────────────────────────────────────────────
  static const Color roomBgDark = Color(0xFF102A43);
  static const Color clayDarkStart = Color(0xFF1B3D5C);
  static const Color clayDarkEnd = Color(0xFF173F5C);
  static const Color outDark = Color(0xFF83CAE2);
  static const Color outDarkText = Color(0xFF102A43);
  static const Color textDark = Color(0xFFD6EBF2);
  static const Color subtitleDark = Color(0xFFA9C6D8);
  static const Color timestampInDark = Color(0xFFA9C6D8);
  static const Color timestampOutDark = Color(0xFF2A4A63);
  static const Color quoteInBgDark = Color(0xFF24425F);
  static const Color quoteOutBgDark = Color(0xFF6FB3CF);
  static const Color senderNameDark = Color(0xFFFF9AA0);
  static const Color rimDarkHighlight = Color(0x4783CAE2); // alpha ~0.28
  static const Color rimDarkShadow = Color(0x33102A43); // alpha ~0.20
  static const Color shadowDarkDeep = Color(0xA606121E); // alpha ~0.65
  static const Color shadowDarkHi = Color(0x6B26567E); // alpha ~0.42
  static const Color debossDarkDeep = Color(0xA606121E);
  static const Color debossDarkHi = Color(0x5926567E);

  // ── Geometri ───────────────────────────────────────────────────────────────
  static const double bubbleRadius = 24.0;
  static const double tailCornerRadius = 6.0;
  static const double rimWidth = 4.0;
  static const double taillessRadius = 24.0;

  // ── Gradien 145° (arah cahaya kiri atas → kanan bawah) ────────────────────
  static const Alignment lightBegin = Alignment(-0.82, -0.82);
  static const Alignment lightEnd = Alignment(0.82, 0.82);

  static LinearGradient clayGradient({required bool isDark}) => LinearGradient(
        begin: lightBegin,
        end: lightEnd,
        colors: isDark
            ? const [clayDarkStart, clayDarkEnd]
            : const [clayLightStart, clayLightEnd],
      );

  static LinearGradient outgoingGradient({required bool isDark}) =>
      LinearGradient(
        begin: lightBegin,
        end: lightEnd,
        colors: isDark
            ? const [outDark, outDark]
            : const [outLightStart, outLightEnd],
      );

  static LinearGradient rimGradient({required bool isDark}) => LinearGradient(
        begin: lightBegin,
        end: lightEnd,
        colors: isDark
            ? const [rimDarkHighlight, rimDarkShadow]
            : const [rimLightHighlight, rimLightShadow],
      );

  // ── Bayangan skala per permukaan ───────────────────────────────────────────
  static List<BoxShadow> bubbleShadows({required bool isDark}) => isDark
      ? const [
          BoxShadow(
            color: shadowDarkHi,
            offset: Offset(-8, -8),
            blurRadius: 18,
          ),
          BoxShadow(
            color: shadowDarkDeep,
            offset: Offset(8, 8),
            blurRadius: 18,
          ),
        ]
      : const [
          BoxShadow(
            color: shadowLightHi,
            offset: Offset(-12, -12),
            blurRadius: 24,
          ),
          BoxShadow(
            color: shadowLightDark,
            offset: Offset(12, 12),
            blurRadius: 24,
          ),
        ];

  static List<BoxShadow> headerShadows({required bool isDark}) => isDark
      ? const [
          BoxShadow(
            color: shadowDarkDeep,
            offset: Offset(0, 9),
            blurRadius: 18,
          ),
        ]
      : const [
          BoxShadow(
            color: shadowLightDark,
            offset: Offset(0, 11),
            blurRadius: 22,
          ),
        ];

  static List<BoxShadow> smallRaisedShadows({required bool isDark}) => isDark
      ? const [
          BoxShadow(
            color: shadowDarkHi,
            offset: Offset(-6, -6),
            blurRadius: 14,
          ),
          BoxShadow(
            color: shadowDarkDeep,
            offset: Offset(6, 6),
            blurRadius: 14,
          ),
        ]
      : const [
          BoxShadow(
            color: shadowLightHi,
            offset: Offset(-6, -6),
            blurRadius: 14,
          ),
          BoxShadow(
            color: shadowLightDark,
            offset: Offset(6, 6),
            blurRadius: 14,
          ),
        ];

  static BorderRadius bubbleBorderRadius({required bool isMe}) {
    const r = Radius.circular(bubbleRadius);
    const tailR = Radius.circular(tailCornerRadius);
    return isMe
        ? const BorderRadius.only(
            topLeft: r,
            topRight: r,
            bottomLeft: r,
            bottomRight: tailR,
          )
        : const BorderRadius.only(
            topLeft: r,
            topRight: r,
            bottomLeft: tailR,
            bottomRight: r,
          );
  }

  static Color roomBg({required bool isDark}) =>
      isDark ? roomBgDark : roomBgLight;

  static Color textPrimary({required bool isDark}) =>
      isDark ? textDark : textLight;

  static Color subtitle({required bool isDark}) =>
      isDark ? subtitleDark : subtitleLight;

  static Color timestamp({required bool isDark, required bool isMe}) {
    if (isDark) return isMe ? timestampOutDark : timestampInDark;
    return isMe ? timestampOutLight : timestampLight;
  }

  static Color senderName({required bool isDark}) =>
      isDark ? senderNameDark : senderNameLight;

  static Color quoteBg({required bool isDark, required bool isMe}) {
    if (isDark) return isMe ? quoteOutBgDark : quoteInBgDark;
    return isMe ? quoteOutBgLight : quoteInBgLight;
  }

  static Color quoteInk({required bool isDark, required bool isMe}) {
    if (isDark) return isMe ? outDarkText : textDark;
    return isMe ? outLightText : textLight;
  }

  static Color clayStart({required bool isDark}) =>
      isDark ? clayDarkStart : clayLightStart;

  static Color clayEnd({required bool isDark}) =>
      isDark ? clayDarkEnd : clayLightEnd;

  static Color borderRimFlat({required bool isDark}) =>
      isDark ? rimDarkHighlight : rimLightHighlight;
}
