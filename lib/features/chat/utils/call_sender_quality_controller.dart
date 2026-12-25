import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Sampel statistik arah kirim (outbound) untuk penyesuaian kualitas video pengirim.
/// Tidak pernah membaca `inbound-rtp` (arah terima).
class SenderOutboundStatsSample {
  final double? fractionLost;
  final double? rttMs;
  final double jitterMs;
  final double? availableOutgoingBitrateKbps;

  /// `true` hanya bila `remote-inbound-rtp` video benar-benar tersedia.
  /// Mencegah absennya umpan balik RTCP video dihitung sebagai sampel baik.
  final bool hasVideoRemoteFeedback;

  /// Sinyal hidup yang tetap ada saat video dijeda di tingkat 4.
  final double? audioFractionLost;
  final double? audioRttMs;
  final double? candidatePairRttMs;

  const SenderOutboundStatsSample({
    required this.fractionLost,
    required this.rttMs,
    this.jitterMs = 0.0,
    this.availableOutgoingBitrateKbps,
    bool? hasVideoRemoteFeedback,
    this.audioFractionLost,
    this.audioRttMs,
    this.candidatePairRttMs,
  }) : hasVideoRemoteFeedback =
           hasVideoRemoteFeedback ?? (fractionLost != null && rttMs != null);
}

/// Konfigurasi encoding video untuk setiap tingkat tangga kualitas adaptif (0..4).
class CallVideoQualitySpec {
  final int level;

  /// Plafon bitrate eksplisit (bps), tidak pernah `null`, agar native
  /// `flutter_webrtc` 1.8.0 (Android & iOS) selalu memperbarui `maxBitrateBps`.
  final int maxBitrate;
  final double scaleResolutionDownBy;
  final int maxFramerate;
  final bool videoActive;

  const CallVideoQualitySpec({
    required this.level,
    required this.maxBitrate,
    required this.scaleResolutionDownBy,
    required this.maxFramerate,
    required this.videoActive,
  });
}

/// Pengendali kualitas video pengirim bertangga (0..4) dengan histeresis
/// untuk memprioritaskan kejernihan suara di atas video saat sinyal melemah.
///
/// Skala resolusi disesuaikan terhadap capture 1280×720 (16:9) agar resolusi
/// tiap tingkat di bawah tingkat 0 tidak melebihi batas sebelumnya:
/// - Tingkat 0: 1.500 kbps, skala 1.0 (~1280×720), 30 fps, video aktif
/// - Tingkat 1: 600 kbps, skala 3.0 (~427×240), 24 fps, video aktif
/// - Tingkat 2: 300 kbps, skala 4.0 (~320×180), 15 fps, video aktif
/// - Tingkat 3: 120 kbps, skala 6.0 (~213×120), 10 fps, video aktif
/// - Tingkat 4: 120 kbps, skala 6.0 (~213×120), 10 fps, video dijeda
class CallSenderQualityController {
  static const List<CallVideoQualitySpec> ladder = [
    CallVideoQualitySpec(
      level: 0,
      maxBitrate: 1500000,
      scaleResolutionDownBy: 1.0,
      maxFramerate: 30,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 1,
      maxBitrate: 600000,
      scaleResolutionDownBy: 3.0,
      maxFramerate: 24,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 2,
      maxBitrate: 300000,
      scaleResolutionDownBy: 4.0,
      maxFramerate: 15,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 3,
      maxBitrate: 120000,
      scaleResolutionDownBy: 6.0,
      maxFramerate: 10,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 4,
      maxBitrate: 120000,
      scaleResolutionDownBy: 6.0,
      maxFramerate: 10,
      videoActive: false,
    ),
  ];

  final DateTime Function() _clock;
  final Duration _level4RecoveryCooldown;

  int _level = 0;
  int _consecutiveBad = 0;
  int _consecutiveGood = 0;
  DateTime? _enteredLevel4At;

  CallSenderQualityController({
    DateTime Function()? clock,
    Duration level4RecoveryCooldown = const Duration(seconds: 10),
  }) : _clock = clock ?? DateTime.now,
       _level4RecoveryCooldown = level4RecoveryCooldown;

  int get currentLevel => _level;
  CallVideoQualitySpec get currentSpec => ladder[_level];

  void reset() {
    _level = 0;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredLevel4At = null;
  }

  /// Menyinkronkan state adaptif saat pengguna menyalakan kembali kamera lokal.
  /// Jika sebelumnya berada di tingkat 4 (dijeda sinyal lemah), turunkan ke
  /// tingkat aktif aman (tingkat 3) agar video langsung terkirim kembali tanpa
  /// melompat ke plafon 1.500 kbps.
  int syncOnCameraEnabled() {
    if (_level >= 4) {
      _level = 3;
    }
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredLevel4At = null;
    return _level;
  }

  /// Mengevaluasi sampel arah kirim dan mengembalikan tingkat terbaru (0..4).
  /// Turun 1 tingkat setelah 2 sampel buruk berurutan; naik 1 tingkat setelah
  /// 3 sampel baik berurutan. Zona tengah mempertahankan tingkat (histeresis).
  ///
  /// Sampel tanpa umpan balik `remote-inbound-rtp` video tidak pernah dihitung
  /// baik pada tingkat 0..3. Pada tingkat 4, pemulihan memakai sinyal yang tetap
  /// hidup (audio `remote-inbound-rtp` dan/atau `candidate-pair` dengan RTT &
  /// bitrate) disertai jendela cooldown minimum agar tidak berosilasi.
  int evaluate(SenderOutboundStatsSample sample) {
    if (_level == 4) {
      return _evaluateLevel4Recovery(sample);
    }

    final videoLost = sample.fractionLost;
    final videoRtt = sample.rttMs;
    final isBad =
        (sample.hasVideoRemoteFeedback &&
            ((videoLost != null && videoLost > 0.05) ||
                (videoRtt != null && videoRtt > 400.0))) ||
        (sample.availableOutgoingBitrateKbps != null &&
            sample.availableOutgoingBitrateKbps! < 150.0);

    final isGood =
        sample.hasVideoRemoteFeedback &&
        videoLost != null &&
        videoRtt != null &&
        videoLost < 0.02 &&
        videoRtt < 250.0 &&
        (sample.availableOutgoingBitrateKbps == null ||
            sample.availableOutgoingBitrateKbps! >= 400.0);

    if (isBad) {
      _consecutiveBad++;
      _consecutiveGood = 0;
      if (_consecutiveBad >= 2) {
        if (_level < 4) {
          _level++;
          if (_level == 4) {
            _enteredLevel4At = _clock();
          }
        }
        _consecutiveBad = 0;
      }
    } else if (isGood) {
      _consecutiveGood++;
      _consecutiveBad = 0;
      if (_consecutiveGood >= 3) {
        if (_level > 0) {
          _level--;
        }
        _consecutiveGood = 0;
      }
    } else {
      // Zona tengah (histeresis) atau tanpa umpan balik RTCP video
      _consecutiveBad = 0;
      _consecutiveGood = 0;
    }

    return _level;
  }

  int _evaluateLevel4Recovery(SenderOutboundStatsSample sample) {
    final hasAudioFeedback =
        sample.audioRttMs != null || sample.audioFractionLost != null;
    final hasPairFeedback =
        sample.candidatePairRttMs != null &&
        sample.availableOutgoingBitrateKbps != null;
    final hasLiveRecoverySignal = hasAudioFeedback || hasPairFeedback;

    final bool liveAllGood;
    if (hasLiveRecoverySignal) {
      liveAllGood =
          (sample.audioFractionLost == null ||
              sample.audioFractionLost! < 0.02) &&
          (sample.audioRttMs == null || sample.audioRttMs! < 250.0) &&
          (sample.candidatePairRttMs == null ||
              sample.candidatePairRttMs! < 250.0) &&
          (sample.availableOutgoingBitrateKbps == null ||
              sample.availableOutgoingBitrateKbps! >= 400.0);
    } else if (sample.hasVideoRemoteFeedback &&
        sample.fractionLost != null &&
        sample.rttMs != null) {
      liveAllGood =
          sample.fractionLost! < 0.02 &&
          sample.rttMs! < 250.0 &&
          (sample.availableOutgoingBitrateKbps == null ||
              sample.availableOutgoingBitrateKbps! >= 400.0);
    } else {
      liveAllGood = false;
    }

    _consecutiveBad = 0;
    if (!liveAllGood) {
      _consecutiveGood = 0;
      return _level;
    }

    _consecutiveGood++;
    final cooldownElapsed =
        _enteredLevel4At == null ||
        _clock().difference(_enteredLevel4At!) >= _level4RecoveryCooldown;
    if (_consecutiveGood >= 3 && cooldownElapsed) {
      _level = 3;
      _consecutiveGood = 0;
      _enteredLevel4At = null;
    }
    return _level;
  }

  /// Mengekstrak sampel statistik arah kirim dari daftar [StatsReport] WebRTC:
  /// membaca `remote-inbound-rtp` (video dan audio) serta `candidate-pair`
  /// terpilih berdasarkan prioritas transport/selected/nominated/succeeded.
  /// Mengembalikan `null` jika tidak ada statistik arah kirim yang tersedia.
  static SenderOutboundStatsSample? extractOutboundSample(
    List<StatsReport> reports,
  ) {
    String? transportSelectedPairId;
    for (final report in reports) {
      if (report.type == 'transport') {
        final pairId = report.values['selectedCandidatePairId']?.toString();
        if (pairId != null && pairId.isNotEmpty) {
          transportSelectedPairId = pairId;
          break;
        }
      }
    }

    Map<dynamic, dynamic>? remoteInboundVideo;
    Map<dynamic, dynamic>? remoteInboundAudio;
    Map<dynamic, dynamic>? bestPair;
    int bestPairPriority = -1;

    for (final report in reports) {
      if (report.type == 'remote-inbound-rtp') {
        final values = report.values;
        final kind = (values['kind'] ?? values['mediaType'])?.toString();
        if (kind == 'video') {
          remoteInboundVideo = values;
        } else if (kind == 'audio') {
          remoteInboundAudio = values;
        }
      } else if (report.type == 'candidate-pair') {
        final values = report.values;
        final isSelectedFlag = values['selected'] == true;
        final isNominated = values['nominated'] == true;
        final isSucceeded = values['state']?.toString() == 'succeeded';

        int priority = -1;
        if (transportSelectedPairId != null &&
            report.id == transportSelectedPairId) {
          priority = 3;
        } else if (isSelectedFlag) {
          priority = 2;
        } else if (isNominated && isSucceeded) {
          priority = 1;
        } else if (isNominated || isSucceeded) {
          priority = 0;
        }

        if (priority < 0) continue;
        final hasMetrics =
            values['availableOutgoingBitrate'] != null ||
            values['currentRoundTripTime'] != null;
        if (!hasMetrics) continue;

        if (priority > bestPairPriority) {
          bestPairPriority = priority;
          bestPair = values;
        }
      }
    }

    double? availableOutgoingKbps;
    double? candidatePairRttMs;
    if (bestPair != null) {
      if (bestPair['availableOutgoingBitrate'] != null) {
        final bps = _toDouble(bestPair['availableOutgoingBitrate']);
        if (bps > 0) {
          availableOutgoingKbps = bps / 1000.0;
        }
      }
      if (bestPair['currentRoundTripTime'] != null) {
        final rawPairRtt = _toDouble(bestPair['currentRoundTripTime']);
        if (rawPairRtt > 0) {
          candidatePairRttMs = _toMillis(rawPairRtt);
        }
      }
    }

    double? audioFractionLost;
    double? audioRttMs;
    if (remoteInboundAudio != null) {
      if (remoteInboundAudio['fractionLost'] != null) {
        audioFractionLost = _toDouble(remoteInboundAudio['fractionLost']);
      }
      if (remoteInboundAudio['roundTripTime'] != null) {
        audioRttMs = _toMillis(_toDouble(remoteInboundAudio['roundTripTime']));
      }
    }

    final hasVideoRemoteFeedback = remoteInboundVideo != null;
    if (!hasVideoRemoteFeedback &&
        remoteInboundAudio == null &&
        availableOutgoingKbps == null &&
        candidatePairRttMs == null) {
      return null;
    }

    final double? fractionLost = hasVideoRemoteFeedback
        ? _toDouble(remoteInboundVideo['fractionLost'])
        : null;
    final double? rttMs = hasVideoRemoteFeedback
        ? _toMillis(_toDouble(remoteInboundVideo['roundTripTime']))
        : null;
    final double jitterMs = hasVideoRemoteFeedback
        ? _toMillis(_toDouble(remoteInboundVideo['jitter']))
        : 0.0;

    return SenderOutboundStatsSample(
      fractionLost: fractionLost,
      rttMs: rttMs,
      jitterMs: jitterMs,
      availableOutgoingBitrateKbps: availableOutgoingKbps,
      hasVideoRemoteFeedback: hasVideoRemoteFeedback,
      audioFractionLost: audioFractionLost,
      audioRttMs: audioRttMs,
      candidatePairRttMs: candidatePairRttMs,
    );
  }

  static double _toMillis(double raw) => raw <= 10.0 ? raw * 1000.0 : raw;

  static double _toDouble(dynamic v) {
    if (v is double) return v;
    if (v is int) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0.0;
    return 0.0;
  }
}
