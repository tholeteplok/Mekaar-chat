import 'package:flutter/material.dart';
import '../../constants/dimensions.dart';
import '../../theme/chat_preset_resolver.dart';
import 'themed_bubble_painter.dart';

/// Container gelembung pesan tersentralisasi yang menggabungkan
/// bentuk kustom (shape), ekor (tail), efek border 3D, dan bayangan
/// untuk seluruh 7 preset obrolan MEKAAR secara konsisten.
class ThemedBubbleContainer extends StatelessWidget {
  final ChatBubbleSpec spec;
  final bool isMe;
  final Widget child;
  final bool isSelected;
  final Color? selectionColor;
  final EdgeInsetsGeometry? customPadding;
  final BoxConstraints? constraints;

  const ThemedBubbleContainer({
    super.key,
    required this.spec,
    required this.isMe,
    required this.child,
    this.isSelected = false,
    this.selectionColor,
    this.customPadding,
    this.constraints,
  });

  /// Lebar zona ekor (tail) dalam dp yang tidak boleh dimasuki konten/media.
  static double tailInsetFor(BubbleTailType tailType) {
    switch (tailType) {
      case BubbleTailType.swoopTop:
      case BubbleTailType.candyTeardropTop:
        return 8.0;
      case BubbleTailType.comicBeakBottom:
        return 10.0;
      case BubbleTailType.pixelVoxelBottom:
        return 6.0;
      case BubbleTailType.neuroNotchBottom:
      case BubbleTailType.solarLeafBottom:
      case BubbleTailType.mechaChamfer:
      case BubbleTailType.none:
        return 0.0;
    }
  }

  @override
  Widget build(BuildContext context) {
    // Hitung padding efektif agar konten & media tidak pernah masuk zona ekor
    final basePadding = (customPadding ?? spec.contentPadding).resolve(
      Directionality.of(context),
    );
    final tailInset = tailInsetFor(spec.tailType);
    final effectivePadding = EdgeInsets.only(
      left: basePadding.left + (isMe ? 0.0 : tailInset),
      right: basePadding.right + (isMe ? tailInset : 0.0),
      top: basePadding.top,
      bottom: basePadding.bottom,
    );

    final isDark = Theme.of(context).brightness == Brightness.dark;
    final paintedBubble = CustomPaint(
      painter: ThemedBubblePainter(
        spec: spec,
        isMe: isMe,
        isSelected: isSelected,
        selectionColor: selectionColor,
        isDark: isDark,
      ),
      child: Container(
        constraints: constraints,
        padding: effectivePadding,
        child: child,
      ),
    );

    if (spec.shapeType == BubbleShapeType.mechaChamfered ||
        spec.shapeType == BubbleShapeType.pixelSteppedVoxel ||
        spec.shapeType == BubbleShapeType.solarLeafBox) {
      return ClipPath(
        clipper: _ThemedBubblePathClipper(spec: spec, isMe: isMe),
        child: paintedBubble,
      );
    }

    return paintedBubble;
  }
}

class _ThemedBubblePathClipper extends CustomClipper<Path> {
  final ChatBubbleSpec spec;
  final bool isMe;

  const _ThemedBubblePathClipper({
    required this.spec,
    required this.isMe,
  });

  @override
  Path getClip(Size size) =>
      ThemedBubblePainter(spec: spec, isMe: isMe).buildUnifiedPath(size);

  @override
  bool shouldReclip(covariant _ThemedBubblePathClipper oldClipper) =>
      oldClipper.spec != spec || oldClipper.isMe != isMe;
}

/// Wadah scrim teks/meta minimal untuk gradien ekstrem (pengecualian
/// terdokumentasi Keputusan 1A: syarat margin >= 4,6:1 sesudah kuantisasi 8-bit
/// dan pratinjau pemilih warna/tema wajib identik dengan bubble nyata).
class BubbleContentScrim extends StatelessWidget {
  final Color? scrimColor;
  final Widget child;
  final EdgeInsetsGeometry padding;

  const BubbleContentScrim({
    super.key,
    required this.scrimColor,
    required this.child,
    this.padding = const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
  });

  @override
  Widget build(BuildContext context) {
    if (scrimColor == null) return child;
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: scrimColor,
        borderRadius: BorderRadius.circular(MekaarRadius.sm),
      ),
      child: child,
    );
  }
}
