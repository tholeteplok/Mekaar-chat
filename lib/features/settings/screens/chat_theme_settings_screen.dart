import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:image_picker/image_picker.dart';
import 'package:solar_icons/solar_icons.dart';

import '../../../core/constants/candy_theme_tokens.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/eco_theme_tokens.dart';
import '../../../core/constants/neuro_theme_tokens.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/providers/font_provider.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/theme/chat_preset_resolver.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/animations.dart';
import '../../../core/widgets/bubbles/themed_bubble_container.dart';
import '../../../core/widgets/custom_card.dart';
import '../../../core/widgets/mekaar_card_divider.dart';
import '../../../core/widgets/mekaar_phone_mockup.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_section_header.dart';
import '../../../core/widgets/mekaar_sliding_segment_bar.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_toggle_controls.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/models/chat_theme_model.dart';
import '../providers/chat_theme_provider.dart';
import '../widgets/settings_tiles.dart';

/// Swatch preset tema chat & wallpaper — data produk (identitas visual
/// tiap preset), BUKAN token UI adaptif. Jangan dipakai untuk chrome UI.
const Color _kSwatchMekaar = AppColors.blue;
const Color _kSwatchComic = Color(0xFFFFD84D);
const Color _kSwatchNeuro = NeuroThemeTokens.blueSupport;
const Color _kSwatchMecha = Color(0xFF1D4E6B);
const Color _kSwatchPixel = Color(0xFF7FB069);
const Color _kSwatchCandy = CandyThemeTokens.accentGraphicLight;
const Color _kSwatchEco = EcoThemeTokens.outgoingBgLight;
const Color _kSwatchCustom = Color(0xFF8B5CF6);

/// Daftar warna swatch palet inline cepat (24 pilihan warna).
const List<String> _kColorSwatches = [
  '#136CFC',
  '#38BDF8',
  '#2DD4BF',
  '#10B981',
  '#4ECDC4',
  '#55EFC4',
  '#FBBF24',
  '#F59E0B',
  '#FF8E53',
  '#FF5D5D',
  '#FB7185',
  '#FF6B9D',
  '#8B5CF6',
  '#7F77DD',
  '#0F172A',
  '#1E1535',
  '#2D2D2D',
  '#64748B',
  '#94A3B8',
  '#CBD5E1',
  '#E2E8F0',
  '#F1F5F9',
  '#FFFFFF',
  '#000000',
];

/// Daftar gradasi cepat siap pakai untuk Pesan Keluar (Saya).
const _kOutgoingGradients = [
  (name: 'Sunset', c1: '#FF5D5D', c2: '#FBBF24'),
  (name: 'Ocean', c1: '#2DD4BF', c2: '#38BDF8'),
  (name: 'Cyber', c1: '#7F77DD', c2: '#136CFC'),
  (name: 'Mint Fresh', c1: '#4ECDC4', c2: '#55EFC4'),
  (name: 'Rose Gold', c1: '#FB7185', c2: '#F59E0B'),
  (name: 'Midnight', c1: '#0F172A', c2: '#8B5CF6'),
];

/// Daftar gradasi cepat siap pakai untuk Pesan Masuk (Teman).
const _kIncomingGradients = [
  (name: 'Soft Slate', c1: '#E2E8F0', c2: '#CBD5E1'),
  (name: 'Cloud Sky', c1: '#E0F2FE', c2: '#BAE6FD'),
  (name: 'Lavender Mist', c1: '#F3E8FF', c2: '#E9D5FF'),
  (name: 'Frosted Mint', c1: '#E6FFFA', c2: '#B2F5EA'),
  (name: 'Warm Peach', c1: '#FFEDD5', c2: '#FED7AA'),
  (name: 'Deep Cosmic', c1: '#1E293B', c2: '#334155'),
];

/// Layar Kustomisasi Tema dan Wallpaper Chat
/// Menerapkan Zero-Occlusion Inline Manipulation:
/// Semua penyesuaian (Preset, Bentuk Bubble, Warna, dan Wallpaper) dilakukan
/// secara inline tanpa dialog modal atau bottomsheet yang menutupi live preview.
class ChatThemeSettingsScreen extends ConsumerStatefulWidget {
  const ChatThemeSettingsScreen({super.key});

  @override
  ConsumerState<ChatThemeSettingsScreen> createState() =>
      _ChatThemeSettingsScreenState();
}

class _ChatThemeSettingsScreenState
    extends ConsumerState<ChatThemeSettingsScreen> {
  final ImagePicker _picker = ImagePicker();
  final ScrollController _presetScrollController = ScrollController();

  static const double _wideBreakpoint = 600;

  int _activePresetScrollIndex = 0;
  int _selectedTabIndex = 0; // 0: Bentuk Gelembung, 1: Warna, 2: Font, 3: Wallpaper
  int _selectedFontCategoryIndex = 0; // 0: Modern & Clean, 1: Playful & Komik
  bool _isOutgoingColorTab =
      true; // Sub-tab warna: true = Keluar (Saya), false = Masuk (Teman)
  bool _enableGradient = false;
  MekaarPreviewCameraMode _cameraMode = MekaarPreviewCameraMode.full;

  void _applyCameraTrigger(MekaarPreviewCameraTrigger trigger) {
    final next = resolvePreviewCameraMode(trigger);
    if (_cameraMode != next) {
      setState(() {
        _cameraMode = next;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _presetScrollController.addListener(_onPresetScroll);
  }

  void _onPresetScroll() {
    if (!_presetScrollController.hasClients) return;
    const cardExtent = 116.0; // 108px width + 8px gap
    final index = (_presetScrollController.offset / cardExtent).round().clamp(
      0,
      7,
    );
    if (index != _activePresetScrollIndex) {
      setState(() {
        _activePresetScrollIndex = index;
      });
    }
  }

  @override
  void dispose() {
    _presetScrollController.removeListener(_onPresetScroll);
    _presetScrollController.dispose();
    super.dispose();
  }

  Future<void> _pickImageFromGallery() async {
    final XFile? image = await _picker.pickImage(
      source: ImageSource.gallery,
      requestFullMetadata: false,
    );
    if (image != null) {
      _applyCameraTrigger(MekaarPreviewCameraTrigger.wallpaperChanged);
      await ref
          .read(chatThemeProvider.notifier)
          .setWallpaper(WallpaperType.customImage, value: image.path);
      if (mounted) {
        MekaarSnackbar.success(
          context,
          'Gambar galeri berhasil dipasang sebagai wallpaper!',
        );
      }
    }
  }

  Color _parseHex(String hex) {
    final cleaned = hex.replaceAll('#', '').trim();
    final val = int.parse(cleaned, radix: 16);
    return Color(cleaned.length == 6 ? 0xFF000000 | val : val);
  }

  Widget _buildFallbackWithNeutralMockup(Widget stateView) {
    final isDark = MekaarColors.isDarkContext(context);
    return Column(
      children: [
        const SettingsTopBar(title: 'Tema & Wallpaper Chat'),
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.xl,
            vertical: MekaarSpacing.sm,
          ),
          child: Center(
            child: MekaarPhoneMockup(
              isDark: isDark,
              width: MekaarPhoneMockup.defaultFrameWidth,
              height: MekaarPhoneMockup.defaultFrameHeight,
              child: const Center(
                child: Icon(
                  SolarIconsOutline.palette,
                  size: MekaarSizes.iconLg * 2,
                ),
              ),
            ),
          ),
        ),
        Expanded(child: stateView),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final themeState = ref.watch(chatThemeProvider);

    return MekaarScaffold(
      flat: true,
      body: SafeArea(
        child: themeState.when(
          loading: () => _buildFallbackWithNeutralMockup(
            const MekaarStateView(
              pose: MikaPose.neutral,
              title: 'Memuat Tema Chat',
              message: 'Sedang mengambil pengaturan tema & wallpaper Anda...',
            ),
          ),
          error: (err, _) => _buildFallbackWithNeutralMockup(
            MekaarStateView(
              pose: ErrorResolver.resolvePose(err),
              title: 'Gagal Memuat Tema Chat',
              message: ErrorResolver.resolve(err),
              actionLabel: 'Coba Lagi',
              onAction: () => ref.invalidate(chatThemeProvider),
            ),
          ),
          data: (chatPref) => _buildContent(context, chatPref),
        ),
      ),
    );
  }

  Widget _buildContent(BuildContext context, ChatThemePreference chatPref) {
    final cardBg = MekaarColors.surfaceOf(context);
    final cardBorderColor = MekaarColors.borderOf(context);
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final textSecondary = MekaarColors.textSecondaryOf(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── 1. Header Terpusat (SettingsTopBar) ──
        const SettingsTopBar(title: 'Tema & Wallpaper Chat'),

        // ── 2. Layout Responsif Dua Kolom (Lebar) / Mockup di Atas (Sempit) ──
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final isWide = constraints.maxWidth >= _wideBreakpoint;
              final controlsScrollable = SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: MekaarSpacing.lg,
                  vertical: MekaarSpacing.sm,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ── PRESET UTAMA — 1 KLIK ──
                    MekaarSectionHeader(
                      title: 'Preset Tema',
                      padding: const EdgeInsets.only(
                        left: MekaarSpacing.xs,
                        top: MekaarSpacing.xs,
                        bottom: MekaarSpacing.sm,
                      ),
                      trailing: Text(
                        'Geser & pilih',
                        style: MekaarTypography.caption.copyWith(
                          color: textSecondary.withValues(alpha: 0.8),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),

                    // Carousel 8 Kartu Preset Horizontal
                    _buildPresetCarousel(
                      context,
                      chatPref,
                      cardBg,
                      cardBorderColor,
                      textPrimary,
                      textSecondary,
                    ),
                    const SizedBox(height: MekaarSpacing.sm),

                    // Dot Indikator Carousel Penanda Posisi
                    _buildCarouselDotIndicators(textSecondary),
                    const SizedBox(height: MekaarSpacing.xl),

                    // ── KUSTOMISASI LANJUTAN (Segmented Control Terpusat) ──
                    const MekaarSectionHeader(
                      title: 'Kustomisasi Lanjutan',
                      padding: EdgeInsets.only(
                        left: MekaarSpacing.xs,
                        top: MekaarSpacing.md,
                        bottom: MekaarSpacing.sm,
                      ),
                    ),

                    // Segmented Control Terpusat (MekaarSlidingSegmentBar)
                    MekaarSlidingSegmentBar(
                      margin: EdgeInsets.zero,
                      height: 42,
                      tabs: const ['Bentuk', 'Warna', 'Font', 'Wallpaper'],
                      selectedIndex: _selectedTabIndex,
                      onTabSelected: (index) {
                        setState(() {
                          _selectedTabIndex = index;
                        });
                        switch (index) {
                          case 0:
                            _applyCameraTrigger(
                              MekaarPreviewCameraTrigger.tabShape,
                            );
                            break;
                          case 1:
                            _applyCameraTrigger(
                              MekaarPreviewCameraTrigger.tabColor,
                            );
                            break;
                          case 2:
                            _applyCameraTrigger(
                              MekaarPreviewCameraTrigger.tabFont,
                            );
                            break;
                          case 3:
                            _applyCameraTrigger(
                              MekaarPreviewCameraTrigger.tabWallpaper,
                            );
                            break;
                        }
                      },
                    ),
                    const SizedBox(height: MekaarSpacing.md),

                    // Panel Inline Berdasarkan Tab Aktif
                    _buildInlineTabContent(
                      context,
                      chatPref,
                      cardBg,
                      cardBorderColor,
                      textPrimary,
                      textSecondary,
                    ),
                    const SizedBox(height: MekaarSpacing.lg),

                    // ── Ukuran Teks Chat Slider ──
                    _buildTextScaleCard(
                      context,
                      chatPref,
                      cardBg,
                      cardBorderColor,
                      textPrimary,
                      textSecondary,
                    ),
                    const SizedBox(height: MekaarSpacing.xl),

                    // ── Tombol Reset ke Mekaar (Default) ──
                    _buildResetButton(context, textSecondary),
                    const SizedBox(height: MekaarSpacing.xxl),
                  ],
                ),
              );

              final previewCard = _buildLivePreviewCard(
                context,
                chatPref,
                cardBg,
                cardBorderColor,
                textPrimary,
                textSecondary,
                compact: !isWide,
              );

              if (isWide) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 3, child: controlsScrollable),
                    Expanded(
                      flex: 2,
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(
                          MekaarSpacing.xs,
                          MekaarSpacing.sm,
                          MekaarSpacing.lg,
                          MekaarSpacing.lg,
                        ),
                        child: Align(
                          alignment: Alignment.topCenter,
                          child: previewCard,
                        ),
                      ),
                    ),
                  ],
                );
              }

              return Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      MekaarSpacing.lg,
                      MekaarSpacing.xxs,
                      MekaarSpacing.lg,
                      MekaarSpacing.xs,
                    ),
                    child: previewCard,
                  ),
                  Expanded(child: controlsScrollable),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // ── 2. LIVE PREVIEW CARD (PINNED ATAS / KANAN)
  // ══════════════════════════════════════════════════════════════════════════

  String _presetDisplayName(ChatThemePreset preset) {
    switch (preset) {
      case ChatThemePreset.mekaar:
      case ChatThemePreset.dynamicTime:
      case ChatThemePreset.monoVibe:
      case ChatThemePreset.swissMinimalist:
        return 'Mekaar Core';
      case ChatThemePreset.comic:
      case ChatThemePreset.comicPopArt:
      case ChatThemePreset.diary:
        return 'Comic Art';
      case ChatThemePreset.neuro:
      case ChatThemePreset.neumorphism:
        return 'Neuro UI';
      case ChatThemePreset.mecha:
      case ChatThemePreset.glass:
      case ChatThemePreset.glassmorphism:
      case ChatThemePreset.fireflyNight:
        return 'Mecha Style';
      case ChatThemePreset.pixel:
      case ChatThemePreset.pixelGarden:
      case ChatThemePreset.retroWave:
      case ChatThemePreset.retroY2K:
        return 'Pixel Craft';
      case ChatThemePreset.candy:
      case ChatThemePreset.candyPop:
      case ChatThemePreset.isometric3d:
        return 'Candy Pop';
      case ChatThemePreset.eco:
      case ChatThemePreset.solarpunk:
        return 'Solar Punk';
      case ChatThemePreset.custom:
        return 'Kustom';
    }
  }

  String _bubbleStyleShortLabel(ChatBubbleStyle style) {
    switch (style) {
      case ChatBubbleStyle.modernPill:
        return 'Modern Pill';
      case ChatBubbleStyle.playfulOutlined:
        return 'Comic Ink';
      case ChatBubbleStyle.neumorphicSoft:
        return 'Neumorphic';
      case ChatBubbleStyle.mechaChamfer:
      case ChatBubbleStyle.glassmorphism:
        return 'Mecha Chamfer';
      case ChatBubbleStyle.pixelGardenStyle:
        return 'Pixel Voxel';
      case ChatBubbleStyle.classicRounded:
        return 'Candy Rounded';
      case ChatBubbleStyle.solarpunkLeaf:
        return 'Solarpunk Leaf';
      default:
        return 'Modern Pill';
    }
  }

  String _colorSummaryLabel(ChatThemePreference pref) {
    if (pref.useCustomBubbleColors) {
      final hasGradient =
          pref.outgoingColor2 != null || pref.incomingColor2 != null;
      return hasGradient ? 'Gradasi Kustom' : 'Warna Kustom';
    }
    switch (pref.bubbleStyle) {
      case ChatBubbleStyle.modernPill:
        return 'Biru / Putih';
      case ChatBubbleStyle.playfulOutlined:
        return 'Kuning / Putih';
      case ChatBubbleStyle.neumorphicSoft:
        return 'Slate 3D';
      case ChatBubbleStyle.mechaChamfer:
      case ChatBubbleStyle.glassmorphism:
        return 'Biru Taktis';
      case ChatBubbleStyle.pixelGardenStyle:
        return 'Hijau Voxel';
      case ChatBubbleStyle.classicRounded:
        return 'Pink / Krem';
      case ChatBubbleStyle.solarpunkLeaf:
        return 'Hijau / Gading';
      default:
        return 'Biru / Putih';
    }
  }

  String _fontDisplayName(String fontKey) {
    for (final font in AppFontFamily.availableFonts) {
      if (font.key == fontKey) return font.displayName;
    }
    return fontKey;
  }

  String _wallpaperShortLabel(WallpaperType type) {
    switch (type) {
      case WallpaperType.solidColor:
        return 'Clean';
      case WallpaperType.comicHalftone:
        return 'Comic Halftone';
      case WallpaperType.neumorphicCanvas:
        return 'Neumorphic';
      case WallpaperType.mechaBlueprintGrid:
        return 'Blueprint Grid';
      case WallpaperType.pixelGardenCanvas:
        return 'Pixel Voxel';
      case WallpaperType.pattern:
        return 'Candy Polka';
      case WallpaperType.solarpunkCanvas:
        return 'Solarpunk';
      case WallpaperType.customImage:
        return 'Foto Galeri';
      default:
        return 'Clean';
    }
  }

  Widget _buildSpecChip(
    BuildContext context, {
    required String label,
    required Color borderColor,
    required Color textSecondary,
    bool highlighted = false,
    List<Color>? swatchColors,
  }) {
    final bgColor = highlighted
        ? AppColors.blue.withValues(alpha: 0.12)
        : MekaarColors.surfaceOf(context);
    final effectiveBorder = highlighted
        ? AppColors.blue.withValues(alpha: 0.45)
        : borderColor;
    final textColor = highlighted ? AppColors.blue : textSecondary;

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: MekaarSpacing.sm,
        vertical: MekaarSpacing.xxs + 1,
      ),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(MekaarRadius.pill),
        border: Border.all(color: effectiveBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (swatchColors != null && swatchColors.isNotEmpty) ...[
            for (final swatch in swatchColors)
              Container(
                width: MekaarSpacing.sm,
                height: MekaarSpacing.sm,
                margin: const EdgeInsets.only(right: MekaarSpacing.xxs),
                decoration: BoxDecoration(
                  color: swatch,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: effectiveBorder.withValues(alpha: 0.7),
                    width: 0.7,
                  ),
                ),
              ),
            const SizedBox(width: MekaarSpacing.xxs),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: MekaarTypography.caption.copyWith(
                color: textColor,
                fontWeight: highlighted ? FontWeight.w700 : FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLivePreviewCard(
    BuildContext context,
    ChatThemePreference pref,
    Color cardBg,
    Color borderColor,
    Color textPrimary,
    Color textSecondary, {
    required bool compact,
  }) {
    final isZoomed = _cameraMode == MekaarPreviewCameraMode.bubbleZoom;
    final isCustom = pref.preset == ChatThemePreset.custom;
    final statusLabel = isCustom ? 'Kustom Aktif' : 'Preset Aktif';
    final presetTitle = _presetDisplayName(pref.preset);

    final isShapeCustom =
        isCustom && pref.bubbleStyle != ChatThemePreference.mekaar.bubbleStyle;
    final isColorCustom = pref.useCustomBubbleColors;
    final isFontCustom = pref.customFontFamily != null;
    final isWallpaperCustom = isCustom &&
        pref.wallpaperType != ChatThemePreference.mekaar.wallpaperType;
    final isTextScaleCustom = (pref.textScale - 1.0).abs() > 0.01;

    final customSwatches = isColorCustom
        ? <Color>[
            _parseHex(pref.outgoingColor1 ?? '#136CFC'),
            _parseHex(pref.incomingColor1 ?? '#E2E8F0'),
          ]
        : null;

    final infoContent = Column(
      crossAxisAlignment:
          compact ? CrossAxisAlignment.start : CrossAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.sm,
            vertical: MekaarSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: AppColors.blue.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(MekaarRadius.pill),
          ),
          child: Text(
            statusLabel,
            style: MekaarTypography.labelSM.copyWith(
              color: AppColors.blue,
            ),
          ),
        ),
        const SizedBox(height: MekaarSpacing.sm),
        Text(
          presetTitle,
          textAlign: compact ? TextAlign.start : TextAlign.center,
          style: MekaarTypography.headingSM.copyWith(
            color: textPrimary,
          ),
        ),
        const SizedBox(height: MekaarSpacing.xs),
        Wrap(
          spacing: MekaarSpacing.xs,
          runSpacing: MekaarSpacing.xs,
          alignment: compact ? WrapAlignment.start : WrapAlignment.center,
          children: [
            _buildSpecChip(
              context,
              label: _bubbleStyleShortLabel(pref.bubbleStyle),
              borderColor: borderColor,
              textSecondary: textSecondary,
              highlighted: isShapeCustom,
            ),
            _buildSpecChip(
              context,
              label: _colorSummaryLabel(pref),
              borderColor: borderColor,
              textSecondary: textSecondary,
              highlighted: isColorCustom,
              swatchColors: customSwatches,
            ),
            _buildSpecChip(
              context,
              label: _fontDisplayName(pref.effectiveFontFamily),
              borderColor: borderColor,
              textSecondary: textSecondary,
              highlighted: isFontCustom,
            ),
            _buildSpecChip(
              context,
              label: _wallpaperShortLabel(pref.wallpaperType),
              borderColor: borderColor,
              textSecondary: textSecondary,
              highlighted: isWallpaperCustom,
            ),
            if (isTextScaleCustom)
              _buildSpecChip(
                context,
                label: 'Teks ${(pref.textScale * 100).round()}%',
                borderColor: borderColor,
                textSecondary: textSecondary,
                highlighted: true,
              ),
          ],
        ),
      ],
    );

    final baseWidth = compact ? 136.0 : 184.0;
    final baseHeight = compact ? 250.0 : 336.0;
    final phoneMockup = _buildChatPhoneMockup(
      context,
      pref,
      width: baseWidth,
      height: baseHeight,
    );

    return CustomCard(
      margin: EdgeInsets.zero,
      padding: const EdgeInsets.all(MekaarSpacing.md),
      borderRadius: MekaarRadius.lg,
      color: MekaarColors.surface2Of(context).withValues(alpha: 0.65),
      child: LayoutBuilder(
        builder: (context, cardConstraints) {
          final double maxZoomSlotWidth;
          if (compact) {
            final minInfoWidth = cardConstraints.maxWidth < 290 ? 112.0 : 128.0;
            maxZoomSlotWidth =
                (cardConstraints.maxWidth - MekaarSpacing.md - minInfoWidth)
                    .clamp(baseWidth, baseWidth * 1.32);
          } else {
            maxZoomSlotWidth =
                cardConstraints.maxWidth.clamp(baseWidth, baseWidth * 1.28);
          }
          final effectiveZoomScale =
              (maxZoomSlotWidth / baseWidth).clamp(1.0, 1.32);
          final slotWidth = isZoomed ? maxZoomSlotWidth : baseWidth;

          final mockupSlot = ClipRect(
            key: const ValueKey('chat_preview_mockup_clip'),
            child: AnimatedContainer(
              duration: context.motion(MekaarMotion.normal),
              curve: MekaarMotion.emphasized,
              width: slotWidth,
              height: baseHeight,
              alignment: Alignment.center,
              child: MekaarPreviewCameraTransform(
                mode: _cameraMode,
                zoomScale: effectiveZoomScale,
                zoomAlignment: Alignment.center,
                clipToBounds: false,
                child: phoneMockup,
              ),
            ),
          );

          return compact
              ? Row(
                  children: [
                    Expanded(child: infoContent),
                    const SizedBox(width: MekaarSpacing.md),
                    mockupSlot,
                  ],
                )
              : Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    infoContent,
                    const SizedBox(height: MekaarSpacing.md),
                    mockupSlot,
                  ],
                );
        },
      ),
    );
  }

  Widget _buildChatPhoneMockup(
    BuildContext context,
    ChatThemePreference pref, {
    required double width,
    required double height,
  }) {
    final activeFontFamily = pref.effectiveFontFamily;
    final outgoingSpec = ChatPresetResolver.getBubbleSpec(
      pref,
      context,
      isMe: true,
      fontFamily: activeFontFamily,
    );
    final incomingSpec = ChatPresetResolver.getBubbleSpec(
      pref,
      context,
      isMe: false,
      fontFamily: activeFontFamily,
    );
    final roomThemeSpec = ChatPresetResolver.getRoomThemeSpec(pref, context);
    final isDark = MekaarColors.isDarkContext(context);
    final textPrimary = MekaarColors.textPrimaryOf(context);
    final baseIncomingSize =
        incomingSpec.textStyle.fontSize ?? MekaarTypography.bodyMD.fontSize!;
    final baseOutgoingSize =
        outgoingSpec.textStyle.fontSize ?? MekaarTypography.bodyMD.fontSize!;

    return MekaarPhoneMockup(
      isDark: isDark,
      width: width,
      height: height,
      viewportColor: isDark ? AppColors.darkBlue : AppColors.lightBlue,
      child: Column(
        children: [
          // Header Ruang Obrolan (proporsi layar asli 300 dp)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.md,
              vertical: MekaarSpacing.sm,
            ),
            child: Row(
              children: [
                Icon(
                  MekaarIcons.back,
                  size: MekaarSizes.iconMd,
                  color: roomThemeSpec.iconColor,
                ),
                const SizedBox(width: MekaarSpacing.xs),
                Container(
                  width: MekaarSpacing.xxxl,
                  height: MekaarSpacing.xxxl,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: AppColors.blue,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    'M',
                    style: MekaarTypography.bodySM.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: MekaarSpacing.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'Pratinjau',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.bodySM.copyWith(
                          color: roomThemeSpec.textColor,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        'Daring',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.caption.copyWith(
                          color: isDark
                              ? MekaarColors.safeTeal
                              : MekaarColors.successInk,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  MekaarIcons.videocam,
                  size: MekaarSizes.iconMd,
                  color: roomThemeSpec.iconColor,
                ),
                const SizedBox(width: MekaarSpacing.md),
                Icon(
                  MekaarIcons.phone,
                  size: MekaarSizes.iconMd,
                  color: roomThemeSpec.iconColor,
                ),
              ],
            ),
          ),

          // Area Wallpaper + Bubble (zoom diterapkan pada seluruh bingkai mockup di kartu pratinjau)
          Expanded(
            child: ClipRect(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ChatPresetResolver.buildWallpaper(pref, context),
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: MekaarSpacing.md,
                      vertical: MekaarSpacing.xl,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: MekaarSpacing.md,
                              vertical: MekaarSpacing.xs,
                            ),
                            decoration: BoxDecoration(
                              color: MekaarColors.surface2Of(context)
                                  .withValues(alpha: 0.9),
                              borderRadius:
                                  BorderRadius.circular(MekaarRadius.pill),
                            ),
                            child: Text(
                              'Hari ini',
                              style: MekaarTypography.caption.copyWith(
                                color: MekaarColors.textSecondaryOf(context),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: MekaarSpacing.xl),
                        // Pesan Masuk (kiri, pendek 1 baris)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: ThemedBubbleContainer(
                            key: const ValueKey('mockup_incoming_bubble'),
                            spec: incomingSpec,
                            isMe: false,
                            constraints: const BoxConstraints(maxWidth: 216),
                            child: BubbleContentScrim(
                              scrimColor: incomingSpec.contentScrimColor,
                              child: Text(
                                'Aman terkendali?',
                                style: incomingSpec.textStyle.copyWith(
                                  fontSize: baseIncomingSize * pref.textScale,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: MekaarSpacing.md),
                        // Pesan Keluar (kanan, pendek 1 baris)
                        Align(
                          alignment: Alignment.centerRight,
                          child: ThemedBubbleContainer(
                            key: const ValueKey('mockup_outgoing_bubble'),
                            spec: outgoingSpec,
                            isMe: true,
                            constraints: const BoxConstraints(maxWidth: 216),
                            child: BubbleContentScrim(
                              scrimColor: outgoingSpec.contentScrimColor,
                              child: Text(
                                'Aman! Rute aktif',
                                style: outgoingSpec.textStyle.copyWith(
                                  fontSize: baseOutgoingSize * pref.textScale,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Komposer Bawah Ruang Obrolan (proporsi layar asli 300 dp)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              MekaarSpacing.md,
              MekaarSpacing.sm,
              MekaarSpacing.md,
              MekaarSpacing.xs,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: MekaarSpacing.lg,
                      vertical: MekaarSpacing.sm,
                    ),
                    decoration: BoxDecoration(
                      color: isDark
                          ? MekaarColors.composerPillDark
                          : MekaarColors.composerPillLight,
                      borderRadius: BorderRadius.circular(MekaarRadius.pill),
                      border: Border.all(
                        color: MekaarColors.borderOf(context)
                            .withValues(alpha: 0.6),
                      ),
                    ),
                    child: Text(
                      'Ketik pesan…',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MekaarTypography.bodySM.copyWith(
                        color: textPrimary.withValues(alpha: 0.5),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: MekaarSpacing.sm),
                Container(
                  width: MekaarSizes.avatarMd,
                  height: MekaarSizes.avatarMd,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: roomThemeSpec.primaryAccentColor,
                  ),
                  child: const Center(
                    child: Icon(
                      SolarIconsOutline.plain,
                      size: MekaarSizes.iconSm,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // ── 3. PRESET CAROUSEL & DOT INDICATORS (8 ITEMS: 7 PRESETS + 1 CUSTOM)
  // ══════════════════════════════════════════════════════════════════════════

  Widget _buildPresetCarousel(
    BuildContext context,
    ChatThemePreference pref,
    Color cardBg,
    Color cardBorderColor,
    Color textPrimary,
    Color textSecondary,
  ) {
    final notifier = ref.read(chatThemeProvider.notifier);

    final presets = [
      (
        title: 'Mekaar Core',
        subtitle: 'Slate clean & swoop',
        color: _kSwatchMekaar,
        preset: ChatThemePreset.mekaar,
        icon: SolarIconsBold.shieldCheck,
      ),
      (
        title: 'Comic Art',
        subtitle: 'Halftone pop & ink',
        color: _kSwatchComic,
        preset: ChatThemePreset.comic,
        icon: SolarIconsBold.chatRoundDots,
      ),
      (
        title: 'Neuro UI',
        subtitle: 'Soft slate 3D deboss',
        color: _kSwatchNeuro,
        preset: ChatThemePreset.neuro,
        icon: SolarIconsBold.boxMinimalistic,
      ),
      (
        title: 'Mecha Style',
        subtitle: 'Chamfer armor tactical',
        color: _kSwatchMecha,
        preset: ChatThemePreset.mecha,
        icon: SolarIconsBold.tuningSquare,
      ),
      (
        title: 'Pixel Craft',
        subtitle: 'Retro arcade voxel',
        color: _kSwatchPixel,
        preset: ChatThemePreset.pixel,
        icon: SolarIconsBold.gamepad,
      ),
      (
        title: 'Candy Pop',
        subtitle: 'Playful pink rounded',
        color: _kSwatchCandy,
        preset: ChatThemePreset.candy,
        icon: SolarIconsBold.heart,
      ),
      (
        title: 'Solar Punk',
        subtitle: 'Ivory nature leaf',
        color: _kSwatchEco,
        preset: ChatThemePreset.eco,
        icon: SolarIconsBold.leaf,
      ),
      (
        title: 'Kustom',
        subtitle: 'Racikan personal',
        color: _kSwatchCustom,
        preset: ChatThemePreset.custom,
        icon: SolarIconsBold.magicStick,
      ),
    ];

    return SizedBox(
      height: 114,
      child: ListView.separated(
        controller: _presetScrollController,
        scrollDirection: Axis.horizontal,
        physics: const BouncingScrollPhysics(),
        itemCount: presets.length,
        separatorBuilder: (context, index) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final item = presets[index];
          final isSelected = pref.preset == item.preset;

          return PressableScale(
            onTap: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              notifier.applyPreset(item.preset);
              _applyCameraTrigger(MekaarPreviewCameraTrigger.presetSelected);
              ref.read(fontFamilyProvider.notifier).setFontFamily(
                ChatThemePreference.defaultFontForPreset(item.preset),
              );
              _presetScrollController.animateTo(
                (index * 116.0).clamp(
                  0.0,
                  _presetScrollController.position.maxScrollExtent,
                ),
                duration: MekaarMotion.counter,
                curve: MekaarMotion.standard,
              );
            },
            child: AnimatedContainer(
              duration: context.motion(MekaarMotion.fast),
              width: 108,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
              decoration: BoxDecoration(
                color: cardBg,
                borderRadius: BorderRadius.circular(MekaarRadius.card),
                border: Border.all(
                  color: isSelected ? AppColors.blue : cardBorderColor,
                  width: isSelected ? 2.0 : 1.0,
                ),
                boxShadow: isSelected
                    ? [
                        BoxShadow(
                          color: AppColors.blue.withValues(alpha: 0.15),
                          blurRadius: 8,
                          offset: const Offset(0, 3),
                        ),
                      ]
                    : null,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Container(
                            width: 28,
                            height: 28,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: item.color.withValues(alpha: 0.2),
                            ),
                            child: Center(
                              child: Icon(
                                item.icon,
                                size: 15,
                                color: item.color,
                              ),
                            ),
                          ),
                          if (item.preset == ChatThemePreset.neuro)
                            Positioned(
                              right: -1,
                              bottom: -1,
                              child: Container(
                                key: const ValueKey('neuro_swatch_coral_dot'),
                                width: 8,
                                height: 8,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: NeuroThemeTokens.coral,
                                  border: Border.all(
                                    color: cardBg,
                                    width: 1.5,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (isSelected)
                        Container(
                          padding: const EdgeInsets.all(2),
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: AppColors.blue,
                          ),
                          child: const Icon(
                            MekaarIcons.check,
                            size: 10,
                            color: Colors.white,
                          ),
                        ),
                    ],
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.labelLG.copyWith(
                          fontWeight: isSelected
                              ? FontWeight.w700
                              : FontWeight.w600,
                          color: isSelected ? AppColors.blue : textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        item.subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.caption.copyWith(
                          fontWeight: FontWeight.normal,
                          color: textSecondary,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildCarouselDotIndicators(Color textSecondary) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(8, (index) {
        final isActive = _activePresetScrollIndex == index;
        return AnimatedContainer(
          duration: context.motion(MekaarMotion.normal),
          margin: const EdgeInsets.symmetric(horizontal: 3),
          width: isActive ? 18 : 6,
          height: 5,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(MekaarRadius.xs),
            color: isActive
                ? AppColors.blue
                : textSecondary.withValues(alpha: 0.25),
          ),
        );
      }),
    );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // ── 4. INLINE TAB PANELS (ZERO OCCLUSION)
  // ══════════════════════════════════════════════════════════════════════════

  Widget _buildInlineTabContent(
    BuildContext context,
    ChatThemePreference chatPref,
    Color cardBg,
    Color cardBorderColor,
    Color textPrimary,
    Color textSecondary,
  ) {
    switch (_selectedTabIndex) {
      case 0:
        return _buildBubbleShapePanel(
          context,
          chatPref,
          cardBg,
          cardBorderColor,
          textPrimary,
          textSecondary,
        );
      case 1:
        return _buildBubbleColorPanel(
          context,
          chatPref,
          cardBg,
          cardBorderColor,
          textPrimary,
          textSecondary,
        );
      case 2:
        return _buildBubbleFontPanel(
          context,
          chatPref,
          cardBg,
          cardBorderColor,
          textPrimary,
          textSecondary,
        );
      case 3:
      default:
        return _buildWallpaperPanel(
          context,
          chatPref,
          cardBg,
          cardBorderColor,
          textPrimary,
          textSecondary,
        );
    }
  }

  // ── TAB 0: BENTUK GELEMBUNG (7 Bentuk Preset Vertikal) ──
  Widget _buildBubbleShapePanel(
    BuildContext context,
    ChatThemePreference chatPref,
    Color cardBg,
    Color cardBorderColor,
    Color textPrimary,
    Color textSecondary,
  ) {
    final notifier = ref.read(chatThemeProvider.notifier);

    final bubbleShapes = [
      (
        style: ChatBubbleStyle.modernPill,
        title: 'Modern Pill (Mekaar Core)',
        desc: 'Membulat halus 20px khas kenyamanan Mekaar Core',
        icon: SolarIconsBold.shieldCheck,
      ),
      (
        style: ChatBubbleStyle.playfulOutlined,
        title: 'Comic Retro Ink',
        desc: 'Border hitam tebal pop-art & ekor gelembung runcing retro',
        icon: SolarIconsBold.chatRoundDots,
      ),
      (
        style: ChatBubbleStyle.neumorphicSoft,
        title: 'Neumorphic Soft (Neuro UI)',
        desc: 'Efek timbul & inset deboss 3D lembut menyatu kanvas',
        icon: SolarIconsBold.boxMinimalistic,
      ),
      (
        style: ChatBubbleStyle.mechaChamfer,
        title: 'Mecha Tactical Armor',
        desc: 'Sudut terpotong chamfer 45° dengan aksen cyber laser tajam',
        icon: SolarIconsBold.tuningSquare,
      ),
      (
        style: ChatBubbleStyle.pixelGardenStyle,
        title: 'Pixel Craft Voxel',
        desc: 'Siku piksel arcade 0px dengan bayangan voxel bertingkat',
        icon: SolarIconsBold.gamepad,
      ),
      (
        style: ChatBubbleStyle.classicRounded,
        title: 'Candy Jelly Rounded',
        desc: 'Bubbly rounded 22px playful, ceria, dan memikat',
        icon: SolarIconsBold.heart,
      ),
      (
        style: ChatBubbleStyle.solarpunkLeaf,
        title: 'Solarpunk Leaf (Solar Punk)',
        desc: 'Kelopak daun melengkung asimetris organik dan menenangkan',
        icon: SolarIconsBold.leaf,
      ),
    ];

    return CustomCard(
      margin: EdgeInsets.zero,
      padding: EdgeInsets.zero,
      borderRadius: MekaarRadius.card,
      child: Column(
        children: List.generate(bubbleShapes.length, (index) {
          final item = bubbleShapes[index];
          final isSelected = chatPref.bubbleStyle == item.style;
          final isLast = index == bubbleShapes.length - 1;

          return Column(
            children: [
              InkWell(
                onTap: () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  notifier.setBubbleStyle(item.style);
                  _applyCameraTrigger(MekaarPreviewCameraTrigger.styleChanged);
                },
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: MekaarSizes.touchTargetMin,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: MekaarSpacing.lg,
                      vertical: MekaarSpacing.md,
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: MekaarSpacing.xxxl,
                          height: MekaarSpacing.xxxl,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isSelected
                                ? AppColors.blue.withValues(alpha: 0.15)
                                : cardBorderColor.withValues(alpha: 0.3),
                          ),
                          child: Center(
                            child: Icon(
                              item.icon,
                              size: MekaarSpacing.lg,
                              color: isSelected ? AppColors.blue : textSecondary,
                            ),
                          ),
                        ),
                        const SizedBox(width: MekaarSpacing.md),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                item.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: MekaarTypography.labelLG.copyWith(
                                  fontWeight: isSelected
                                      ? FontWeight.w700
                                      : FontWeight.w600,
                                  color: isSelected
                                      ? AppColors.blue
                                      : textPrimary,
                                ),
                              ),
                              const SizedBox(height: MekaarSpacing.xxs),
                              Text(
                                item.desc,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: MekaarTypography.subtitle.copyWith(
                                  color: textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: MekaarSpacing.xs),
                        if (isSelected)
                          const Icon(
                            SolarIconsBold.checkCircle,
                            size: MekaarSizes.iconMd,
                            color: AppColors.blue,
                          )
                        else
                          Container(
                            width: MekaarSizes.iconSm,
                            height: MekaarSizes.iconSm,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: cardBorderColor,
                                width: 1.5,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
              if (!isLast) const MekaarCardDivider(indent: 56),
            ],
          );
        }),
      ),
    );
  }

  // ── TAB 1: WARNA GELEMBUNG (Inline Palet, Gradasi Keluar & Masuk) ──
  Widget _buildBubbleColorPanel(
    BuildContext context,
    ChatThemePreference chatPref,
    Color cardBg,
    Color cardBorderColor,
    Color textPrimary,
    Color textSecondary,
  ) {
    final notifier = ref.read(chatThemeProvider.notifier);

    final currentOutgoingC1 = chatPref.outgoingColor1 ?? '#136CFC';
    final currentOutgoingC2 = chatPref.outgoingColor2;
    final currentIncomingC1 = chatPref.incomingColor1 ?? '#E2E8F0';
    final currentIncomingC2 = chatPref.incomingColor2;

    final targetC1 = _isOutgoingColorTab
        ? currentOutgoingC1
        : currentIncomingC1;
    final targetC2 = _isOutgoingColorTab
        ? currentOutgoingC2
        : currentIncomingC2;
    final isGradActive = _enableGradient || targetC2 != null;

    final activePresetGradients = _isOutgoingColorTab
        ? _kOutgoingGradients
        : _kIncomingGradients;

    return Container(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Sub-Segment Terpusat: Gelembung Saya vs Gelembung Teman
          MekaarSlidingSegmentBar(
            margin: EdgeInsets.zero,
            height: 36,
            tabs: const ['Pesan Saya (Keluar)', 'Pesan Teman (Masuk)'],
            selectedIndex: _isOutgoingColorTab ? 0 : 1,
            onTabSelected: (index) {
              setState(() {
                _isOutgoingColorTab = index == 0;
              });
            },
          ),
          const SizedBox(height: 14),

          // Preset Gradasi Siap Pakai (Tersedia untuk Keluar Maupun Masuk)
          Text(
            _isOutgoingColorTab
                ? 'Preset Gradasi Pesan Saya:'
                : 'Preset Gradasi Pesan Teman:',
            style: MekaarTypography.labelMD.copyWith(
              fontWeight: FontWeight.w600,
              color: textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: activePresetGradients.map((g) {
                final c1 = _parseHex(g.c1);
                final c2 = _parseHex(g.c2);
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: InkWell(
                    onTap: () {
                      HapticService.trigger(MekaarHapticIntent.selection);
                      setState(() {
                        _enableGradient = true;
                      });
                      if (_isOutgoingColorTab) {
                        _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                        notifier.setCustomOutgoingColors(
                          color1: g.c1,
                          color2: g.c2,
                        );
                      } else {
                        _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                        notifier.setCustomIncomingColors(
                          color1: g.c1,
                          color2: g.c2,
                        );
                      }
                    },
                    borderRadius: BorderRadius.circular(MekaarRadius.pill),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        border: Border.all(color: cardBorderColor, width: 1),
                        borderRadius: BorderRadius.circular(MekaarRadius.pill),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 12,
                            height: 12,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: LinearGradient(
                                colors: [c1, c2],
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            g.name,
                            style: MekaarTypography.bodySM.copyWith(
                              color: textPrimary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
          const SizedBox(height: 14),

          // Switch Aktifkan Gradasi 2 Warna
          MekaarSwitchTile(
            title: MekaarCopy.chatThemeUseGradientTitle,
            value: isGradActive,
            activeColor: MekaarColors.primaryOf(context),
            padding: EdgeInsets.zero,
            onChanged: (val) {
              setState(() {
                _enableGradient = val;
              });
              if (_isOutgoingColorTab) {
                _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                notifier.setCustomOutgoingColors(
                  color1: targetC1,
                  color2: val ? (targetC2 ?? '#7F77DD') : null,
                );
              } else {
                _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                notifier.setCustomIncomingColors(
                  color1: targetC1,
                  color2: val ? (targetC2 ?? '#94A3B8') : null,
                );
              }
            },
          ),
          const SizedBox(height: 10),

          // Swatches Warna 1 (Utama)
          Text(
            isGradActive ? 'Warna 1 (Awal):' : 'Pilihan Warna Swatch:',
            style: MekaarTypography.labelMD.copyWith(
              fontWeight: FontWeight.w600,
              color: textSecondary,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _kColorSwatches.map((hex) {
              final color = _parseHex(hex);
              final isSelected = targetC1.toUpperCase() == hex.toUpperCase();
              void selectColor1() {
                HapticService.trigger(MekaarHapticIntent.selection);
                if (_isOutgoingColorTab) {
                  _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                  notifier.setCustomOutgoingColors(
                    color1: hex,
                    color2: isGradActive ? targetC2 : null,
                  );
                } else {
                  _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                  notifier.setCustomIncomingColors(
                    color1: hex,
                    color2: isGradActive ? targetC2 : null,
                  );
                }
              }

              return Semantics(
                button: true,
                excludeSemantics: true,
                selected: isSelected,
                label: 'Pilih warna gelembung $hex',
                onTap: selectColor1,
                child: MekaarFocusable(
                  borderRadius: BorderRadius.circular(MekaarRadius.pill),
                  onActivate: selectColor1,
                  child: GestureDetector(
                    onTap: selectColor1,
                    child: Container(
                      width: 30,
                      height: 30,
                      decoration: BoxDecoration(
                        color: color,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: isSelected ? Colors.white : Colors.black26,
                          width: isSelected ? 2.5 : 1.0,
                        ),
                        boxShadow: isSelected
                            ? [
                                BoxShadow(
                                  color: color.withValues(alpha: 0.6),
                                  blurRadius: 5,
                                ),
                              ]
                            : null,
                      ),
                      child: isSelected
                          ? Icon(
                              MekaarIcons.check,
                              size: 14,
                              color: color.computeLuminance() < 0.45
                                  ? Colors.white
                                  : Colors.black,
                            )
                          : null,
                    ),
                  ),
                ),
              );
            }).toList(),
          ),

          // Swatches Warna 2 (Gradasi Akhir) jika gradasi aktif
          if (isGradActive) ...[
            const SizedBox(height: 14),
            Text(
              'Warna 2 (Akhir Gradasi):',
              style: MekaarTypography.labelMD.copyWith(
                fontWeight: FontWeight.w600,
                color: textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: _kColorSwatches.map((hex) {
                final color = _parseHex(hex);
                final isSelected =
                    targetC2 != null &&
                    targetC2.toUpperCase() == hex.toUpperCase();
                void selectColor2() {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  if (_isOutgoingColorTab) {
                    _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                    notifier.setCustomOutgoingColors(
                      color1: targetC1,
                      color2: hex,
                    );
                  } else {
                    _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                    notifier.setCustomIncomingColors(
                      color1: targetC1,
                      color2: hex,
                    );
                  }
                }

                return Semantics(
                  button: true,
                  excludeSemantics: true,
                  selected: isSelected,
                  label: 'Pilih warna akhir gradasi $hex',
                  onTap: selectColor2,
                  child: MekaarFocusable(
                    borderRadius: BorderRadius.circular(MekaarRadius.pill),
                    onActivate: selectColor2,
                    child: GestureDetector(
                      onTap: selectColor2,
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: color,
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: isSelected ? Colors.white : Colors.black26,
                            width: isSelected ? 2.5 : 1.0,
                          ),
                          boxShadow: isSelected
                              ? [
                                  BoxShadow(
                                    color: color.withValues(alpha: 0.6),
                                    blurRadius: 5,
                                  ),
                                ]
                              : null,
                        ),
                        child: isSelected
                            ? Icon(
                                MekaarIcons.check,
                                size: 14,
                                color: color.computeLuminance() < 0.45
                                    ? Colors.white
                                    : Colors.black,
                              )
                            : null,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ],

          // Tombol Reset Warna Custom ke Preset
          if (chatPref.useCustomBubbleColors) ...[
            const SizedBox(height: 14),
            Center(
              child: TextButton.icon(
                onPressed: () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  notifier.resetCustomBubbleColors();
                  _applyCameraTrigger(MekaarPreviewCameraTrigger.colorChanged);
                  setState(() {
                    _enableGradient = false;
                  });
                  MekaarSnackbar.success(
                    context,
                    'Warna gelembung dikembalikan ke warna bawaan preset!',
                  );
                },
                icon: const Icon(SolarIconsOutline.restart, size: 14),
                label: Text(
                  'Gunakan Warna Bawaan Preset',
                  style: MekaarTypography.bodySM.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ── TAB 2: GAYA FONT OBROLAN (Modern & Clean vs Playful & Komik) ──
  Widget _buildBubbleFontPanel(
    BuildContext context,
    ChatThemePreference chatPref,
    Color cardBg,
    Color cardBorderColor,
    Color textPrimary,
    Color textSecondary,
  ) {
    final currentFontKey = chatPref.effectiveFontFamily;
    final notifier = ref.read(fontFamilyProvider.notifier);

    final currentCategory = _selectedFontCategoryIndex == 0
        ? FontCategory.modern
        : FontCategory.playful;
    final fonts = AppFontFamily.availableFonts
        .where((f) => f.category == currentCategory)
        .toList();

    return CustomCard(
      margin: EdgeInsets.zero,
      borderRadius: MekaarRadius.card,
      padding: const EdgeInsets.all(MekaarSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: MekaarSpacing.sm,
            runSpacing: MekaarSpacing.xs,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                'Pilih Tipografi Pesan',
                style: MekaarTypography.labelLG.copyWith(
                  fontWeight: FontWeight.w700,
                  color: textPrimary,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: MekaarSpacing.sm,
                  vertical: MekaarSpacing.xxs,
                ),
                decoration: BoxDecoration(
                  color: MekaarColors.accentOf(context).withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(MekaarRadius.sm),
                ),
                child: Text(
                  'Khusus Ruang Chat',
                  style: MekaarTypography.caption.copyWith(
                    color: MekaarColors.accentOf(context),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: MekaarSpacing.md),
          MekaarSlidingSegmentBar(
            margin: EdgeInsets.zero,
            height: 36,
            tabs: const ['Modern & Clean', 'Playful & Komik'],
            selectedIndex: _selectedFontCategoryIndex,
            onTabSelected: (index) {
              setState(() {
                _selectedFontCategoryIndex = index;
              });
            },
          ),
          const SizedBox(height: MekaarSpacing.md),
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: fonts.length,
            separatorBuilder: (_, index) =>
                const MekaarCardDivider(fullWidth: true),
            itemBuilder: (ctx, idx) {
              final font = fonts[idx];
              final isSelected = font.key == currentFontKey;
              return InkWell(
                borderRadius: BorderRadius.circular(MekaarRadius.sub),
                onTap: () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  ref.read(chatThemeProvider.notifier).setCustomFontFamily(font.key);
                  _applyCameraTrigger(MekaarPreviewCameraTrigger.fontChanged);
                  notifier.setFontFamily(font.key);
                },
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minHeight: MekaarSizes.touchTargetMin,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: MekaarSpacing.sm,
                      vertical: MekaarSpacing.sm,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                font.displayName,
                                style: GoogleFonts.getFont(
                                  font.key,
                                  textStyle: MekaarTypography.bodyMD,
                                  fontWeight: isSelected
                                      ? FontWeight.bold
                                      : FontWeight.w600,
                                  color: isSelected
                                      ? MekaarColors.accentOf(context)
                                      : textPrimary,
                                ),
                              ),
                              const SizedBox(height: MekaarSpacing.xxs),
                              Text(
                                font.subtitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: MekaarTypography.subtitle.copyWith(
                                  color: textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (isSelected)
                          Icon(
                            SolarIconsBold.checkCircle,
                            color: MekaarColors.accentOf(context),
                            size: MekaarSizes.iconMd,
                          ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  // ── TAB 3: WALLPAPER (List Vertikal Terpadu — 7 Preset + 1 Galeri HP) ──
  Widget _buildWallpaperPanel(
    BuildContext context,
    ChatThemePreference chatPref,
    Color cardBg,
    Color cardBorderColor,
    Color textPrimary,
    Color textSecondary,
  ) {
    final notifier = ref.read(chatThemeProvider.notifier);

    final wallpapers = [
      (
        type: WallpaperType.solidColor,
        title: 'Mekaar Clean Canvas',
        desc: 'Latar bersih adaptif siang & malam (Default)',
        icon: SolarIconsBold.shieldCheck,
        color: _kSwatchMekaar,
      ),
      (
        type: WallpaperType.comicHalftone,
        title: 'Comic Halftone',
        desc: 'Pola titik halftone pop-art retro bergaris',
        icon: SolarIconsBold.chatRoundDots,
        color: _kSwatchComic,
      ),
      (
        type: WallpaperType.neumorphicCanvas,
        title: 'Neumorphic Slate Canvas',
        desc: 'Tekstur lembut timbul menyatu dengan kanvas',
        icon: SolarIconsBold.boxMinimalistic,
        color: _kSwatchNeuro,
      ),
      (
        type: WallpaperType.mechaBlueprintGrid,
        title: 'Mecha Blueprint Grid',
        desc: 'Kisi blueprint taktis futuristik berpresisi tinggi',
        icon: SolarIconsBold.tuningSquare,
        color: _kSwatchMecha,
      ),
      (
        type: WallpaperType.pixelGardenCanvas,
        title: 'Pixel Craft Voxel Canvas',
        desc: 'Kisi piksel arcade 8-bit retro dengan bayangan voxel',
        icon: SolarIconsBold.gamepad,
        color: _kSwatchPixel,
      ),
      (
        type: WallpaperType.pattern,
        title: 'Pola Candy Polka',
        desc: 'Taburan bintik ceria manis playful',
        icon: SolarIconsBold.heart,
        color: _kSwatchCandy,
      ),
      (
        type: WallpaperType.solarpunkCanvas,
        title: 'Solarpunk Calm Canvas',
        desc: 'Tekstur dedaunan alami bernuansa tenang & ivory',
        icon: SolarIconsBold.leaf,
        color: _kSwatchEco,
      ),
      (
        type: WallpaperType.customImage,
        title: 'Pilih Foto dari Galeri',
        desc: 'Gunakan foto pribadi dari penyimpanan HP sebagai wallpaper',
        icon: SolarIconsBold.gallery,
        color: AppColors.blue,
      ),
    ];

    return Column(
      children: List.generate(wallpapers.length, (index) {
          final item = wallpapers[index];
          final isSelected = chatPref.wallpaperType == item.type;
          final isLast = index == wallpapers.length - 1;

          return Column(
            children: [
              InkWell(
                onTap: () {
                  HapticService.trigger(MekaarHapticIntent.selection);
                  if (item.type == WallpaperType.customImage) {
                    _pickImageFromGallery();
                  } else {
                    notifier.setWallpaper(item.type);
                    _applyCameraTrigger(MekaarPreviewCameraTrigger.wallpaperChanged);
                  }
                },
                borderRadius: BorderRadius.vertical(
                  top: index == 0 ? const Radius.circular(14) : Radius.zero,
                  bottom: isLast ? const Radius.circular(14) : Radius.zero,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.md,
                    vertical: MekaarSpacing.md,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: MekaarSpacing.xxxl,
                        height: MekaarSpacing.xxxl,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: item.color.withValues(alpha: 0.18),
                        ),
                        child: Center(
                          child: Icon(
                            item.icon,
                            size: MekaarSpacing.lg,
                            color: item.color,
                          ),
                        ),
                      ),
                      const SizedBox(width: MekaarSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: MekaarTypography.bodyMD.copyWith(
                                fontWeight: isSelected
                                    ? FontWeight.w700
                                    : FontWeight.w600,
                                color: isSelected
                                    ? AppColors.blue
                                    : textPrimary,
                              ),
                            ),
                            const SizedBox(height: MekaarSpacing.xxs),
                            Text(
                              item.desc,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: MekaarTypography.caption.copyWith(
                                fontWeight: FontWeight.normal,
                                color: textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: MekaarSpacing.xs),
                      if (isSelected)
                        const Icon(
                          SolarIconsBold.checkCircle,
                          size: MekaarSizes.iconMd,
                          color: AppColors.blue,
                        )
                      else
                        Container(
                          width: MekaarSizes.iconSm,
                          height: MekaarSizes.iconSm,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: cardBorderColor,
                              width: 1.5,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (!isLast)
                Divider(
                  height: 1,
                  thickness: 0.8,
                  indent: 48,
                  endIndent: 0,
                  color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
                ),
            ],
          );
        }),
      );
  }

  // ══════════════════════════════════════════════════════════════════════════
  // ── 5. UKURAN TEKS SLIDER CARD & RESET BUTTON
  // ══════════════════════════════════════════════════════════════════════════

  Widget _buildTextScaleCard(
    BuildContext context,
    ChatThemePreference pref,
    Color cardBg,
    Color borderColor,
    Color textPrimary,
    Color textSecondary,
  ) {
    final notifier = ref.read(chatThemeProvider.notifier);
    final percentage = (pref.textScale * 100).toInt();

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(
                child: Text(
                  'Ukuran Teks Obrolan',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: MekaarTypography.bodyMD.copyWith(
                    fontWeight: FontWeight.w600,
                    color: textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: MekaarSpacing.sm),
              Text(
                '$percentage%',
                style: MekaarTypography.labelLG.copyWith(
                  fontWeight: FontWeight.w700,
                  color: AppColors.blue,
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: AppColors.blue,
              inactiveTrackColor: AppColors.blue.withValues(alpha: 0.15),
              thumbColor: AppColors.blue,
              overlayColor: AppColors.blue.withValues(alpha: 0.12),
              trackHeight: 3,
            ),
            child: Slider(
              value: pref.textScale.clamp(0.8, 1.4),
              min: 0.8,
              max: 1.4,
              divisions: 6,
              onChanged: (val) {
                notifier.setTextScale(val);
                _applyCameraTrigger(MekaarPreviewCameraTrigger.textScaleChanged);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildResetButton(BuildContext context, Color textSecondary) {
    return Center(
      child: InkWell(
        onTap: () {
          HapticService.trigger(MekaarHapticIntent.selection);
          ref.read(chatThemeProvider.notifier).resetToDefault();
          _applyCameraTrigger(MekaarPreviewCameraTrigger.reset);
          setState(() {
            _enableGradient = false;
          });
          MekaarSnackbar.success(
            context,
            'Tema chat berhasil dikembalikan ke default!',
          );
        },
        borderRadius: BorderRadius.circular(MekaarRadius.sm),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(SolarIconsOutline.restart, size: 16, color: textSecondary),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  'Reset ke Mekaar (default)',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: MekaarTypography.bodySM.copyWith(
                    color: textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
