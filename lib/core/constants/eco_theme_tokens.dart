import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Token desain tersentralisasi untuk tema **Solar Punk** (preset kanonis `eco`).
///
/// Seluruh angka warna dan geometri mengikuti Spesifikasi Teknis Tema Solar Punk
/// (verifikasi 19 Desember 2026). Geometri daun diagonal: tepat dua sudut lancip
/// (4 dp) dan dua sudut melengkung (20 dp), tanpa tangkai/paruh terpisah.
class EcoThemeTokens {
  EcoThemeTokens._();

  // ── Palet Terang ───────────────────────────────────────────────────────────
  static const Color roomBgLight = Color(0xFFF4EFE8);
  static const Color incomingBgLight = Color(0xFFE8EFE8);
  static const Color incomingTextLight = Color(0xFF2D3A2F);
  static const Color incomingBorderLight = Color(0xFF6B7F6E);
  static const Color outgoingBgLight = Color(0xFF4A634E);
  static const Color outgoingTextLight = Color(0xFFF4EFE8);
  static const Color textPrimaryLight = Color(0xFF2D3A2F);
  static const Color headerBgLight = Color(0xFFFFFDF8);
  static const Color headerBorderLight = Color(0xFF8FA58F);
  static const Color subtitleLight = Color(0xFF54655A);
  static const Color chipBgLight = Color(0xFFDCE8DC);
  static const Color chipTextLight = Color(0xFF2D3A2F);
  static const Color quoteInBgLight = Color(0xFFDCE8DC);
  static const Color quoteInBarLight = Color(0xFF4A634E);
  static const Color quoteOutBgLight = Color(0xFF344837);
  static const Color quoteOutBarLight = Color(0xFFF2C14E);
  static const Color senderNameLight = Color(0xFF3F5A44);
  static const Color timestampInLight = Color(0xFF54655A);
  static const Color timestampOutLight = Color(0xFFD9E1D9);
  static const Color sunBorderLight = Color(0xFF8A6414);
  static const Color accentGraphicLight = Color(0xFF4A634E);

  // ── Palet Gelap ────────────────────────────────────────────────────────────
  static const Color roomBgDark = Color(0xFF202D23);
  static const Color incomingBgDark = Color(0xFFD9E1D9);
  static const Color incomingTextDark = Color(0xFF202D23);
  static const Color incomingBorderDark = Color(0xFF8FA58F);
  static const Color outgoingBgDark = Color(0xFF5A6D5D);
  static const Color outgoingTextDark = Color(0xFFF4EFE8);
  static const Color outgoingBorderDark = Color(0xFFA7B8A7);
  static const Color textPrimaryDark = Color(0xFFE8EFE8);
  static const Color headerBgDark = Color(0xFF2A3B2E);
  static const Color headerBorderDark = Color(0xFFA7B8A7);
  static const Color subtitleDark = Color(0xFFC4D2C4);
  static const Color chipBgDark = Color(0xFF344837);
  static const Color chipTextDark = Color(0xFFE8EFE8);
  static const Color quoteInBgDark = Color(0xFFB9C9B9);
  static const Color quoteInTextDark = Color(0xFF202D23);
  static const Color quoteInBarDark = Color(0xFF2F5233);
  static const Color quoteOutBgDark = Color(0xFF344837);
  static const Color quoteOutBarDark = Color(0xFFF2C14E);
  static const Color senderNameDark = Color(0xFF2F5233);
  static const Color timestampInDark = Color(0xFF43584A);
  static const Color timestampOutDark = Color(0xFFE8EFE8);
  static const Color accentGraphicDark = Color(0xFFA7B8A7);

  // ── Aksen bersama ──────────────────────────────────────────────────────────
  static const Color sunAccent = Color(0xFFF2C14E);
  static const Color sunIconColor = Color(0xFF202D23);
  static const Color terracotta = Color(0xFFC96F4A);

  // ── Geometri daun diagonal (tanpa paruh/tangkai) ───────────────────────────
  static const double leafPointRadius = 4.0;
  static const double leafCurveRadius = 20.0;
  static const double borderWidth = 1.5;

  /// Radius daun diagonal yang dibatasi setengah tinggi/lebar untuk bubble pendek.
  static BorderRadius leafBorderRadius({
    required bool isMe,
    Size? clampToSize,
  }) {
    final maxR = clampToSize == null
        ? double.infinity
        : math.min(clampToSize.width / 2, clampToSize.height / 2);
    final sharp = Radius.circular(math.min(leafPointRadius, maxR));
    final curve = Radius.circular(math.min(leafCurveRadius, maxR));
    // Masuk: lancip TL & BR (4), melengkung TR & BL (20)
    // Keluar: cerminannya — lancip TR & BL (4), melengkung TL & BR (20)
    return isMe
        ? BorderRadius.only(
            topLeft: curve,
            topRight: sharp,
            bottomLeft: sharp,
            bottomRight: curve,
          )
        : BorderRadius.only(
            topLeft: sharp,
            topRight: curve,
            bottomLeft: curve,
            bottomRight: sharp,
          );
  }

  static Path buildLeafPath(Size size, {required bool isMe}) {
    final r = leafBorderRadius(isMe: isMe, clampToSize: size);
    return Path()..addRRect(r.toRRect(Offset.zero & size));
  }

  static Color roomBg({required bool isDark}) =>
      isDark ? roomBgDark : roomBgLight;

  static Color headerBg({required bool isDark}) =>
      isDark ? headerBgDark : headerBgLight;

  static Color headerBorder({required bool isDark}) =>
      isDark ? headerBorderDark : headerBorderLight;

  static Color textPrimary({required bool isDark}) =>
      isDark ? textPrimaryDark : textPrimaryLight;

  static Color subtitle({required bool isDark}) =>
      isDark ? subtitleDark : subtitleLight;

  static Color chipBg({required bool isDark}) =>
      isDark ? chipBgDark : chipBgLight;

  static Color chipText({required bool isDark}) =>
      isDark ? chipTextDark : chipTextLight;

  static Color accentGraphic({required bool isDark}) =>
      isDark ? accentGraphicDark : accentGraphicLight;

  static Color timestamp({required bool isDark, required bool isMe}) {
    if (isDark) return isMe ? timestampOutDark : timestampInDark;
    return isMe ? timestampOutLight : timestampInLight;
  }

  static Color senderName({required bool isDark}) =>
      isDark ? senderNameDark : senderNameLight;

  static Color quoteBg({required bool isDark, required bool isMe}) {
    if (isDark) return isMe ? quoteOutBgDark : quoteInBgDark;
    return isMe ? quoteOutBgLight : quoteInBgLight;
  }

  static Color quoteInk({required bool isDark, required bool isMe}) {
    if (isDark) return isMe ? outgoingTextDark : quoteInTextDark;
    return isMe ? outgoingTextLight : incomingTextLight;
  }

  static Color quoteBar({required bool isDark, required bool isMe}) {
    if (isMe) return isDark ? quoteOutBarDark : quoteOutBarLight;
    return isDark ? quoteInBarDark : quoteInBarLight;
  }

  static Color typingLeafColor({required bool isDark}) =>
      isDark ? quoteInBarDark : accentGraphicLight;
}
