import 'package:flutter/material.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import 'animations.dart';
import 'mekaar_glass_blur_container.dart';

/// Item aksi ringkas pada bilah aksi lengket layar detail (Kontak, Guardian, Grup).
class MekaarDetailActionItem {
  final Key? key;
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool isActive;
  final Color? activeColor;
  final String? semanticLabel;

  const MekaarDetailActionItem({
    this.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.isActive = false,
    this.activeColor,
    this.semanticLabel,
  });
}

/// Bilah tombol aksi berlatar kaca buram (frosted glass) terpusat untuk layar detail
/// (Info Kontak, Detail Guardian, dan Info Grup) yang tetap lengket di bawah header
/// saat konten digulir.
class MekaarDetailStickyActionBar extends StatelessWidget {
  final List<MekaarDetailActionItem> items;
  final EdgeInsetsGeometry padding;

  const MekaarDetailStickyActionBar({
    super.key,
    required this.items,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
  });

  /// Menghitung tinggi aman bilah aksi lengket berdasarkan skala teks aktif
  /// agar bebas overflow hingga `TextScaler.linear(2.0)` dan target >= 48dp.
  static double preferredExtentFor(BuildContext context) {
    final scaledLabel = MediaQuery.textScalerOf(context).scale(11.0);
    return (58.0 + scaledLabel * 1.4 + 14.0).clamp(74.0, 120.0);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = MekaarColors.isDarkContext(context);
    final defaultInk = MekaarColors.textPrimaryOf(context);

    return Padding(
      padding: padding,
      child: MekaarGlassBlurContainer(
        isFloating: true,
        blurSigma: MekaarColors.frostedBlurSigma,
        customColor: MekaarColors.frostedSurfaceOf(context),
        border: Border.all(
          color: MekaarColors.frostedBorderOf(context),
          width: 1.0,
        ),
        borderRadius: BorderRadius.circular(MekaarRadius.lg),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Row(
          children: [
            for (int i = 0; i < items.length; i++) ...[
              if (i > 0) const SizedBox(width: 4),
              Expanded(
                child: _buildActionButton(
                  context,
                  items[i],
                  isDark: isDark,
                  defaultInk: defaultInk,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildActionButton(
    BuildContext context,
    MekaarDetailActionItem item, {
    required bool isDark,
    required Color defaultInk,
  }) {
    final activeAccent = item.activeColor ?? MekaarColors.accentTextOf(context);
    final contentColor = item.isActive ? activeAccent : defaultInk;

    return Semantics(
      button: true,
      excludeSemantics: true,
      label: item.semanticLabel ?? item.label,
      onTap: item.onTap,
      child: PressableScale(
        key: item.key,
        scale: 0.94,
        onTap: item.onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          decoration: item.isActive
              ? BoxDecoration(
                  color: activeAccent.withValues(alpha: isDark ? 0.16 : 0.10),
                  borderRadius: BorderRadius.circular(MekaarRadius.md),
                )
              : null,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(item.icon, size: 20, color: contentColor),
              const SizedBox(height: 3),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    item.label,
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: contentColor,
                    ),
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

/// Delegate `SliverPersistentHeader` untuk menyematkan [MekaarDetailStickyActionBar]
/// tepat di bawah header saat layar detail digulir.
class MekaarDetailStickyActionDelegate extends SliverPersistentHeaderDelegate {
  final List<MekaarDetailActionItem> items;
  final double extent;
  final EdgeInsetsGeometry padding;

  MekaarDetailStickyActionDelegate({
    required this.items,
    required this.extent,
    this.padding = const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
  });

  @override
  double get minExtent => extent;

  @override
  double get maxExtent => extent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return SizedBox.expand(
      child: MekaarDetailStickyActionBar(
        items: items,
        padding: padding,
      ),
    );
  }

  @override
  bool shouldRebuild(covariant MekaarDetailStickyActionDelegate oldDelegate) {
    if (extent != oldDelegate.extent || items.length != oldDelegate.items.length) {
      return true;
    }
    for (int i = 0; i < items.length; i++) {
      final a = items[i];
      final b = oldDelegate.items[i];
      if (a.label != b.label ||
          a.icon != b.icon ||
          a.isActive != b.isActive ||
          a.activeColor != b.activeColor) {
        return true;
      }
    }
    return false;
  }
}
