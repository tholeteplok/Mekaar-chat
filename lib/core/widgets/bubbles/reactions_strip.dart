import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import '../../constants/candy_theme_tokens.dart';
import '../../constants/colors.dart';
import '../../constants/eco_theme_tokens.dart';
import '../../constants/mecha_theme_tokens.dart';
import '../../constants/motion.dart';
import '../../constants/neuro_theme_tokens.dart';
import '../../constants/pixel_theme_tokens.dart';
import '../animations.dart';
import '../comic_theme_widgets.dart';

/// Komponen animasi reaksi emoji yang muncul saat tap/update
class PopReaction extends StatefulWidget {
  final String emoji;
  final int count;
  final bool showCount;
  final bool isComic;
  final bool isMecha;
  final bool isPixel;
  final bool isNeuro;
  final bool isCandy;
  final bool isEco;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const PopReaction({
    super.key,
    required this.emoji,
    required this.count,
    this.showCount = true,
    this.isComic = false,
    this.isMecha = false,
    this.isPixel = false,
    this.isNeuro = false,
    this.isCandy = false,
    this.isEco = false,
    this.onTap,
    this.onLongPress,
  });

  @override
  State<PopReaction> createState() => _PopReactionState();
}

class _PopReactionState extends State<PopReaction>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: MekaarMotion.pop,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.reduceMotion) {
      _ctrl.value = 1.0;
    } else if (!_ctrl.isAnimating && _ctrl.value == 0.0) {
      _ctrl.forward();
    }
  }

  @override
  void didUpdateWidget(covariant PopReaction oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.count != widget.count) {
      if (context.reduceMotion) {
        _ctrl.value = 1.0;
      } else {
        _ctrl.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.isComic) {
      return ComicStarburstBadge(
        emoji: widget.emoji,
        count: widget.count,
        showCount: widget.showCount,
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
      );
    }

    final label = widget.showCount
        ? '${widget.emoji} ${widget.count}'
        : widget.emoji;
    final curved = CurvedAnimation(parent: _ctrl, curve: MekaarMotion.bounce);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final Widget badge = widget.isPixel
        ? ClipPath(
            key: const Key('pixel_reaction_badge'),
            clipper: const _PixelReactionClipper(),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: isDark
                    ? PixelThemeTokens.peach
                    : PixelThemeTokens.plum,
              ),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: ClipPath(
                  clipper: const _PixelReactionClipper(),
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: isDark
                          ? PixelThemeTokens.plumMid
                          : PixelThemeTokens.cream,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      child: Text(
                        label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: isDark
                              ? PixelThemeTokens.cream
                              : PixelThemeTokens.plum,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          )
        : widget.isMecha
        ? ClipPath(
            clipper: const MechaChamferClipper(
              chamfer: MechaThemeTokens.cardInnerChamfer,
            ),
            child: CustomPaint(
              painter: MechaChamferBorderPainter(
                chamfer: MechaThemeTokens.cardInnerChamfer,
                borderColor: isDark
                    ? MechaThemeTokens.armorWhite
                    : MechaThemeTokens.navy,
                fillColor: isDark
                    ? MechaThemeTokens.armorWhiteInner
                    : MechaThemeTokens.navyInner,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark
                        ? MechaThemeTokens.navyText
                        : Colors.white,
                  ),
                ),
              ),
            ),
          )
        : widget.isNeuro
        ? Container(
            key: const Key('neuro_reaction_badge'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              gradient: NeuroThemeTokens.clayGradient(isDark: isDark),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: NeuroThemeTokens.borderRimFlat(isDark: isDark),
                width: 1.5,
              ),
              boxShadow: NeuroThemeTokens.smallRaisedShadows(isDark: isDark),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: NeuroThemeTokens.textPrimary(isDark: isDark),
              ),
            ),
          )
        : widget.isCandy
        ? Container(
            key: const Key('candy_reaction_badge'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: CandyThemeTokens.chipBg(isDark: isDark),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: CandyThemeTokens.stickerBorder(isDark: isDark),
                width: CandyThemeTokens.stickerBorderWidth,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: CandyThemeTokens.textPrimary(isDark: isDark),
              ),
            ),
          )
        : widget.isEco
        ? Container(
            key: const Key('eco_reaction_badge'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: EcoThemeTokens.chipBg(isDark: isDark),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: EcoThemeTokens.headerBorder(isDark: isDark),
                width: 1.0,
              ),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: EcoThemeTokens.chipText(isDark: isDark),
              ),
            ),
          )
        : Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: MekaarColors.surface2Of(context),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: MekaarColors.borderLight),
            ),
            child: Text(
              label,
              style: const TextStyle(fontSize: 12),
            ),
          );

    final scaledBadge = context.reduceMotion
        ? badge
        : ScaleTransition(
            scale: Tween<double>(begin: 0.4, end: 1).animate(curved),
            child: badge,
          );

    return Semantics(
      button: true,
      excludeSemantics: true,
      label: 'Reaksi ${widget.emoji}, ${widget.count}',
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: MekaarFocusable(
        enabled: widget.onTap != null || widget.onLongPress != null,
        borderRadius: BorderRadius.circular(14),
        onActivate: widget.onTap ?? widget.onLongPress,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onLongPress: widget.onLongPress,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minWidth: 48,
              minHeight: 48,
            ),
            child: Center(
              widthFactor: 1.0,
              heightFactor: 1.0,
              child: scaledBadge,
            ),
          ),
        ),
      ),
    );
  }
}

/// Strip daftar reaksi emoji yang menempel pada sudut bawah bubble chat
/// (ketika [attachedToBubble] = true) atau berdiri sendiri di bawah bubble.
class ReactionsStrip extends StatelessWidget {
  final Map<String, List<String>> reactions;
  final bool isMe;
  final bool showCount;
  final bool attachedToBubble;
  final double? maxWidth;
  final bool isComic;
  final bool isMecha;
  final bool isPixel;
  final bool isNeuro;
  final bool isCandy;
  final bool isEco;
  final Function(String emoji)? onReact;
  final void Function(String emoji)? onLongPressReaction;
  final double leftIndent;

  const ReactionsStrip({
    super.key,
    required this.reactions,
    required this.isMe,
    this.showCount = true,
    this.attachedToBubble = false,
    this.maxWidth,
    this.isComic = false,
    this.isMecha = false,
    this.isPixel = false,
    this.isNeuro = false,
    this.isCandy = false,
    this.isEco = false,
    this.onReact,
    this.onLongPressReaction,
    this.leftIndent = 0.0,
  });

  @override
  Widget build(BuildContext context) {
    final wrapWidget = Wrap(
      alignment: isMe ? WrapAlignment.end : WrapAlignment.start,
      spacing: attachedToBubble ? (isComic ? 4 : 2) : (isComic ? 6 : 4),
      runSpacing: attachedToBubble ? 0 : (isComic ? 4 : 0),
      children: reactions.entries.map((entry) {
        final emoji = entry.key;
        final count = entry.value.length;
        return PopReaction(
          emoji: emoji,
          count: count,
          showCount: showCount,
          isComic: isComic,
          isMecha: isMecha,
          isPixel: isPixel,
          isNeuro: isNeuro,
          isCandy: isCandy,
          isEco: isEco,
          onTap: () => onReact?.call(emoji),
          onLongPress: onLongPressReaction != null
              ? () => onLongPressReaction!(emoji)
              : null,
        );
      }).toList(),
    );

    final Widget constrained = maxWidth != null
        ? ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxWidth!),
            child: wrapWidget,
          )
        : wrapWidget;

    if (attachedToBubble) {
      return constrained;
    }

    return Padding(
      padding: EdgeInsets.only(
        left: isMe ? 0 : (20 + leftIndent),
        right: isMe ? 20 : 0,
        bottom: 4,
      ),
      child: constrained,
    );
  }
}

/// Tata letak terpusat yang menempelkan [reactions] (mis. [ReactionsStrip])
/// tepat pada sudut bawah [bubble] (kiri untuk masuk, kanan untuk keluar).
///
/// Menjamin:
/// - Baris pertama pill memotong tepi bawah bubble secara visual tanpa menutup
///   isi pesan maupun merusak hit-area 48×48dp.
/// - Baris wrap ke-2+ tumbuh ke bawah di dalam bounds sehingga tidak pernah
///   menimpa pesan berikutnya (termasuk pesan tergrup rapat / pesan terakhir).
/// - Hit-test memeriksa [reactions] lebih dulu sebelum [bubble].
class BubbleReactionOverlayLayout extends MultiChildRenderObjectWidget {
  final bool isMe;
  final double maxWidth;
  final double horizontalInset;
  final double visualOverlap;

  BubbleReactionOverlayLayout({
    super.key,
    required Widget bubble,
    required Widget reactions,
    required this.isMe,
    required this.maxWidth,
    this.horizontalInset = 8.0,
    this.visualOverlap = 20.0,
  }) : super(children: [bubble, reactions]);

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderBubbleReactionOverlay(
      isMe: isMe,
      maxWidth: maxWidth,
      horizontalInset: horizontalInset,
      visualOverlap: visualOverlap,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderBubbleReactionOverlay renderObject,
  ) {
    renderObject
      ..isMe = isMe
      ..maxWidth = maxWidth
      ..horizontalInset = horizontalInset
      ..visualOverlap = visualOverlap;
  }
}

class _BubbleReactionOverlayParentData
    extends ContainerBoxParentData<RenderBox> {}

class _RenderBubbleReactionOverlay extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _BubbleReactionOverlayParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox,
            _BubbleReactionOverlayParentData> {
  _RenderBubbleReactionOverlay({
    required bool isMe,
    required double maxWidth,
    required double horizontalInset,
    required double visualOverlap,
  }) : _isMe = isMe,
       _maxWidth = maxWidth,
       _horizontalInset = horizontalInset,
       _visualOverlap = visualOverlap;

  bool _isMe;
  bool get isMe => _isMe;
  set isMe(bool value) {
    if (_isMe == value) return;
    _isMe = value;
    markNeedsLayout();
  }

  double _maxWidth;
  double get maxWidth => _maxWidth;
  set maxWidth(double value) {
    if (_maxWidth == value) return;
    _maxWidth = value;
    markNeedsLayout();
  }

  double _horizontalInset;
  double get horizontalInset => _horizontalInset;
  set horizontalInset(double value) {
    if (_horizontalInset == value) return;
    _horizontalInset = value;
    markNeedsLayout();
  }

  double _visualOverlap;
  double get visualOverlap => _visualOverlap;
  set visualOverlap(double value) {
    if (_visualOverlap == value) return;
    _visualOverlap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _BubbleReactionOverlayParentData) {
      child.parentData = _BubbleReactionOverlayParentData();
    }
  }

  double _effectiveMaxWidth(BoxConstraints constraints) {
    if (constraints.maxWidth.isFinite) {
      return math.min(_maxWidth, constraints.maxWidth);
    }
    return _maxWidth;
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final bubble = firstChild;
    final reactions = bubble == null ? null : childAfter(bubble);
    final limitW = _effectiveMaxWidth(constraints);
    final childConstraints = BoxConstraints(maxWidth: limitW);
    final bubbleSize = bubble?.getDryLayout(childConstraints) ?? Size.zero;
    final reactionsSize =
        reactions?.getDryLayout(childConstraints) ?? Size.zero;
    final totalW = math.max(bubbleSize.width, reactionsSize.width);
    final dy = math.max(0.0, bubbleSize.height - _visualOverlap);
    final totalH = math.max(bubbleSize.height, dy + reactionsSize.height);
    return constraints.constrain(Size(totalW, totalH));
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final bubble = firstChild;
    final reactions = bubble == null ? null : childAfter(bubble);
    return math.max(
      bubble?.getMinIntrinsicWidth(height) ?? 0.0,
      reactions?.getMinIntrinsicWidth(height) ?? 0.0,
    );
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    final bubble = firstChild;
    final reactions = bubble == null ? null : childAfter(bubble);
    return math.max(
      bubble?.getMaxIntrinsicWidth(height) ?? 0.0,
      reactions?.getMaxIntrinsicWidth(height) ?? 0.0,
    );
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final bubble = firstChild;
    final reactions = bubble == null ? null : childAfter(bubble);
    final limitW = width.isFinite ? math.min(_maxWidth, width) : _maxWidth;
    final bubbleH = bubble?.getMinIntrinsicHeight(limitW) ?? 0.0;
    final reactionsH = reactions?.getMinIntrinsicHeight(limitW) ?? 0.0;
    final dy = math.max(0.0, bubbleH - _visualOverlap);
    return math.max(bubbleH, dy + reactionsH);
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final bubble = firstChild;
    final reactions = bubble == null ? null : childAfter(bubble);
    final limitW = width.isFinite ? math.min(_maxWidth, width) : _maxWidth;
    final bubbleH = bubble?.getMaxIntrinsicHeight(limitW) ?? 0.0;
    final reactionsH = reactions?.getMaxIntrinsicHeight(limitW) ?? 0.0;
    final dy = math.max(0.0, bubbleH - _visualOverlap);
    return math.max(bubbleH, dy + reactionsH);
  }

  @override
  void performLayout() {
    final bubble = firstChild;
    final reactions = bubble == null ? null : childAfter(bubble);
    final limitW = _effectiveMaxWidth(constraints);
    final childConstraints = BoxConstraints(maxWidth: limitW);

    Size bubbleSize = Size.zero;
    if (bubble != null) {
      bubble.layout(childConstraints, parentUsesSize: true);
      bubbleSize = bubble.size;
    }

    Size reactionsSize = Size.zero;
    if (reactions != null) {
      reactions.layout(childConstraints, parentUsesSize: true);
      reactionsSize = reactions.size;
    }

    final totalW = math.max(bubbleSize.width, reactionsSize.width);
    final bubbleDx = _isMe ? (totalW - bubbleSize.width) : 0.0;
    if (bubble != null) {
      (bubble.parentData! as _BubbleReactionOverlayParentData).offset =
          Offset(bubbleDx, 0.0);
    }

    final dy = math.max(0.0, bubbleSize.height - _visualOverlap);
    if (reactions != null) {
      final rawDx = _isMe
          ? (totalW - reactionsSize.width - _horizontalInset)
          : _horizontalInset;
      final clampedDx = rawDx
          .clamp(0.0, math.max(0.0, totalW - reactionsSize.width))
          .toDouble();
      (reactions.parentData! as _BubbleReactionOverlayParentData).offset =
          Offset(clampedDx, dy);
    }

    final totalH = math.max(bubbleSize.height, dy + reactionsSize.height);
    size = constraints.constrain(Size(totalW, totalH));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    defaultPaint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }
}

class _PixelReactionClipper extends CustomClipper<Path> {
  const _PixelReactionClipper();

  @override
  Path getClip(Size size) => PixelThemeTokens.buildSteppedPath(size);

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}
