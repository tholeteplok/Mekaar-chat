import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/force_dark_scope.dart';

/// AppColors — Single source of truth untuk token warna resmi MEKAAR (Clean Core).
abstract class AppColors {
  // ── Brand Core (Sumber Tunggal) ──
  static const Color blue = Color(0xFF136CFC);
  static const Color darkBlue = Color(0xFF111E34);
  static const Color green = Color(0xFF2EF77A);
  static const Color lightBlue = Color(0xFFFAF9F6);

  // ── Protective Semantics (Tidak Berubah) ──
  static const Color sosCoral = Color(0xFFFF5D5D);
  static const Color sosDeep = Color(0xFFD92632);
  static const Color safeTeal = Color(0xFF2DD4BF);
  static const Color warnAmber = Color(0xFFFBBF24);

  // ── Text & Surface ──
  static const Color textOnBlue = Colors.white;
  static const Color textOnGreen = Color(0xFF011E34);
  static const Color cardLight = Colors.white;
  static const Color cardDark = Color(0xFF1E304F);
  static const Color borderLight = Color(0xFFDCE7F5);
  static const Color borderDark = Color(0xFF25395B);
  static const Color charcoal = Color(0xFF262626);
}

/// MekaarColors — Kelas utilitas warna MEKAAR dengan kompatibilitas dan context-aware helpers.
class MekaarColors {
  MekaarColors._();

  // ── Brand Core ──
  static const Color blue = AppColors.blue;
  static const Color darkBlue = AppColors.darkBlue;
  static const Color green = AppColors.green;
  static const Color lightBlue = AppColors.lightBlue;
  static const Color charcoal = AppColors.charcoal;

  // ── Brand Aliases ──
  static const Color brandPrimary = AppColors.blue;
  static const Color brandSecondary = AppColors.green;
  static const Color canvasTop = AppColors.darkBlue;
  static const Color canvasMid = AppColors.darkBlue;
  static const Color canvasBottom = AppColors.darkBlue;

  // ── Functional Accent ──
  static const Color accent = AppColors.blue;
  static const Color accentDark = AppColors.blue;

  static Color accentOf(BuildContext c) => AppColors.blue;

  // ── Playful accents (untuk preset chat room & badges) ──
  static const Color primary = AppColors.blue;
  static const Color cyan = Color(0xFF38BDF8);
  static const Color yellow = Color(0xFFFFD84D);
  static const Color purple = Color(0xFF8B5CF6);
  static const Color purpleLight = Color(0xFFA78BFA);
  static const Color pink = Color(0xFFF472B6);
  static const Color lime = AppColors.green;

  // ── Protective Semantics ──
  static const Color sosCoral = AppColors.sosCoral;
  static const Color sosDeep = AppColors.sosDeep;
  static const Color safeTeal = AppColors.safeTeal;

  // ── Palet Taktis & Darurat (Stealth OLED) ──
  static const Color stealthBg = Color(0xFF000000); // OLED Pure Black (Zero glow)
  static const Color stealthSurface = Color(0xFF0F172A); // Slate 900
  static const Color stealthCard = Color(0xFF1E293B); // Slate 800
  static const Color stealthCardBorder = Color(0xFF334155); // Slate 700
  static const Color stealthText = Color(0xFFF8FAFC); // Slate 50
  static const Color stealthTextMuted = Color(0xFF94A3B8); // Slate 400
  static const Color stealthSuccess = Color(0xFF22C55E); // Green 500
  static const Color stealthWarning = Color(0xFFF59E0B); // Amber 500
  static const Color stealthDanger = Color(0xFFEF4444); // Red 500

  /// Tinta nyaris-hitam untuk warna kustom ber-luminansi menengah (AK-06).
  /// Titik potong kontrasnya terhadap putih di seluruh sRGB mencapai ≥ 4.5013:1
  /// tanpa zona mati.
  static const Color nearBlackInk = Color(0xFF060606);

  /// Tinta gelap teal untuk teks/ikon di atas permukaan terang
  /// (safeTeal #2DD4BF hanya ≈1.8:1 di atas putih).
  static const Color safeTealInk = Color(0xFF0C6B60);
  static const Color warnAmber = AppColors.warnAmber;
  static const Color warnAmberInk = Color(0xFF92400E);
  static const Color navActiveLightInk = Color(0xFF0842A0);
  static const Color navInactiveLightInk = Color(0xFF334155);
  static const Color navInactiveDarkInk = Color(0xFFCBD5E1);

  // ── Frosted Glass Tokens (Terpusat P1) ──
  static const double frostedSurfaceAlpha = 0.80;
  static const double frostedBlurSigma = 10.0;
  static const Color frostedBaseLight = Color(0xFFFFFFFF);
  static const Color frostedBaseDark = Color(0xFF0B1220);
  static const Color frostedSurfaceLight = Color(0xCCFFFFFF);
  static const Color frostedSurfaceDark = Color(0xCC0B1220);
  static const Color frostedBorderLight = Color(0x1F000000);
  static const Color frostedBorderDark = Color(0x29FFFFFF);

  // ── Surfaces & Text Tokens ──
  static const Color textPrimaryLight = AppColors.darkBlue;
  static const Color textPrimaryDark = Color(0xFFF4F9FF);
  static const Color textPrimary = Color(0xFFF4F9FF); // Dark mode text primary

  static const Color textSecondaryLight = Color(0xFF5C6B85);
  static const Color textSecondaryDark = Color(0xFF9FB0C9);
  static const Color textSecondary = Color(0xFF9FB0C9);

  @Deprecated('Gunakan MekaarColors.textSecondaryLight.')
  static const Color textMutedLight = Color(0xFF5C6B85);

  @Deprecated('Gunakan MekaarColors.textSecondaryDark.')
  static const Color textMutedDark = Color(0xFF9FB0C9);

  @Deprecated('Gunakan MekaarColors.textMutedOf(context) untuk kontras yang adaptif.')
  static const Color textMuted = Color(0xFF6B7599);

  static const Color textOnBlue = AppColors.textOnBlue;
  static const Color textOnGreen = AppColors.textOnGreen;
  static const Color textOnYellow = Color(0xFF2B2400);
  static const Color textOnLime = AppColors.textOnGreen;

  /// Tinta gelap untuk teks di atas permukaan teal #2DD4BF (putih ≈1.9:1).
  static const Color textOnTeal = Color(0xFF04302A);

  static const Color card = AppColors.cardLight;
  static const Color cardDark = AppColors.cardDark;
  static const Color surfaceOverlay = Color(0x99152641); // 60% overlay

  // ── Borders ──
  static const Color borderLight = AppColors.borderLight;
  static const Color borderDark = AppColors.borderDark;
  static const Color border = Color(0xFFDCE7F5);

  /// Garis tepi tipis adaptif untuk media gambar/video/album obrolan agar
  /// tangkapan layar berlatar senada tidak menyatu dengan kanvas obrolan.
  static const Color mediaOutlineLight = Color(0x1F111E34);
  static const Color mediaOutlineDark = Color(0x24FFFFFF);

  /// Latar dan tinta kontras tinggi untuk pill waktu pesan frameless
  /// (emoji-only, stiker/GIF, foto frameless murni) di atas wallpaper terang/gelap.
  static const Color framelessTimestampBg = Color(0xAD0B1220);
  static const Color framelessTimestampInk = Colors.white;

  // ── Permukaan komposer chat & mockup preview-nya ──
  /// Frosted bar komposer & search bar di chat_screen (memakai token frosted terpusat).
  static const Color composerOverlayLight = frostedSurfaceLight;
  static const Color composerOverlayDark = frostedSurfaceDark;

  /// Pil input "Ketik pesan…" pada preview pengaturan tema chat.
  static const Color composerPillLight = Color(0xFFE8F4FC);
  static const Color composerPillDark = Color(0xFF1E2638);

  // ── Background Surfaces ──
  static const Color background = AppColors.lightBlue;
  static const Color backgroundDark = AppColors.darkBlue;
  static const Color surface = AppColors.cardLight;
  static const Color surfaceDark = AppColors.cardDark;

  static const Color surface2 = Color(0xFFE8F4FC);
  static const Color surface2Dark = Color(0xFF25395B);
  static const Color surface3 = Color(0xFFDCE7F5);
  static const Color surface3Dark = Color(0xFF1E304F);

  // ── Legacy Compatibility Mappings ──
  @Deprecated('Gunakan MekaarColors.sosCoral sebagai token resmi.')
  static const Color softCoral = AppColors.sosCoral;

  @Deprecated('Gunakan MekaarColors.sosDeep atau AppColors.sosDeep.')
  static const Color sosRed = AppColors.sosDeep;

  @Deprecated('Gunakan MekaarColors.safeTeal sebagai token resmi.')
  static const Color guardianTeal = AppColors.safeTeal;
  static const Color sosLight = Color(0xFFFFF1F2);
  static const Color guardianLight = Color(0xFFE6FFFA);
  static const Color success = Color(0xFF10B981);

  /// Warna hijau terang kontras untuk status bukti baca (centang ganda terbaca ala WhatsApp).
  static const Color readReceiptGreen = Color(0xFF25D366);

  /// Warna hijau gelap kontras untuk teks status online/aktif di permukaan terang.
  static const Color successInk = Color(0xFF047857);

  // ── Palet Nama Pengirim Grup (Deterministik, 6 warna WCAG-safe) ──
  static const List<Color> groupSenderPaletteLight = [
    Color(0xFF1D4ED8), // Blue 700
    Color(0xFF047857), // Emerald 700
    Color(0xFF7C3AED), // Violet 600
    Color(0xFFBE185D), // Pink 700
    Color(0xFFB45309), // Amber 700
    Color(0xFF0F766E), // Teal 700
  ];

  static const List<Color> groupSenderPaletteDark = [
    Color(0xFF60A5FA), // Blue 400
    Color(0xFF34D399), // Emerald 400
    Color(0xFFA78BFA), // Violet 400
    Color(0xFFF472B6), // Pink 400
    Color(0xFFFBBF24), // Amber 400
    Color(0xFF2DD4BF), // Teal 400
  ];

  /// Mengembalikan warna nama pengirim grup yang deterministik berdasarkan [senderId].
  static Color groupSenderColorFor(String senderId, {required bool isDark}) {
    final palette = isDark ? groupSenderPaletteDark : groupSenderPaletteLight;
    if (senderId.isEmpty) return palette.first;
    var hash = 0;
    for (var i = 0; i < senderId.length; i++) {
      hash = (hash * 31 + senderId.codeUnitAt(i)) & 0x7fffffff;
    }
    return palette[hash % palette.length];
  }
  static Color successTextOf(BuildContext c) =>
      isDarkContext(c) ? success : successInk;
  static const Color successLight = Color(0xFFECFDF5);
  static const Color warning = Color(0xFFF59E0B);
  static const Color warningLight = Color(0xFFFFFBEB);
  static const Color info = AppColors.blue;
  static const Color infoLight = Color(0xFFEFF6FF);

  // ── Context-aware Helpers ──
  /// True jika konteks ini harus memakai palet gelap: tema sistem gelap
  /// ATAU berada di dalam subtree forceDark (SOS / device-lost).
  static bool isDarkContext(BuildContext c) =>
      Theme.of(c).brightness == Brightness.dark ||
      ForceDarkScope.isForcedDark(c);

  static Color primaryOf(BuildContext c) => Theme.of(c).colorScheme.primary;

  static Color surfaceOf(BuildContext c) =>
      isDarkContext(c) ? cardDark : Theme.of(c).colorScheme.surface;

  static Color surface2Of(BuildContext c) {
    final isDark = isDarkContext(c);
    return isDark ? surface2Dark : surface2;
  }

  static Color surface3Of(BuildContext c) {
    final isDark = isDarkContext(c);
    return isDark ? surface3Dark : surface3;
  }

  static Color backgroundOf(BuildContext c) {
    final isDark = isDarkContext(c);
    return isDark ? backgroundDark : background;
  }

  static Color dividerOf(BuildContext c) =>
      isDarkContext(c) ? borderDark : Theme.of(c).dividerColor;

  static Color borderOf(BuildContext c) {
    final isDark = isDarkContext(c);
    return isDark ? borderDark : borderLight;
  }

  static Color cardBorderOf(BuildContext c) => borderOf(c);

  static Color mediaOutlineOf(BuildContext c) =>
      isDarkContext(c) ? mediaOutlineDark : mediaOutlineLight;

  static Color textPrimaryOf(BuildContext c) {
    final isDark = isDarkContext(c);
    return isDark ? textPrimaryDark : textPrimaryLight;
  }

  static Color textSecondaryOf(BuildContext c) {
    final isDark = isDarkContext(c);
    return isDark ? textSecondaryDark : textSecondaryLight;
  }

  static Color textMutedOf(BuildContext c) {
    final isDark = isDarkContext(c);
    return isDark ? textSecondaryDark : textSecondaryLight;
  }

  /// Warna aksen yang tetap terbaca sebagai teks/ikon di permukaan terang:
  /// biru brand di light mode (cyan #38BDF8 gagal kontras di atas putih),
  /// cyan di dark mode.
  static Color accentTextOf(BuildContext c) => isDarkContext(c) ? cyan : blue;

  /// Teal semantik "aman/guardian" untuk teks & ikon:
  /// terang di dark mode, tinta gelap kontras-tinggi di light mode.
  static Color safeTextOf(BuildContext c) =>
      isDarkContext(c) ? safeTeal : safeTealInk;

  static Color outgoingBubbleOf(BuildContext c) => AppColors.blue;

  static Color outgoingBubbleBorderOf(BuildContext c) => Colors.transparent;

  /// Warna teks peringatan adaptif kontras WCAG AA (>= 4.5:1) di terang & gelap.
  static Color warnTextOf(BuildContext c) =>
      isDarkContext(c) ? warnAmber : warnAmberInk;

  /// Warna item navigasi aktif/nonaktif dengan kontras worst-case >= 4.5:1 di atas nav frosted.
  static Color navActiveInkOf(BuildContext c) =>
      isDarkContext(c) ? cyan : navActiveLightInk;

  static Color navInactiveInkOf(BuildContext c) =>
      isDarkContext(c) ? navInactiveDarkInk : navInactiveLightInk;

  static Color frostedSurfaceOf(BuildContext c) =>
      isDarkContext(c) ? frostedSurfaceDark : frostedSurfaceLight;

  static Color frostedBorderOf(BuildContext c) =>
      isDarkContext(c) ? frostedBorderDark : frostedBorderLight;

  static Color frostedSecondaryInkOf(BuildContext c) => navInactiveInkOf(c);

  /// Tinta aksen chip & permukaan frosted yang terjamin kontras >= 4.5:1
  /// di atas [frostedSurfaceOf] (alpha 0.80) baik terhadap latar hitam maupun putih.
  static Color frostedAccentOf(BuildContext c) =>
      isDarkContext(c) ? cyan : navActiveLightInk;

  static Color frostedWarnOf(BuildContext c) =>
      isDarkContext(c) ? warnAmber : const Color(0xFF78350F);

  static Color frostedErrorOf(BuildContext c) =>
      isDarkContext(c) ? const Color(0xFFFFA3A3) : const Color(0xFFA61B26);

  static Color frostedSafeOf(BuildContext c) =>
      isDarkContext(c) ? safeTeal : const Color(0xFF065F46);

  /// Warna teks destruktif di atas permukaan gelap yang memenuhi kontras WCAG AA (>= 4.5:1).
  static const Color errorDarkInk = Color(0xFFFF8A8A);

  /// Warna teks destruktif adaptif yang memenuhi rasio kontras WCAG AA (>= 4.5:1)
  /// pada tema terang maupun gelap (AK-13).
  static Color errorTextOf(BuildContext c) =>
      isDarkContext(c) ? errorDarkInk : AppColors.sosDeep;

  /// Mengompositkan [foreground] (termasuk alpha) di atas [background].
  static Color compositeOver(Color foreground, Color background) =>
      Color.alphaBlend(foreground, background);

  /// Menghitung rasio kontras WCAG 2.1 antara [foreground] (dikompositkan alpha-nya)
  /// dan [background].
  static double contrastRatioComposited(Color foreground, Color background) =>
      contrastRatio(Color.alphaBlend(foreground, background), background);

  /// Menghitung rasio kontras WCAG 2.1 antara dua warna (`1.0` s.d. `21.0`).
  static double contrastRatio(Color a, Color b) {
    final la = a.computeLuminance();
    final lb = b.computeLuminance();
    final lighter = la > lb ? la : lb;
    final darker = la > lb ? lb : la;
    return (lighter + 0.05) / (darker + 0.05);
  }

  static double _worstContrast(Color ink, Color bg1, [Color? bg2]) {
    final c1 = contrastRatio(ink, bg1);
    if (bg2 == null || bg1 == bg2) return c1;

    const int steps = 64;
    var minRatio = c1;
    var minIdx = 0;

    for (var i = 1; i <= steps; i++) {
      final t = i / steps;
      final sample = Color.lerp(bg1, bg2, t)!;
      final ratio = contrastRatio(ink, sample);
      if (ratio < minRatio) {
        minRatio = ratio;
        minIdx = i;
      }
    }

    // Perhalus pencarian minimum interior di sekitar titik sampel terendah
    var lo = math.max(0.0, (minIdx - 1) / steps);
    var hi = math.min(1.0, (minIdx + 1) / steps);
    for (var iter = 0; iter < 18; iter++) {
      final t1 = lo + (hi - lo) / 3.0;
      final t2 = hi - (hi - lo) / 3.0;
      final r1 = contrastRatio(ink, Color.lerp(bg1, bg2, t1)!);
      final r2 = contrastRatio(ink, Color.lerp(bg1, bg2, t2)!);
      if (r1 < minRatio) minRatio = r1;
      if (r2 < minRatio) minRatio = r2;
      if (r1 < r2) {
        hi = t2;
      } else {
        lo = t1;
      }
    }

    return minRatio;
  }

  /// Mengevaluasi rasio kontras terburuk [ink] di seluruh interior gradien
  /// antara [bg1] dan [bg2] (AK-06).
  static double worstContrastForGradient(Color ink, Color bg1, [Color? bg2]) =>
      _worstContrast(ink, bg1, bg2);

  static Color _quantize8Bit(Color c) => Color(c.toARGB32());

  static double _worstContrastWithScrim(
    Color ink,
    Color bg1,
    Color? bg2,
    Color scrim,
  ) {
    final scrimQ = _quantize8Bit(scrim);
    final bg1Q = _quantize8Bit(bg1);
    final b1Float = Color.alphaBlend(scrim, bg1);
    final b1Q = _quantize8Bit(Color.alphaBlend(scrimQ, bg1Q));
    var minRatio = math.min(contrastRatio(ink, b1Float), contrastRatio(ink, b1Q));
    if (bg2 == null || bg1 == bg2) {
      return minRatio;
    }
    const int steps = 64;
    var minIdx = 0;
    for (var i = 1; i <= steps; i++) {
      final t = i / steps;
      final stop = Color.lerp(bg1, bg2, t)!;
      final blendedFloat = Color.alphaBlend(scrim, stop);
      final blendedQ = _quantize8Bit(
        Color.alphaBlend(scrimQ, _quantize8Bit(stop)),
      );
      final ratio = math.min(
        contrastRatio(ink, blendedFloat),
        contrastRatio(ink, blendedQ),
      );
      if (ratio < minRatio) {
        minRatio = ratio;
        minIdx = i;
      }
    }
    var lo = math.max(0.0, (minIdx - 1) / steps);
    var hi = math.min(1.0, (minIdx + 1) / steps);
    for (var iter = 0; iter < 16; iter++) {
      final t1 = lo + (hi - lo) / 3.0;
      final t2 = hi - (hi - lo) / 3.0;
      final s1 = Color.lerp(bg1, bg2, t1)!;
      final s2 = Color.lerp(bg1, bg2, t2)!;
      final r1 = math.min(
        contrastRatio(ink, Color.alphaBlend(scrim, s1)),
        contrastRatio(ink, _quantize8Bit(Color.alphaBlend(scrimQ, _quantize8Bit(s1)))),
      );
      final r2 = math.min(
        contrastRatio(ink, Color.alphaBlend(scrim, s2)),
        contrastRatio(ink, _quantize8Bit(Color.alphaBlend(scrimQ, _quantize8Bit(s2)))),
      );
      if (r1 < minRatio) minRatio = r1;
      if (r2 < minRatio) minRatio = r2;
      if (r1 < r2) {
        hi = t2;
      } else {
        lo = t1;
      }
    }
    return minRatio;
  }

  /// Memilih tinta ([lightInk] atau [darkInk]) dengan rasio kontras terburuk
  /// paling tinggi terhadap [background1] (serta seluruh interior gradien ke [background2]) (AK-06).
  static Color pickContrastingInk(
    Color background1, [
    Color? background2,
    Color lightInk = Colors.white,
    Color darkInk = AppColors.darkBlue,
  ]) {
    final lightWorst = _worstContrast(lightInk, background1, background2);
    final darkWorst = _worstContrast(darkInk, background1, background2);
    return lightWorst >= darkWorst ? lightInk : darkInk;
  }

  /// Tinta metadata/timestamp bubble dengan kontras optimal terhadap latar solid atau gradien (AK-07).
  static Color metaInkFor(
    Color bubbleBg, [
    Color? bubbleBg2,
    Color darkInk = nearBlackInk,
  ]) =>
      pickContrastingInk(bubbleBg, bubbleBg2, Colors.white, darkInk);

  /// Menilai warna/gradien bubble kustom tanpa menggeser warna pilihan pengguna.
  /// - Untuk warna solid sRGB, putih vs [nearBlackInk] (`#060606`) selalu ≥ 4.5013:1.
  /// - Untuk gradien ekstrem yang melintasi zona terang-gelap dan gagal mencapai
  ///   [minContrast] pada titik interior mana pun, [meetsContrast] bernilai `false`
  ///   dan [contentScrim] menyediakan scrim minimal khusus area teks/meta (Opsi A).
  static ({
    Color color1,
    Color? color2,
    Color ink,
    double worstContrast,
    bool meetsContrast,
    Color? contentScrim,
  }) ensureContrastGradient(
    Color rawColor1,
    Color? rawColor2, {
    required Color canvasBg,
    double minContrast = 4.5,
    Color lightInk = Colors.white,
    Color darkInk = nearBlackInk,
  }) {
    final eff1 = Color.alphaBlend(rawColor1, canvasBg);
    final eff2 = rawColor2 != null ? Color.alphaBlend(rawColor2, canvasBg) : null;
    final ink = pickContrastingInk(eff1, eff2, lightInk, darkInk);
    final worst = _worstContrast(ink, eff1, eff2);
    final meets = worst >= minContrast;

    Color? contentScrim;
    if (!meets) {
      // Pengecualian terdokumentasi Keputusan 1A (diratifikasi bersyarat 12 Des 2026):
      // (a) alpha scrim diselesaikan menargetkan >= 4,6:1 sesudah kuantisasi 8-bit;
      // (b) pratinjau pemilih warna/tema wajib menampilkan scrim yang sama via jalur resolver.
      const double scrimTargetContrast = 4.6;
      final effectiveTarget = math.max(minContrast, scrimTargetContrast);
      final baseScrim = ink == lightInk ? Colors.black : Colors.white;
      var loAlpha = 5;
      var hiAlpha = 255;
      while (loAlpha < hiAlpha) {
        final midAlpha = (loAlpha + hiAlpha) >> 1;
        final candidate = baseScrim.withAlpha(midAlpha);
        final ratio = _worstContrastWithScrim(ink, eff1, eff2, candidate);
        if (ratio >= effectiveTarget) {
          hiAlpha = midAlpha;
        } else {
          loAlpha = midAlpha + 1;
        }
      }
      contentScrim = baseScrim.withAlpha(hiAlpha);
    }

    return (
      color1: rawColor1,
      color2: rawColor2,
      ink: ink,
      worstContrast: worst,
      meetsContrast: meets,
      contentScrim: contentScrim,
    );
  }

  /// Memilih warna centang dibaca yang kontras (>= 3.0:1) terhadap seluruh interior
  /// latar bubble (AK-07).
  static Color readReceiptColorFor(Color bubbleBg, [Color? bubbleBg2]) {
    const lightMint = Color(0xFFA7F3D0);
    const candidates = [
      lightMint,
      successInk,
      textOnTeal,
      nearBlackInk,
      AppColors.darkBlue,
      Colors.white,
    ];

    final lightMintRatio = _worstContrast(lightMint, bubbleBg, bubbleBg2);
    final successInkRatio = _worstContrast(successInk, bubbleBg, bubbleBg2);
    if (lightMintRatio >= 3.0 || successInkRatio >= 3.0) {
      return lightMintRatio >= successInkRatio ? lightMint : successInk;
    }

    var best = candidates.first;
    var bestRatio = -1.0;
    for (final c in candidates) {
      final r = _worstContrast(c, bubbleBg, bubbleBg2);
      if (r > bestRatio) {
        bestRatio = r;
        best = c;
      }
    }
    return best;
  }

  /// Warna teks pada gelembung keluar (outgoing).
  /// Memilih tinta putih atau gelap berdasarkan rasio kontras WCAG AA
  /// tertinggi terhadap [bubbleColor] (AK-06).
  static Color outgoingTextOf(BuildContext c, [Color? bubbleColor]) {
    if (bubbleColor != null) {
      return pickContrastingInk(bubbleColor);
    }
    return Colors.white;
  }
}

/// MekaarColorTokens — Sistem token warna semantik deklaratif (ThemeExtension).
///
/// Menyediakan resolusi tema modern dengan dukungan transisi mulus (`lerp`)
/// dan integrasi native ke `Theme.of(context).extension<MekaarColorTokens>()`.
@immutable
class MekaarColorTokens extends ThemeExtension<MekaarColorTokens> {
  final Color surfaceCanvas;
  final Color surfaceCard;
  final Color surfaceElevated;
  final Color borderSubtle;
  final Color borderInteractive;
  final Color textPrimary;
  final Color textSecondary;
  final Color textMuted;
  final Color brandPrimary;
  final Color brandSecondary;
  final Color onBrandPrimary;
  final Color onBrandSecondary;
  final Color bubbleOutgoingBg;
  final Color bubbleOutgoingText;
  final Color bubbleIncomingBg;
  final Color bubbleIncomingText;
  final Color statusDangerBg;
  final Color statusDangerText;

  const MekaarColorTokens({
    required this.surfaceCanvas,
    required this.surfaceCard,
    required this.surfaceElevated,
    required this.borderSubtle,
    required this.borderInteractive,
    required this.textPrimary,
    required this.textSecondary,
    required this.textMuted,
    required this.brandPrimary,
    required this.brandSecondary,
    required this.onBrandPrimary,
    required this.onBrandSecondary,
    required this.bubbleOutgoingBg,
    required this.bubbleOutgoingText,
    required this.bubbleIncomingBg,
    required this.bubbleIncomingText,
    required this.statusDangerBg,
    required this.statusDangerText,
  });

  static const light = MekaarColorTokens(
    surfaceCanvas: AppColors.lightBlue,
    surfaceCard: AppColors.cardLight,
    surfaceElevated: Colors.white,
    borderSubtle: AppColors.borderLight,
    borderInteractive: Color(0xFF8CA2C0),
    textPrimary: AppColors.darkBlue,
    textSecondary: Color(0xFF5C6B85),
    textMuted: Color(0xFF5C6B85),
    brandPrimary: AppColors.blue,
    brandSecondary: AppColors.green,
    onBrandPrimary: Colors.white,
    onBrandSecondary: AppColors.textOnGreen,
    bubbleOutgoingBg: AppColors.blue,
    bubbleOutgoingText: Colors.white,
    bubbleIncomingBg: Colors.white,
    bubbleIncomingText: AppColors.darkBlue,
    statusDangerBg: AppColors.sosDeep,
    statusDangerText: Colors.white,
  );

  static const dark = MekaarColorTokens(
    surfaceCanvas: AppColors.darkBlue,
    surfaceCard: AppColors.cardDark,
    surfaceElevated: Color(0xFF25395B),
    borderSubtle: AppColors.borderDark,
    borderInteractive: Color(0xFF9FB0C9),
    textPrimary: Color(0xFFF4F9FF),
    textSecondary: Color(0xFF9FB0C9),
    textMuted: Color(0xFF9FB0C9),
    brandPrimary: AppColors.blue,
    brandSecondary: AppColors.green,
    onBrandPrimary: Colors.white,
    onBrandSecondary: AppColors.textOnGreen,
    bubbleOutgoingBg: AppColors.blue,
    bubbleOutgoingText: Colors.white,
    bubbleIncomingBg: AppColors.cardDark,
    bubbleIncomingText: Color(0xFFF4F9FF),
    statusDangerBg: AppColors.sosDeep,
    statusDangerText: Colors.white,
  );

  static const stealth = MekaarColorTokens(
    surfaceCanvas: Color(0xFF000000),
    surfaceCard: Color(0xFF0F172A),
    surfaceElevated: Color(0xFF1E293B),
    borderSubtle: Color(0xFF334155),
    borderInteractive: Color(0xFF475569),
    textPrimary: Color(0xFFE2E8F0),
    textSecondary: Color(0xFF94A3B8),
    textMuted: Color(0xFF94A3B8),
    brandPrimary: AppColors.blue,
    brandSecondary: AppColors.green,
    onBrandPrimary: Colors.white,
    onBrandSecondary: AppColors.textOnGreen,
    bubbleOutgoingBg: Color(0xFF334155),
    bubbleOutgoingText: Color(0xFFE2E8F0),
    bubbleIncomingBg: Color(0xFF0F172A),
    bubbleIncomingText: Color(0xFFE2E8F0),
    statusDangerBg: AppColors.sosDeep,
    statusDangerText: Colors.white,
  );

  /// Helper akses deklaratif berbasis konteks
  static MekaarColorTokens of(BuildContext context) {
    return Theme.of(context).extension<MekaarColorTokens>() ??
        (MekaarColors.isDarkContext(context) ? dark : light);
  }

  @override
  MekaarColorTokens copyWith({
    Color? surfaceCanvas,
    Color? surfaceCard,
    Color? surfaceElevated,
    Color? borderSubtle,
    Color? borderInteractive,
    Color? textPrimary,
    Color? textSecondary,
    Color? textMuted,
    Color? brandPrimary,
    Color? brandSecondary,
    Color? onBrandPrimary,
    Color? onBrandSecondary,
    Color? bubbleOutgoingBg,
    Color? bubbleOutgoingText,
    Color? bubbleIncomingBg,
    Color? bubbleIncomingText,
    Color? statusDangerBg,
    Color? statusDangerText,
  }) {
    return MekaarColorTokens(
      surfaceCanvas: surfaceCanvas ?? this.surfaceCanvas,
      surfaceCard: surfaceCard ?? this.surfaceCard,
      surfaceElevated: surfaceElevated ?? this.surfaceElevated,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      borderInteractive: borderInteractive ?? this.borderInteractive,
      textPrimary: textPrimary ?? this.textPrimary,
      textSecondary: textSecondary ?? this.textSecondary,
      textMuted: textMuted ?? this.textMuted,
      brandPrimary: brandPrimary ?? this.brandPrimary,
      brandSecondary: brandSecondary ?? this.brandSecondary,
      onBrandPrimary: onBrandPrimary ?? this.onBrandPrimary,
      onBrandSecondary: onBrandSecondary ?? this.onBrandSecondary,
      bubbleOutgoingBg: bubbleOutgoingBg ?? this.bubbleOutgoingBg,
      bubbleOutgoingText: bubbleOutgoingText ?? this.bubbleOutgoingText,
      bubbleIncomingBg: bubbleIncomingBg ?? this.bubbleIncomingBg,
      bubbleIncomingText: bubbleIncomingText ?? this.bubbleIncomingText,
      statusDangerBg: statusDangerBg ?? this.statusDangerBg,
      statusDangerText: statusDangerText ?? this.statusDangerText,
    );
  }

  @override
  MekaarColorTokens lerp(ThemeExtension<MekaarColorTokens>? other, double t) {
    if (other is! MekaarColorTokens) return this;
    return MekaarColorTokens(
      surfaceCanvas: Color.lerp(surfaceCanvas, other.surfaceCanvas, t)!,
      surfaceCard: Color.lerp(surfaceCard, other.surfaceCard, t)!,
      surfaceElevated: Color.lerp(surfaceElevated, other.surfaceElevated, t)!,
      borderSubtle: Color.lerp(borderSubtle, other.borderSubtle, t)!,
      borderInteractive:
          Color.lerp(borderInteractive, other.borderInteractive, t)!,
      textPrimary: Color.lerp(textPrimary, other.textPrimary, t)!,
      textSecondary: Color.lerp(textSecondary, other.textSecondary, t)!,
      textMuted: Color.lerp(textMuted, other.textMuted, t)!,
      brandPrimary: Color.lerp(brandPrimary, other.brandPrimary, t)!,
      brandSecondary: Color.lerp(brandSecondary, other.brandSecondary, t)!,
      onBrandPrimary: Color.lerp(onBrandPrimary, other.onBrandPrimary, t)!,
      onBrandSecondary:
          Color.lerp(onBrandSecondary, other.onBrandSecondary, t)!,
      bubbleOutgoingBg:
          Color.lerp(bubbleOutgoingBg, other.bubbleOutgoingBg, t)!,
      bubbleOutgoingText:
          Color.lerp(bubbleOutgoingText, other.bubbleOutgoingText, t)!,
      bubbleIncomingBg:
          Color.lerp(bubbleIncomingBg, other.bubbleIncomingBg, t)!,
      bubbleIncomingText:
          Color.lerp(bubbleIncomingText, other.bubbleIncomingText, t)!,
      statusDangerBg: Color.lerp(statusDangerBg, other.statusDangerBg, t)!,
      statusDangerText:
          Color.lerp(statusDangerText, other.statusDangerText, t)!,
    );
  }
}

class MekaarGradients {
  MekaarGradients._();

  static const LinearGradient canvasDark = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [AppColors.darkBlue, AppColors.darkBlue],
  );

  static const LinearGradient canvasLight = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [AppColors.lightBlue, AppColors.lightBlue],
  );

  static const LinearGradient canvasSos = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [AppColors.sosDeep, AppColors.sosCoral],
  );

  static const LinearGradient incomingBubble = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [MekaarColors.purple, MekaarColors.purpleLight],
  );

  static const LinearGradient coral = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [AppColors.sosCoral, Color(0xFFFFA07A)],
  );

  static const LinearGradient teal = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [AppColors.safeTeal, Color(0xFF5EEAD4)],
  );
}
