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

/// Transform kamera murni tampilan di dalam viewport [MekaarPhoneMockup].
///
/// Tidak mengubah ukuran asli gelembung pesan maupun preferensi pengguna,
/// serta menghormati preferensi pengurangan gerak sistem lewat [MekaarMotionContext].
class MekaarPreviewCameraTransform extends StatelessWidget {
  static const Key transformKey = Key('mekaar_preview_camera_transform');

  const MekaarPreviewCameraTransform({
    super.key,
    required this.mode,
    required this.child,
    this.zoomScale = 1.38,
    this.zoomAlignment = const Alignment(0, -0.05),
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
/// Murni tampilan: dibungkus [IgnorePointer], tidak memicu jaringan, dan tidak
/// membaca data pengguna asli. Seluruh pratinjau tema global maupun tema obrolan
/// WAJIB memakai widget sentral ini.
class MekaarPhoneMockup extends StatelessWidget {
  static const Key frameKey = Key('mekaar_phone_mockup_frame');
  static const Key viewportKey = Key('mekaar_phone_mockup_viewport');

  const MekaarPhoneMockup({
    super.key,
    required this.child,
    this.isDark = false,
    this.width = 160,
    this.height = 310,
    this.viewportColor,
    this.statusBarTime = '09:41',
    this.showStatusBar = true,
  });

  final Widget child;
  final bool isDark;
  final double width;
  final double height;
  final Color? viewportColor;
  final String statusBarTime;
  final bool showStatusBar;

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
          padding: const EdgeInsets.all(MekaarSpacing.xs + MekaarSpacing.xxs),
          decoration: BoxDecoration(
            color: frameColor,
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            border: Border.all(
              color: isDark
                  ? MekaarColors.stealthCardBorder
                  : MekaarColors.borderDark,
              width: 1.5,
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
                      width: width * 0.34,
                      height: 3,
                      margin: const EdgeInsets.symmetric(
                        vertical: MekaarSpacing.xs,
                      ),
                      decoration: BoxDecoration(
                        color: statusIconColor.withValues(alpha: 0.25),
                        borderRadius: BorderRadius.circular(MekaarRadius.pill),
                      ),
                    ),
                  ),
                ],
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
        MekaarSpacing.sm,
        MekaarSpacing.xs,
        MekaarSpacing.sm,
        MekaarSpacing.xxs,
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
            width: 34,
            height: 10,
            decoration: BoxDecoration(
              color: bezelColor,
              borderRadius: BorderRadius.circular(MekaarRadius.pill),
            ),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.signal_cellular_alt, size: 10, color: color),
              const SizedBox(width: MekaarSpacing.xxs),
              Icon(Icons.wifi, size: 10, color: color),
              const SizedBox(width: MekaarSpacing.xxs),
              Icon(Icons.battery_full, size: 10, color: color),
            ],
          ),
        ],
      ),
    );
  }
}
