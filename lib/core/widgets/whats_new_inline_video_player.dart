import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';
import '../constants/typography.dart';
import 'video/mekaar_video_player_controller.dart';

/// Koordinator tunggal agar hanya satu [WhatsNewInlineVideoPlayer] yang aktif
/// memutar video pada satu waktu.
class WhatsNewInlineVideoCoordinator {
  WhatsNewInlineVideoCoordinator._();
  static final WhatsNewInlineVideoCoordinator instance =
      WhatsNewInlineVideoCoordinator._();

  factory WhatsNewInlineVideoCoordinator.isolated() =>
      WhatsNewInlineVideoCoordinator._();

  Object? _activeToken;
  VoidCallback? _activePauseCallback;

  Object? get activeToken => _activeToken;

  void requestActive(Object token, VoidCallback onPreempted) {
    if (_activeToken != null && !identical(_activeToken, token)) {
      final prevPause = _activePauseCallback;
      _activeToken = null;
      _activePauseCallback = null;
      prevPause?.call();
    }
    _activeToken = token;
    _activePauseCallback = onPreempted;
  }

  void release(Object token) {
    if (identical(_activeToken, token)) {
      _activeToken = null;
      _activePauseCallback = null;
    }
  }
}

/// Menghitung sisa durasi video yang dijepit ke `[0..duration]` dan dibulatkan
/// ke atas ke detik penuh (0→total, 5→total-5, 11.2/12→1, >=total→0).
Duration computeRemainingVideoDuration({
  required Duration duration,
  required Duration position,
}) {
  if (duration <= Duration.zero) return Duration.zero;
  final clampedMs = position.inMilliseconds.clamp(0, duration.inMilliseconds);
  final remainingMs = duration.inMilliseconds - clampedMs;
  if (remainingMs <= 0) return Duration.zero;
  return Duration(seconds: (remainingMs + 999) ~/ 1000);
}

/// Abstraksi adapter pemutaran inline agar widget test dapat memverifikasi
/// `play()`/`pause()` secara deterministik tanpa plugin platform.
abstract class WhatsNewInlinePlaybackAdapter {
  bool get isInitialized;
  Duration get duration;
  Size get size;
  ValueListenable<Duration> get positionListenable;

  Future<void> initialize();
  Future<void> setVolume(double volume);
  Future<void> setLooping(bool looping);
  Future<void> play();
  Future<void> pause();
  Future<void> dispose();
  Widget buildView(BuildContext context);
}

typedef WhatsNewInlineAdapterFactory =
    WhatsNewInlinePlaybackAdapter Function(File file);

class _VideoPlayerInlineAdapter implements WhatsNewInlinePlaybackAdapter {
  final VideoPlayerController _controller;
  final ValueNotifier<Duration> _positionNotifier =
      ValueNotifier<Duration>(Duration.zero);
  bool _disposed = false;

  _VideoPlayerInlineAdapter(File file)
      : _controller = VideoPlayerController.file(file) {
    _controller.addListener(_onControllerTick);
  }

  void _onControllerTick() {
    if (_disposed) return;
    final pos = _controller.value.position;
    if (_positionNotifier.value != pos) {
      _positionNotifier.value = pos;
    }
  }

  @override
  bool get isInitialized => _controller.value.isInitialized;

  @override
  Duration get duration => _controller.value.duration;

  @override
  Size get size => _controller.value.size;

  @override
  ValueListenable<Duration> get positionListenable => _positionNotifier;

  @override
  Future<void> initialize() => _controller.initialize();

  @override
  Future<void> setVolume(double volume) => _controller.setVolume(volume);

  @override
  Future<void> setLooping(bool looping) => _controller.setLooping(looping);

  @override
  Future<void> play() => _controller.play();

  @override
  Future<void> pause() => _controller.pause();

  @override
  Future<void> dispose() {
    _disposed = true;
    _controller.removeListener(_onControllerTick);
    _positionNotifier.dispose();
    return _controller.dispose();
  }

  @override
  Widget buildView(BuildContext context) {
    final s = size;
    if (!isInitialized || s.width <= 0 || s.height <= 0) {
      return const SizedBox.shrink();
    }
    return FittedBox(
      fit: BoxFit.contain,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: s.width,
        height: s.height,
        child: VideoPlayer(_controller),
      ),
    );
  }
}

/// Pemutar video mini inline bergaya WhatsApp untuk kartu Feed "Apa yang Baru".
///
/// - Otomatis memutar video dalam keadaan bisu (`volume: 0`) dan berulang
///   (`looping: true`) **hanya** saat kartu terlihat di viewport (>= 50%),
///   aplikasi aktif (`resumed`), [playbackAllowed] bernilai `true`, dan
///   `MediaQuery.disableAnimationsOf` bernilai `false`.
/// - Menjamin hanya 1 pemutar mini aktif pada satu waktu melalui
///   [WhatsNewInlineVideoCoordinator].
/// - Menggunakan ikon jeda Solar kanonis ([MekaarIcons.pauseBold]).
class WhatsNewInlineVideoPlayer extends StatefulWidget {
  final File file;
  final FutureOr<void> Function() onOpenFullscreen;
  final Key? tapKey;
  final bool autoPlay;
  final bool playbackAllowed;
  final Object? modeScopeKey;
  final String? semanticLabel;
  final WhatsNewInlineAdapterFactory? adapterFactory;
  final WhatsNewInlineVideoCoordinator? coordinator;

  const WhatsNewInlineVideoPlayer({
    super.key,
    required this.file,
    required this.onOpenFullscreen,
    this.tapKey,
    this.autoPlay = true,
    this.playbackAllowed = true,
    this.modeScopeKey,
    this.semanticLabel,
    this.adapterFactory,
    this.coordinator,
  });

  @override
  State<WhatsNewInlineVideoPlayer> createState() =>
      _WhatsNewInlineVideoPlayerState();
}

class _WhatsNewInlineVideoPlayerState extends State<WhatsNewInlineVideoPlayer>
    with WidgetsBindingObserver {
  WhatsNewInlinePlaybackAdapter? _adapter;
  ScrollPosition? _scrollPosition;
  bool _isInitialized = false;
  bool _isPlaying = false;
  bool _userPaused = false;
  bool _isVisible = true;
  bool _appResumed = true;
  bool _reduceMotion = false;
  bool _hasStartedInit = false;
  bool _visibilityCheckScheduled = false;
  Duration _frozenPosition = Duration.zero;

  WhatsNewInlineVideoCoordinator get _coordinator =>
      widget.coordinator ?? WhatsNewInlineVideoCoordinator.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null) {
      _appResumed = lifecycle == AppLifecycleState.resumed;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduceMotion = MediaQuery.disableAnimationsOf(context);
    final reduceMotionChanged = _reduceMotion != nextReduceMotion;
    _reduceMotion = nextReduceMotion;
    final nextScroll = Scrollable.maybeOf(context)?.position;
    if (!identical(_scrollPosition, nextScroll)) {
      _scrollPosition?.removeListener(_onScrollChanged);
      _scrollPosition = nextScroll;
      _scrollPosition?.addListener(_onScrollChanged);
    }
    if (!_hasStartedInit) {
      _hasStartedInit = true;
      _initAdapter();
    } else if (reduceMotionChanged) {
      unawaited(_syncPlayback());
    }
    _scheduleVisibilityCheck();
  }

  @override
  void didUpdateWidget(covariant WhatsNewInlineVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.path != widget.file.path) {
      _disposeAdapter();
      _userPaused = false;
      _initAdapter();
      return;
    }
    if (oldWidget.modeScopeKey != widget.modeScopeKey) {
      _userPaused = false;
      unawaited(_pauseInternal(releaseCoordinator: true));
    }
    if (!widget.playbackAllowed && _isPlaying) {
      unawaited(_pauseInternal(releaseCoordinator: true));
    } else {
      _scheduleVisibilityCheck();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextResumed = state == AppLifecycleState.resumed;
    if (_appResumed != nextResumed) {
      _appResumed = nextResumed;
      unawaited(_syncPlayback());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollPosition?.removeListener(_onScrollChanged);
    _scrollPosition = null;
    _coordinator.release(this);
    _disposeAdapter();
    super.dispose();
  }

  void _onScrollChanged() {
    _evaluateVisibility();
    _scheduleVisibilityCheck();
  }

  void _scheduleVisibilityCheck() {
    if (_visibilityCheckScheduled) return;
    _visibilityCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _visibilityCheckScheduled = false;
      if (mounted) {
        _evaluateVisibility();
      }
    });
  }

  void _evaluateVisibility() {
    if (!mounted) return;
    final renderObj = context.findRenderObject();
    if (renderObj is! RenderBox || !renderObj.attached || !renderObj.hasSize) {
      return;
    }
    final size = renderObj.size;
    if (size.height <= 0 || size.width <= 0) return;

    Rect viewportRect;
    final scrollableBox = Scrollable.maybeOf(context)?.context.findRenderObject();
    if (scrollableBox is RenderBox &&
        scrollableBox.attached &&
        scrollableBox.hasSize) {
      final scrollOrigin = scrollableBox.localToGlobal(Offset.zero);
      viewportRect = scrollOrigin & scrollableBox.size;
    } else {
      final mediaSize = MediaQuery.sizeOf(context);
      viewportRect = Offset.zero & mediaSize;
    }

    final itemOrigin = renderObj.localToGlobal(Offset.zero);
    final itemRect = itemOrigin & size;
    final intersection = itemRect.intersect(viewportRect);
    final visibleHeight =
        intersection.height > 0 && intersection.width > 0
            ? intersection.height
            : 0.0;
    final visibleFraction = (visibleHeight / size.height).clamp(0.0, 1.0);
    final nextVisible = visibleFraction >= 0.5;

    if (nextVisible != _isVisible) {
      _isVisible = nextVisible;
      unawaited(_syncPlayback());
    }
  }

  void _disposeAdapter() {
    final adapter = _adapter;
    _adapter = null;
    _isInitialized = false;
    _isPlaying = false;
    _frozenPosition = Duration.zero;
    if (adapter != null) {
      unawaited(adapter.dispose());
    }
  }

  Future<void> _initAdapter() async {
    try {
      if (!await widget.file.exists()) return;
      final adapter = widget.adapterFactory != null
          ? widget.adapterFactory!(widget.file)
          : _VideoPlayerInlineAdapter(widget.file);
      await adapter.initialize();
      if (!mounted) {
        await adapter.dispose();
        return;
      }
      await adapter.setVolume(0.0);
      await adapter.setLooping(true);
      if (!mounted) {
        await adapter.dispose();
        return;
      }
      setState(() {
        _adapter = adapter;
        _isInitialized = true;
      });
      _evaluateVisibility();
      await _syncPlayback();
    } catch (_) {
      if (mounted) {
        setState(() {
          _isInitialized = false;
          _isPlaying = false;
        });
      }
    }
  }

  bool get _shouldPlay =>
      _isInitialized &&
      widget.autoPlay &&
      !_userPaused &&
      !_reduceMotion &&
      widget.playbackAllowed &&
      _appResumed &&
      _isVisible;

  Future<void> _syncPlayback() async {
    if (!mounted) return;
    if (_shouldPlay) {
      if (!_isPlaying) {
        final adapter = _adapter;
        if (adapter == null) return;
        _coordinator.requestActive(this, _onPreemptedByOtherPlayer);
        _isPlaying = true;
        await adapter.play();
        if (!mounted || !identical(_coordinator.activeToken, this)) {
          await adapter.pause();
          if (mounted) setState(() => _isPlaying = false);
          return;
        }
        if (mounted) {
          setState(() {});
        }
      }
    } else if (_isPlaying) {
      await _pauseInternal(releaseCoordinator: true);
    }
  }

  void _onPreemptedByOtherPlayer() {
    if (!mounted) return;
    unawaited(_pauseInternal(releaseCoordinator: false));
  }

  Future<void> _pauseInternal({required bool releaseCoordinator}) async {
    if (releaseCoordinator) {
      _coordinator.release(this);
    }
    final adapter = _adapter;
    final wasPlaying = _isPlaying;
    if (adapter != null && _isInitialized) {
      _frozenPosition = adapter.positionListenable.value;
    }
    _isPlaying = false;
    if (adapter != null && _isInitialized) {
      await adapter.pause();
    }
    if (mounted && wasPlaying) {
      setState(() {});
    }
  }

  Future<void> _toggleInlinePlayPause() async {
    if (!_isInitialized || !widget.playbackAllowed) return;
    if (_isPlaying) {
      _userPaused = true;
      await _pauseInternal(releaseCoordinator: true);
    } else {
      _userPaused = false;
      await _syncPlayback();
    }
  }

  Future<void> _handleOpenFullscreen() async {
    final wasPlaying = _isPlaying;
    if (wasPlaying) {
      await _pauseInternal(releaseCoordinator: true);
    }
    await widget.onOpenFullscreen();
    if (mounted && wasPlaying) {
      _evaluateVisibility();
      await _syncPlayback();
    }
  }

  @override
  Widget build(BuildContext context) {
    final primary = MekaarColors.primaryOf(context);
    final isEn = Localizations.localeOf(context).languageCode == 'en';
    final adapter = _adapter;
    final totalDuration = (_isInitialized && adapter != null)
        ? adapter.duration
        : Duration.zero;

    final fullscreenLabel = widget.semanticLabel ??
        (isEn ? 'Play video in fullscreen' : 'Putar video layar penuh');
    final toggleLabel = _isPlaying
        ? (isEn ? 'Pause preview' : 'Jeda pratinjau')
        : (isEn ? 'Play preview' : 'Putar pratinjau');

    return Stack(
      fit: StackFit.expand,
      children: [
        ExcludeSemantics(
          child: (_isInitialized && adapter != null)
              ? adapter.buildView(context)
              : ColoredBox(
                  color: MekaarColors.surface2Of(context),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(
                            color: primary,
                            shape: BoxShape.circle,
                          ),
                          child: SizedBox(
                            width: 52,
                            height: 52,
                            child: Icon(
                              MekaarIcons.playBold,
                              color: MekaarColors.pickContrastingInk(
                                primary,
                                null,
                                Colors.white,
                                MekaarColors.nearBlackInk,
                              ),
                              size: 26,
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          isEn ? 'Play Video' : 'Putar Video',
                          style: MekaarTypography.labelMD.copyWith(
                            color: MekaarColors.textPrimaryOf(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
        ),

        // Area ketuk utama -> buka pemutar video internal layar penuh
        Positioned.fill(
          child: Semantics(
            button: true,
            excludeSemantics: true,
            label: fullscreenLabel,
            onTap: _handleOpenFullscreen,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: widget.tapKey,
                onTap: _handleOpenFullscreen,
              ),
            ),
          ),
        ),

        // Lencana durasi di kiri bawah
        Positioned(
          left: 10,
          bottom: 10,
          child: ExcludeSemantics(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(MekaarRadius.pill),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        MekaarIcons.playBold,
                        size: 12,
                        color: Colors.white,
                      ),
                      const SizedBox(width: 4),
                      if (_isInitialized &&
                          adapter != null &&
                          totalDuration > Duration.zero)
                        ValueListenableBuilder<Duration>(
                          valueListenable: adapter.positionListenable,
                          builder: (_, position, __) {
                            if (_isPlaying) {
                              _frozenPosition = position;
                            }
                            final effectivePos =
                                _isPlaying ? position : _frozenPosition;
                            final remaining = computeRemainingVideoDuration(
                              duration: totalDuration,
                              position: effectivePos,
                            );
                            return Text(
                              formatVideoDuration(remaining),
                              style: MekaarTypography.labelSM.copyWith(
                                color: Colors.white,
                              ),
                            );
                          },
                        )
                      else
                        Text(
                          'Video',
                          style: MekaarTypography.labelSM.copyWith(
                            color: Colors.white,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),

        // Tombol jeda/putar mini di kanan bawah saat video aktif terinisialisasi
        if (_isInitialized)
          Positioned(
            right: 4,
            bottom: 4,
            child: Semantics(
              button: true,
              excludeSemantics: true,
              label: toggleLabel,
              onTap: _toggleInlinePlayPause,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                child: IconButton(
                  tooltip: toggleLabel,
                  onPressed: _toggleInlinePlayPause,
                  icon: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.65),
                      shape: BoxShape.circle,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        _isPlaying ? MekaarIcons.pauseBold : MekaarIcons.playBold,
                        size: 18,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
