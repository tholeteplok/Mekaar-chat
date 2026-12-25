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

/// Konfigurasi encoding video untuk setiap tingkat tangga kualitas adaptif (0..7).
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

/// Pengendali kualitas video pengirim bertangga halus (0..7) dengan reaksi turun
/// cepat dan naik lambat untuk memprioritaskan kejernihan suara serta gerak wajah.
///
/// Skala resolusi disesuaikan terhadap capture 1280×720 (16:9):
/// - Tingkat 0: 1.500 kbps, skala 1.0 (~1280×720), 30 fps, video aktif
/// - Tingkat 1: 900 kbps, skala 1.5 (~853×480), 30 fps, video aktif (awal Wi-Fi/Ethernet)
/// - Tingkat 2: 600 kbps, skala 2.0 (~640×360), 24 fps, video aktif (awal seluler/tak dikenal)
/// - Tingkat 3: 400 kbps, skala 2.5 (~512×288), 20 fps, video aktif
/// - Tingkat 4: 250 kbps, skala 3.0 (~427×240), 18 fps, video aktif
/// - Tingkat 5: 140 kbps, skala 4.0 (~320×180), 15 fps, video aktif
/// - Tingkat 6: 80 kbps, skala 5.0 (~256×144), 12 fps, video aktif (terendah aktif)
/// - Tingkat 7: 80 kbps, skala 5.0 (~256×144), 10 fps, video dijeda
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
      maxBitrate: 900000,
      scaleResolutionDownBy: 1.5,
      maxFramerate: 30,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 2,
      maxBitrate: 600000,
      scaleResolutionDownBy: 2.0,
      maxFramerate: 24,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 3,
      maxBitrate: 400000,
      scaleResolutionDownBy: 2.5,
      maxFramerate: 20,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 4,
      maxBitrate: 250000,
      scaleResolutionDownBy: 3.0,
      maxFramerate: 18,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 5,
      maxBitrate: 140000,
      scaleResolutionDownBy: 4.0,
      maxFramerate: 15,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 6,
      maxBitrate: 80000,
      scaleResolutionDownBy: 5.0,
      maxFramerate: 12,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 7,
      maxBitrate: 80000,
      scaleResolutionDownBy: 5.0,
      maxFramerate: 10,
      videoActive: false,
    ),
  ];

  static const int wifiInitialLevel = 1;
  static const int conservativeInitialLevel = 2;
  static const int lowMotionSafeLevel = 4;

  static int get lowestActiveLevel => ladder.length - 2;
  static int get pausedLevel => ladder.length - 1;

  static const double audioBitrateReserveKbps = 48.0;
  static const double safeVideoBitrateFraction = 0.85;
  static const double climbHeadroomFactor = 1.15;
  static const int samplesToClimb = 4;

  /// Menentukan tingkat awal berdasarkan jenis jaringan.
  static int initialLevelForNetwork({required bool isWifiOrEthernet}) =>
      isWifiOrEthernet ? wifiInitialLevel : conservativeInitialLevel;

  /// Menghitung anggaran aman bitrate video setelah menyisihkan cadangan audio.
  static double safeVideoBudgetKbps(double availableOutgoingBitrateKbps) {
    final afterAudio = availableOutgoingBitrateKbps - audioBitrateReserveKbps;
    if (afterAudio <= 0) return 0.0;
    return afterAudio * safeVideoBitrateFraction;
  }

  /// Menghitung tingkat aman terendah (indeks terbesar di `0..lowestActiveLevel`)
  /// yang plafon videonya tidak melebihi kapasitas aman bitrate tersedia.
  static int requiredLevelForAvailableBitrate(
    double availableOutgoingBitrateKbps,
  ) {
    final budget = safeVideoBudgetKbps(availableOutgoingBitrateKbps);
    var budgetLevel = lowestActiveLevel;
    for (var i = 0; i <= lowestActiveLevel; i++) {
      if ((ladder[i].maxBitrate / 1000.0) <= budget) {
        budgetLevel = i;
        break;
      }
    }

    var sweepFloor = 0;
    if (availableOutgoingBitrateKbps < 180.0) {
      sweepFloor = lowestActiveLevel;
    } else if (availableOutgoingBitrateKbps < 350.0) {
      sweepFloor = 4;
    } else if (availableOutgoingBitrateKbps < 700.0) {
      sweepFloor = 2;
    }

    final target = budgetLevel > sweepFloor ? budgetLevel : sweepFloor;
    return target.clamp(0, lowestActiveLevel);
  }

  /// Menentukan interval polling statistik adaptif (500 ms saat lemah/degradasi, 1 detik saat sehat).
  static Duration nextStatsPollInterval({
    required bool isWeakConnection,
    required int currentLevel,
    required int consecutiveBadSamples,
  }) {
    if (isWeakConnection ||
        currentLevel >= lowMotionSafeLevel ||
        consecutiveBadSamples > 0) {
      return const Duration(milliseconds: 500);
    }
    return const Duration(seconds: 1);
  }

  final DateTime Function() _clock;
  final Duration _climbCooldown;
  final Duration _pausedRecoveryCooldown;

  int _initialLevel;
  int _level;
  int _consecutiveBad = 0;
  int _consecutiveGood = 0;
  DateTime? _enteredPausedAt;
  DateTime? _lastDegradedAt;
  String? _lastTransitionReason;

  CallSenderQualityController({
    int initialLevel = 0,
    DateTime Function()? clock,
    Duration climbCooldown = const Duration(seconds: 6),
    Duration pausedRecoveryCooldown = const Duration(seconds: 10),
  }) : _clock = clock ?? DateTime.now,
       _climbCooldown = climbCooldown,
       _pausedRecoveryCooldown = pausedRecoveryCooldown,
       _initialLevel = initialLevel.clamp(0, lowestActiveLevel),
       _level = initialLevel.clamp(0, lowestActiveLevel);

  int get currentLevel => _level;
  CallVideoQualitySpec get currentSpec => ladder[_level];
  bool get isPaused => _level >= pausedLevel;
  int get consecutiveBadCount => _consecutiveBad;
  String? get lastTransitionReason => _lastTransitionReason;

  /// Menyetel tingkat awal panggilan sebelum media dikirimkan.
  void configureInitialLevel(int level) {
    _initialLevel = level.clamp(0, lowestActiveLevel);
    _level = _initialLevel;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredPausedAt = null;
    _lastDegradedAt = null;
    _lastTransitionReason = null;
  }

  void reset() {
    _level = _initialLevel;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredPausedAt = null;
    _lastDegradedAt = null;
    _lastTransitionReason = null;
  }

  /// Menyinkronkan state adaptif saat pengguna menyalakan kembali kamera lokal.
  /// Jika sebelumnya berada di tingkat jeda, aktifkan lagi pada tingkat aktif terendah.
  /// Selain itu pastikan tidak melompat lebih tinggi dari plafon awal aman jaringan.
  int syncOnCameraEnabled({bool isCellularOrUnknown = false}) {
    if (_level >= pausedLevel) {
      _level = lowestActiveLevel;
    } else {
      final safeFloor = initialLevelForNetwork(
        isWifiOrEthernet: !isCellularOrUnknown,
      );
      if (_level < safeFloor) {
        _level = safeFloor;
      }
    }
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredPausedAt = null;
    _lastDegradedAt = _clock();
    _lastTransitionReason = 'camera_enabled';
    return _level;
  }

  /// Menahan atau menurunkan kualitas saat ICE restart atau pindah jaringan
  /// agar sampel baik pertama tidak langsung melompat ke kualitas tinggi.
  int onIceRestartOrNetworkChange({
    bool isCellularOrUnknown = false,
    String reason = 'ice_restart_hold',
  }) {
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    if (_level < pausedLevel) {
      if (_level < lowMotionSafeLevel) {
        _level = _level + 1;
      }
      if (isCellularOrUnknown && _level < conservativeInitialLevel) {
        _level = conservativeInitialLevel;
      }
      _level = _level.clamp(0, lowestActiveLevel);
    }
    _lastDegradedAt = _clock();
    _lastTransitionReason = reason;
    return _level;
  }

  /// Mengevaluasi sampel arah kirim dan mengembalikan tingkat terbaru (0..7).
  ///
  /// - Bitrate tersedia yang menyempit langsung menurunkan ke tingkat aman dalam 1 sampel.
  /// - Sampel sangat buruk (loss > 8% atau RTT > 500 ms) langsung turun 2 tingkat.
  /// - 2 sampel buruk sedang (loss > 5%, RTT > 400 ms, atau jitter > 60 ms) turun 1 tingkat.
  /// - Naik 1 tingkat membutuhkan 4 sampel baik berurutan + headroom bitrate + climb cooldown.
  /// - Pemulihan dari tingkat jeda memakai sinyal hidup (audio/candidate-pair) + cooldown.
  int evaluate(SenderOutboundStatsSample sample) {
    _lastTransitionReason = null;
    if (_level >= pausedLevel) {
      return _evaluatePausedRecovery(sample);
    }

    final videoLost = sample.fractionLost;
    final videoRtt = sample.rttMs;
    final avail = sample.availableOutgoingBitrateKbps;
    final budgetKbps = avail != null ? safeVideoBudgetKbps(avail) : null;
    final bitrateCapLevel = avail != null
        ? requiredLevelForAvailableBitrate(avail)
        : null;
    final isBitrateCriticallyStarved =
        budgetKbps != null &&
        budgetKbps < (ladder[lowestActiveLevel].maxBitrate / 1000.0);

    final isSevere =
        sample.hasVideoRemoteFeedback &&
        ((videoLost != null && videoLost > 0.08) ||
            (videoRtt != null && videoRtt > 500.0));
    final isModerateLossOrRtt =
        sample.hasVideoRemoteFeedback &&
        ((videoLost != null && videoLost > 0.05) ||
            (videoRtt != null && videoRtt > 400.0));
    final isHighJitter =
        sample.hasVideoRemoteFeedback && sample.jitterMs > 60.0;

    // A. Penurunan cepat (1 sampel) saat tingkat aktif masih di atas terendah aktif.
    if (_level < lowestActiveLevel) {
      int? immediateTarget;
      String? immediateReason;
      if (bitrateCapLevel != null && bitrateCapLevel > _level) {
        immediateTarget = bitrateCapLevel;
        immediateReason = 'degrade_bitrate_cap';
      }
      if (isSevere) {
        final severeTarget = (_level + 2).clamp(0, lowestActiveLevel);
        if (immediateTarget == null || severeTarget > immediateTarget) {
          immediateTarget = severeTarget;
          immediateReason = 'degrade_severe';
        }
      }
      if (immediateTarget != null) {
        _level = immediateTarget;
        _consecutiveGood = 0;
        _consecutiveBad = isBitrateCriticallyStarved ? 1 : 0;
        _lastDegradedAt = _clock();
        _lastTransitionReason = immediateReason;
        return _level;
      }
    }

    // B. Tingkat aktif terendah tetap buruk/tercekik -> jeda setelah 2 sampel berurutan.
    if (_level == lowestActiveLevel &&
        (isSevere ||
            isModerateLossOrRtt ||
            isHighJitter ||
            isBitrateCriticallyStarved)) {
      _consecutiveBad++;
      _consecutiveGood = 0;
      if (_consecutiveBad >= 2) {
        final now = _clock();
        _level = pausedLevel;
        _enteredPausedAt = now;
        _lastDegradedAt = now;
        _consecutiveBad = 0;
        _lastTransitionReason = isBitrateCriticallyStarved
            ? 'degrade_bitrate_cap'
            : (isSevere
                  ? 'degrade_severe'
                  : (isHighJitter && !isModerateLossOrRtt
                        ? 'degrade_jitter'
                        : 'degrade_loss_rtt'));
      }
      return _level;
    }

    // C. Penurunan sedang (2 sampel berurutan -> turun 1 tingkat).
    if (_level < lowestActiveLevel && (isModerateLossOrRtt || isHighJitter)) {
      _consecutiveBad++;
      _consecutiveGood = 0;
      if (_consecutiveBad >= 2) {
        _level = (_level + 1).clamp(0, lowestActiveLevel);
        _consecutiveBad = 0;
        _lastDegradedAt = _clock();
        _lastTransitionReason = (isHighJitter && !isModerateLossOrRtt)
            ? 'degrade_jitter'
            : 'degrade_loss_rtt';
      }
      return _level;
    }

    // D. Naik lambat anti-osilasi.
    if (_level > 0) {
      final targetLevel = _level - 1;
      final nextCapKbps = ladder[targetLevel].maxBitrate / 1000.0;
      final hasBitrateHeadroom =
          avail == null ||
          (budgetKbps! >= nextCapKbps * climbHeadroomFactor &&
              bitrateCapLevel! <= targetLevel);
      final isGood =
          sample.hasVideoRemoteFeedback &&
          videoLost != null &&
          videoRtt != null &&
          videoLost < 0.02 &&
          videoRtt < 250.0 &&
          sample.jitterMs < 35.0 &&
          hasBitrateHeadroom;
      if (isGood) {
        _consecutiveBad = 0;
        _consecutiveGood++;
        final cooldownElapsed =
            _lastDegradedAt == null ||
            _clock().difference(_lastDegradedAt!) >= _climbCooldown;
        if (_consecutiveGood >= samplesToClimb && cooldownElapsed) {
          _level = targetLevel;
          _consecutiveGood = 0;
          _lastTransitionReason = 'recover';
        }
        return _level;
      }
    }

    // E. Zona histeresis atau tanpa umpan balik RTCP video.
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    return _level;
  }

  int _evaluatePausedRecovery(SenderOutboundStatsSample sample) {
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
              sample.availableOutgoingBitrateKbps! >= 180.0);
    } else if (sample.hasVideoRemoteFeedback &&
        sample.fractionLost != null &&
        sample.rttMs != null) {
      liveAllGood =
          sample.fractionLost! < 0.02 &&
          sample.rttMs! < 250.0 &&
          (sample.availableOutgoingBitrateKbps == null ||
              sample.availableOutgoingBitrateKbps! >= 180.0);
    } else {
      liveAllGood = false;
    }

    _consecutiveBad = 0;
    if (!liveAllGood) {
      _consecutiveGood = 0;
      return _level;
    }

    _consecutiveGood++;
    final now = _clock();
    final cooldownElapsed =
        _enteredPausedAt == null ||
        now.difference(_enteredPausedAt!) >= _pausedRecoveryCooldown;
    if (_consecutiveGood >= 3 && cooldownElapsed) {
      _level = lowestActiveLevel;
      _consecutiveGood = 0;
      _enteredPausedAt = null;
      _lastDegradedAt = now;
      _lastTransitionReason = 'recover';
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
