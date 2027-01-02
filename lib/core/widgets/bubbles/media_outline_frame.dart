import 'package:flutter/material.dart';
import '../../constants/colors.dart';
import '../../constants/dimensions.dart';

/// Pembungkus terpusat untuk media gambar, video, dan album obrolan
/// yang menambahkan garis tepi tipis (`MekaarSizes.mediaOutlineWidth`)
/// pada `DecorationPosition.foreground` di atas `ClipRRect` agar bebas
/// artefak sudut dan memisahkan media berlatar serupa dari kanvas obrolan.
class MekaarMediaOutlineFrame extends StatelessWidget {
  final BorderRadius borderRadius;
  final Widget child;
  final bool enabled;

  const MekaarMediaOutlineFrame({
    super.key,
    required this.borderRadius,
    required this.child,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final clipped = ClipRRect(
      borderRadius: borderRadius,
      child: child,
    );
    if (!enabled) return clipped;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        border: Border.all(
          color: MekaarColors.mediaOutlineOf(context),
          width: MekaarSizes.mediaOutlineWidth,
        ),
      ),
      child: clipped,
    );
  }
}
