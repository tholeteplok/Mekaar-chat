import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/repositories/screen_protection_repository.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../../features/chat/providers/call_state_provider.dart';
import '../../../features/chat/providers/screen_protection_provider.dart';
import '../../../features/sos/providers/sos_provider.dart';
import '../../constants/colors.dart';
import '../../constants/dimensions.dart';
import '../../constants/icons.dart';
import '../../constants/typography.dart';
import '../../services/haptic_service.dart';
import '../animations.dart';
import '../mekaar_glass_blur_container.dart';
import '../mekaar_scaffold.dart';
import 'mekaar_video_player_controller.dart';

/// Factory untuk membuat [MekaarVideoPlaybackAdapter] dari berkas lokal.
typedef MekaarVideoAdapterFactory = MekaarVideoPlaybackAdapter Function(
  File file,
);

/// Layar pemutar video internal Mekaar (layar penuh, kontrol frosted glass,
/// ergonomi jempol kanan, tanpa tombol ekspor/bagikan).
class MekaarVideoPlayerScreen extends ConsumerStatefulWidget {
  final File file;
  final VideoPlaybackKind kind;
  final String? title;
  final String? caption;
  final String? roomId;
  final bool autoPlay;
  final MekaarVideoAdapterFactory? adapterFactory;
  final VoidCallback? onFirstFrameRendered;
  final FutureOr<void> Function(File file, VideoPlaybackKind kind)? onClosed;
  final VideoPlaybackLifecycleService? lifecycleService;

  const MekaarVideoPlayerScreen({
    super.key,
    required this.file,
    this.kind = VideoPlaybackKind.regular,
    this.title,
    this.caption,
    this.roomId,
    this.autoPlay = true,
    this.adapterFactory,
    this.onFirstFrameRendered,
    this.onClosed,
    this.lifecycleService,
  });

  /// Membuka pemutar video internal sebagai rute layar penuh.
  static Future<void> open(
    BuildContext context, {
    required File file,
    VideoPlaybackKind kind = VideoPlaybackKind.regular,
    String? title,
    String? caption,
    String? roomId,
    bool autoPlay = true,
    MekaarVideoAdapterFactory? adapterFactory,
    VoidCallback? onFirstFrameRendered,
    FutureOr<void> Function(File file, VideoPlaybackKind kind)? onClosed,
    VideoPlaybackLifecycleService? lifecycleService,
  }) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => MekaarVideoPlayerScreen(
          file: file,
          kind: kind,
          title: title,
          caption: caption,
          roomId: roomId,
          autoPlay: autoPlay,
          adapterFactory: adapterFactory,
          onFirstFrameRendered: onFirstFrameRendered,
          onClosed: onClosed,
          lifecycleService: lifecycleService,
        ),
      ),
    );
  }

  @override
  ConsumerState<MekaarVideoPlayerScreen> createState() =>
      _MekaarVideoPlayerScreenState();
}

class _MekaarVideoPlayerScreenState
    extends ConsumerState<MekaarVideoPlayerScreen> {
  late final MekaarVideoPlaybackAdapter _adapter;
  bool _controlsVisible = true;
  bool _isFullscreen = false;
  bool _firstFrameNotified = false;
  bool _closedNotified = false;
  bool _isScrubbing = false;
  double? _scrubSeconds;
  bool _isInterrupted = false;
  bool _adapterDisposed = false;
  ScreenProtectionController? _screenProtection;
  String? _mandatorySurfaceId;
  StreamSubscription<VideoInterruptionEvent>? _interruptionSub;

  VideoPlaybackLifecycleService get _lifecycle =>
      widget.lifecycleService ?? VideoPlaybackLifecycleService.instance;

  bool get _requiresMandatoryScreenProtection =>
      widget.kind == VideoPlaybackKind.vault ||
      widget.kind == VideoPlaybackKind.viewOnce;

  @override
  void initState() {
    super.initState();
    _adapter = widget.adapterFactory != null
        ? widget.adapterFactory!(widget.file)
        : FlutterVideoPlayerAdapter(file: widget.file);
    _adapter.addListener(_handlePlaybackStateChanged);
    _activateScreenProtectionIfNeeded();
    _interruptionSub = _lifecycle.interruptionStream.listen((event) {
      if (event.reason == VideoInterruptionReason.burnOnExit &&
          event.roomId != null &&
          widget.roomId != null &&
          event.roomId != widget.roomId) {
        return;
      }
      _interruptAndClose(event.reason);
    });
    unawaited(_initPlayer());
  }

  void _activateScreenProtectionIfNeeded() {
    if (!_requiresMandatoryScreenProtection) return;
    try {
      _screenProtection = ref.read(screenProtectionControllerProvider);
      _mandatorySurfaceId = 'internal_video_player_${identityHashCode(this)}';
      unawaited(_screenProtection!.enterMandatorySurface(_mandatorySurfaceId!));
    } catch (_) {}
  }

  void _leaveMandatorySurfaceOnce() {
    final id = _mandatorySurfaceId;
    final ctrl = _screenProtection;
    if (id == null || ctrl == null) return;
    _mandatorySurfaceId = null;
    unawaited(ctrl.leaveMandatorySurface(id));
  }

  void _disposeAdapterOnce() {
    if (_adapterDisposed) return;
    _adapterDisposed = true;
    _adapter.removeListener(_handlePlaybackStateChanged);
    _adapter.dispose();
  }

  void _interruptAndClose(VideoInterruptionReason reason) {
    if (_isInterrupted) return;
    _isInterrupted = true;
    unawaited(_adapter.pause());
    _disposeAdapterOnce();
    _leaveMandatorySurfaceOnce();
    unawaited(_restoreSystemUi());
    _notifyClosedOnce();
    if (mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          Navigator.of(context).maybePop();
        }
      });
    }
  }

  Future<void> _initPlayer() async {
    await _adapter.initialize();
    if (!mounted) return;
    if (widget.autoPlay && !_adapter.value.hasError) {
      await _adapter.play();
    }
    _checkFirstFrameNotification();
  }

  void _handlePlaybackStateChanged() {
    if (!mounted) return;
    _checkFirstFrameNotification();
    setState(() {});
  }

  void _checkFirstFrameNotification() {
    if (_firstFrameNotified) return;
    final s = _adapter.value;
    if (s.isInitialized && s.hasFirstFrame && !s.hasError) {
      _firstFrameNotified = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          widget.onFirstFrameRendered?.call();
        }
      });
    }
  }

  Future<void> _togglePlayPause() async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final s = _adapter.value;
    if (!s.isInitialized || s.hasError) return;
    if (s.isPlaying) {
      await _adapter.pause();
    } else {
      if (s.duration > Duration.zero && s.position >= s.duration) {
        await _adapter.seekTo(Duration.zero);
      }
      await _adapter.play();
    }
  }

  Future<void> _cycleSpeed() async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final nextSpeed = nextVideoPlaybackSpeed(_adapter.value.playbackSpeed);
    await _adapter.setPlaybackSpeed(nextSpeed);
  }

  Future<void> _toggleFullscreen() async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final next = !_isFullscreen;
    setState(() => _isFullscreen = next);
    if (next) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      if (_adapter.value.aspectRatio >= 1.0) {
        await SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
      }
    } else {
      await _restoreSystemUi();
    }
  }

  Future<void> _restoreSystemUi() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  void _notifyClosedOnce() {
    if (_closedNotified) return;
    _closedNotified = true;
    final cb = widget.onClosed;
    if (cb != null) {
      unawaited(Future<void>.sync(() => cb(widget.file, widget.kind)));
    }
  }

  @override
  void dispose() {
    _interruptionSub?.cancel();
    _leaveMandatorySurfaceOnce();
    _disposeAdapterOnce();
    unawaited(_restoreSystemUi());
    _notifyClosedOnce();
    super.dispose();
  }

  String _formatSpeedLabel(double speed) {
    if ((speed - speed.roundToDouble()).abs() < 0.01) {
      return '${speed.toInt()}x';
    }
    return '${speed}x';
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<SOSState>(sosProvider, (_, next) {
      if (next.isSOSActive) {
        _interruptAndClose(VideoInterruptionReason.sosActive);
      }
    });
    ref.listen<ActiveCallOverlayState>(activeCallOverlayProvider, (_, next) {
      if (next.hasActiveSession) {
        _interruptAndClose(VideoInterruptionReason.incomingCall);
      }
    });

    final state = _adapter.value;
    final maxSeconds = state.duration.inMilliseconds > 0
        ? state.duration.inMilliseconds / 1000.0
        : 1.0;
    final currentSeconds = _isScrubbing && _scrubSeconds != null
        ? _scrubSeconds!.clamp(0.0, maxSeconds)
        : (state.position.inMilliseconds / 1000.0).clamp(0.0, maxSeconds);
    final displayPosition = _isScrubbing && _scrubSeconds != null
        ? Duration(milliseconds: (_scrubSeconds! * 1000).round())
        : state.position;

    return MekaarScaffold(
      forceDark: true,
      body: ColoredBox(
        color: Colors.black,
        child: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 1. Area Video Utama (tap untuk tampilkan/sembunyikan kontrol)
            Material(
              type: MaterialType.transparency,
              child: InkWell(
                splashColor: Colors.transparent,
                highlightColor: Colors.transparent,
                onTap: () =>
                    setState(() => _controlsVisible = !_controlsVisible),
                child: Center(
                  child: state.hasError
                      ? _buildErrorView(context, state.errorMessage)
                      : !state.isInitialized
                          ? const CircularProgressIndicator(color: Colors.white)
                          : AspectRatio(
                              aspectRatio: state.aspectRatio,
                              child: _adapter.buildVideoView(context),
                            ),
                ),
              ),
            ),

            // 2. Bilah Atas Frosted Glass (tombol kembali + label jenis/judul, tanpa ekspor)
            if (_controlsVisible)
              Positioned(
                top: MekaarSpacing.sm,
                left: MekaarSpacing.md,
                right: MekaarSpacing.md,
                child: _buildTopBar(context),
              ),

            // 3. Kontrol Bawah Frosted Glass (ergonomi jempol kanan)
            if (_controlsVisible)
              Positioned(
                left: MekaarSpacing.md,
                right: MekaarSpacing.md,
                bottom: MekaarSpacing.md,
                child: _buildBottomControls(
                  context,
                  state: state,
                  displayPosition: displayPosition,
                  currentSeconds: currentSeconds,
                  maxSeconds: maxSeconds,
                ),
              ),
          ],
        ),
      ),
      ),
    );
  }

  Widget _buildErrorView(BuildContext context, String? errorMessage) {
    return Padding(
      padding: const EdgeInsets.all(MekaarSpacing.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            MekaarIcons.warningCircle,
            color: MekaarColors.sosRed,
            size: 48,
          ),
          const SizedBox(height: MekaarSpacing.md),
          Text(
            'Video tidak dapat diputar',
            style: MekaarTypography.bodyLG.copyWith(
              color: Colors.white,
              fontWeight: FontWeight.w700,
            ),
            textAlign: TextAlign.center,
          ),
          if (errorMessage != null && errorMessage.trim().isNotEmpty) ...[
            const SizedBox(height: MekaarSpacing.xs),
            Text(
              errorMessage,
              style: MekaarTypography.bodySM.copyWith(
                color: MekaarColors.textMutedOf(context),
              ),
              textAlign: TextAlign.center,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTopBar(BuildContext context) {
    final badgeLabel = switch (widget.kind) {
      VideoPlaybackKind.viewOnce => 'Sekali lihat',
      VideoPlaybackKind.vault => 'Vault Terenkripsi',
      VideoPlaybackKind.regular => widget.title?.trim().isNotEmpty == true
          ? widget.title!.trim()
          : 'Pemutar Video',
    };

    return MekaarGlassBlurContainer(
      borderRadius: BorderRadius.circular(MekaarRadius.xl),
      padding: const EdgeInsets.symmetric(
        horizontal: MekaarSpacing.sm,
        vertical: MekaarSpacing.xs,
      ),
      child: Row(
        children: [
          _buildTouchButton(
            key: const Key('video_player_back_btn'),
            semanticLabel: 'Tutup pemutar video',
            minSize: 48,
            onTap: () {
              HapticService.trigger(MekaarHapticIntent.selection);
              Navigator.of(context).maybePop();
            },
            child: const Icon(
              MekaarIcons.back,
              color: Colors.white,
              size: 22,
            ),
          ),
          const SizedBox(width: MekaarSpacing.xs),
          Expanded(
            child: Text(
              badgeLabel,
              style: MekaarTypography.bodyMD.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomControls(
    BuildContext context, {
    required MekaarVideoPlaybackState state,
    required Duration displayPosition,
    required double currentSeconds,
    required double maxSeconds,
  }) {
    final captionText = widget.caption?.trim() ?? '';

    return MekaarGlassBlurContainer(
      borderRadius: BorderRadius.circular(MekaarRadius.xl),
      padding: const EdgeInsets.fromLTRB(
        MekaarSpacing.md,
        MekaarSpacing.sm,
        MekaarSpacing.md,
        MekaarSpacing.sm,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (captionText.isNotEmpty) ...[
            Text(
              captionText,
              style: MekaarTypography.bodySM.copyWith(color: Colors.white),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: MekaarSpacing.xs),
          ],

          // Seek Bar (bebas seek termasuk untuk viewOnce)
          Semantics(
            label: 'Penggeser posisi video',
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 4,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
                activeTrackColor: MekaarColors.primary,
                inactiveTrackColor: Colors.white24,
                thumbColor: Colors.white,
              ),
              child: Slider(
                key: const Key('video_player_seek_slider'),
                value: currentSeconds,
                min: 0.0,
                max: maxSeconds,
                onChangeStart: (v) {
                  setState(() {
                    _isScrubbing = true;
                    _scrubSeconds = v;
                  });
                },
                onChanged: (v) {
                  setState(() => _scrubSeconds = v);
                },
                onChangeEnd: (v) async {
                  setState(() {
                    _isScrubbing = false;
                    _scrubSeconds = null;
                  });
                  await _adapter.seekTo(
                    Duration(milliseconds: (v * 1000).round()),
                  );
                },
              ),
            ),
          ),

          // Baris Kontrol Bawah: Durasi di kiri, tombol sekunder & kontrol utama Putar/Jeda (>=56dp) di sisi kanan (jempol kanan)
          Row(
            children: [
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '${formatVideoDuration(displayPosition)} / ${formatVideoDuration(state.duration)}',
                    key: const Key('video_player_duration_text'),
                    style: MekaarTypography.labelMD.copyWith(
                      color: Colors.white,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                    maxLines: 1,
                  ),
                ),
              ),
              const SizedBox(width: MekaarSpacing.xs),
              _buildTouchButton(
                key: const Key('video_player_speed_btn'),
                semanticLabel:
                    'Kecepatan putar ${_formatSpeedLabel(state.playbackSpeed)}',
                minSize: 48,
                onTap: _cycleSpeed,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    _formatSpeedLabel(state.playbackSpeed),
                    style: MekaarTypography.labelMD.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                    maxLines: 1,
                  ),
                ),
              ),
              const SizedBox(width: MekaarSpacing.xs),
              _buildTouchButton(
                key: const Key('video_player_fullscreen_btn'),
                semanticLabel:
                    _isFullscreen ? 'Keluar layar penuh' : 'Layar penuh',
                minSize: 48,
                onTap: _toggleFullscreen,
                child: Icon(
                  _isFullscreen
                      ? MekaarIcons.fullscreenExit
                      : MekaarIcons.fullscreenEnter,
                  color: Colors.white,
                  size: 22,
                ),
              ),
              const SizedBox(width: MekaarSpacing.xs),
              // Kontrol Utama Putar/Jeda: >= 56dp di sisi kanan (ergonomi jempol kanan)
              _buildTouchButton(
                key: const Key('video_player_play_pause_btn'),
                semanticLabel: state.isPlaying ? 'Jeda video' : 'Putar video',
                minSize: 56,
                backgroundColor: MekaarColors.primary,
                onTap: _togglePlayPause,
                child: Icon(
                  state.isPlaying
                      ? MekaarIcons.pauseBold
                      : MekaarIcons.playBold,
                  color: Colors.white,
                  size: 26,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTouchButton({
    Key? key,
    required String semanticLabel,
    required double minSize,
    required VoidCallback onTap,
    required Widget child,
    Color? backgroundColor,
  }) {
    return Semantics(
      button: true,
      excludeSemantics: true,
      label: semanticLabel,
      onTap: onTap,
      child: MekaarFocusable(
        borderRadius: BorderRadius.circular(minSize / 2),
        onActivate: onTap,
        child: Material(
          key: key,
          color: backgroundColor ?? Colors.white10,
          shape: const StadiumBorder(),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: minSize,
                minHeight: minSize,
              ),
              child: Center(child: child),
            ),
          ),
        ),
      ),
    );
  }
}
