import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../constants/dimensions.dart';

/// Cache dimensi berkas gambar berdasarkan path lokal (dibatasi agar tidak boros RAM).
final Map<String, ({int width, int height})> _probedPathDimensions =
    <String, ({int width, int height})>{};
final Map<String, Future<({int width, int height})?>> _inFlightProbes =
    <String, Future<({int width, int height})?>>{};
const int _maxProbedPathEntries = 256;

@visibleForTesting
void clearProbedImageDimensionsCache() {
  _probedPathDimensions.clear();
  _inFlightProbes.clear();
}

/// Menghitung rasio `width / height` bila kedua dimensi valid positif.
double? aspectRatioFromDimensions(int? width, int? height) {
  if (width == null || height == null || width <= 0 || height <= 0) {
    return null;
  }
  return width / height;
}

/// Menormalkan dimensi video terhadap metadata orientasi rotasi (0/90/180/270)
/// agar video portrait kamera ponsel tidak terbaca sebagai landscape.
({int width, int height})? normalizeOrientedDimensions({
  required int? width,
  required int? height,
  int? orientation,
}) {
  if (width == null || height == null || width <= 0 || height <= 0) {
    return null;
  }
  final rotated = orientation != null && (orientation.abs() % 180) == 90;
  return rotated ? (width: height, height: width) : (width: width, height: height);
}

/// Menghitung ukuran kotak pratinjau media foto/video di ruang obrolan
/// yang mempertahankan rasio asli di dalam batas Design System (`MekaarSizes`).
Size resolveChatMediaPreviewSize({
  required double maxWidth,
  double? aspectRatio,
}) {
  final double effectiveMaxW = maxWidth.isFinite && maxWidth > 0
      ? math.min(maxWidth, MekaarSizes.chatMediaMaxWidth)
      : MekaarSizes.chatMediaMaxWidth;
  final double effectiveMinW = math.min(
    MekaarSizes.chatMediaMinWidth,
    effectiveMaxW,
  );
  const double maxH = MekaarSizes.chatMediaMaxHeight;
  const double minH = MekaarSizes.chatMediaMinHeight;
  final double rawRatio =
      (aspectRatio != null && aspectRatio.isFinite && aspectRatio > 0)
          ? aspectRatio
          : MekaarSizes.chatMediaDefaultAspectRatio;
  final double ratio = rawRatio.clamp(
    MekaarSizes.chatMediaMinAspectRatio,
    MekaarSizes.chatMediaMaxAspectRatio,
  );

  double w = effectiveMaxW;
  double h = w / ratio;
  if (h > maxH) {
    h = maxH;
    w = h * ratio;
  }
  if (w < effectiveMinW) {
    w = effectiveMinW;
    h = (w / ratio).clamp(minH, maxH);
  }
  if (h < minH) {
    h = minH;
    w = (h * ratio).clamp(effectiveMinW, effectiveMaxW);
  }
  return Size(w, h);
}

/// Membaca dimensi asli berkas gambar lokal secara ringan melalui `ImageDescriptor`
/// (tanpa decode bitmap penuh ke RAM), dengan deduplikasi in-flight dan cache path.
Future<({int width, int height})?> probeImageFileDimensions(File file) {
  final path = file.path;
  if (path.isEmpty) return Future<({int width, int height})?>.value(null);

  final cached = _probedPathDimensions[path];
  if (cached != null) {
    return Future<({int width, int height})?>.value(cached);
  }

  final existing = _inFlightProbes[path];
  if (existing != null) return existing;

  final future = _doProbeImageFileDimensions(file).then((dims) {
    if (dims != null) {
      if (_probedPathDimensions.length >= _maxProbedPathEntries) {
        _probedPathDimensions.remove(_probedPathDimensions.keys.first);
      }
      _probedPathDimensions[path] = dims;
    }
    return dims;
  }).whenComplete(() {
    _inFlightProbes.remove(path);
  });

  _inFlightProbes[path] = future;
  return future;
}

Future<({int width, int height})?> _doProbeImageFileDimensions(
  File file,
) async {
  try {
    if (!await file.exists()) return null;

    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width;
      final h = descriptor.height;
      if (w > 0 && h > 0) {
        return (width: w, height: h);
      }
      return null;
    } catch (_) {
      descriptor?.dispose();
      buffer?.dispose();
      descriptor = null;
      buffer = null;

      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      final w = descriptor.width;
      final h = descriptor.height;
      if (w > 0 && h > 0) {
        return (width: w, height: h);
      }
      return null;
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
    }
  } catch (_) {
    return null;
  }
}
