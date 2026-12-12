import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';
import '../constants/colors.dart';
import '../constants/typography.dart';
import '../services/haptic_service.dart';

/// MekaarTopBar — Header sub-screen terpusat Mekaar (Desain 2: Stacked Two-Row / Large Header).
///
/// Baris 1: Tombol kembali (<) dengan lingkaran squircle di kiri, dan action icon / trailing widget di kanan.
/// Baris 2: Judul besar (Large Title) selebar layar tanpa risiko pemotongan teks (*anti-truncation*) + subtitle opsional.
///
/// Dapat digunakan langsung sebagai:
/// 1. `appBar: MekaarTopBar(...)` di dalam [MekaarScaffold] atau [Scaffold] (sebagai [PreferredSizeWidget]), ATAU
/// 2. Widget biasa di dalam [Column] / [SafeArea].
class MekaarTopBar extends StatelessWidget implements PreferredSizeWidget {
  const MekaarTopBar({
    super.key,
    required this.title,
    this.subtitle,
    this.onBack,
    this.trailing,
    this.actions,
    this.showBackButton = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    this.maxTitleLines = 1,
  });

  final String title;
  final String? subtitle;
  final VoidCallback? onBack;
  final Widget? trailing;
  final List<Widget>? actions;
  final bool showBackButton;
  final EdgeInsetsGeometry padding;
  final int maxTitleLines;

  @override
  Widget build(BuildContext context) {
    final canPop = showBackButton && (Navigator.canPop(context) || onBack != null);

    Widget? effectiveTrailing;
    if (trailing != null) {
      effectiveTrailing = trailing;
    } else if (actions != null && actions!.isNotEmpty) {
      effectiveTrailing = Row(
        mainAxisSize: MainAxisSize.min,
        children: actions!,
      );
    }

    return SafeArea(
      bottom: false,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final content = Padding(
            padding: padding,
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  if (canPop)
                    IconButton(
                      tooltip: 'Kembali',
                      onPressed: () {
                        HapticService.trigger(MekaarHapticIntent.selection);
                        if (onBack != null) {
                          onBack!();
                        } else {
                          Navigator.of(context).pop();
                        }
                      },
                      icon: Icon(
                        SolarIconsOutline.altArrowLeft,
                        color: MekaarColors.textPrimaryOf(context),
                        size: 20,
                      ),
                      style: IconButton.styleFrom(
                        backgroundColor:
                            MekaarColors.surface2Of(context).withValues(alpha: 0.85),
                        side: BorderSide(
                          color: MekaarColors.cardBorderOf(context)
                              .withValues(alpha: 0.8),
                          width: 1.0,
                        ),
                        shape: const CircleBorder(),
                      ),
                    )
                  else
                    const SizedBox(width: 40, height: 40),
                  ?effectiveTrailing,
                ],
              ),
              const SizedBox(height: 14),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: maxTitleLines,
                      overflow: TextOverflow.ellipsis,
                      style: MekaarTypography.headingLG.copyWith(
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                        color: MekaarColors.textPrimaryOf(context),
                        letterSpacing: -0.5,
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        subtitle!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.subtitle.copyWith(
                          color: MekaarColors.textSecondaryOf(context),
                          fontSize: 13,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
          if (!constraints.hasBoundedHeight || !constraints.hasBoundedWidth) {
            return content;
          }
          return FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: constraints.maxWidth,
              child: content,
            ),
          );
        },
      ),
    );
  }

  double _heightForScale(double scale) {
    final effectiveScale = scale.clamp(1.0, 2.5);
    final hasSubtitle = subtitle != null && subtitle!.isNotEmpty;
    final extraTitleLines = math.max(0, maxTitleLines - 1);
    final titleDelta =
        42.0 * ((effectiveScale - 1.0) + extraTitleLines * effectiveScale);
    final subtitleDelta = hasSubtitle
        ? (22.0 * (effectiveScale - 1.0) +
              (effectiveScale > 1.35 ? 20.0 * effectiveScale : 0.0))
        : 0.0;
    final base = hasSubtitle ? 136.0 : 112.0;
    return (base + titleDelta + subtitleDelta).ceilToDouble();
  }

  /// Menghitung tinggi preferensi mengikuti [MediaQuery.textScalerOf].
  Size preferredSizeFor(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1.0);
    return Size.fromHeight(_heightForScale(scale));
  }

  @override
  Size get preferredSize {
    final scale = WidgetsBinding.instance.platformDispatcher.textScaleFactor;
    return Size.fromHeight(_heightForScale(scale));
  }
}
