import 'dart:math' as math;
import 'dart:ui';
import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/motion.dart';
import '../constants/typography.dart';
import '../services/haptic_service.dart';
import 'animations.dart';

/// Item untuk [MekaarBottomNav].
class MekaarNavItem {
  final String label;
  final IconData inactiveIcon;
  final IconData activeIcon;
  final int? unreadCount; // null = tidak tampil badge

  const MekaarNavItem({
    required this.label,
    required this.inactiveIcon,
    required this.activeIcon,
    this.unreadCount,
  });
}

/// MekaarBottomNav — Floating pill bottom navigation bar dengan efek
/// frosted-glass ala Rhytmu: sliding active pill (gradient + specular
/// gloss), backdrop blur sigma 10, spring bounce scale 1.12.
///
/// Ukuran dan shape tetap Mekaar existing (height 72dp, corner pill 100,
/// width dinamis = items.length * 72). Warna aktif menggunakan
/// [MekaarColors.softCoral] sesuai brand.
class MekaarBottomNav extends StatelessWidget {
  final List<MekaarNavItem> items;
  final int currentIndex;
  final ValueChanged<int> onTap;
  final Color? activeColor;
  final Color? inactiveColor;

  // Dimensi pill bar Mekaar (rasio 1:1 pada jangkar 72 dp).
  static const double _barHeight = 72.0;
  static const double _tabWidth = 72.0;
  static const double _minTabSize = 48.0;

  // Tipografi sentral navigasi (labelMD/caption 11.5px proporsional).
  static const double _iconSize = 24.0;
  static const double _fontSize = 11.5;

  // Outer pill radius Mekaar existing (tidak diubah).
  static const double _barCornerRadius = 100.0;

  const MekaarBottomNav({
    super.key,
    required this.items,
    required this.currentIndex,
    required this.onTap,
    this.activeColor,
    this.inactiveColor,
  });

  @override
  Widget build(BuildContext context) {
    final isDark = MekaarColors.isDarkContext(context);
    final navBgColor = MekaarColors.frostedSurfaceOf(context);
    final navBorderColor = MekaarColors.frostedBorderOf(context);
    final effectiveActive = activeColor ?? MekaarColors.navActiveInkOf(context);
    final effectiveInactive =
        inactiveColor ?? MekaarColors.navInactiveInkOf(context);
    final animationsDisabled = MediaQuery.disableAnimationsOf(context);

    final availableWidth = math.max(0.0, MediaQuery.sizeOf(context).width - 24);
    final tabCount = items.isEmpty ? 1 : items.length;
    final rawTabSize = math.min(_tabWidth, availableWidth / tabCount);
    final effectiveTabSize = math.max(_minTabSize, rawTabSize);
    final effectiveBarWidth = items.isEmpty ? _barHeight : items.length * effectiveTabSize;
    final effectiveBarHeight = effectiveTabSize.clamp(_minTabSize, _barHeight);

    // Clamp currentIndex untuk safety.
    final safeIndex =
        currentIndex.clamp(0, items.isEmpty ? 0 : items.length - 1);

    return SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: Container(
          margin: const EdgeInsets.only(bottom: 16),
          width: effectiveBarWidth,
          height: effectiveBarHeight,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(_barCornerRadius),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(
                  alpha: isDark ? 0.25 : 0.08,
                ),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: ClipRRect(
            key: const ValueKey('mekaar_bottom_nav_bar'),
            borderRadius: BorderRadius.circular(_barCornerRadius),
            child: BackdropFilter(
              filter: ImageFilter.blur(
                sigmaX: MekaarColors.frostedBlurSigma,
                sigmaY: MekaarColors.frostedBlurSigma,
              ),
              child: Container(
                decoration: BoxDecoration(
                  color: navBgColor,
                  borderRadius: BorderRadius.circular(_barCornerRadius),
                  border: Border.all(
                    color: navBorderColor,
                    width: 1.0,
                  ),
                ),
                child: Stack(
                  children: [
                    // Nav items row.
                    Row(
                      children: List.generate(items.length, (index) {
                        final item = items[index];
                        final isActive = safeIndex == index;
                        final unreadLabel = (item.unreadCount != null && item.unreadCount! > 0)
                            ? ', ${item.unreadCount! > 99 ? 'lebih dari 99' : item.unreadCount} belum dibaca'
                            : '';
                        void handleNavTap() {
                          if (safeIndex != index) {
                            HapticService.trigger(MekaarHapticIntent.selection);
                            onTap(index);
                          }
                        }

                        return Expanded(
                          child: Semantics(
                            button: true,
                            excludeSemantics: true,
                            selected: isActive,
                            label: '${item.label}$unreadLabel',
                            hint: 'Ketuk untuk membuka menu ${item.label}',
                            onTap: handleNavTap,
                            child: PressableScale(
                              scale: 0.94,
                              onTap: handleNavTap,
                              child: SizedBox(
                                height: effectiveBarHeight,
                                child: Padding(
                                  padding: EdgeInsets.symmetric(
                                    vertical: effectiveBarHeight < 64 ? 4 : 8,
                                    horizontal: 2,
                                  ),
                                  child: ExcludeSemantics(
                                    child: FittedBox(
                                      fit: BoxFit.scaleDown,
                                      child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                      Stack(
                                        clipBehavior: Clip.none,
                                        children: [
                                          AnimatedScale(
                                            scale: isActive ? 1.12 : 1.0,
                                            duration: animationsDisabled
                                                ? Duration.zero
                                                : MekaarMotion.fast,
                                            curve: MekaarMotion.bounce,
                                            child: Icon(
                                              isActive
                                                  ? item.activeIcon
                                                  : item.inactiveIcon,
                                              color: isActive
                                                  ? effectiveActive
                                                  : effectiveInactive,
                                              size: _iconSize,
                                            ),
                                          ),
                                          // Unread badge
                                          if (item.unreadCount != null &&
                                              item.unreadCount! > 0)
                                            Positioned(
                                              top: -4,
                                              right: -8,
                                              child: Container(
                                                constraints:
                                                    const BoxConstraints(
                                                        minWidth: 16),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 4,
                                                  vertical: 1,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: AppColors.blue,
                                                  borderRadius:
                                                      BorderRadius.circular(
                                                          MekaarRadius.pill),
                                                  border: Border.all(
                                                    color: navBgColor,
                                                    width: 1.5,
                                                  ),
                                                ),
                                                child: Text(
                                                  item.unreadCount! > 99
                                                      ? '99+'
                                                      : '${item.unreadCount}',
                                                  textAlign: TextAlign.center,
                                                  style:
                                                      MekaarTypography.badge,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                      const SizedBox(height: 2),
                                      AnimatedDefaultTextStyle(
                                        duration: animationsDisabled
                                            ? Duration.zero
                                            : MekaarMotion.fast,
                                        curve: Curves.easeInOut,
                                        style: TextStyle(
                                          fontSize: _fontSize,
                                          fontWeight: isActive
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                          color: isActive
                                              ? effectiveActive
                                              : effectiveInactive,
                                          letterSpacing: -0.2,
                                        ),
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 2,
                                            ),
                                            child: Text(
                                              item.label,
                                              maxLines: 2,
                                              softWrap: true,
                                              textAlign: TextAlign.center,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    }),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
