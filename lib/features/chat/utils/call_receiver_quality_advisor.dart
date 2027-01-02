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
  static const Duration postFreezeEscalationGrace = Duration(seconds: 3);
  static const Duration startupGracePeriod = Duration(seconds: 4);
  static const Duration severeMinDuration = Duration(milliseconds: 1800);
  static const Duration moderateMinDuration = Duration(milliseconds: 1800);
  static const double moderateJitterMsThreshold = 65.0;
  static const double severeJitterMsThreshold = 100.0;

  final DateTime Function() _clock;

  VideoInboundStatsSample? _previous;
  DateTime? _baselineStartedAt;
  int _consecutiveSevere = 0;
  int _consecutiveModerate = 0;
  int _consecutiveCleanFreeze = 0;
  int _severeDurationMs = 0;
  int _moderateDurationMs = 0;
  DateTime? _lastSentAt;
  DateTime? _lastFreezeRequestSentAt;
  int? _lastSentMaxBitrateKbps;

  CallReceiverQualityAdvisor({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  void reset() {
    _previous = null;
    _baselineStartedAt = null;
    _consecutiveSevere = 0;
    _consecutiveModerate = 0;
    _consecutiveCleanFreeze = 0;
    _severeDurationMs = 0;
    _moderateDurationMs = 0;
    _lastSentAt = null;
    _lastFreezeRequestSentAt = null;
    _lastSentMaxBitrateKbps = null;
  }

  /// Menghapus sampel pembanding saat video lawan dijeda atau ICE restart
  /// agar delta lama tidak memicu permintaan palsu.
  void resetBaseline() {
    _previous = null;
    _baselineStartedAt = null;
    _consecutiveSevere = 0;
    _consecutiveModerate = 0;
    _consecutiveCleanFreeze = 0;
    _severeDurationMs = 0;
    _moderateDurationMs = 0;
    _lastFreezeRequestSentAt = null;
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
    _baselineStartedAt ??= now;

    CallVideoQualityRequest? dynamicRequest;
    bool allowImmediateFreezeEscalation = true;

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
        _consecutiveCleanFreeze = 0;
        _severeDurationMs = 0;
        _moderateDurationMs = 0;
        _baselineStartedAt = now;
      } else {
        final elapsedMs = sample.timestampMs - prev.timestampMs;
        if (elapsedMs > 0) {
          final inStartupGrace =
              now.difference(_baselineStartedAt!) < startupGracePeriod;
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
          final hasNetworkFreezeSymptom =
              lossRatio > 0.05 || jitterMs > moderateJitterMsThreshold;
          final bool isStalled;
          if (sample.framesDecoded != null && prev.framesDecoded != null) {
            final deltaFrames = (sample.framesDecoded! - prev.framesDecoded!)
                .clamp(0, 1 << 30);
            isStalled = bitrateKbps < 35.0 && deltaFrames == 0;
          } else {
            isStalled = bitrateKbps < 15.0 && deltaReceived == 0;
          }
          final hasAnyCongestionSymptom = lossRatio > 0.02 || jitterMs > 30.0;
          final effectiveStalled =
              isStalled && (!inStartupGrace || hasAnyCongestionSymptom);
          final isSevere =
              lossRatio > 0.08 ||
              jitterMs > severeJitterMsThreshold ||
              effectiveStalled ||
              (hasAnyCongestionSymptom && bitrateKbps < 120.0);
          final isModerate =
              lossRatio > 0.05 ||
              jitterMs > moderateJitterMsThreshold ||
              (hasAnyCongestionSymptom && bitrateKbps < 220.0);

          if (hasNewFreeze) {
            _consecutiveSevere = 0;
            _consecutiveModerate = 0;
            _severeDurationMs = 0;
            _moderateDurationMs = 0;
            if (hasNetworkFreezeSymptom) {
              _consecutiveCleanFreeze = 0;
              final isHeavyNetworkFreeze =
                  lossRatio > 0.08 ||
                  jitterMs > severeJitterMsThreshold ||
                  deltaFreezeDurationSec >= 1.0;
              final inPostFreezeGrace =
                  _lastFreezeRequestSentAt != null &&
                  now.difference(_lastFreezeRequestSentAt!) <
                      postFreezeEscalationGrace;
              final isExtremeForImmediate80 =
                  effectiveStalled || lossRatio > 0.15;
              if (inPostFreezeGrace && !isExtremeForImmediate80) {
                allowImmediateFreezeEscalation = false;
              }
              if (bitrateKbps < 180.0) {
                if (inPostFreezeGrace && !isExtremeForImmediate80) {
                  dynamicRequest = const CallVideoQualityRequest(
                    maxBitrateKbps: 140,
                    maxFramerate: 15,
                    ttlMs: CallVideoQualityRequest.defaultTtlMs,
                    reason: 'receiver_freeze',
                  );
                } else {
                  dynamicRequest = const CallVideoQualityRequest(
                    maxBitrateKbps: 80,
                    maxFramerate: 12,
                    ttlMs: CallVideoQualityRequest.defaultTtlMs,
                    reason: 'receiver_freeze',
                  );
                }
              } else if (bitrateKbps >= 450.0 && !isHeavyNetworkFreeze) {
                dynamicRequest = const CallVideoQualityRequest(
                  maxBitrateKbps: 400,
                  maxFramerate: 20,
                  ttlMs: CallVideoQualityRequest.defaultTtlMs,
                  reason: 'receiver_freeze',
                );
              } else if (!isHeavyNetworkFreeze) {
                dynamicRequest = const CallVideoQualityRequest(
                  maxBitrateKbps: dataSaverMaxBitrateKbps,
                  maxFramerate: dataSaverMaxFramerate,
                  ttlMs: CallVideoQualityRequest.defaultTtlMs,
                  reason: 'receiver_freeze',
                );
              } else {
                dynamicRequest = const CallVideoQualityRequest(
                  maxBitrateKbps: 140,
                  maxFramerate: 15,
                  ttlMs: CallVideoQualityRequest.defaultTtlMs,
                  reason: 'receiver_freeze',
                );
              }
            } else if (!inStartupGrace) {
              _consecutiveCleanFreeze++;
              if (_consecutiveCleanFreeze >= 2 ||
                  deltaFreezeDurationSec >= 1.2) {
                dynamicRequest = const CallVideoQualityRequest(
                  maxBitrateKbps: dataSaverMaxBitrateKbps,
                  maxFramerate: dataSaverMaxFramerate,
                  ttlMs: CallVideoQualityRequest.defaultTtlMs,
                  reason: 'receiver_freeze',
                );
                _consecutiveCleanFreeze = 0;
              }
            }
          } else if (isSevere) {
            _consecutiveCleanFreeze = 0;
            _consecutiveSevere++;
            _severeDurationMs += elapsedMs;
            _consecutiveModerate = 0;
            _moderateDurationMs = 0;
            if (_consecutiveSevere >= 2 &&
                _severeDurationMs >= severeMinDuration.inMilliseconds) {
              final reason = lossRatio > 0.08
                  ? 'receiver_loss'
                  : (jitterMs > severeJitterMsThreshold
                        ? 'receiver_jitter'
                        : 'receiver_low_bitrate');
              dynamicRequest = CallVideoQualityRequest(
                maxBitrateKbps: 140,
                maxFramerate: 15,
                ttlMs: CallVideoQualityRequest.defaultTtlMs,
                reason: reason,
              );
              _consecutiveSevere = 0;
              _severeDurationMs = 0;
            }
          } else if (isModerate) {
            _consecutiveCleanFreeze = 0;
            _consecutiveSevere = 0;
            _severeDurationMs = 0;
            _consecutiveModerate++;
            _moderateDurationMs += elapsedMs;
            if (_consecutiveModerate >= 2 &&
                _moderateDurationMs >= moderateMinDuration.inMilliseconds) {
              final reason = lossRatio > 0.05
                  ? 'receiver_loss'
                  : (jitterMs > moderateJitterMsThreshold
                        ? 'receiver_jitter'
                        : 'receiver_low_bitrate');
              dynamicRequest = CallVideoQualityRequest(
                maxBitrateKbps: dataSaverMaxBitrateKbps,
                maxFramerate: dataSaverMaxFramerate,
                ttlMs: CallVideoQualityRequest.defaultTtlMs,
                reason: reason,
              );
              _consecutiveModerate = 0;
              _moderateDurationMs = 0;
            }
          } else {
            _consecutiveCleanFreeze = 0;
            _consecutiveSevere = 0;
            _consecutiveModerate = 0;
            _severeDurationMs = 0;
            _moderateDurationMs = 0;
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
        lastCap != null &&
        candidate.maxBitrateKbps < lastCap &&
        allowImmediateFreezeEscalation;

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
    if (candidate.reason == 'receiver_freeze') {
      _lastFreezeRequestSentAt = now;
    }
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
