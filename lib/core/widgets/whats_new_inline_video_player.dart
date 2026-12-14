import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../constants/colors.dart';
import '../constants/dimensions.dart';
import '../constants/icons.dart';
import '../constants/typography.dart';
import 'video/mekaar_video_player_controller.dart';

/// Pemutar video mini inline bergaya WhatsApp untuk kartu Feed "Apa yang Baru".
///
/// - Otomatis memutar video dalam keadaan bisu (`volume: 0`) dan berulang
///   (`looping: true`) di dalam bingkai kartu 4:3, kecuali jika pengguna
///   mengaktifkan kurangi animasi (`MediaQuery.disableAnimationsOf`).
/// - Menyediakan lencana durasi di sudut kiri bawah, tombol jeda/putar mini di
///   sudut kanan bawah, serta mengetuk area video membuka pemutar layar penuh.
class WhatsNewInlineVideoPlayer extends StatefulWidget {
  final File file;
  final FutureOr<void> Function() onOpenFullscreen;
  final Key? tapKey;
  final bool autoPlay;
  final String? semanticLabel;

  const WhatsNewInlineVideoPlayer({
    super.key,
    required this.file,
    required this.onOpenFullscreen,
    this.tapKey,
    this.autoPlay = true,
    this.semanticLabel,
  });

  @override
  State<WhatsNewInlineVideoPlayer> createState() =>
      _WhatsNewInlineVideoPlayerState();
}

class _WhatsNewInlineVideoPlayerState extends State<WhatsNewInlineVideoPlayer> {
  VideoPlayerController? _controller;
  bool _isInitialized = false;
  bool _isPlaying = false;
  bool _hasStartedInit = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_hasStartedInit) {
      _hasStartedInit = true;
      _initController();
    }
  }

  @override
  void didUpdateWidget(covariant WhatsNewInlineVideoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.file.path != widget.file.path) {
      _disposeController();
      _initController();
    }
  }

  @override
  void dispose() {
    _disposeController();
    super.dispose();
  }

  void _disposeController() {
    final c = _controller;
    _controller = null;
    _isInitialized = false;
    _isPlaying = false;
    c?.dispose();
  }

  Future<void> _initController() async {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    try {
      if (!await widget.file.exists()) return;
      final controller = VideoPlayerController.file(widget.file);
      await controller.initialize();
      if (!mounted) {
        await controller.dispose();
        return;
      }
      await controller.setVolume(0.0);
      await controller.setLooping(true);
      var playing = false;
      if (widget.autoPlay && !reduceMotion) {
        await controller.play();
        playing = true;
      }
      if (!mounted) {
        await controller.dispose();
        return;
      }
      setState(() {
        _controller = controller;
        _isInitialized = true;
        _isPlaying = playing;
      });
    } catch (_) {
      // Lingkungan headless/widget test atau codec tidak tersedia -> tampilkan fallback rapi
      if (mounted) {
        setState(() {
          _isInitialized = false;
          _isPlaying = false;
        });
      }
    }
  }

  Future<void> _toggleInlinePlayPause() async {
    final c = _controller;
    if (c == null || !_isInitialized) return;
    if (_isPlaying) {
      await c.pause();
      if (mounted) setState(() => _isPlaying = false);
    } else {
      await c.play();
      if (mounted) setState(() => _isPlaying = true);
    }
  }

  Future<void> _handleOpenFullscreen() async {
    final c = _controller;
    final wasPlaying = _isPlaying;
    if (c != null && _isInitialized && wasPlaying) {
      await c.pause();
      if (mounted) setState(() => _isPlaying = false);
    }
    await widget.onOpenFullscreen();
    if (mounted &&
        c != null &&
        _isInitialized &&
        wasPlaying &&
        !MediaQuery.disableAnimationsOf(context)) {
      await c.play();
      if (mounted) setState(() => _isPlaying = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final primary = MekaarColors.primaryOf(context);
    final isEn = Localizations.localeOf(context).languageCode == 'en';
    final controller = _controller;
    final duration = (_isInitialized && controller != null)
        ? controller.value.duration
        : Duration.zero;
    final badgeText = duration > Duration.zero
        ? formatVideoDuration(duration)
        : 'Video';
    final videoSize = (_isInitialized && controller != null)
        ? controller.value.size
        : Size.zero;

    return Semantics(
      button: true,
      label: widget.semanticLabel ??
          (isEn ? 'Play video in fullscreen' : 'Putar video layar penuh'),
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (_isInitialized &&
              controller != null &&
              videoSize.width > 0 &&
              videoSize.height > 0)
            FittedBox(
              fit: BoxFit.cover,
              clipBehavior: Clip.hardEdge,
              child: SizedBox(
                width: videoSize.width,
                height: videoSize.height,
                child: VideoPlayer(controller),
              ),
            )
          else
            ColoredBox(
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

          // Area ketuk utama -> buka pemutar video internal layar penuh
          Positioned.fill(
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: widget.tapKey,
                onTap: _handleOpenFullscreen,
              ),
            ),
          ),

          // Lencana durasi di kiri bawah
          Positioned(
            left: 10,
            bottom: 10,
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
                      Text(
                        badgeText,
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

          // Tombol jeda/putar mini di kanan bawah saat video aktif terinisialisasi
          if (_isInitialized)
            Positioned(
              right: 4,
              bottom: 4,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                child: IconButton(
                  tooltip: _isPlaying
                      ? (isEn ? 'Pause preview' : 'Jeda pratinjau')
                      : (isEn ? 'Play preview' : 'Putar pratinjau'),
                  onPressed: _toggleInlinePlayPause,
                  icon: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.65),
                      shape: BoxShape.circle,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(6),
                      child: Icon(
                        _isPlaying ? Icons.pause_rounded : MekaarIcons.playBold,
                        size: 18,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
