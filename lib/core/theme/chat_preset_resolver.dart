import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import '../../data/models/chat_theme_model.dart';
import '../constants/colors.dart';
import '../constants/comic_theme_tokens.dart';
import '../constants/mecha_theme_tokens.dart';
import '../constants/pixel_theme_tokens.dart';

/// Tipe animasi masuk signature per preset tema.
enum EntranceType {
  neumorphismSoft,
  glassmorphismBlur,
  pixelGlitchStep,
  isometricSnap,
  retroY2KHeaderFirst,
  swissRevealHorizontal,
  solarpunkGrowth,
  neonFlickerGlow,
  comicPopElastic,
  mekaarFadeSlide,
  dynamicTimeFadeSlide,
  fireflySlowGlow,
  diaryWritingSlideLeft,
  mechaTacticalSnap,
}

/// Spec animasi masuk gelembung pesan per preset tema.
class BubbleEntranceSpec {
  final Duration duration;
  final Curve curve;
  final EntranceType type;

  const BubbleEntranceSpec({
    required this.duration,
    required this.curve,
    required this.type,
  });
}

/// Tipe ekor gelembung chat sesuai spesifikasi visual 7 tema MEKAAR.
enum BubbleTailType {
  none,
  swoopTop, // Mekaar Core: Ekor segitiga di sudut atas
  comicBeakBottom, // Comic Art: Paruh komik di sudut bawah ber-outline ganda
  neuroNotchBottom, // Neuro UI: Notch sudut lancip di sudut bawah
  mechaChamfer, // Mecha Style: Sayap chamfered tanpa ekor konvensional
  pixelVoxelBottom, // Pixel Craft: Kubus voxel 5x5px menonjol di sudut bawah
  candyTeardropTop, // Candy Pop: Setengah lingkaran teardrop 10x10px di sudut atas
  solarLeafBottom, // Solar Punk: Tangkai daun segitiga 9x9px miring ber-border 1px
}

/// Tipe bentuk / clipping gelembung pesan.
enum BubbleShapeType {
  roundedPill, // Mekaar Core
  comicBox, // Comic Art (12px rounded outline tebal)
  neuroClay, // Neuro UI (16px rounded surface)
  mechaChamfered, // Mecha Style (Potongan miring chamfer apex 12px)
  pixelSteppedVoxel, // Pixel Craft (Potongan bertingkat 2-step voxel 4px/8px)
  candyRounded, // Candy Pop (18px rounded)
  solarLeafBox, // Solar Punk (16px rounded mist/sage)
}

/// Border bevel 3D untuk blok Voxel Minecraft.
class VoxelBevelBorder {
  final Color highlightColor; // Sisi atas dan kiri
  final Color shadowColor; // Sisi bawah dan kanan
  final double width;

  const VoxelBevelBorder({
    required this.highlightColor,
    required this.shadowColor,
    this.width = 3.0,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VoxelBevelBorder &&
          runtimeType == other.runtimeType &&
          highlightColor == other.highlightColor &&
          shadowColor == other.shadowColor &&
          width == other.width;

  @override
  int get hashCode => Object.hash(highlightColor, shadowColor, width);
}

/// Spec styling lengkap untuk gelembung chat (termasuk Tipografi).
class ChatBubbleSpec {
  final Color backgroundColor;
  final Gradient? gradient;
  final Border? border;
  final BorderRadius borderRadius;
  final List<BoxShadow>? boxShadow;
  final Color textColor;
  final String? fontFamily;
  final TextStyle textStyle;
  final Widget? headerWidget;
  final BubbleTailType tailType;
  final BubbleShapeType shapeType;
  final VoxelBevelBorder? voxelBevel;
  final Color? accentVerticalBorderColor;
  final double? accentVerticalBorderWidth;
  final bool hasInsetDeboss;
  final Color? debossDarkColor;
  final Color? debossLightColor;
  final EdgeInsets bubbleMargin;
  final EdgeInsets contentPadding;
  final Color? contentScrimColor;
  final bool isDeleted;

  const ChatBubbleSpec({
    required this.backgroundColor,
    this.gradient,
    this.border,
    required this.borderRadius,
    this.boxShadow,
    required this.textColor,
    this.fontFamily,
    required this.textStyle,
    this.headerWidget,
    this.tailType = BubbleTailType.none,
    this.shapeType = BubbleShapeType.roundedPill,
    this.voxelBevel,
    this.accentVerticalBorderColor,
    this.accentVerticalBorderWidth,
    this.hasInsetDeboss = false,
    this.debossDarkColor,
    this.debossLightColor,
    this.bubbleMargin = EdgeInsets.zero,
    this.contentPadding = const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
    this.contentScrimColor,
    this.isDeleted = false,
  });

  ChatBubbleSpec copyWith({
    Color? backgroundColor,
    Gradient? gradient,
    Border? border,
    BorderRadius? borderRadius,
    List<BoxShadow>? boxShadow,
    Color? textColor,
    String? fontFamily,
    TextStyle? textStyle,
    Widget? headerWidget,
    BubbleTailType? tailType,
    BubbleShapeType? shapeType,
    VoxelBevelBorder? voxelBevel,
    Color? accentVerticalBorderColor,
    double? accentVerticalBorderWidth,
    bool? hasInsetDeboss,
    Color? debossDarkColor,
    Color? debossLightColor,
    EdgeInsets? bubbleMargin,
    EdgeInsets? contentPadding,
    Color? contentScrimColor,
    bool? isDeleted,
  }) {
    return ChatBubbleSpec(
      backgroundColor: backgroundColor ?? this.backgroundColor,
      gradient: gradient ?? this.gradient,
      border: border ?? this.border,
      borderRadius: borderRadius ?? this.borderRadius,
      boxShadow: boxShadow ?? this.boxShadow,
      textColor: textColor ?? this.textColor,
      fontFamily: fontFamily ?? this.fontFamily,
      textStyle: textStyle ?? this.textStyle,
      headerWidget: headerWidget ?? this.headerWidget,
      tailType: tailType ?? this.tailType,
      shapeType: shapeType ?? this.shapeType,
      voxelBevel: voxelBevel ?? this.voxelBevel,
      accentVerticalBorderColor:
          accentVerticalBorderColor ?? this.accentVerticalBorderColor,
      accentVerticalBorderWidth:
          accentVerticalBorderWidth ?? this.accentVerticalBorderWidth,
      hasInsetDeboss: hasInsetDeboss ?? this.hasInsetDeboss,
      debossDarkColor: debossDarkColor ?? this.debossDarkColor,
      debossLightColor: debossLightColor ?? this.debossLightColor,
      bubbleMargin: bubbleMargin ?? this.bubbleMargin,
      contentPadding: contentPadding ?? this.contentPadding,
      contentScrimColor: contentScrimColor ?? this.contentScrimColor,
      isDeleted: isDeleted ?? this.isDeleted,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ChatBubbleSpec &&
          runtimeType == other.runtimeType &&
          backgroundColor == other.backgroundColor &&
          gradient == other.gradient &&
          border == other.border &&
          borderRadius == other.borderRadius &&
          listEquals(boxShadow, other.boxShadow) &&
          textColor == other.textColor &&
          fontFamily == other.fontFamily &&
          textStyle == other.textStyle &&
          headerWidget?.runtimeType == other.headerWidget?.runtimeType &&
          headerWidget?.key == other.headerWidget?.key &&
          tailType == other.tailType &&
          shapeType == other.shapeType &&
          voxelBevel == other.voxelBevel &&
          accentVerticalBorderColor == other.accentVerticalBorderColor &&
          accentVerticalBorderWidth == other.accentVerticalBorderWidth &&
          hasInsetDeboss == other.hasInsetDeboss &&
          debossDarkColor == other.debossDarkColor &&
          debossLightColor == other.debossLightColor &&
          bubbleMargin == other.bubbleMargin &&
          contentPadding == other.contentPadding &&
          contentScrimColor == other.contentScrimColor;

  @override
  int get hashCode => Object.hashAll([
        backgroundColor,
        gradient,
        border,
        borderRadius,
        boxShadow == null ? null : Object.hashAll(boxShadow!),
        textColor,
        fontFamily,
        textStyle,
        headerWidget?.runtimeType,
        headerWidget?.key,
        tailType,
        shapeType,
        voxelBevel,
        accentVerticalBorderColor,
        accentVerticalBorderWidth,
        hasInsetDeboss,
        debossDarkColor,
        debossLightColor,
        bubbleMargin,
        contentPadding,
        contentScrimColor,
      ]);
}

/// Spec styling lengkap untuk seluruh komponen UI Chat Room (AppBar, Composer, Buttons, Dividers, Badges).
class ChatRoomThemeSpec {
  final ChatThemePreset preset;
  final Color primaryAccentColor;
  final Color secondaryAccentColor;
  final Color iconColor;
  final Color textColor;
  final Color subtitleColor;
  final Border? glassBorder;
  final Color? glassBackgroundColor;

  bool get isComic => ChatPresetResolver.isComicPreset(preset);
  bool get isMecha => ChatPresetResolver.isMechaPreset(preset);
  bool get isPixel => ChatPresetResolver.isPixelPreset(preset);
  bool get isNeuro => ChatPresetResolver.isNeuroPreset(preset);
  bool get isCandy => ChatPresetResolver.isCandyPreset(preset);
  bool get isEco => ChatPresetResolver.isEcoPreset(preset);

  const ChatRoomThemeSpec({
    this.preset = ChatThemePreset.mekaar,
    required this.primaryAccentColor,
    required this.secondaryAccentColor,
    required this.iconColor,
    required this.textColor,
    required this.subtitleColor,
    this.glassBorder,
    this.glassBackgroundColor,
  });
}

/// Resolver tersentralisasi untuk 7 Preset Tema Chat Mekaar (Adaptif Light & Dark).
class ChatPresetResolver {
  ChatPresetResolver._();

  /// Mengembalikan `true` bila [preset] menggunakan sistem visual Comic v2.
  static bool isComicPreset(ChatThemePreset preset) =>
      preset == ChatThemePreset.comic ||
      preset == ChatThemePreset.comicPopArt ||
      preset == ChatThemePreset.diary;

  /// Mengembalikan `true` bila preferensi aktif memakai tema Comic v2.
  /// Hanya membaca preset: dipakai komponen ruang (header, komposer, chip, kartu).
  static bool isComicPreference(ChatThemePreference pref) =>
      isComicPreset(pref.preset);

  /// Bahasa Comic pada bentuk bubble: preset ATAU pilihan bentuk bubble.
  /// Hanya untuk bubble teks/media/album/video.
  static bool isComicBubbleStyle(ChatThemePreference pref) =>
      isComicPreset(pref.preset) ||
      pref.bubbleStyle == ChatBubbleStyle.playfulOutlined;

  /// Mengembalikan `true` bila [preset] menggunakan sistem visual Mecha.
  static bool isMechaPreset(ChatThemePreset preset) =>
      preset == ChatThemePreset.mecha ||
      preset == ChatThemePreset.glass ||
      preset == ChatThemePreset.glassmorphism ||
      preset == ChatThemePreset.fireflyNight;

  /// Mengembalikan `true` bila preferensi aktif memakai tema Mecha.
  /// Hanya membaca preset: dipakai komponen ruang (header, komposer, chip, kartu).
  static bool isMechaPreference(ChatThemePreference pref) =>
      isMechaPreset(pref.preset);

  /// Bahasa Mecha pada bentuk bubble: preset ATAU pilihan bentuk bubble.
  /// Hanya untuk bubble teks/media/album/video.
  static bool isMechaBubbleStyle(ChatThemePreference pref) =>
      isMechaPreset(pref.preset) ||
      pref.bubbleStyle == ChatBubbleStyle.mechaChamfer ||
      pref.bubbleStyle == ChatBubbleStyle.glassmorphism;

  /// Mengembalikan `true` bila [preset] menggunakan sistem visual Pixel Cozy.
  static bool isPixelPreset(ChatThemePreset preset) =>
      preset == ChatThemePreset.pixel ||
      preset == ChatThemePreset.pixelGarden ||
      preset == ChatThemePreset.retroWave ||
      preset == ChatThemePreset.retroY2K;

  /// Mengembalikan `true` bila preferensi aktif memakai tema Pixel Cozy.
  /// Hanya membaca preset: dipakai komponen ruang (header, komposer, chip, kartu).
  static bool isPixelPreference(ChatThemePreference pref) =>
      isPixelPreset(pref.preset);

  /// Bahasa Pixel pada bentuk bubble: preset ATAU pilihan bentuk bubble.
  /// Hanya untuk bubble teks/media/album/video.
  static bool isPixelBubbleStyle(ChatThemePreference pref) =>
      isPixelPreset(pref.preset) ||
      pref.bubbleStyle == ChatBubbleStyle.pixelGardenStyle;

  /// Mengembalikan `true` bila [preset] menggunakan sistem visual Neuro.
  static bool isNeuroPreset(ChatThemePreset preset) =>
      preset == ChatThemePreset.neuro ||
      preset == ChatThemePreset.neumorphism;

  /// Mengembalikan `true` bila [preset] menggunakan sistem visual Candy.
  static bool isCandyPreset(ChatThemePreset preset) =>
      preset == ChatThemePreset.candy ||
      preset == ChatThemePreset.candyPop ||
      preset == ChatThemePreset.isometric3d;

  /// Mengembalikan `true` bila [preset] menggunakan sistem visual Eco/Solarpunk.
  static bool isEcoPreset(ChatThemePreset preset) =>
      preset == ChatThemePreset.eco ||
      preset == ChatThemePreset.solarpunk;

  /// Preferensi kanonik sebuah preset tanpa kustomisasi pengguna (warna bubble,
  /// bentuk bubble, ukuran/jenis font). Dipakai komponen non-bubble (mis. kartu
  /// panggilan) agar tidak terpengaruh kustomisasi lokal bubble.
  static ChatThemePreference presetOnlyPreference(ChatThemePreference pref) {
    final p = pref.preset;
    final ChatThemePreference base;
    if (isComicPreset(p)) {
      base = ChatThemePreference.comic;
    } else if (isMechaPreset(p)) {
      base = ChatThemePreference.mecha;
    } else if (p == ChatThemePreset.neuro ||
        p == ChatThemePreset.neumorphism ||
        p == ChatThemePreset.neonDreams ||
        p == ChatThemePreset.neonCyberpunk) {
      base = ChatThemePreference.neuro;
    } else if (p == ChatThemePreset.pixel ||
        p == ChatThemePreset.pixelGarden ||
        p == ChatThemePreset.retroWave ||
        p == ChatThemePreset.retroY2K) {
      base = ChatThemePreference.pixel;
    } else if (p == ChatThemePreset.candy ||
        p == ChatThemePreset.candyPop ||
        p == ChatThemePreset.isometric3d) {
      base = ChatThemePreference.candy;
    } else if (p == ChatThemePreset.eco || p == ChatThemePreset.solarpunk) {
      base = ChatThemePreference.eco;
    } else {
      base = ChatThemePreference.mekaar;
    }
    return base.copyWith(preset: p);
  }

  /// Mendapatkan spesifikasi animasi masuk signature untuk preset tema yang dipilih.
  static BubbleEntranceSpec getEntranceAnimation(ChatThemePreset preset) {
    switch (preset) {
      case ChatThemePreset.neuro:
      case ChatThemePreset.neumorphism:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          type: EntranceType.neumorphismSoft,
        );
      case ChatThemePreset.mecha:
      case ChatThemePreset.glass:
      case ChatThemePreset.glassmorphism:
      case ChatThemePreset.fireflyNight:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          type: EntranceType.mechaTacticalSnap,
        );
      case ChatThemePreset.pixel:
      case ChatThemePreset.pixelGarden:
      case ChatThemePreset.retroWave:
      case ChatThemePreset.retroY2K:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 180),
          curve: Curves.easeOut,
          type: EntranceType.pixelGlitchStep,
        );
      case ChatThemePreset.candy:
      case ChatThemePreset.candyPop:
      case ChatThemePreset.isometric3d:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 280),
          curve: Curves.elasticOut,
          type: EntranceType.comicPopElastic,
        );
      case ChatThemePreset.comic:
      case ChatThemePreset.comicPopArt:
      case ChatThemePreset.diary:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 280),
          curve: Curves.elasticOut,
          type: EntranceType.comicPopElastic,
        );
      case ChatThemePreset.eco:
      case ChatThemePreset.solarpunk:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 320),
          curve: Curves.elasticOut,
          type: EntranceType.solarpunkGrowth,
        );
      case ChatThemePreset.neonDreams:
      case ChatThemePreset.neonCyberpunk:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 200),
          curve: Curves.linear,
          type: EntranceType.neonFlickerGlow,
        );
      case ChatThemePreset.monoVibe:
      case ChatThemePreset.swissMinimalist:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 150),
          curve: Curves.easeInOutQuart,
          type: EntranceType.swissRevealHorizontal,
        );
      case ChatThemePreset.mekaar:
      case ChatThemePreset.dynamicTime:
      case ChatThemePreset.custom:
        return const BubbleEntranceSpec(
          duration: Duration(milliseconds: 200),
          curve: Curves.easeOut,
          type: EntranceType.mekaarFadeSlide,
        );
    }
  }

  /// Mendapatkan spesifikasi visual gelembung obrolan berdasarkan preferensi & posisi (pengirim/penerima).
  static ChatBubbleSpec getBubbleSpec(
    ChatThemePreference pref,
    BuildContext context, {
    required bool isMe,
    double baseFontSize = 16.0,
    String? fontFamily,
  }) {
    final baseSpec = _resolveBaseBubbleSpec(
      pref,
      context,
      isMe: isMe,
      baseFontSize: baseFontSize,
      fontFamily: fontFamily,
    );

    // Custom Bubble Color Override: preserves baseSpec shapeType, tailType, borderRadius,
    // borders, voxelBevel, inset deboss, margins, and paddings!
    if (pref.useCustomBubbleColors) {
      final hex1 = isMe ? pref.outgoingColor1 : pref.incomingColor1;
      final hex2 = isMe ? pref.outgoingColor2 : pref.incomingColor2;
      Color? parseHex(String? hex) {
        if (hex == null || hex.isEmpty) return null;
        try {
          final cleaned = hex.replaceAll('#', '').trim();
          final val = int.parse(cleaned, radix: 16);
          return Color(cleaned.length == 6 ? 0xFF000000 | val : val);
        } catch (_) {
          return null;
        }
      }
      final color1 = parseHex(hex1);
      final color2 = parseHex(hex2);

      if (color1 != null) {
        final isDark = MekaarColors.isDarkContext(context);
        final canvasBg = MekaarColors.backgroundOf(context);
        final resolved = MekaarColors.ensureContrastGradient(
          color1,
          color2,
          canvasBg: canvasBg,
          minContrast: 4.5,
        );
        final resolvedColor1 = resolved.color1;
        final resolvedColor2 = resolved.color2;
        final txtColor = resolved.ink;

        final gradient = resolvedColor2 != null
            ? LinearGradient(
                colors: [resolvedColor1, resolvedColor2],
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
              )
            : null;

        final isComicPanel = baseSpec.shapeType == BubbleShapeType.comicBox;
        return baseSpec.copyWith(
          backgroundColor: resolvedColor1,
          gradient: gradient,
          textColor: txtColor,
          textStyle: baseSpec.textStyle.copyWith(color: txtColor),
          contentScrimColor: resolved.contentScrim,
          boxShadow: isComicPanel
              ? baseSpec.boxShadow
              : [
                  BoxShadow(
                    color: resolvedColor1.withValues(alpha: isDark ? 0.3 : 0.15),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ],
        );
      }
    }

    return baseSpec;
  }

  /// Resolusi internal bentuk & gaya gelembung dasar menurut preset dan bubbleStyle.
  static ChatBubbleSpec _resolveBaseBubbleSpec(
    ChatThemePreference pref,
    BuildContext context, {
    required bool isMe,
    double baseFontSize = 16.0,
    String? fontFamily,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final fontSize = baseFontSize * pref.textScale;
    final activeFont = (fontFamily != null && fontFamily.isNotEmpty)
        ? fontFamily
        : pref.effectiveFontFamily;

    // Helper untuk meresolusi TextStyle sesuai skema font tema aktif atau kustomisasi mandiri
    TextStyle resolveTextStyle(Color textColor) {
      try {
        return GoogleFonts.getFont(
          activeFont,
          color: textColor,
          fontSize: fontSize,
          height: 1.4,
        );
      } catch (_) {
        return TextStyle(
          fontFamily: activeFont,
          color: textColor,
          fontSize: fontSize,
          height: 1.4,
        );
      }
    }



    // 1. Comic Pop Art / Buku Komik v2 (Corner Beak & Hard Comic Shadow)
    if (isComicBubbleStyle(pref)) {
      const r = Radius.circular(MekaarComicMetrics.bubbleRadius);
      final borderRad = isMe
          ? const BorderRadius.only(
              topLeft: r,
              topRight: r,
              bottomLeft: r,
              bottomRight: Radius.zero,
            )
          : const BorderRadius.only(
              topLeft: r,
              topRight: r,
              bottomLeft: Radius.zero,
              bottomRight: r,
            );

      final comic = MekaarComicPalette.fromBrightness(isDark: isDark);
      final txt = isMe ? comic.outgoingText : comic.incomingText;
      final bg = isMe ? comic.outgoingBg : comic.incomingBg;
      final borderClr = isMe ? comic.outgoingBorder : comic.incomingBorder;

      return ChatBubbleSpec(
        backgroundColor: bg,
        border: Border.all(
          color: borderClr,
          width: MekaarComicMetrics.borderWidth,
        ),
        borderRadius: borderRad,
        boxShadow: [
          BoxShadow(
            color: comic.hardShadow,
            offset: MekaarComicMetrics.shadowOffset,
            blurRadius: 0,
          ),
        ],
        textColor: txt,
        textStyle: resolveTextStyle(txt),
        tailType: BubbleTailType.comicBeakBottom,
        shapeType: BubbleShapeType.comicBox,
        bubbleMargin: isMe
            ? const EdgeInsets.only(right: 10)
            : const EdgeInsets.only(left: 10),
      );
    }

    // 2. Neuro / Neumorphism Soft UI (Corner Notch & Dual Clay Shadows)
    if (pref.preset == ChatThemePreset.neuro ||
        pref.preset == ChatThemePreset.neumorphism ||
        pref.bubbleStyle == ChatBubbleStyle.neumorphicSoft) {
      final borderRad = isMe
          ? const BorderRadius.only(
              topLeft: Radius.circular(16),
              topRight: Radius.circular(16),
              bottomLeft: Radius.circular(16),
              bottomRight: Radius.zero,
            )
          : const BorderRadius.only(
              topLeft: Radius.circular(16),
              topRight: Radius.circular(16),
              bottomLeft: Radius.zero,
              bottomRight: Radius.circular(16),
            );

      if (isDark) {
        if (isMe) {
          const txt = Color(0xFF67E8F9);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFF2B3342),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0xFF191D24),
                offset: Offset(2, 2),
                blurRadius: 6,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.neuroNotchBottom,
            shapeType: BubbleShapeType.neuroClay,
            hasInsetDeboss: true,
            debossDarkColor: const Color(0xFF1B202A),
            debossLightColor: const Color(0xFF3B465A),
            bubbleMargin: const EdgeInsets.only(right: 10),
          );
        } else {
          const txt = Color(0xFFE2E8F0);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFF242933),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0xFF191D24),
                offset: Offset(4, 4),
                blurRadius: 8,
              ),
              BoxShadow(
                color: Color(0xFF2F3542),
                offset: Offset(-3, -3),
                blurRadius: 8,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.neuroNotchBottom,
            shapeType: BubbleShapeType.neuroClay,
            bubbleMargin: const EdgeInsets.only(left: 10),
          );
        }
      } else {
        if (isMe) {
          const txt = Color(0xFF0369A1);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFFD8E2EC),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0xFFCBD5E1),
                offset: Offset(2, 2),
                blurRadius: 6,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.neuroNotchBottom,
            shapeType: BubbleShapeType.neuroClay,
            hasInsetDeboss: true,
            debossDarkColor: const Color(0xFFB8C4D2),
            debossLightColor: const Color(0xFFF8FFFF),
            bubbleMargin: const EdgeInsets.only(right: 10),
          );
        } else {
          const txt = Color(0xFF1E293B);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFFE2E8F0),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0xFFC8D0DA),
                offset: Offset(4, 4),
                blurRadius: 8,
              ),
              BoxShadow(
                color: Color(0xFFFCFFFF),
                offset: Offset(-4, -4),
                blurRadius: 8,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.neuroNotchBottom,
            shapeType: BubbleShapeType.neuroClay,
            bubbleMargin: const EdgeInsets.only(left: 10),
          );
        }
      }
    }

    // 3. Mecha Style (Panel Armor Chamfer Asimetris Tanpa Paruh)
    if (isMechaBubbleStyle(pref)) {
      const padding = EdgeInsets.symmetric(horizontal: 14, vertical: 9);

      if (isMe) {
        if (isDark) {
          const txt = MechaThemeTokens.navyText;
          return ChatBubbleSpec(
            backgroundColor: MechaThemeTokens.armorWhite,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(12),
              topRight: Radius.circular(12),
              bottomLeft: Radius.circular(12),
              bottomRight: Radius.circular(0),
            ),
            border: Border.all(
              color: MechaThemeTokens.armorWhite,
              width: 1,
            ),
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.mechaChamfer,
            shapeType: BubbleShapeType.mechaChamfered,
            contentPadding: padding,
          );
        } else {
          const txt = Colors.white;
          return ChatBubbleSpec(
            backgroundColor: MechaThemeTokens.navy,
            borderRadius: const BorderRadius.only(
              topLeft: Radius.circular(12),
              topRight: Radius.circular(12),
              bottomLeft: Radius.circular(12),
              bottomRight: Radius.circular(0),
            ),
            border: Border.all(
              color: MechaThemeTokens.navy,
              width: 1,
            ),
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.mechaChamfer,
            shapeType: BubbleShapeType.mechaChamfered,
            contentPadding: padding,
          );
        }
      }

      if (isDark) {
        const txt = MechaThemeTokens.incomingDarkText;
        return ChatBubbleSpec(
          backgroundColor: MechaThemeTokens.incomingDarkBg,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(0),
            topRight: Radius.circular(12),
            bottomLeft: Radius.circular(12),
            bottomRight: Radius.circular(12),
          ),
          border: Border.all(
            color: MechaThemeTokens.slateFrame,
            width: 1,
          ),
          textColor: txt,
          textStyle: resolveTextStyle(txt),
          tailType: BubbleTailType.mechaChamfer,
          shapeType: BubbleShapeType.mechaChamfered,
          contentPadding: padding,
        );
      } else {
        const txt = MechaThemeTokens.navyText;
        return ChatBubbleSpec(
          backgroundColor: MechaThemeTokens.armorWhite,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(0),
            topRight: Radius.circular(12),
            bottomLeft: Radius.circular(12),
            bottomRight: Radius.circular(12),
          ),
          border: Border.all(
            color: MechaThemeTokens.navy,
            width: 1,
          ),
          textColor: txt,
          textStyle: resolveTextStyle(txt),
          tailType: BubbleTailType.mechaChamfer,
          shapeType: BubbleShapeType.mechaChamfered,
          contentPadding: padding,
        );
      }
    }

    // 4. Pixel Cozy Retro Voxel (Plum, Peach, Terracotta, Cream, Sage)
    if (isPixelBubbleStyle(pref)) {
      if (isDark) {
        if (isMe) {
          const txt = PixelThemeTokens.plum;
          return ChatBubbleSpec(
            backgroundColor: PixelThemeTokens.sage,
            border: Border.all(
              color: PixelThemeTokens.plum,
              width: PixelThemeTokens.borderWidth,
            ),
            borderRadius: BorderRadius.zero,
            boxShadow: const [
              BoxShadow(
                color: PixelThemeTokens.shadowDark,
                offset: Offset(0, 3),
                blurRadius: 0,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.pixelVoxelBottom,
            shapeType: BubbleShapeType.pixelSteppedVoxel,
            voxelBevel: const VoxelBevelBorder(
              highlightColor: PixelThemeTokens.sageHi,
              shadowColor: PixelThemeTokens.sageLo,
              width: PixelThemeTokens.bevelBandWidth,
            ),
            bubbleMargin: const EdgeInsets.only(right: 8),
          );
        } else {
          const txt = PixelThemeTokens.cream;
          return ChatBubbleSpec(
            backgroundColor: PixelThemeTokens.plumMid,
            border: Border.all(
              color: PixelThemeTokens.peach,
              width: PixelThemeTokens.borderWidth,
            ),
            borderRadius: BorderRadius.zero,
            boxShadow: const [
              BoxShadow(
                color: PixelThemeTokens.shadowDark,
                offset: Offset(0, 3),
                blurRadius: 0,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.pixelVoxelBottom,
            shapeType: BubbleShapeType.pixelSteppedVoxel,
            voxelBevel: const VoxelBevelBorder(
              highlightColor: PixelThemeTokens.plumHi,
              shadowColor: PixelThemeTokens.plumDark,
              width: PixelThemeTokens.bevelBandWidth,
            ),
            bubbleMargin: const EdgeInsets.only(left: 8),
          );
        }
      } else {
        if (isMe) {
          const txt = PixelThemeTokens.plum;
          return ChatBubbleSpec(
            backgroundColor: PixelThemeTokens.sage,
            border: Border.all(
              color: PixelThemeTokens.plum,
              width: PixelThemeTokens.borderWidth,
            ),
            borderRadius: BorderRadius.zero,
            boxShadow: const [
              BoxShadow(
                color: PixelThemeTokens.shadowLight,
                offset: Offset(0, 3),
                blurRadius: 0,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.pixelVoxelBottom,
            shapeType: BubbleShapeType.pixelSteppedVoxel,
            voxelBevel: const VoxelBevelBorder(
              highlightColor: PixelThemeTokens.sageHi,
              shadowColor: PixelThemeTokens.sageLo,
              width: PixelThemeTokens.bevelBandWidth,
            ),
            bubbleMargin: const EdgeInsets.only(right: 8),
          );
        } else {
          const txt = PixelThemeTokens.plum;
          return ChatBubbleSpec(
            backgroundColor: PixelThemeTokens.cream,
            border: Border.all(
              color: PixelThemeTokens.plum,
              width: PixelThemeTokens.borderWidth,
            ),
            borderRadius: BorderRadius.zero,
            boxShadow: const [
              BoxShadow(
                color: PixelThemeTokens.shadowLight,
                offset: Offset(0, 3),
                blurRadius: 0,
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.pixelVoxelBottom,
            shapeType: BubbleShapeType.pixelSteppedVoxel,
            voxelBevel: const VoxelBevelBorder(
              highlightColor: Colors.white,
              shadowColor: PixelThemeTokens.peach,
              width: PixelThemeTokens.bevelBandWidth,
            ),
            bubbleMargin: const EdgeInsets.only(left: 8),
          );
        }
      }
    }

    // 5. Candy Pop (Playful & Top Teardrop Half-Circle Ear)
    if (pref.preset == ChatThemePreset.candy ||
        pref.preset == ChatThemePreset.candyPop ||
        pref.preset == ChatThemePreset.isometric3d ||
        pref.bubbleStyle == ChatBubbleStyle.classicRounded ||
        pref.bubbleStyle == ChatBubbleStyle.isometric3D) {
      final borderRad = isMe
          ? const BorderRadius.only(
              topLeft: Radius.circular(18),
              topRight: Radius.zero,
              bottomLeft: Radius.circular(18),
              bottomRight: Radius.circular(18),
            )
          : const BorderRadius.only(
              topLeft: Radius.zero,
              topRight: Radius.circular(18),
              bottomLeft: Radius.circular(18),
              bottomRight: Radius.circular(18),
            );

      if (isDark) {
        if (isMe) {
          const txt = Colors.white;
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFFDB2777),
            gradient: const LinearGradient(
              colors: [Color(0xFFDB2777), Color(0xFFE11D48)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x40DB2777),
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.candyTeardropTop,
            shapeType: BubbleShapeType.candyRounded,
            bubbleMargin: const EdgeInsets.only(right: 8),
          );
        } else {
          const txt = Color(0xFFFCE7F3);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFF381E35), // Sweet Berry Blackcurrant
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x35000000),
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.candyTeardropTop,
            shapeType: BubbleShapeType.candyRounded,
            bubbleMargin: const EdgeInsets.only(left: 8),
          );
        }
      } else {
        if (isMe) {
          final txt = MekaarColors.pickContrastingInk(
            const Color(0xFFF472B6),
            const Color(0xFFFB7185),
          );
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFFF472B6),
            gradient: const LinearGradient(
              colors: [Color(0xFFF472B6), Color(0xFFFB7185)],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x35FB7185),
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.candyTeardropTop,
            shapeType: BubbleShapeType.candyRounded,
            bubbleMargin: const EdgeInsets.only(right: 8),
          );
        } else {
          const txt = Color(0xFF831843);
          return ChatBubbleSpec(
            backgroundColor: Colors.white,
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x25F472B6),
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.candyTeardropTop,
            shapeType: BubbleShapeType.candyRounded,
            bubbleMargin: const EdgeInsets.only(left: 8),
          );
        }
      }
    }

    // 6. Eco / Solarpunk (Calm Nature Kit & Leaf Stem Triangle)
    if (pref.preset == ChatThemePreset.eco ||
        pref.preset == ChatThemePreset.solarpunk ||
        pref.bubbleStyle == ChatBubbleStyle.solarpunkLeaf) {
      final borderRad = isMe
          ? const BorderRadius.only(
              topLeft: Radius.circular(16),
              topRight: Radius.circular(16),
              bottomLeft: Radius.circular(16),
              bottomRight: Radius.zero,
            )
          : const BorderRadius.only(
              topLeft: Radius.circular(16),
              topRight: Radius.circular(16),
              bottomLeft: Radius.zero,
              bottomRight: Radius.circular(16),
            );

      if (isDark) {
        if (isMe) {
          const txt = Color(0xFFF4EFE8);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFF344837), // Muted Moss
            border: Border.all(color: const Color(0xFF4A634E), width: 1.0),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x40000000),
                blurRadius: 12,
                offset: Offset(0, 3),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.solarLeafBottom,
            shapeType: BubbleShapeType.solarLeafBox,
            bubbleMargin: const EdgeInsets.only(right: 8),
          );
        } else {
          const txt = Color(0xFFE8EFE8);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFF202D23), // Forest Earth
            border: Border.all(color: const Color(0xFF2F4233), width: 1.0),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x35000000),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.solarLeafBottom,
            shapeType: BubbleShapeType.solarLeafBox,
            bubbleMargin: const EdgeInsets.only(left: 8),
          );
        }
      } else {
        if (isMe) {
          const txt = Color(0xFFF4EFE8);
          return ChatBubbleSpec(
            backgroundColor: const Color(0xFF4A5E4D), // Deep Sage Green
            border: Border.all(color: const Color(0xFF5A6D5D), width: 1.0),
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x286B7F6E),
                blurRadius: 10,
                offset: Offset(0, 3),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.solarLeafBottom,
            shapeType: BubbleShapeType.solarLeafBox,
            bubbleMargin: const EdgeInsets.only(right: 8),
          );
        } else {
          const txt = Color(0xFF2D3A2F);
          return ChatBubbleSpec(
            backgroundColor: Colors.white,
            border: Border.all(color: const Color(0xFFD9E1D9), width: 1.0), // Mist border
            borderRadius: borderRad,
            boxShadow: const [
              BoxShadow(
                color: Color(0x146B7F6E),
                blurRadius: 8,
                offset: Offset(0, 2),
              ),
            ],
            textColor: txt,
            textStyle: resolveTextStyle(txt),
            tailType: BubbleTailType.solarLeafBottom,
            shapeType: BubbleShapeType.solarLeafBox,
            bubbleMargin: const EdgeInsets.only(left: 8),
          );
        }
      }
    }

    // 7. MEKAAR Core Theme (Default Fallback & Top-Corner Swoop)
    final mekaarBorderRad = isMe
        ? const BorderRadius.only(
            topLeft: Radius.circular(14),
            topRight: Radius.zero,
            bottomLeft: Radius.circular(14),
            bottomRight: Radius.circular(14),
          )
        : const BorderRadius.only(
            topLeft: Radius.zero,
            topRight: Radius.circular(14),
            bottomLeft: Radius.circular(14),
            bottomRight: Radius.circular(14),
          );

    if (isDark) {
      if (isMe) {
        return ChatBubbleSpec(
          backgroundColor: const Color(0xFF0369A1),
          borderRadius: mekaarBorderRad,
          border: Border.all(color: const Color(0xFF075985), width: 1.0),
          textColor: Colors.white,
          fontFamily: activeFont,
          textStyle: resolveTextStyle(Colors.white),
          tailType: BubbleTailType.swoopTop,
          shapeType: BubbleShapeType.roundedPill,
          bubbleMargin: const EdgeInsets.only(right: 8),
        );
      } else {
        return ChatBubbleSpec(
          backgroundColor: const Color(0xFF1E293B),
          borderRadius: mekaarBorderRad,
          border: Border.all(color: const Color(0xFF334155), width: 1.0),
          textColor: const Color(0xFFF1F5F9),
          fontFamily: activeFont,
          textStyle: resolveTextStyle(const Color(0xFFF1F5F9)),
          tailType: BubbleTailType.swoopTop,
          shapeType: BubbleShapeType.roundedPill,
          bubbleMargin: const EdgeInsets.only(left: 8),
        );
      }
    } else {
      if (isMe) {
        return ChatBubbleSpec(
          backgroundColor: AppColors.blue,
          borderRadius: mekaarBorderRad,
          boxShadow: [
            BoxShadow(
              color: AppColors.blue.withValues(alpha: 0.25),
              blurRadius: 3,
              offset: const Offset(0, 1),
            ),
          ],
          textColor: Colors.white,
          fontFamily: activeFont,
          textStyle: resolveTextStyle(Colors.white),
          tailType: BubbleTailType.swoopTop,
          shapeType: BubbleShapeType.roundedPill,
          bubbleMargin: const EdgeInsets.only(right: 8),
        );
      } else {
        return ChatBubbleSpec(
          backgroundColor: Colors.white,
          borderRadius: mekaarBorderRad,
          boxShadow: const [
            BoxShadow(
              color: Color(0x14000000),
              blurRadius: 3,
              offset: Offset(0, 1),
            ),
          ],
          textColor: const Color(0xFF0F172A),
          fontFamily: activeFont,
          textStyle: resolveTextStyle(const Color(0xFF0F172A)),
          tailType: BubbleTailType.swoopTop,
          shapeType: BubbleShapeType.roundedPill,
          bubbleMargin: const EdgeInsets.only(left: 8),
        );
      }
    }
  }

  /// Menghitung warna latar efektif header frosted setelah komposit alpha di atas kanvas.
  static Color effectiveFrostedHeaderSurface(
    ChatRoomThemeSpec spec, {
    required bool isDark,
  }) {
    final canvasBg = isDark
        ? MekaarColors.backgroundDark
        : MekaarColors.background;
    final glassBg =
        spec.glassBackgroundColor ??
        (isDark ? MekaarColors.surface2Dark : Colors.white);
    return MekaarColors.compositeOver(glassBg, canvasBg);
  }

  /// Mendapatkan spesifikasi tema tersentralisasi untuk komponen chat room (AppBar, Composer, Buttons, Badges).
  static ChatRoomThemeSpec getRoomThemeSpec(
    ChatThemePreference pref,
    BuildContext context,
  ) {
    final raw = _resolveRawRoomThemeSpec(pref, context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final frostedSurface = effectiveFrostedHeaderSurface(raw, isDark: isDark);

    Color safeHeaderInk(Color candidate) {
      if (MekaarColors.contrastRatio(candidate, frostedSurface) >= 4.5) {
        return candidate;
      }
      return MekaarColors.pickContrastingInk(frostedSurface);
    }

    return ChatRoomThemeSpec(
      preset: raw.preset,
      primaryAccentColor: raw.primaryAccentColor,
      secondaryAccentColor: raw.secondaryAccentColor,
      iconColor: safeHeaderInk(raw.iconColor),
      textColor: safeHeaderInk(raw.textColor),
      subtitleColor: safeHeaderInk(raw.subtitleColor),
      glassBorder: raw.glassBorder,
      glassBackgroundColor: raw.glassBackgroundColor,
    );
  }

  static ChatRoomThemeSpec _resolveRawRoomThemeSpec(
    ChatThemePreference pref,
    BuildContext context,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final defaultPrimary = AppColors.blue;
    final defaultSecondary = isDark ? const Color(0xFF38BDF8) : MekaarColors.cyan;
    final defaultText = MekaarColors.textPrimaryOf(context);
    final defaultSubtitle = MekaarColors.textMutedOf(context);

    // Kustomisasi pengguna (warna/bentuk/font bubble) bersifat lokal: spesifikasi
    // ruang hanya mengikuti preset. Tidak ada jalur warna kustom di sini.

    // 1. Comic Pop Art / Buku Komik v2
    if (isComicPreference(pref)) {
      final comic = MekaarComicPalette.fromBrightness(isDark: isDark);
      return ChatRoomThemeSpec(
        preset: ChatThemePreset.comic,
        primaryAccentColor: comic.accentColor,
        secondaryAccentColor: comic.outgoingBorder,
        iconColor: isDark ? comic.accentColor : comic.mastheadText,
        textColor: comic.mastheadText,
        subtitleColor: comic.mastheadSubtitle,
        glassBorder: Border.all(
          color: comic.mastheadBorder,
          width: MekaarComicMetrics.mediaBorderWidth,
        ),
        glassBackgroundColor: comic.mastheadBg,
      );
    }

    // 2. Neuro / Neumorphism Soft UI
    if (pref.preset == ChatThemePreset.neuro ||
        pref.preset == ChatThemePreset.neumorphism) {
      final accent = isDark ? const Color(0xFF67E8F9) : const Color(0xFF0369A1);
      return ChatRoomThemeSpec(
        preset: pref.preset,
        primaryAccentColor: accent,
        secondaryAccentColor: const Color(0xFF64748B),
        iconColor: isDark ? Colors.white70 : const Color(0xFF334155),
        textColor: defaultText,
        subtitleColor: defaultSubtitle,
        glassBorder: Border.all(
          color: isDark ? Colors.white.withValues(alpha: 0.15) : const Color(0xFFCBD5E1),
          width: 1.2,
        ),
        glassBackgroundColor: isDark ? const Color(0x33242933) : const Color(0x33E2E8F0),
      );
    }

    // 3. Mecha Style (Putih Armor, Navy, Merah Aksen)
    if (isMechaPreference(pref)) {
      if (isDark) {
        return ChatRoomThemeSpec(
          preset: pref.preset,
          primaryAccentColor: MechaThemeTokens.redAccent,
          secondaryAccentColor: MechaThemeTokens.cyanHud,
          iconColor: MechaThemeTokens.armorWhite,
          textColor: MechaThemeTokens.armorWhite,
          subtitleColor: MechaThemeTokens.slateSoft,
          glassBorder: const Border(
            bottom: BorderSide(
              color: MechaThemeTokens.headerDividerDark,
              width: 1.2,
            ),
          ),
          glassBackgroundColor: MechaThemeTokens.headerDarkBg,
        );
      } else {
        return ChatRoomThemeSpec(
          preset: pref.preset,
          primaryAccentColor: MechaThemeTokens.redAccent,
          secondaryAccentColor: MechaThemeTokens.cyanLight,
          iconColor: MechaThemeTokens.navyText,
          textColor: MechaThemeTokens.navyText,
          subtitleColor: MechaThemeTokens.slateMuted,
          glassBorder: const Border(
            bottom: BorderSide(
              color: MechaThemeTokens.headerDividerLight,
              width: 1.2,
            ),
          ),
          glassBackgroundColor: MechaThemeTokens.headerLightBg,
        );
      }
    }

    // 4. Pixel Cozy Retro Voxel (Plum, Peach, Terracotta, Cream, Sage)
    if (isPixelPreference(pref)) {
      if (isDark) {
        return ChatRoomThemeSpec(
          preset: pref.preset,
          primaryAccentColor: PixelThemeTokens.sage,
          secondaryAccentColor: PixelThemeTokens.terracotta,
          iconColor: PixelThemeTokens.cream,
          textColor: PixelThemeTokens.cream,
          subtitleColor: PixelThemeTokens.peach,
          glassBorder: Border.all(
            color: PixelThemeTokens.peach,
            width: PixelThemeTokens.borderWidth,
          ),
          glassBackgroundColor: PixelThemeTokens.plumMid,
        );
      } else {
        return ChatRoomThemeSpec(
          preset: pref.preset,
          primaryAccentColor: PixelThemeTokens.sage,
          secondaryAccentColor: PixelThemeTokens.terracotta,
          iconColor: PixelThemeTokens.plum,
          textColor: PixelThemeTokens.plum,
          subtitleColor: PixelThemeTokens.subtitleLight,
          glassBorder: Border.all(
            color: PixelThemeTokens.plum,
            width: PixelThemeTokens.borderWidth,
          ),
          glassBackgroundColor: PixelThemeTokens.creamTint,
        );
      }
    }

    // 5. Candy Pop (Playful)
    if (pref.preset == ChatThemePreset.candy ||
        pref.preset == ChatThemePreset.candyPop ||
        pref.preset == ChatThemePreset.isometric3d) {
      final accent = isDark ? const Color(0xFFDB2777) : const Color(0xFFF472B6);
      final secondary = isDark ? const Color(0xFFE11D48) : const Color(0xFFFB7185);
      return ChatRoomThemeSpec(
        preset: pref.preset,
        primaryAccentColor: accent,
        secondaryAccentColor: secondary,
        iconColor: accent,
        textColor: defaultText,
        subtitleColor: defaultSubtitle,
        glassBorder: Border.all(color: accent.withValues(alpha: 0.4), width: 1.2),
        glassBackgroundColor: accent.withValues(alpha: isDark ? 0.15 : 0.08),
      );
    }

    // 6. Eco / Solarpunk (Calm Nature Kit)
    if (pref.preset == ChatThemePreset.eco ||
        pref.preset == ChatThemePreset.solarpunk) {
      final accent = isDark ? const Color(0xFFA7B8A7) : const Color(0xFF6B7F6E);
      final secondary = isDark ? const Color(0xFF344837) : const Color(0xFF5A6D5D);
      return ChatRoomThemeSpec(
        preset: pref.preset,
        primaryAccentColor: accent,
        secondaryAccentColor: secondary,
        iconColor: accent,
        textColor: defaultText,
        subtitleColor: defaultSubtitle,
        glassBorder: Border.all(color: secondary.withValues(alpha: 0.4), width: 1.2),
        glassBackgroundColor: secondary.withValues(alpha: isDark ? 0.15 : 0.08),
      );
    }

    // 7. MEKAAR Core Theme (Default Fallback)
    return ChatRoomThemeSpec(
      preset: pref.preset,
      primaryAccentColor: defaultPrimary,
      secondaryAccentColor: defaultSecondary,
      iconColor: defaultText,
      textColor: defaultText,
      subtitleColor: defaultSubtitle,
    );
  }

  /// Membangun widget wallpaper canvas sesuai preset/wallpaperType (Adaptif Light & Dark).
  static Widget buildWallpaper(ChatThemePreference pref, BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    switch (pref.wallpaperType) {
      case WallpaperType.comicHalftone:
        final comic = MekaarComicPalette.fromBrightness(isDark: isDark);
        return Positioned.fill(
          child: RepaintBoundary(
            child: ColoredBox(
              color: comic.paperBg,
              child: CustomPaint(painter: _ComicHalftonePainter(isDark: isDark)),
            ),
          ),
        );
      case WallpaperType.neumorphicCanvas:
        return Positioned.fill(
          child: Container(
            color: isDark ? const Color(0xFF242933) : const Color(0xFFE2E8F0),
          ),
        );
      case WallpaperType.mechaBlueprintGrid:
      case WallpaperType.gradient: // Fallback legacy glass
        return Positioned.fill(
          child: Container(
            color: isDark
                ? MechaThemeTokens.darkCanvas
                : MechaThemeTokens.armorWhite,
            child: CustomPaint(
              key: const Key('mecha_armor_panel_wallpaper'),
              painter: MechaArmorPanelPainter(isDark: isDark),
            ),
          ),
        );
      case WallpaperType.pixelGardenCanvas:
        return Positioned.fill(
          child: RepaintBoundary(
            child: ColoredBox(
              color: isDark ? PixelThemeTokens.plum : PixelThemeTokens.cream,
              child: CustomPaint(
                key: const Key('pixel_voxel_wallpaper'),
                painter: _PixelVoxelPainter(isDark: isDark),
              ),
            ),
          ),
        );
      case WallpaperType.pattern:
        return Positioned.fill(
          child: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: isDark
                    ? const [Color(0xFF281326), Color(0xFF190B18)]
                    : const [Color(0xFFFFF1F6), Color(0xFFFCE7F3)],
              ),
            ),
          ),
        );
      case WallpaperType.solarpunkCanvas:
        return Positioned.fill(
          child: Container(
            color: isDark ? const Color(0xFF172119) : const Color(0xFFF4EFE8),
            child: CustomPaint(painter: _SolarPunkGrainPainter(isDark: isDark)),
          ),
        );
      case WallpaperType.solidColor:
        final hex = int.tryParse(pref.wallpaperValue ?? '');
        if (hex != null) {
          return Positioned.fill(child: Container(color: Color(hex)));
        }
        return _buildMekaarCleanWallpaper(context);
      case WallpaperType.customImage:
        if (pref.wallpaperValue != null && pref.wallpaperValue!.isNotEmpty) {
          final file = File(pref.wallpaperValue!);
          if (file.existsSync()) {
            return Positioned.fill(
              child: Image.file(
                file,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) {
                  return _buildMekaarCleanWallpaper(context);
                },
              ),
            );
          }
        }
        return _buildMekaarCleanWallpaper(context);
      case WallpaperType.dynamicTime:
      default:
        return _buildMekaarCleanWallpaper(context);
    }
  }

  static Widget _buildMekaarCleanWallpaper(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Positioned.fill(
      child: Container(
        color: isDark ? const Color(0xFF0B1120) : const Color(0xFFF1F5F9),
      ),
    );
  }
}

// ── Custom Painters untuk Canvas Background 60fps (Adaptif Light & Dark) ──────

class _ComicHalftonePainter extends CustomPainter {
  final bool isDark;
  _ComicHalftonePainter({required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final comic = MekaarComicPalette.fromBrightness(isDark: isDark);
    final paint = Paint()
      ..color = comic.halftoneDot
      ..strokeWidth = MekaarComicMetrics.halftoneDotDiameter
      ..strokeCap = StrokeCap.round;

    const step = MekaarComicMetrics.halftoneStep;
    const halfStep = step / 2;
    final points = <Offset>[];
    for (double x = halfStep; x < size.width; x += step) {
      for (double y = halfStep; y < size.height; y += step) {
        points.add(Offset(x, y));
      }
    }
    canvas.drawPoints(ui.PointMode.points, points, paint);
  }

  @override
  bool shouldRepaint(covariant _ComicHalftonePainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

/// Painter latar panel armor garis tipis untuk tema Mecha:
/// panel diagonal besar & jarang, tekstur heksagon di zona sudut, alur chevron
/// sangat samar, garis cahaya merah 1 dp, dan tepat satu segmen orangeMicro.
class MechaArmorPanelPainter extends CustomPainter {
  static const double lineStrokeWidth = 1.0;
  static const double maxPatternOpacity = 0.10;

  final bool isDark;
  MechaArmorPanelPainter({required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final sx = size.width / 360.0;
    final sy = size.height / 660.0;
    Offset pt(double x, double y) => Offset(x * sx, y * sy);

    final baseSlate = isDark
        ? const Color(0xFFB4CDE6)
        : MechaThemeTokens.navy;

    final seamPaint = Paint()
      ..color = baseSlate.withValues(alpha: maxPatternOpacity)
      ..strokeWidth = lineStrokeWidth
      ..style = PaintingStyle.stroke;

    final hexPaint = Paint()
      ..color = baseSlate.withValues(alpha: 0.08)
      ..strokeWidth = lineStrokeWidth
      ..style = PaintingStyle.stroke;

    final chevronPaint = Paint()
      ..color = baseSlate.withValues(alpha: 0.07)
      ..style = PaintingStyle.fill;

    // 1. Tekstur heksagon hanya di dua zona panel sudut (kanan atas & kiri bawah)
    void drawHexZone(Rect zone, Path clipPoly) {
      canvas.save();
      canvas.clipPath(clipPoly);
      const stepX = 18.0;
      const stepY = 15.6;
      for (double y = zone.top; y < zone.bottom; y += stepY) {
        for (double x = zone.left; x < zone.right; x += stepX) {
          final hex = Path()
            ..moveTo(x + 4.5, y)
            ..lineTo(x + 13.5, y)
            ..lineTo(x + 18.0, y + 7.8)
            ..lineTo(x + 13.5, y + 15.6)
            ..lineTo(x + 4.5, y + 15.6)
            ..lineTo(x, y + 7.8)
            ..close();
          canvas.drawPath(hex, hexPaint);
        }
      }
      canvas.restore();
    }

    drawHexZone(
      Rect.fromLTRB(245 * sx, 0, size.width, 150 * sy),
      Path()
        ..moveTo(245 * sx, 0)
        ..lineTo(size.width, 0)
        ..lineTo(size.width, 150 * sy)
        ..lineTo(295 * sx, 150 * sy)
        ..lineTo(245 * sx, 95 * sy)
        ..close(),
    );

    drawHexZone(
      Rect.fromLTRB(0, 420 * sy, 135 * sx, 595 * sy),
      Path()
        ..moveTo(0, 420 * sy)
        ..lineTo(95 * sx, 420 * sy)
        ..lineTo(135 * sx, 465 * sy)
        ..lineTo(135 * sx, 595 * sy)
        ..lineTo(0, 595 * sy)
        ..close(),
    );

    // 2. Sambungan panel diagonal besar dan jarang (1 dp)
    final seams = Path()
      ..moveTo(0, 35 * sy)
      ..lineTo(38 * sx, 73 * sy)
      ..lineTo(38 * sx, 165 * sy)
      ..lineTo(215 * sx, 342 * sy)
      ..lineTo(215 * sx, 445 * sy)
      ..lineTo(size.width, 590 * sy)
      ..moveTo(size.width, 120 * sy)
      ..lineTo(295 * sx, 120 * sy)
      ..lineTo(245 * sx, 70 * sy)
      ..lineTo(245 * sx, 0)
      ..moveTo(0, 420 * sy)
      ..lineTo(95 * sx, 420 * sy)
      ..lineTo(135 * sx, 465 * sy)
      ..lineTo(135 * sx, size.height);
    canvas.drawPath(seams, seamPaint);
    canvas.drawLine(pt(310, 150), pt(310, 660), seamPaint);
    canvas.drawLine(pt(0, 240), pt(95, 240), seamPaint);

    // 3. Alur chevron sangat samar
    void drawChevron(double x, double y) {
      final p = Path()
        ..moveTo(x * sx, y * sy)
        ..lineTo((x + 6) * sx, (y + 6) * sy)
        ..lineTo((x + 12) * sx, y * sy)
        ..lineTo((x + 12) * sx, (y + 4) * sy)
        ..lineTo((x + 6) * sx, (y + 10) * sy)
        ..lineTo(x * sx, (y + 4) * sy)
        ..close();
      canvas.drawPath(p, chevronPaint);
    }

    for (final y in const [95.0, 105.0, 115.0, 125.0]) {
      drawChevron(16, y);
    }
    for (final y in const [478.0, 488.0, 498.0]) {
      drawChevron(148, y);
    }

    // 4. Garis cahaya sambungan merah tipis 1 dp tanpa glow tebal
    final redSeamPaint = Paint()
      ..color = MechaThemeTokens.redAccent.withValues(alpha: maxPatternOpacity)
      ..strokeWidth = lineStrokeWidth
      ..style = PaintingStyle.stroke;
    final redSeams = Path()
      ..moveTo(22 * sx, 57 * sy)
      ..lineTo(38 * sx, 73 * sy)
      ..lineTo(38 * sx, 165 * sy)
      ..lineTo(92 * sx, 219 * sy)
      ..moveTo(300 * sx, 480 * sy)
      ..lineTo(342 * sx, 522 * sy)
      ..lineTo(342 * sx, 575 * sy);
    canvas.drawPath(redSeams, redSeamPaint);

    // 5. Tepat satu segmen orangeMicro pada sambungan diagonal
    canvas.drawLine(
      pt(88, 215),
      pt(104, 231),
      Paint()
        ..color = MechaThemeTokens.orangeMicro.withValues(
          alpha: maxPatternOpacity,
        )
        ..strokeWidth = lineStrokeWidth
        ..strokeCap = StrokeCap.square,
    );
  }

  @override
  bool shouldRepaint(covariant MechaArmorPanelPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _PixelVoxelPainter extends CustomPainter {
  final bool isDark;
  _PixelVoxelPainter({required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    final gridPaint = Paint()
      ..color = isDark
          ? PixelThemeTokens.peach.withValues(alpha: 0.07)
          : PixelThemeTokens.terracotta.withValues(alpha: 0.10)
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;

    // Grid isometrik halus (tile 48 x 28)
    const tileW = 48.0;
    const tileH = 28.0;
    for (double y = 0; y < size.height; y += tileH) {
      for (double x = 0; x < size.width; x += tileW) {
        final diamond = Path()
          ..moveTo(x + tileW / 2, y)
          ..lineTo(x + tileW, y + tileH / 2)
          ..lineTo(x + tileW / 2, y + tileH)
          ..lineTo(x, y + tileH / 2)
          ..close();
        canvas.drawPath(diamond, gridPaint);
      }
    }

    // Kubus voxel jarang (3 posisi relatif terhadap kanvas)
    final cubePaint = Paint()
      ..color = isDark
          ? PixelThemeTokens.peach.withValues(alpha: 0.12)
          : PixelThemeTokens.terracotta.withValues(alpha: 0.14)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;

    void drawVoxelCube(double cx, double cy) {
      final path = Path()
        ..moveTo(cx, cy - 8)
        ..lineTo(cx + 8, cy - 4)
        ..lineTo(cx, cy)
        ..lineTo(cx - 8, cy - 4)
        ..close()
        ..moveTo(cx - 8, cy - 4)
        ..lineTo(cx - 8, cy + 4)
        ..lineTo(cx, cy + 8)
        ..lineTo(cx + 8, cy + 4)
        ..lineTo(cx + 8, cy - 4)
        ..moveTo(cx, cy)
        ..lineTo(cx, cy + 8);
      canvas.drawPath(path, cubePaint);
    }

    drawVoxelCube(size.width * 0.10, size.height * 0.20);
    drawVoxelCube(size.width * 0.84, size.height * 0.42);
    drawVoxelCube(size.width * 0.72, size.height * 0.72);
  }

  @override
  bool shouldRepaint(covariant _PixelVoxelPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

class _SolarPunkGrainPainter extends CustomPainter {
  final bool isDark;
  _SolarPunkGrainPainter({required this.isDark});

  @override
  void paint(Canvas canvas, Size size) {
    final baseColor = isDark ? const Color(0xFF263629) : const Color(0xFFC9BDAF);
    final paint = Paint()..color = baseColor.withValues(alpha: 0.40);
    const step = 32.0;
    for (double x = 0; x < size.width; x += step) {
      for (double y = 0; y < size.height; y += step) {
        canvas.drawCircle(Offset(x + 16, y + 16), 0.8, paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
