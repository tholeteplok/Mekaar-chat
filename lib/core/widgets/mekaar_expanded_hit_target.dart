import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../constants/dimensions.dart';

/// Ruang lingkup koordinasi area ketuk diperluas untuk menjaga komponen baris
/// kecil (mis. nama pengirim grup) tetap memiliki target sentuh minimal 48×48 dp
/// **tanpa menambah tinggi layout**.
///
/// Kontrol interaktif lain di bawah zona perluasan (kutipan balasan, tautan,
/// media, reaksi, atau tombol lain) selalu diprioritaskan.
class MekaarExpandedHitTargetScope extends SingleChildRenderObjectWidget {
  const MekaarExpandedHitTargetScope({
    super.key,
    required super.child,
  });

  @override
  RenderExpandedHitTargetScope createRenderObject(BuildContext context) {
    return RenderExpandedHitTargetScope();
  }
}

class RenderExpandedHitTargetScope extends RenderProxyBox {
  final Set<RenderExpandedHitTarget> _targets = <RenderExpandedHitTarget>{};

  void register(RenderExpandedHitTarget target) {
    _targets.add(target);
  }

  void unregister(RenderExpandedHitTarget target) {
    _targets.remove(target);
  }

  bool _hasInteractiveHit(Iterable<HitTestEntry<HitTestTarget>> addedEntries) {
    for (final entry in addedEntries) {
      final target = entry.target;
      if (target is RenderPointerListener) {
        return true;
      }
      if (target is TextSpan && target.recognizer != null) {
        return true;
      }
    }
    return false;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final beforeCount = result.path.length;
    final normalHit =
        size.contains(position) ? super.hitTest(result, position: position) : false;

    final addedEntries = result.path.skip(beforeCount);
    if (_hasInteractiveHit(addedEntries)) {
      return normalHit;
    }

    for (final target in _targets) {
      if (!target.attached || !target.enabled || !target.hasSize) {
        continue;
      }
      final transform = target.getTransformTo(this);
      final inverted = Matrix4.tryInvert(transform);
      if (inverted == null) continue;
      final localPosition = MatrixUtils.transformPoint(inverted, position);
      if (target.hitTestExpanded(result, localPosition: localPosition)) {
        if (!normalHit) {
          result.add(BoxHitTestEntry(this, position));
        }
        return true;
      }
    }

    return normalHit;
  }
}

/// Memperluas area ketuk (*hit-test*) widget anak ke minimal [minWidth] × [minHeight]
/// berjangkar kiri-atas tanpa mengubah ukuran layout alaminya.
///
/// Ketika berada di dalam [MekaarExpandedHitTargetScope], perluasan ke bawah/kanan
/// hanya aktif pada area yang tidak ditempati kontrol interaktif lain.
class MekaarExpandedHitTarget extends SingleChildRenderObjectWidget {
  const MekaarExpandedHitTarget({
    super.key,
    required super.child,
    this.enabled = true,
    this.minWidth = MekaarSizes.touchTargetMin,
    this.minHeight = MekaarSizes.touchTargetMin,
  });

  final bool enabled;
  final double minWidth;
  final double minHeight;

  @override
  RenderExpandedHitTarget createRenderObject(BuildContext context) {
    return RenderExpandedHitTarget(
      enabled: enabled,
      minWidth: minWidth,
      minHeight: minHeight,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    RenderExpandedHitTarget renderObject,
  ) {
    renderObject
      ..enabled = enabled
      ..minWidth = minWidth
      ..minHeight = minHeight;
  }
}

class RenderExpandedHitTarget extends RenderProxyBox {
  RenderExpandedHitTarget({
    required bool enabled,
    required double minWidth,
    required double minHeight,
  })  : _enabled = enabled,
        _minWidth = minWidth,
        _minHeight = minHeight;

  bool _enabled;
  bool get enabled => _enabled;
  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
  }

  double _minWidth;
  double get minWidth => _minWidth;
  set minWidth(double value) {
    if (_minWidth == value) return;
    _minWidth = value;
  }

  double _minHeight;
  double get minHeight => _minHeight;
  set minHeight(double value) {
    if (_minHeight == value) return;
    _minHeight = value;
  }

  RenderExpandedHitTargetScope? _scope;

  /// Ukuran efektif area ketuk tanpa mempengaruhi ukuran layout.
  Size get effectiveHitSize => enabled
      ? Size(
          math.max(size.width, minWidth),
          math.max(size.height, minHeight),
        )
      : size;

  RenderExpandedHitTargetScope? _findAncestorScope() {
    var node = parent;
    while (node != null) {
      if (node is RenderExpandedHitTargetScope) {
        return node;
      }
      node = node.parent;
    }
    return null;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _scope = _findAncestorScope();
    _scope?.register(this);
  }

  @override
  void detach() {
    _scope?.unregister(this);
    _scope = null;
    super.detach();
  }

  bool _containsInExpandedZone(Offset localPosition) {
    final hitSize = effectiveHitSize;
    return localPosition.dx >= 0 &&
        localPosition.dx <= hitSize.width &&
        localPosition.dy >= 0 &&
        localPosition.dy <= hitSize.height;
  }

  bool hitTestExpanded(
    BoxHitTestResult result, {
    required Offset localPosition,
  }) {
    if (!enabled || !hasSize || !_containsInExpandedZone(localPosition)) {
      return false;
    }
    final maxX = size.width > 0 ? math.max(0.0, size.width - 0.01) : 0.0;
    final maxY = size.height > 0 ? math.max(0.0, size.height - 0.01) : 0.0;
    final clamped = Offset(
      localPosition.dx.clamp(0.0, maxX),
      localPosition.dy.clamp(0.0, maxY),
    );
    if (hitTestChildren(result, position: clamped)) {
      result.add(BoxHitTestEntry(this, localPosition));
      return true;
    }
    return false;
  }

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!enabled) {
      return super.hitTest(result, position: position);
    }
    if (!_containsInExpandedZone(position)) {
      return false;
    }
    if (size.contains(position)) {
      return super.hitTest(result, position: position);
    }
    return hitTestExpanded(result, localPosition: position);
  }
}
