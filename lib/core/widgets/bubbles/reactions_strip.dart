import 'package:flutter/material.dart';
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
        onTap: widget.onTap,
        onLongPress: widget.onLongPress,
      );
    }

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
                        '${widget.emoji} ${widget.count}',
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
                  '${widget.emoji} ${widget.count}',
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
              '${widget.emoji} ${widget.count}',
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
              '${widget.emoji} ${widget.count}',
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
              '${widget.emoji} ${widget.count}',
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
              '${widget.emoji} ${widget.count}',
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

/// Strip daftar reaksi emoji di bawah bubble chat
class ReactionsStrip extends StatelessWidget {
  final Map<String, List<String>> reactions;
  final bool isMe;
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
    return Padding(
      padding: EdgeInsets.only(
        left: isMe ? 0 : (20 + leftIndent),
        right: isMe ? 20 : 0,
        bottom: 4,
      ),
      child: Wrap(
        spacing: isComic ? 6 : 4,
        runSpacing: isComic ? 4 : 0,
        children: reactions.entries.map((entry) {
          final emoji = entry.key;
          final count = entry.value.length;
          return PopReaction(
            emoji: emoji,
            count: count,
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
      ),
    );
  }
}

class _PixelReactionClipper extends CustomClipper<Path> {
  const _PixelReactionClipper();

  @override
  Path getClip(Size size) => PixelThemeTokens.buildSteppedPath(size);

  @override
  bool shouldReclip(covariant CustomClipper<Path> oldClipper) => false;
}
