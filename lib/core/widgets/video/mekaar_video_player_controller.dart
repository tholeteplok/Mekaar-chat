import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

/// Jenis sumber pemutaran video internal Mekaar.
enum VideoPlaybackKind {
  /// Video chat/grup biasa (dapat di-cache terenkripsi, dibersihkan saat kunci/logout).
  regular,

  /// Video sekali lihat (seek bebas saat ditonton, shred segera saat ditutup).
  viewOnce,

  /// Video dari Vault terenkripsi (shred segera saat ditutup).
  vault,
}

/// Pilihan kecepatan putar video internal.
const List<double> kVideoPlaybackSpeeds = <double>[0.5, 1.0, 1.25, 1.5, 2.0];

/// Mengembalikan kecepatan putar berikutnya dalam siklus [kVideoPlaybackSpeeds].
double nextVideoPlaybackSpeed(double current) {
  final idx = kVideoPlaybackSpeeds.indexWhere(
    (speed) => (speed - current).abs() < 0.01,
  );
  if (idx == -1) return 1.0;
  return kVideoPlaybackSpeeds[(idx + 1) % kVideoPlaybackSpeeds.length];
}

/// Memformat [Duration] menjadi `mm:ss` atau `h:mm:ss` bila >= 1 jam.
String formatVideoDuration(Duration duration) {
  final safe = duration.isNegative ? Duration.zero : duration;
  final hours = safe.inHours;
  final minutes = safe.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = safe.inSeconds.remainder(60).toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:$minutes:$seconds';
  }
  return '$minutes:$seconds';
}

/// Snapshot keadaan pemutaran video yang diamati oleh UI kontrol kustom.
@immutable
class MekaarVideoPlaybackState {
  final bool isInitialized;
  final bool hasFirstFrame;
  final bool isPlaying;
  final bool isBuffering;
  final Duration position;
  final Duration duration;
  final double playbackSpeed;
  final double aspectRatio;
  final bool hasError;
  final String? errorMessage;

  const MekaarVideoPlaybackState({
    this.isInitialized = false,
    this.hasFirstFrame = false,
    this.isPlaying = false,
    this.isBuffering = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.playbackSpeed = 1.0,
    this.aspectRatio = 16 / 9,
    this.hasError = false,
    this.errorMessage,
  });

  MekaarVideoPlaybackState copyWith({
    bool? isInitialized,
    bool? hasFirstFrame,
    bool? isPlaying,
    bool? isBuffering,
    Duration? position,
    Duration? duration,
    double? playbackSpeed,
    double? aspectRatio,
    bool? hasError,
    String? errorMessage,
  }) {
    return MekaarVideoPlaybackState(
      isInitialized: isInitialized ?? this.isInitialized,
      hasFirstFrame: hasFirstFrame ?? this.hasFirstFrame,
      isPlaying: isPlaying ?? this.isPlaying,
      isBuffering: isBuffering ?? this.isBuffering,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      playbackSpeed: playbackSpeed ?? this.playbackSpeed,
      aspectRatio: aspectRatio ?? this.aspectRatio,
      hasError: hasError ?? this.hasError,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

/// Abstraksi adapter pemutar video agar UI terpisah dari platform channel saat pengujian.
abstract class MekaarVideoPlaybackAdapter
    implements ValueListenable<MekaarVideoPlaybackState> {
  Future<void> initialize();
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration position);
  Future<void> setPlaybackSpeed(double speed);
  Widget buildVideoView(BuildContext context);
  void dispose();
}

/// Implementasi nyata berbasis `package:video_player` (`VideoPlayerController.file`).
class FlutterVideoPlayerAdapter extends ValueNotifier<MekaarVideoPlaybackState>
    implements MekaarVideoPlaybackAdapter {
  final File file;
  late final VideoPlayerController _controller;
  bool _isDisposed = false;

  FlutterVideoPlayerAdapter({required this.file})
      : super(const MekaarVideoPlaybackState()) {
    _controller = VideoPlayerController.file(file);
    _controller.addListener(_syncFromController);
  }

  void _syncFromController() {
    if (_isDisposed) return;
    final v = _controller.value;
    final safeRatio = (v.aspectRatio.isFinite && v.aspectRatio > 0)
        ? v.aspectRatio
        : 16 / 9;
    final firstFrameReady = value.hasFirstFrame ||
        (v.isInitialized &&
            !v.hasError &&
            (v.isPlaying || v.position > Duration.zero || v.size != Size.zero));

    value = value.copyWith(
      isInitialized: v.isInitialized,
      hasFirstFrame: firstFrameReady,
      isPlaying: v.isPlaying,
      isBuffering: v.isBuffering,
      position: v.position,
      duration: v.duration,
      playbackSpeed: v.playbackSpeed,
      aspectRatio: safeRatio,
      hasError: v.hasError,
      errorMessage: v.errorDescription,
    );
  }

  @override
  Future<void> initialize() async {
    if (_isDisposed) return;
    try {
      await _controller.initialize();
      if (_isDisposed) return;
      _syncFromController();
    } catch (e) {
      if (_isDisposed) return;
      value = value.copyWith(
        hasError: true,
        errorMessage: e.toString(),
      );
    }
  }

  @override
  Future<void> play() async {
    if (_isDisposed) return;
    await _controller.play();
  }

  @override
  Future<void> pause() async {
    if (_isDisposed) return;
    await _controller.pause();
  }

  @override
  Future<void> seekTo(Duration position) async {
    if (_isDisposed) return;
    await _controller.seekTo(position);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    if (_isDisposed) return;
    await _controller.setPlaybackSpeed(speed);
  }

  @override
  Widget buildVideoView(BuildContext context) {
    return VideoPlayer(_controller);
  }

  @override
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    _controller.removeListener(_syncFromController);
    _controller.dispose();
    super.dispose();
  }
}
