import 'package:flutter/material.dart';
import '../constants/colors.dart';
import '../constants/comic_theme_tokens.dart';
import '../constants/icons.dart';
import '../constants/mecha_theme_tokens.dart';
import '../constants/typography.dart';
import 'animations.dart';
import 'avatar.dart';
import 'comic_theme_widgets.dart';
import 'mekaar_glass_blur_container.dart';

/// CustomAppBar — AppBar terpusat Mekaar.
/// Mendukung dua mode:
/// - [isFloating] = true  → 3 Floating Glass Containers (Back | Kontak | Aksi)
///                          untuk ChatScreen (dirender manual sebagai widget biasa di Stack).
/// - [isFloating] = false → AppBar standar dengan GlassBlur background.
class CustomAppBar extends StatelessWidget implements PreferredSizeWidget {
  final String title;
  final String? subtitle;
  final String? avatarInitial;
  final String? avatarUrl;
  final String? avatarAssetPath;
  final Object? avatarHeroTag;
  final bool isGuardian;
  final bool showOnlineIndicator;
  final bool isOnline;
  final List<Widget>? actions;
  final VoidCallback? onBackPress;
  final VoidCallback? onAvatarTap;
  final bool enableGlassBlur;
  final bool isFloating;
  final bool isMaterialHeader;
  final bool isComic;
  final bool isMecha;
  final BoxBorder? glassBorder;
  final Color? glassBackgroundColor;
  final Color? iconColor;
  final Color? textColor;
  final Color? subtitleColor;

  const CustomAppBar({
    super.key,
    required this.title,
    this.subtitle,
    this.avatarInitial,
    this.avatarUrl,
    this.avatarAssetPath,
    this.avatarHeroTag,
    this.isGuardian = false,
    this.showOnlineIndicator = false,
    this.isOnline = false,
    this.actions,
    this.onBackPress,
    this.onAvatarTap,
    this.enableGlassBlur = true,
    this.isFloating = false,
    this.isMaterialHeader = false,
    this.isComic = false,
    this.isMecha = false,
    this.glassBorder,
    this.glassBackgroundColor,
    this.iconColor,
    this.textColor,
    this.subtitleColor,
  });

  @override
  Widget build(BuildContext context) {
    final canPop = Navigator.canPop(context);

    if (isMaterialHeader) {
      return _buildMaterialHeader(context, canPop);
    }

    if (isFloating) {
      return _buildFloating(context, canPop);
    }

    return _buildStandard(context, canPop);
  }

  // ── Mode Material Header: Full-Width Solid Surface untuk ChatScreen ───────
  Widget _buildMaterialHeader(BuildContext context, bool canPop) {
    final topPadding = MediaQuery.of(context).padding.top;
    final isDark = MekaarColors.isDarkContext(context);
    final comicPalette = isComic ? MekaarComicPalette.of(context) : null;
    final surfaceColor = isComic
        ? (glassBackgroundColor ?? comicPalette!.mastheadBg)
        : isMecha
        ? (glassBackgroundColor ??
              (isDark
                  ? MechaThemeTokens.headerDarkBg
                  : MechaThemeTokens.headerLightBg))
        : (glassBackgroundColor ?? MekaarColors.surfaceOf(context));

    final headerContainer = Container(
      padding: EdgeInsets.only(top: topPadding),
      decoration: BoxDecoration(
        color: surfaceColor,
        border: isMecha
            ? null
            : Border(
                bottom: BorderSide(
                  color: isComic
                      ? comicPalette!.mastheadBorder
                      : MekaarColors.borderOf(
                          context,
                        ).withValues(alpha: isDark ? 0.3 : 0.1),
                  width: isComic ? MekaarComicMetrics.borderWidth : 1.0,
                ),
              ),
        boxShadow: isComic
            ? [
                BoxShadow(
                  color: comicPalette!.hardShadow,
                  blurRadius: 0,
                  offset: const Offset(0, 3),
                ),
              ]
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.35 : 0.05),
                  blurRadius: 4,
                  offset: const Offset(0, 1),
                ),
              ],
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: _toolbarHeightForScale(
            MediaQuery.textScalerOf(context).scale(1.0),
          ),
        ),
        child: Row(
          children: [
            if (canPop)
              IconButton(
                icon: Icon(
                  MekaarIcons.arrowBackIosNew,
                  size: 20,
                  color: iconColor ?? MekaarColors.textPrimaryOf(context),
                ),
                onPressed: onBackPress ?? () => Navigator.pop(context),
                tooltip: 'Kembali',
              )
            else
              const SizedBox(width: 16),

            if (avatarInitial != null ||
                avatarUrl != null ||
                avatarAssetPath != null) ...[
              if (isComic)
                ComicPortraitFrame(
                  size: MekaarComicMetrics.mastheadPortraitSize,
                  initial: avatarInitial,
                  imageUrl: avatarUrl,
                  isGuardian: isGuardian,
                  heroTag: avatarHeroTag,
                  onTap: onAvatarTap,
                )
              else
                Semantics(
                  button: onAvatarTap != null,
                  excludeSemantics: true,
                  label: 'Buka info $title',
                  onTap: onAvatarTap,
                  child: MekaarFocusable(
                    enabled: onAvatarTap != null,
                    borderRadius: BorderRadius.circular(999),
                    onActivate: onAvatarTap,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: onAvatarTap,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                          minWidth: 48,
                          minHeight: 48,
                        ),
                        child: Center(
                          widthFactor: 1.0,
                          heightFactor: 1.0,
                          child: Avatar(
                            initial: avatarInitial,
                            imageUrl: avatarUrl,
                            assetPath: avatarAssetPath,
                            size: 38,
                            isGuardian: isGuardian,
                            heroTag: avatarHeroTag,
                            showReticle: isMecha ? true : false,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              const SizedBox(width: 10),
            ],

            Expanded(
              child: InkWell(
                onTap: onAvatarTap,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            style: isComic
                                ? MekaarTypography.comicDisplay(
                                    fontSize: 16.5,
                                    color:
                                        textColor ?? comicPalette!.mastheadText,
                                    letterSpacing: 0.8,
                                  )
                                : Theme.of(
                                    context,
                                  ).textTheme.headlineSmall?.copyWith(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color:
                                        textColor ??
                                        MekaarColors.textPrimaryOf(context),
                                    letterSpacing: -0.2,
                                  ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ),
                    if (showOnlineIndicator || subtitle != null) ...[
                      const SizedBox(height: 1),
                      Row(
                        children: [
                          if (showOnlineIndicator) ...[
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: isMecha && subtitleColor != null
                                    ? subtitleColor
                                    : isOnline
                                    ? MekaarColors.successTextOf(context)
                                    : (subtitleColor ??
                                          MekaarColors.textMutedOf(context)),
                              ),
                            ),
                            const SizedBox(width: 4),
                          ],
                          Flexible(
                            child: Text(
                              subtitle ?? (isOnline ? 'Online' : 'Offline'),
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w400,
                                color: isMecha && subtitleColor != null
                                    ? subtitleColor
                                    : isOnline && showOnlineIndicator
                                    ? MekaarColors.successTextOf(context)
                                    : (subtitleColor ??
                                          MekaarColors.textMutedOf(context)),
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),

            if (actions != null && actions!.isNotEmpty) ...actions!,
          ],
        ),
      ),
    );

    if (!isMecha) return headerContainer;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        headerContainer,
        Positioned(
          left: 0,
          right: 0,
          bottom: -6,
          height: 7,
          child: IgnorePointer(
            child: CustomPaint(
              key: const Key('mecha_header_polyline'),
              painter: _MechaHeaderDividerPainter(
                color: isDark
                    ? MechaThemeTokens.headerDividerDark
                    : MechaThemeTokens.headerDividerLight,
              ),
            ),
          ),
        ),
      ],
    );
  }

  // ── Mode Floating: 3 Floating Glass Containers ──────────────────────────
  Widget _buildFloating(BuildContext context, bool canPop) {
    final topPadding = MediaQuery.of(context).padding.top;

    return Padding(
      padding: EdgeInsets.only(
        top: topPadding + 4,
        left: 8,
        right: 8,
        bottom: 6,
      ),
      child: Row(
        children: [
          // ── Container 1 (Kiri): Tombol Back ──
          if (canPop) ...[
            MekaarGlassBlurContainer(
              isFloating: true,
              shape: BoxShape.circle,
              width: 50,
              height: 50,
              border: glassBorder,
              customColor: glassBackgroundColor,
              child: IconButton(
                padding: EdgeInsets.zero,
                icon: Icon(
                  MekaarIcons.arrowBackIosNew,
                  size: 18,
                  color: iconColor ?? MekaarColors.textPrimaryOf(context),
                ),
                onPressed: onBackPress ?? () => Navigator.pop(context),
                tooltip: 'Kembali',
              ),
            ),
            const SizedBox(width: 6),
          ],

          // ── Container 2 (Tengah): Informasi Kontak (Avatar, Nama, Status) ──
          Expanded(
            child: Semantics(
              header: true,
              label: '$title, ${subtitle ?? (isOnline ? 'Online' : 'Offline')}',
              hint: onAvatarTap != null ? 'Ketuk untuk membuka profil' : null,
              child: MekaarGlassBlurContainer(
                isFloating: true,
                constraints: const BoxConstraints(minHeight: 50),
                borderRadius: BorderRadius.circular(25),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                border: glassBorder,
                customColor: glassBackgroundColor,
                child: InkWell(
                  onTap: onAvatarTap,
                  borderRadius: BorderRadius.circular(25),
                  child: Row(
                    children: [
                      if (avatarInitial != null ||
                          avatarUrl != null ||
                          avatarAssetPath != null) ...[
                        Avatar(
                          initial: avatarInitial,
                          imageUrl: avatarUrl,
                          assetPath: avatarAssetPath,
                          size: 38,
                          isGuardian: isGuardian,
                          heroTag: avatarHeroTag,
                        ),
                        const SizedBox(width: 8),
                      ],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    title,
                                    maxLines: 1,
                                    style: Theme.of(context).textTheme.headlineSmall
                                        ?.copyWith(
                                          fontSize: 16,
                                          fontWeight: FontWeight.w700,
                                          color:
                                              textColor ??
                                              MekaarColors.textPrimaryOf(context),
                                          letterSpacing: -0.2,
                                        ),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                            if (showOnlineIndicator || subtitle != null) ...[
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (showOnlineIndicator) ...[
                                    Container(
                                      width: 7,
                                      height: 7,
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        color: isOnline
                                            ? MekaarColors.success
                                            : (subtitleColor ??
                                                  MekaarColors.textMutedOf(
                                                    context,
                                                  )),
                                      ),
                                    ),
                                    const SizedBox(width: 4),
                                  ],
                                  Flexible(
                                    child: Text(
                                      subtitle ??
                                          (isOnline ? 'Online' : 'Offline'),
                                      maxLines: 1,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w400,
                                        color: isOnline && showOnlineIndicator
                                            ? MekaarColors.success
                                            : (subtitleColor ??
                                                  MekaarColors.textMutedOf(
                                                    context,
                                                  )),
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),

          // ── Container 3 (Kanan): Aksi & Menu Dots ──
          if (actions != null && actions!.isNotEmpty) ...[
            const SizedBox(width: 6),
            MekaarGlassBlurContainer(
              isFloating: true,
              shape: actions!.length == 1
                  ? BoxShape.circle
                  : BoxShape.rectangle,
              width: actions!.length == 1 ? 50 : null,
              height: 50,
              borderRadius: actions!.length == 1
                  ? null
                  : BorderRadius.circular(25),
              padding: EdgeInsets.symmetric(
                horizontal: actions!.length == 1 ? 0 : 6,
              ),
              border: glassBorder,
              customColor: glassBackgroundColor,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: actions!,
              ),
            ),
          ],
        ],
      ),
    );
  }

  // ── Mode Standard: AppBar biasa dengan GlassBlur ─────────────────────────
  Widget _buildStandard(BuildContext context, bool canPop) {
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    return AppBar(
      toolbarHeight: _toolbarHeightForScale(textScale),
      titleSpacing: 0,
      backgroundColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      flexibleSpace: enableGlassBlur
          ? const MekaarGlassBlurContainer(
              position: BlurPosition.top,
              child: SizedBox.expand(),
            )
          : null,
      leading: canPop
          ? Center(
              child: IconButton(
                tooltip: 'Kembali',
                icon: const Icon(MekaarIcons.back, size: 20),
                style: IconButton.styleFrom(
                  backgroundColor: MekaarColors.surface2Of(
                    context,
                  ).withValues(alpha: 0.85),
                  side: BorderSide(
                    color: MekaarColors.cardBorderOf(
                      context,
                    ).withValues(alpha: 0.8),
                    width: 1.0,
                  ),
                  shape: const CircleBorder(),
                ),
                onPressed: onBackPress ?? () => Navigator.pop(context),
              ),
            )
          : null,
      title: Row(
        children: [
          if (avatarInitial != null ||
              avatarUrl != null ||
              avatarAssetPath != null) ...[
            const SizedBox(width: 8),
            Semantics(
              container: true,
              button: onAvatarTap != null,
              excludeSemantics: true,
              label: 'Buka info $title',
              onTap: onAvatarTap,
              child: MekaarFocusable(
                enabled: onAvatarTap != null,
                borderRadius: BorderRadius.circular(999),
                onActivate: onAvatarTap,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onAvatarTap,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    child: Center(
                      widthFactor: 1.0,
                      heightFactor: 1.0,
                      child: Avatar(
                        initial: avatarInitial,
                        imageUrl: avatarUrl,
                        assetPath: avatarAssetPath,
                        size: 38,
                        isGuardian: isGuardian,
                        heroTag: avatarHeroTag,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 12),
          ] else if (canPop) ...[
            const SizedBox(width: 8),
          ] else ...[
            const SizedBox(width: 20),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        style:
                            Theme.of(context).textTheme.headlineSmall?.copyWith(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.3,
                                ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                if (showOnlineIndicator || subtitle != null) ...[
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (showOnlineIndicator) ...[
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isOnline
                                ? MekaarColors.success
                                : MekaarColors.textMutedOf(context),
                          ),
                        ),
                        const SizedBox(width: 5),
                      ],
                      Flexible(
                        child: Text(
                          subtitle ?? (isOnline ? 'Online' : 'Offline'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w400,
                            color: isOnline && showOnlineIndicator
                                ? MekaarColors.success
                                : MekaarColors.textMutedOf(context),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
      actions: actions,
    );
  }

  double _toolbarHeightForScale(double scale) {
    final effectiveScale = scale.clamp(1.0, 2.5);
    final base = isFloating ? (kToolbarHeight + 20.0) : kToolbarHeight;
    return (base + 48.0 * (effectiveScale - 1.0)).ceilToDouble();
  }

  /// Menghitung ukuran preferensi [CustomAppBar] mengikuti [MediaQuery.textScalerOf].
  Size preferredSizeFor(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1.0);
    return Size.fromHeight(_toolbarHeightForScale(scale));
  }

  @override
  Size get preferredSize {
    final scale = WidgetsBinding.instance.platformDispatcher.textScaleFactor;
    return Size.fromHeight(_toolbarHeightForScale(scale));
  }
}

class _MechaHeaderDividerPainter extends CustomPainter {
  final Color color;

  const _MechaHeaderDividerPainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0) return;
    canvas.drawPath(
      MechaThemeTokens.buildHeaderDividerPath(size.width),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..strokeCap = StrokeCap.square,
    );
  }

  @override
  bool shouldRepaint(covariant _MechaHeaderDividerPainter oldDelegate) =>
      oldDelegate.color != color;
}
