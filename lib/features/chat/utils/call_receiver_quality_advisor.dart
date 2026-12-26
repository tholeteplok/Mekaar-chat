import 'call_connection_quality_evaluator.dart';
import 'call_sender_quality_controller.dart';

/// Advisor murni sisi penerima untuk menghasilkan sinyal efemeral
/// `video_quality_request` saat terdeteksi freeze, packet loss, jitter tinggi,
/// bitrate masuk rendah, atau saat mode hemat data aktif di penerima.
class CallReceiverQualityAdvisor {
  static const int dataSaverMaxBitrateKbps = 250;
  static const int dataSaverMaxFramerate = 18;
  static const Duration minSendInterval = Duration(seconds: 2);
  static const Duration dataSaverRefreshInterval = Duration(seconds: 5);

  final DateTime Function() _clock;

  VideoInboundStatsSample? _previous;
  int _consecutiveSevere = 0;
  int _consecutiveModerate = 0;
  DateTime? _lastSentAt;
  int? _lastSentMaxBitrateKbps;

  CallReceiverQualityAdvisor({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  void reset() {
    _previous = null;
    _consecutiveSevere = 0;
    _consecutiveModerate = 0;
    _lastSentAt = null;
    _lastSentMaxBitrateKbps = null;
  }

  /// Menghapus sampel pembanding saat video lawan dijeda atau ICE restart
  /// agar delta lama tidak memicu permintaan palsu.
  void resetBaseline() {
    _previous = null;
    _consecutiveSevere = 0;
    _consecutiveModerate = 0;
  }

  /// Membangun permintaan segera saat mode hemat data aktif di panggilan ini
  /// (atau saat panggilan baru tersambung dengan mode hemat data aktif).
  CallVideoQualityRequest buildImmediateDataSaverRequest() {
    _lastSentAt = _clock();
    _lastSentMaxBitrateKbps = dataSaverMaxBitrateKbps;
    return const CallVideoQualityRequest(
      maxBitrateKbps: dataSaverMaxBitrateKbps,
      maxFramerate: dataSaverMaxFramerate,
      ttlMs: CallVideoQualityRequest.defaultTtlMs,
      reason: 'receiver_data_saver',
    );
  }

  /// Mengevaluasi sampel `inbound-rtp` video dan mengembalikan permintaan kualitas
  /// baru bila memenuhi ambang dan lolos throttle pengiriman.
  CallVideoQualityRequest? evaluate(
    VideoInboundStatsSample sample, {
    required bool dataSaverEnabled,
  }) {
    final now = _clock();
    final prev = _previous;
    _previous = sample;

    CallVideoQualityRequest? dynamicRequest;

    if (prev != null) {
      final ssrcChanged =
          sample.ssrc != null && prev.ssrc != null && sample.ssrc != prev.ssrc;
      final freezeReset =
          sample.freezeCount != null &&
          prev.freezeCount != null &&
          sample.freezeCount! < prev.freezeCount!;
      final framesReset =
          sample.framesDecoded != null &&
          prev.framesDecoded != null &&
          sample.framesDecoded! < prev.framesDecoded!;
      final countersReset =
          sample.bytesReceived < prev.bytesReceived ||
          sample.packetsReceived < prev.packetsReceived ||
          freezeReset ||
          framesReset;

      if (ssrcChanged || countersReset) {
        _consecutiveSevere = 0;
        _consecutiveModerate = 0;
      } else {
        final elapsedMs = sample.timestampMs - prev.timestampMs;
        if (elapsedMs > 0) {
          final deltaLost = (sample.packetsLost - prev.packetsLost).clamp(
            0,
            1 << 30,
          );
          final deltaReceived =
              (sample.packetsReceived - prev.packetsReceived).clamp(0, 1 << 30);
          final totalPackets = deltaLost + deltaReceived;
          final lossRatio = totalPackets > 0 ? deltaLost / totalPackets : 0.0;
          final deltaBytes = (sample.bytesReceived - prev.bytesReceived).clamp(
            0,
            1 << 40,
          );
          final bitrateKbps = (deltaBytes * 8.0) / elapsedMs;
          final jitterMs = sample.jitterMs;

          final deltaFreezeCount =
              (sample.freezeCount != null && prev.freezeCount != null)
              ? (sample.freezeCount! - prev.freezeCount!).clamp(0, 1 << 20)
              : 0;
          final deltaFreezeDurationSec =
              (sample.totalFreezesDurationSec != null &&
                  prev.totalFreezesDurationSec != null)
              ? (sample.totalFreezesDurationSec! -
                        prev.totalFreezesDurationSec!)
                    .clamp(0.0, 3600.0)
              : 0.0;

          final hasNewFreeze =
              deltaFreezeCount > 0 || deltaFreezeDurationSec >= 0.3;
          final bool isStalled;
          if (sample.framesDecoded != null && prev.framesDecoded != null) {
            final deltaFrames = (sample.framesDecoded! - prev.framesDecoded!)
                .clamp(0, 1 << 30);
            isStalled = bitrateKbps < 35.0 && deltaFrames == 0;
          } else {
            isStalled = bitrateKbps < 15.0 && deltaReceived == 0;
          }
          final hasAnyCongestionSymptom = lossRatio > 0.02 || jitterMs > 30.0;
          final isSevere =
              lossRatio > 0.08 ||
              jitterMs > 80.0 ||
              isStalled ||
              (hasAnyCongestionSymptom && bitrateKbps < 120.0);
          final isModerate =
              lossRatio > 0.05 ||
              jitterMs > 50.0 ||
              (hasAnyCongestionSymptom && bitrateKbps < 220.0);

          if (hasNewFreeze) {
            _consecutiveSevere = 0;
            _consecutiveModerate = 0;
            dynamicRequest = bitrateKbps < 180.0
                ? const CallVideoQualityRequest(
                    maxBitrateKbps: 80,
                    maxFramerate: 12,
                    ttlMs: CallVideoQualityRequest.defaultTtlMs,
                    reason: 'receiver_freeze',
                  )
                : const CallVideoQualityRequest(
                    maxBitrateKbps: 140,
                    maxFramerate: 15,
                    ttlMs: CallVideoQualityRequest.defaultTtlMs,
                    reason: 'receiver_freeze',
                  );
          } else if (isSevere) {
            _consecutiveSevere++;
            _consecutiveModerate = 0;
            if (_consecutiveSevere >= 2) {
              final reason = lossRatio > 0.08
                  ? 'receiver_loss'
                  : (jitterMs > 80.0
                        ? 'receiver_jitter'
                        : 'receiver_low_bitrate');
              dynamicRequest = CallVideoQualityRequest(
                maxBitrateKbps: 140,
                maxFramerate: 15,
                ttlMs: CallVideoQualityRequest.defaultTtlMs,
                reason: reason,
              );
              _consecutiveSevere = 0;
            }
          } else if (isModerate) {
            _consecutiveSevere = 0;
            _consecutiveModerate++;
            if (_consecutiveModerate >= 2) {
              final reason = lossRatio > 0.05
                  ? 'receiver_loss'
                  : (jitterMs > 50.0
                        ? 'receiver_jitter'
                        : 'receiver_low_bitrate');
              dynamicRequest = CallVideoQualityRequest(
                maxBitrateKbps: dataSaverMaxBitrateKbps,
                maxFramerate: dataSaverMaxFramerate,
                ttlMs: CallVideoQualityRequest.defaultTtlMs,
                reason: reason,
              );
              _consecutiveModerate = 0;
            }
          } else {
            _consecutiveSevere = 0;
            _consecutiveModerate = 0;
          }
        }
      }
    }

    CallVideoQualityRequest? candidate = dynamicRequest;
    bool isDataSaverRefreshOnly = false;
    if (dataSaverEnabled) {
      if (candidate == null ||
          (candidate.reason == 'receiver_low_bitrate' &&
              candidate.maxBitrateKbps >= dataSaverMaxBitrateKbps)) {
        candidate = const CallVideoQualityRequest(
          maxBitrateKbps: dataSaverMaxBitrateKbps,
          maxFramerate: dataSaverMaxFramerate,
          ttlMs: CallVideoQualityRequest.defaultTtlMs,
          reason: 'receiver_data_saver',
        );
        isDataSaverRefreshOnly = true;
      }
    }

    if (candidate == null) return null;

    final lastSentAt = _lastSentAt;
    final lastCap = _lastSentMaxBitrateKbps;
    final isStricterEscalation =
        lastCap != null && candidate.maxBitrateKbps < lastCap;

    if (!isStricterEscalation && lastSentAt != null) {
      final elapsedSinceLastSend = now.difference(lastSentAt);
      final requiredInterval = isDataSaverRefreshOnly
          ? dataSaverRefreshInterval
          : minSendInterval;
      if (elapsedSinceLastSend < requiredInterval) {
        return null;
      }
    }

    _lastSentAt = now;
    _lastSentMaxBitrateKbps = candidate.maxBitrateKbps;
    return candidate;
  }
}

/// Pelacak murni saran otomatis mode hemat data saat panggilan video memakai
/// jaringan seluler dengan sinyal lemah bertahan (>= 6 detik), maksimal sekali
/// per sesi panggilan.
class CallDataSaverSuggestionTracker {
  static const Duration minWeakDuration = Duration(seconds: 6);

  final DateTime Function() _clock;
  DateTime? _weakStartedAt;
  bool _hasShown = false;
  bool _isDismissed = false;
  bool _isVisible = false;

  CallDataSaverSuggestionTracker({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  bool get isVisible => _isVisible;
  bool get hasShownOrDismissed => _hasShown || _isDismissed;

  void dismiss() {
    _isDismissed = true;
    _isVisible = false;
    _weakStartedAt = null;
  }

  void reset() {
    _weakStartedAt = null;
    _hasShown = false;
    _isDismissed = false;
    _isVisible = false;
  }

  bool evaluate({
    required bool isVideoCall,
    required bool isConnected,
    required bool isCellular,
    required bool isDataSaverActive,
    required bool isSignalWeak,
  }) {
    if (isDataSaverActive && _isVisible) {
      // Pengguna sudah menerima saran: jangan munculkan lagi di sesi ini.
      _isDismissed = true;
    }
    if (_isDismissed || isDataSaverActive || !isVideoCall) {
      _isVisible = false;
      _weakStartedAt = null;
      return false;
    }
    if (_hasShown) {
      // Banner tetap tampil sampai diaktifkan atau ditutup.
      return _isVisible;
    }
    if (!isConnected || !isCellular || !isSignalWeak) {
      _weakStartedAt = null;
      return _isVisible;
    }

    final now = _clock();
    _weakStartedAt ??= now;
    if (now.difference(_weakStartedAt!) >= minWeakDuration) {
      _hasShown = true;
      _isVisible = true;
    }
    return _isVisible;
  }
}
