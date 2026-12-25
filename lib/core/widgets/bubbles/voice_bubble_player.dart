import 'dart:async';
import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/models/message_model.dart';
import '../../../data/services/aegis_shredder_service.dart';
import '../../../features/chat/providers/chat_provider.dart';
import '../../constants/colors.dart';
import '../../constants/dimensions.dart';
import '../../constants/icons.dart';
import '../../services/haptic_service.dart';
import '../mekaar_snackbar.dart';
import 'bubble_media_helper.dart';
import 'view_once_store.dart';

/// Daftar kecepatan putar voice note yang didukung sesuai README (1x -> 1.5x -> 2x).
const List<double> kVoicePlaybackRates = <double>[1.0, 1.5, 2.0];

/// Mengembalikan kecepatan putar berikutnya pada siklus 1x -> 1.5x -> 2x -> 1x.
double nextVoicePlaybackRate(double current) {
  final idx = kVoicePlaybackRates.indexWhere(
    (r) => (r - current).abs() < 0.01,
  );
  if (idx == -1) return kVoicePlaybackRates.first;
  return kVoicePlaybackRates[(idx + 1) % kVoicePlaybackRates.length];
}

/// Memformat label angka kecepatan putar ('1x', '1.5x', '2x').
String formatVoicePlaybackRate(double rate) {
  if ((rate - 1.5).abs() < 0.01) return '1.5x';
  if ((rate - 2.0).abs() < 0.01) return '2x';
  return '1x';
}

/// Menghitung target durasi [seek] berdasarkan posisi ketuk horizontal pada waveform.
Duration resolveVoiceSeekTarget({
  required double localDx,
  required double waveformWidth,
  required Duration totalDuration,
}) {
  if (waveformWidth <= 0 || totalDuration <= Duration.zero) {
    return Duration.zero;
  }
  final fraction = (localDx / waveformWidth).clamp(0.0, 1.0);
  return Duration(
    milliseconds: (totalDuration.inMilliseconds * fraction).round(),
  );
}

/// Voice Note Player (pemutar audio dengan status sekali lihat, waveform, kecepatan, dan seek)
class VoiceBubblePlayer extends ConsumerStatefulWidget {
  final Message message;
  final bool isMe;
  final Color textColor;
  final AudioPlayer? player;
  final Future<File?> Function(Message message)? mediaLoaderOverride;

  const VoiceBubblePlayer({
    super.key,
    required this.message,
    required this.isMe,
    required this.textColor,
    this.player,
    this.mediaLoaderOverride,
  });

  @override
  ConsumerState<VoiceBubblePlayer> createState() => _VoiceBubblePlayerState();
}

class _VoiceBubblePlayerState extends ConsumerState<VoiceBubblePlayer> {
  static const double _waveformWidth = 100.0;

  late final AudioPlayer _player;
  late final bool _ownsPlayer;
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  bool _isPlaying = false;
  bool _isLoading = false;
  double _playbackRate = 1.0;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  File? _downloadedFile;

  @override
  void initState() {
    super.initState();
    _ownsPlayer = widget.player == null;
    _player = widget.player ?? AudioPlayer();
    _subscriptions.add(
      _player.onPlayerStateChanged.listen((state) {
        if (!mounted) return;
        setState(() => _isPlaying = state == PlayerState.playing);
      }),
    );
    _subscriptions.add(
      _player.onDurationChanged.listen((d) {
        if (mounted) setState(() => _duration = d);
      }),
    );
    _subscriptions.add(
      _player.onPositionChanged.listen((p) {
        if (mounted) setState(() => _position = p);
      }),
    );
    _subscriptions.add(
      _player.onPlayerComplete.listen((_) {
        if (!mounted) return;
        setState(() => _position = Duration.zero);
        if (widget.message.isViewOnce) {
          ViewOnceStore.markViewed(widget.message.id);
          try {
            ref.read(chatActionsProvider).markViewOnceOpened(widget.message.id);
          } catch (_) {}
          final temp = _downloadedFile;
          if (temp != null && temp.existsSync()) {
            unawaited(AegisShredderService.instance.shredFile(temp.path));
          }
          setState(() {});
        }
      }),
    );
  }

  @override
  void dispose() {
    for (final sub in _subscriptions) {
      unawaited(sub.cancel());
    }
    _subscriptions.clear();
    if (_ownsPlayer) {
      _player.dispose();
    }
    if (widget.message.isViewOnce) {
      final temp = _downloadedFile;
      if (temp != null && temp.existsSync()) {
        unawaited(AegisShredderService.instance.shredFile(temp.path));
      }
    }
    super.dispose();
  }

  Future<void> _cyclePlaybackRate() async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final nextRate = nextVoicePlaybackRate(_playbackRate);
    setState(() => _playbackRate = nextRate);
    try {
      await _player.setPlaybackRate(nextRate);
    } catch (_) {}
  }

  Future<void> _seekByStep(int direction) async {
    if (_duration <= Duration.zero) return;
    final stepMs = (_duration.inMilliseconds ~/ 10).clamp(2000, 15000);
    final nextMs = (_position.inMilliseconds + direction * stepMs)
        .clamp(0, _duration.inMilliseconds);
    final target = Duration(milliseconds: nextMs);
    if (mounted) {
      setState(() => _position = target);
    }
    try {
      await _player.seek(target);
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Pesan suara tidak dapat diputar');
      }
    }
  }

  Future<void> _handleWaveformTap(TapUpDetails details) async {
    if (_duration <= Duration.zero) {
      await _togglePlay();
      return;
    }
    final target = resolveVoiceSeekTarget(
      localDx: details.localPosition.dx,
      waveformWidth: _waveformWidth,
      totalDuration: _duration,
    );
    if (mounted) {
      setState(() => _position = target);
    }
    try {
      await _player.seek(target);
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Pesan suara tidak dapat diputar');
      }
    }
  }

  Future<void> _togglePlay() async {
    final url = widget.message.mediaUrl;
    if (url == null || url.isEmpty) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Pesan suara tidak dapat diputar');
      }
      return;
    }
    try {
      if (_isPlaying) {
        await _player.pause();
      } else {
        setState(() => _isLoading = true);
        final payload = parseMediaPayload(widget.message);
        final file = widget.mediaLoaderOverride != null
            ? await widget.mediaLoaderOverride!(widget.message)
            : await getOrDecryptMedia(
                messageId: widget.message.id,
                url: url,
                isEncrypted: widget.message.isEncrypted,
                fileKeyB64: payload.fileKeyB64,
                roomId: widget.message.roomId,
                isViewOnce: widget.message.isViewOnce,
              );
        if (file == null) {
          if (mounted) {
            MekaarSnackbar.error(context, 'Pesan suara tidak dapat diputar');
          }
          return;
        }
        _downloadedFile = file;
        await _player.play(DeviceFileSource(file.path));
        if ((_playbackRate - 1.0).abs() >= 0.01) {
          await _player.setPlaybackRate(_playbackRate);
        }
      }
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Pesan suara tidak dapat diputar');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  double get _progress {
    if (_duration.inMilliseconds == 0) return 0;
    return (_position.inMilliseconds / _duration.inMilliseconds).clamp(
      0.0,
      1.0,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.message.isViewOnce) {
      return FutureBuilder<bool>(
        future: ViewOnceStore.isViewed(widget.message.id),
        initialData: widget.message.isOpened,
        builder: (ctx, snap) {
          final alreadyViewed = widget.message.isOpened || (snap.data ?? false);
          if (alreadyViewed) {
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.75),
                borderRadius: BorderRadius.circular(MekaarRadius.sub),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    MekaarIcons.visibilityOff,
                    color: Color(0xFFE2EEFF),
                    size: 20,
                  ),
                  SizedBox(width: 8),
                  Text(
                    'Pesan suara telah diputar',
                    style: TextStyle(
                      color: Color(0xFFE2EEFF),
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            );
          }
          return _buildPlayerRow(context);
        },
      );
    }
    return _buildPlayerRow(context);
  }

  Widget _buildPlayerRow(BuildContext context) {
    final accentColor = MekaarColors.navActiveInkOf(context);
    final mainColor = widget.isMe ? widget.textColor : accentColor;
    final activeWave = widget.isMe ? widget.textColor : accentColor;
    final inactiveWave = widget.isMe
        ? widget.textColor.withValues(alpha: 0.50)
        : MekaarColors.textMutedOf(context).withValues(alpha: 0.50);
    final speedChipBg = widget.isMe
        ? (MekaarColors.contrastRatio(Colors.white, widget.textColor) >= 4.5
              ? Colors.white.withValues(alpha: 0.92)
              : Colors.black.withValues(alpha: 0.35))
        : MekaarColors.surface2Of(context);
    final speedChipInk = widget.isMe
        ? (MekaarColors.contrastRatio(Colors.white, widget.textColor) >= 4.5
              ? AppColors.darkBlue
              : Colors.white)
        : MekaarColors.navActiveInkOf(context);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          button: true,
          excludeSemantics: true,
          label: _isPlaying ? 'Jeda pesan suara' : 'Putar pesan suara',
          value: _label(),
          onTap: _togglePlay,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: _togglePlay,
              borderRadius: BorderRadius.circular(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minWidth: 48,
                  minHeight: 48,
                ),
                child: Center(
                  child: _isLoading
                      ? SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: mainColor,
                          ),
                        )
                      : Icon(
                          _isPlaying
                              ? MekaarIcons.pauseCircleFilled
                              : MekaarIcons.playCircleFilled,
                          size: 34,
                          color: mainColor,
                        ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 4),
        Builder(
          builder: (context) {
            final canSeek = _duration > Duration.zero;
            final currentPct = (_progress * 100).round().clamp(0, 100);
            final stepPct = canSeek
                ? (((_duration.inMilliseconds ~/ 10).clamp(2000, 15000) /
                            _duration.inMilliseconds) *
                        100)
                    .round()
                    .clamp(1, 100)
                : 10;
            final nextPct = (currentPct + stepPct).clamp(0, 100);
            final prevPct = (currentPct - stepPct).clamp(0, 100);
            return Semantics(
              slider: true,
              label: 'Posisi pemutaran pesan suara',
              value: '$currentPct%',
              increasedValue: canSeek ? '$nextPct%' : null,
              decreasedValue: canSeek ? '$prevPct%' : null,
              onIncrease: canSeek ? () => _seekByStep(1) : null,
              onDecrease: canSeek ? () => _seekByStep(-1) : null,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: _handleWaveformTap,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  child: SizedBox(
                    width: _waveformWidth,
                    height: 20,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: List.generate(15, (index) {
                        final played = (index / 15) <= _progress;
                        return Container(
                          width: 3,
                          height: (4 + (index % 4) * 3.0).toDouble(),
                          margin: const EdgeInsets.symmetric(horizontal: 1),
                          decoration: BoxDecoration(
                            color: played ? activeWave : inactiveWave,
                            borderRadius: BorderRadius.circular(MekaarRadius.xxs),
                          ),
                        );
                      }),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(width: 8),
        Text(
          _label(),
          style: TextStyle(
            color: widget.isMe
                ? widget.textColor
                : MekaarColors.textSecondaryOf(context),
            fontSize: 12,
            fontWeight: FontWeight.w500,
          ),
        ),
        const SizedBox(width: 6),
        Semantics(
          button: true,
          excludeSemantics: true,
          label: 'Kecepatan putar ${formatVoicePlaybackRate(_playbackRate)}',
          onTap: _cyclePlaybackRate,
          child: InkWell(
            onTap: _cyclePlaybackRate,
            borderRadius: BorderRadius.circular(MekaarRadius.pill),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 7,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: speedChipBg,
                    borderRadius: BorderRadius.circular(MekaarRadius.pill),
                  ),
                  child: Text(
                    formatVoicePlaybackRate(_playbackRate),
                    style: TextStyle(
                      color: speedChipInk,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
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

  String _label() {
    if (_isPlaying || _position > Duration.zero) {
      final m = _position.inMinutes;
      final s = _position.inSeconds % 60;
      return '$m:${s.toString().padLeft(2, '0')}';
    }
    if (_duration > Duration.zero) {
      final m = _duration.inMinutes;
      final s = _duration.inSeconds % 60;
      return '$m:${s.toString().padLeft(2, '0')}';
    }
    return '0:00';
  }
}
