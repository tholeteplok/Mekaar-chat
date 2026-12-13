import 'dart:ui' show lerpDouble;

import 'package:flutter/material.dart';
import 'package:solar_icons/solar_icons.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/typography.dart';
import 'mekaar_detail_sticky_action_bar.dart';
import 'mekaar_glass_blur_container.dart';

/// Header + kerangka scroll terpusat untuk layar detail (Info Kontak, Detail Guardian,
/// Info Grup) bergaya Telegram:
/// - Mode ringkas: top bar + avatar 88dp + identitas + [MekaarDetailStickyActionBar] lengket.
/// - Tarik ke bawah (pull): avatar membesar mulus menjadi lebar penuh layar rasio 1:1
///   (termasuk placeholder inisial 1:1 saat tanpa foto), nama & status tampil di atas
///   gradasi scrim gelap bawah, tombol kembali/aksi memakai pil kaca adaptif, dan lepas/scroll
///   naik kembali mulus ke mode ringkas.
class MekaarDetailPullAvatarScaffold extends StatefulWidget {
  final String title;
  final String displayName;
  final String? subtitle;
  final String? imageUrl;
  final String avatarInitial;
  final bool isGuardian;
  final String? heroTag;
  final Widget? badge;
  final Widget? avatarOverlayAction;
  final Widget? extraHeaderContent;
  final List<Widget>? topBarActions;
  final List<MekaarDetailActionItem> actionItems;
  final List<Widget> bodySlivers;

  const MekaarDetailPullAvatarScaffold({
    super.key,
    required this.title,
    required this.displayName,
    required this.avatarInitial,
    required this.actionItems,
    required this.bodySlivers,
    this.subtitle,
    this.imageUrl,
    this.isGuardian = false,
    this.heroTag,
    this.badge,
    this.avatarOverlayAction,
    this.extraHeaderContent,
    this.topBarActions,
  });

  @override
  State<MekaarDetailPullAvatarScaffold> createState() =>
      _MekaarDetailPullAvatarScaffoldState();
}

class _MekaarDetailPullAvatarScaffoldState
    extends State<MekaarDetailPullAvatarScaffold>
    with SingleTickerProviderStateMixin {
  static const double _expandThreshold = 48.0;

  late final ScrollController _scrollController;
  late final AnimationController _expandController;
  double _pullOffset = 0.0;
  double _maxPullInGesture = 0.0;
  bool _isExpanded = false;

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController();
    _expandController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _expandController.dispose();
    super.dispose();
  }

  double get _effectiveProgress {
    if (_isExpanded) return _expandController.value;
    final dragProgress = (_pullOffset / _expandThreshold).clamp(0.0, 1.0);
    return dragProgress > _expandController.value
        ? dragProgress
        : _expandController.value;
  }

  void _handleScrollNotification(ScrollNotification notification) {
    if (notification is ScrollStartNotification) {
      _maxPullInGesture = 0.0;
    } else if (notification is ScrollUpdateNotification) {
      final pixels = notification.metrics.pixels;
      if (pixels < 0) {
        final nextPull = (-pixels).clamp(0.0, 140.0);
        if (nextPull > _maxPullInGesture) {
          _maxPullInGesture = nextPull;
        }
        if (nextPull != _pullOffset) {
          setState(() => _pullOffset = nextPull);
        }
      } else if (_isExpanded && pixels > 24.0) {
        _collapseAvatar();
      } else if (_pullOffset != 0.0 && pixels >= 0) {
        setState(() => _pullOffset = 0.0);
      }
    } else if (notification is ScrollEndNotification) {
      if (!_isExpanded && _maxPullInGesture >= _expandThreshold) {
        _expandAvatar();
      } else if (_pullOffset != 0.0) {
        setState(() => _pullOffset = 0.0);
      }
      _maxPullInGesture = 0.0;
    }
  }

  void _expandAvatar() {
    setState(() {
      _isExpanded = true;
      _pullOffset = 0.0;
      _maxPullInGesture = 0.0;
    });
    _expandController.forward();
  }

  void _collapseAvatar() {
    if (!_isExpanded && _expandController.value == 0.0) return;
    setState(() {
      _isExpanded = false;
      _pullOffset = 0.0;
    });
    _expandController.reverse();
  }

  @override
  Widget build(BuildContext context) {
    final safeTop = MediaQuery.paddingOf(context).top;
    final viewportWidth = MediaQuery.sizeOf(context).width;
    const topBarHeight = kToolbarHeight;

    return AnimatedBuilder(
      animation: _expandController,
      builder: (context, _) {
        final progress = _effectiveProgress.clamp(0.0, 1.0);
        final isExpandedVisual = progress > 0.35;
        final avatarSize = lerpDouble(88.0, viewportWidth, progress)!;
        final avatarRadius = lerpDouble(44.0, 0.0, progress)!;
        final pinnedTopBarExtent =
            (safeTop + topBarHeight) * (1.0 - (progress / 0.35).clamp(0.0, 1.0));

        return Stack(
          children: [
            Listener(
              onPointerUp: (_) {
                if (!_isExpanded && _maxPullInGesture >= _expandThreshold) {
                  _expandAvatar();
                }
              },
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  _handleScrollNotification(notification);
                  return false;
                },
                child: CustomScrollView(
                controller: _scrollController,
                physics: const BouncingScrollPhysics(
                  parent: AlwaysScrollableScrollPhysics(),
                ),
                slivers: [
                  if (pinnedTopBarExtent > 0.5)
                    SliverPersistentHeader(
                      pinned: true,
                      delegate: _DetailPinnedTopBarDelegate(
                        extent: pinnedTopBarExtent,
                        fullExtent: safeTop + topBarHeight,
                        child: _buildAdaptiveTopBar(
                          context,
                          safeTop: safeTop,
                          topBarHeight: topBarHeight,
                          progress: progress,
                          isExpandedVisual: false,
                        ),
                      ),
                    ),
                  SliverToBoxAdapter(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(height: lerpDouble(12.0, 0.0, progress)!),
                        _buildAvatarAndIdentity(
                          context,
                          progress: progress,
                          avatarSize: avatarSize,
                          avatarRadius: avatarRadius,
                          isExpandedVisual: isExpandedVisual,
                        ),
                        if (!isExpandedVisual &&
                            widget.extraHeaderContent != null) ...[
                          const SizedBox(height: 8),
                          widget.extraHeaderContent!,
                        ],
                        SizedBox(height: lerpDouble(12.0, 6.0, progress)!),
                      ],
                    ),
                  ),
                  SliverPersistentHeader(
                    pinned: true,
                    delegate: MekaarDetailStickyActionDelegate(
                      extent: MekaarDetailStickyActionBar.preferredExtentFor(
                        context,
                      ),
                      items: widget.actionItems,
                    ),
                  ),
                  ...widget.bodySlivers,
                ],
              ),
            ),
            ),
            // Floating Top Bar adaptif hanya muncul saat avatar ditarik 1:1
            if (isExpandedVisual)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: _buildAdaptiveTopBar(
                  context,
                  safeTop: safeTop,
                  topBarHeight: topBarHeight,
                  progress: progress,
                  isExpandedVisual: true,
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildAdaptiveTopBar(
    BuildContext context, {
    required double safeTop,
    required double topBarHeight,
    required double progress,
    required bool isExpandedVisual,
  }) {
    final frostedSurface = MekaarColors.frostedSurfaceOf(context);
    final frostedBorder = MekaarColors.frostedBorderOf(context);
    final inkColor = MekaarColors.textPrimaryOf(context);
    final titleOpacity = (1.0 - progress * 2.2).clamp(0.0, 1.0);

    Widget wrapAdaptiveControl(Widget child) {
      if (!isExpandedVisual) return child;
      return MekaarGlassBlurContainer(
        isFloating: true,
        blurSigma: MekaarColors.frostedBlurSigma,
        customColor: frostedSurface,
        border: Border.all(color: frostedBorder, width: 1.0),
        borderRadius: BorderRadius.circular(MekaarRadius.pill),
        child: child,
      );
    }

    return Container(
      key: isExpandedVisual
          ? const ValueKey('detail_floating_top_bar')
          : const ValueKey('detail_pinned_top_bar'),
      padding: EdgeInsets.only(top: safeTop, left: 8, right: 8),
      height: safeTop + topBarHeight,
      decoration: isExpandedVisual
          ? null
          : BoxDecoration(
              color: MekaarColors.backgroundOf(context).withValues(alpha: 0.92),
            ),
      child: Row(
        children: [
          wrapAdaptiveControl(
            IconButton(
              tooltip: 'Kembali',
              icon: Icon(SolarIconsOutline.arrowLeft, color: inkColor),
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: () {
                if (_isExpanded) {
                  _collapseAvatar();
                } else {
                  Navigator.maybePop(context);
                }
              },
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Opacity(
              opacity: titleOpacity,
              child: Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MekaarTypography.headingSM.copyWith(
                  color: inkColor,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ),
          if (widget.topBarActions != null && widget.topBarActions!.isNotEmpty)
            wrapAdaptiveControl(
              Row(
                mainAxisSize: MainAxisSize.min,
                children: widget.topBarActions!,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAvatarAndIdentity(
    BuildContext context, {
    required double progress,
    required double avatarSize,
    required double avatarRadius,
    required bool isExpandedVisual,
  }) {
    final initial = widget.avatarInitial.isNotEmpty
        ? widget.avatarInitial[0].toUpperCase()
        : 'M';
    final hasImage = widget.imageUrl != null && widget.imageUrl!.isNotEmpty;

    Widget buildAvatarVisual() {
      if (hasImage) {
        return Image.network(
          widget.imageUrl!,
          width: avatarSize,
          height: avatarSize,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => _buildInitialPlaceholder(
            initial: initial,
            size: avatarSize,
            progress: progress,
          ),
        );
      }
      return _buildInitialPlaceholder(
        initial: initial,
        size: avatarSize,
        progress: progress,
      );
    }

    final avatarSurface = Container(
      key: const ValueKey('detail_pull_avatar_surface'),
      width: avatarSize,
      height: avatarSize,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(avatarRadius),
        border: !isExpandedVisual && widget.isGuardian
            ? Border.all(color: MekaarColors.safeTeal, width: 2.5)
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          buildAvatarVisual(),
          if (isExpandedVisual)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(20, 44, 20, 16),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.78),
                    ],
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      widget.displayName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: MekaarTypography.headingMD.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (widget.subtitle != null &&
                        widget.subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        widget.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: MekaarTypography.bodySM.copyWith(
                          color: Colors.white.withValues(alpha: 0.90),
                        ),
                      ),
                    ],
                    if (widget.badge != null) ...[
                      const SizedBox(height: 6),
                      widget.badge!,
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );

    final avatarWithOverlay = Stack(
      alignment: Alignment.center,
      children: [
        if (widget.heroTag != null)
          Hero(tag: widget.heroTag!, child: avatarSurface)
        else
          avatarSurface,
        if (widget.avatarOverlayAction != null)
          Positioned(
            right: isExpandedVisual ? 16 : 0,
            bottom: isExpandedVisual ? 16 : 0,
            child: widget.avatarOverlayAction!,
          ),
      ],
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Center(child: avatarWithOverlay),
        if (!isExpandedVisual) ...[
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Text(
              widget.displayName,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: MekaarTypography.headingMD.copyWith(
                fontWeight: FontWeight.bold,
                letterSpacing: -0.2,
              ),
            ),
          ),
          if (widget.subtitle != null && widget.subtitle!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Text(
                widget.subtitle!,
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MekaarTypography.bodySM.copyWith(
                  color: MekaarColors.textSecondaryOf(context),
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ],
          if (widget.badge != null) ...[
            const SizedBox(height: 8),
            widget.badge!,
          ],
        ],
      ],
    );
  }

  Widget _buildInitialPlaceholder({
    required String initial,
    required double size,
    required double progress,
  }) {
    final fontSize = lerpDouble(32.0, 96.0, progress)!;
    return Container(
      width: size,
      height: size,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [MekaarColors.blue, MekaarColors.purple],
        ),
      ),
      alignment: Alignment.center,
      child: Text(
        initial,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
      ),
    );
  }
}

class _DetailPinnedTopBarDelegate extends SliverPersistentHeaderDelegate {
  final double extent;
  final double fullExtent;
  final Widget child;

  const _DetailPinnedTopBarDelegate({
    required this.extent,
    required this.fullExtent,
    required this.child,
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
    return ClipRect(
      child: OverflowBox(
        minHeight: fullExtent,
        maxHeight: fullExtent,
        alignment: Alignment.bottomCenter,
        child: child,
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _DetailPinnedTopBarDelegate oldDelegate) {
    return extent != oldDelegate.extent ||
        fullExtent != oldDelegate.fullExtent ||
        child != oldDelegate.child;
  }
}
