import 'package:flutter/material.dart';

/// Token visual tersentralisasi untuk tema obrolan Pixel Cozy Retro Voxel.
///
/// Palet acuan: Plum (#2B2233), Peach (#F6CFA8), Terracotta (#D9824A),
/// Cream (#FFF6E5), dan Sage (#7FB069).
class PixelThemeTokens {
  PixelThemeTokens._();

  // Palet inti
  static const Color plum = Color(0xFF2B2233);
  static const Color plumDark = Color(0xFF211928);
  static const Color plumMid = Color(0xFF3A2E44);
  static const Color plumHi = Color(0xFF483A54);

  static const Color peach = Color(0xFFF6CFA8);
  static const Color peachDeep = Color(0xFFE2B488);

  static const Color terracotta = Color(0xFFD9824A);
  static const Color terracottaHi = Color(0xFFE89D68);
  static const Color terracottaLo = Color(0xFFB86532);

  static const Color cream = Color(0xFFFFF6E5);
  static const Color creamTint = Color(0xFFF5E8D0);

  static const Color sage = Color(0xFF7FB069);
  static const Color sageHi = Color(0xFF99C982);
  static const Color sageLo = Color(0xFF5E8B4A);

  // Teks & sekunder ber-kontras >= 4.5:1
  static const Color subtitleLight = Color(0xFF5E4B63);
  static const Color callRed = Color(0xFFD9534F);

  // Bayangan piksel bertingkat
  static const Color shadowDark = Color(0xB80F0A14); // rgba(15, 10, 20, 0.72)
  static const Color shadowLight = Color(0x382B2233); // rgba(43, 34, 51, 0.22)

  // Dimensi sudut bertingkat & band 3 dp
  static const double outerStep = 4.0;
  static const double innerStep = 2.0;
  static const double borderWidth = 2.0;
  static const double bevelBandWidth = 3.0;
  static const double headerStepHeight = 8.0;
  static const double headerEdgeTotalHeight = 18.0;
}
