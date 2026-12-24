import 'package:flutter/material.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/motion.dart';
import '../constants/shadows.dart';
import '../constants/typography.dart';

/// Keadaan kamera pratinjau di dalam [MekaarPhoneMockup].
enum MekaarPreviewCameraMode {
  /// Tampilan layar penuh ponsel (preset, wallpaper, reset, tema global).
  full,

  /// Zoom ke area gelembung pesan (kustomisasi bentuk, warna, font, skala teks).
  bubbleZoom,
}

/// Pemicu perubahan kamera pratinjau tema obrolan.
enum MekaarPreviewCameraTrigger {
  presetSelected,
  tabShape,
  tabColor,
  tabFont,
  tabWallpaper,
  styleChanged,
  colorChanged,
  fontChanged,
  wallpaperChanged,
  textScaleChanged,
  reset,
}

/// Fungsi murni penentu mode kamera pratinjau berdasarkan pemicu terakhir.
MekaarPreviewCameraMode resolvePreviewCameraMode(
  MekaarPreviewCameraTrigger trigger,
) {
  switch (trigger) {
    case MekaarPreviewCameraTrigger.presetSelected:
    case MekaarPreviewCameraTrigger.tabWallpaper:
    case MekaarPreviewCameraTrigger.wallpaperChanged:
    case MekaarPreviewCameraTrigger.reset:
      return MekaarPreviewCameraMode.full;
    case MekaarPreviewCameraTrigger.tabShape:
    case MekaarPreviewCameraTrigger.tabColor:
    case MekaarPreviewCameraTrigger.tabFont:
    case MekaarPreviewCameraTrigger.styleChanged:
    case MekaarPreviewCameraTrigger.colorChanged:
    case MekaarPreviewCameraTrigger.fontChanged:
    case MekaarPreviewCameraTrigger.textScaleChanged:
      return MekaarPreviewCameraMode.bubbleZoom;
  }
}

/// Label chip penanda mode kamera yang sejajar di kedua mode.
///
/// Literal "Zoom Gelembung" dilarang di seluruh `lib/`.
String previewCameraModeLabel(MekaarPreviewCameraMode mode) {
  switch (mode) {
    case MekaarPreviewCameraMode.full:
      return 'Layar Penuh';
    case MekaarPreviewCameraMode.bubbleZoom:
      return 'Fokus Gelembung';
  }
}

/// Transform kamera murni tampilan di dalam viewport [MekaarPhoneMockup].
///
/// Bekerja sebagai transform skala tambahan di atas skala dasar mockup.
/// Tidak mengubah ukuran asli gelembung pesan maupun preferensi pengguna,
/// serta menghormati preferensi pengurangan gerak sistem lewat [MekaarMotionContext].
class MekaarPreviewCameraTransform extends StatelessWidget {
  static const Key transformKey = Key('mekaar_preview_camera_transform');

  const MekaarPreviewCameraTransform({
    super.key,
    required this.mode,
    required this.child,
    this.zoomScale = 1.42,
    this.zoomAlignment = Alignment.center,
  });

  final MekaarPreviewCameraMode mode;
  final Widget child;
  final double zoomScale;
  final Alignment zoomAlignment;

  @override
  Widget build(BuildContext context) {
    final isZoomed = mode == MekaarPreviewCameraMode.bubbleZoom;
    return ClipRect(
      child: AnimatedScale(
        key: transformKey,
        scale: isZoomed ? zoomScale : 1.0,
        alignment: zoomAlignment,
        duration: context.motion(MekaarMotion.normal),
        curve: MekaarMotion.emphasized,
        child: child,
      ),
    );
  }
}

/// Komponen tunggal bingkai mockup ponsel MEKAAR untuk pratinjau tema.
///
/// Isi dirender pada lebar kanvas internal [defaultInternalWidth] (±300 dp)
/// lalu diskalakan masuk viewport (±126 dp, bingkai ±136×276 dp, skala ±0,42)
/// menggunakan transform skala terpusat. Pemanggil tidak boleh mengecilkan
/// font/ukuran sendiri untuk meniru bingkai sempit.
///
/// Murni tampilan: dibungkus [IgnorePointer], tidak memicu jaringan, dan tidak
/// membaca data pengguna asli. Seluruh pratinjau tema global maupun tema obrolan
/// WAJIB memakai widget sentral ini.
class MekaarPhoneMockup extends StatelessWidget {
  static const Key frameKey = Key('mekaar_phone_mockup_frame');
  static const Key viewportKey = Key('mekaar_phone_mockup_viewport');
  static const Key scaledCanvasKey = ValueKey(
    'mekaar_phone_mockup_scaled_canvas',
  );
  static const Key internalCanvasKey = ValueKey(
    'mekaar_phone_mockup_internal_canvas',
  );

  /// Lebar bingkai luar baku (126 dp viewport + 2×5 dp bezel).
  static const double defaultFrameWidth = 136.0;

  /// Tinggi bingkai luar baku agar rasio viewport mendekati ponsel nyata.
  static const double defaultFrameHeight = 276.0;

  /// Lebar kanvas internal setara layar ponsel asli (±300 dp).
  static const double defaultInternalWidth = 300.0;

  /// Lebar viewport dalam pada bingkai baku (±126 dp).
  static const double defaultViewportWidth = 126.0;

  /// Ambang minimum lebar untuk mempertahankan layout dua kolom berdampingan.
  /// Dua kolom bertahan pada 360 dp maupun 320 dp; hanya menumpuk bila < 280 dp.
  static const double twoColumnMinWidth = 280.0;

  /// Ketebalan border luar bingkai (bezel total = MekaarSpacing.xs + 1.0 = 5 dp/sisi).
  static const double _frameBorderWidth = 1.0;

  const MekaarPhoneMockup({
    super.key,
    required this.child,
    this.isDark = false,
    this.width = defaultFrameWidth,
    this.height = defaultFrameHeight,
    this.internalWidth = defaultInternalWidth,
    this.viewportColor,
    this.statusBarTime = '09:41',
    this.showStatusBar = true,
  });

  final Widget child;
  final bool isDark;
  final double width;
  final double height;
  final double internalWidth;
  final Color? viewportColor;
  final String statusBarTime;
  final bool showStatusBar;

  /// Rasio skala dasar bawaan (126 / 300 = 0.42).
  static double get defaultBaseScale =>
      defaultViewportWidth / defaultInternalWidth;

  @override
  Widget build(BuildContext context) {
    final effectiveViewportBg = viewportColor ??
        (isDark ? AppColors.darkBlue : AppColors.lightBlue);
    final frameColor = isDark
        ? MekaarColors.stealthCard
        : AppColors.darkBlue;
    final statusIconColor = isDark
        ? MekaarColors.textPrimaryDark
        : MekaarColors.textPrimaryLight;

    return IgnorePointer(
      child: RepaintBoundary(
        child: Container(
          key: frameKey,
          width: width,
          height: height,
          padding: const EdgeInsets.all(MekaarSpacing.xs),
          decoration: BoxDecoration(
            color: frameColor,
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            border: Border.all(
              color: isDark
                  ? MekaarColors.stealthCardBorder
                  : MekaarColors.borderDark,
              width: _frameBorderWidth,
            ),
            boxShadow: MekaarShadows.floating,
          ),
          child: ClipRRect(
            key: viewportKey,
            borderRadius: BorderRadius.circular(MekaarRadius.md),
            child: AnimatedContainer(
              duration: context.motion(MekaarMotion.normal),
              curve: MekaarMotion.standard,
              color: effectiveViewportBg,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final viewportWidth = constraints.maxWidth.isFinite
                      ? constraints.maxWidth
                      : defaultViewportWidth;
                  final viewportHeight = constraints.maxHeight.isFinite
                      ? constraints.maxHeight
                      : height - (MekaarSpacing.xs + _frameBorderWidth) * 2;
                  final scale = (viewportWidth / internalWidth).clamp(0.1, 1.0);
                  final internalHeight = viewportHeight / scale;

                  return OverflowBox(
                    alignment: Alignment.topLeft,
                    minWidth: internalWidth,
                    maxWidth: internalWidth,
                    minHeight: internalHeight,
                    maxHeight: internalHeight,
                    child: Transform.scale(
                      key: scaledCanvasKey,
                      scale: scale,
                      alignment: Alignment.topLeft,
                      child: SizedBox(
                        key: internalCanvasKey,
                        width: internalWidth,
                        height: internalHeight,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (showStatusBar)
                              _MockupStatusBar(
                                time: statusBarTime,
                                color: statusIconColor,
                                bezelColor: frameColor,
                              ),
                            Expanded(child: child),
                            Center(
                              child: Container(
                                width: internalWidth * 0.36,
                                height: MekaarSpacing.xs,
                                margin: const EdgeInsets.symmetric(
                                  vertical: MekaarSpacing.sm,
                                ),
                                decoration: BoxDecoration(
                                  color: statusIconColor.withValues(alpha: 0.25),
                                  borderRadius:
                                      BorderRadius.circular(MekaarRadius.pill),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MockupStatusBar extends StatelessWidget {
  const _MockupStatusBar({
    required this.time,
    required this.color,
    required this.bezelColor,
  });

  final String time;
  final Color color;
  final Color bezelColor;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        MekaarSpacing.lg,
        MekaarSpacing.sm,
        MekaarSpacing.lg,
        MekaarSpacing.xs,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            time,
            style: MekaarTypography.caption.copyWith(
              color: color,
              fontWeight: FontWeight.w700,
            ),
          ),
          Container(
            width: MekaarSpacing.xxxl * 2,
            height: MekaarSpacing.lg,
            decoration: BoxDecoration(
              color: bezelColor,
              borderRadius: BorderRadius.circular(MekaarRadius.pill),
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.signal_cellular_alt,
                size: MekaarSizes.iconSm,
                color: color,
              ),
              const SizedBox(width: MekaarSpacing.xxs),
              Icon(
                Icons.wifi,
                size: MekaarSizes.iconSm,
                color: color,
              ),
              const SizedBox(width: MekaarSpacing.xxs),
              Icon(
                Icons.battery_full,
                size: MekaarSizes.iconSm,
                color: color,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
