import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Permintaan plafon kualitas video efemeral dari penerima (`video_quality_request`).
/// Tidak memuat data media, alamat IP, SDP, atau metadata yang disimpan di server.
@immutable
class CallVideoQualityRequest {
  static const int minBitrateKbps = 80;
  static const int maxBitrateKbpsBound = 1500;
  static const int minTtlMs = 2000;
  static const int maxTtlMs = 15000;
  static const int defaultTtlMs = 10000;

  static const Set<String> allowedReasons = {
    'receiver_freeze',
    'receiver_loss',
    'receiver_jitter',
    'receiver_low_bitrate',
    'receiver_data_saver',
  };

  final int maxBitrateKbps;
  final int? maxFramerate;
  final int ttlMs;
  final String reason;

  const CallVideoQualityRequest({
    required this.maxBitrateKbps,
    this.maxFramerate,
    this.ttlMs = defaultTtlMs,
    required this.reason,
  });

  Map<String, dynamic> toSignalData() => <String, dynamic>{
    'maxBitrateKbps': maxBitrateKbps.clamp(minBitrateKbps, maxBitrateKbpsBound),
    if (maxFramerate != null) 'maxFramerate': maxFramerate!.clamp(10, 30),
    'ttlMs': ttlMs.clamp(minTtlMs, maxTtlMs),
    'reason': allowedReasons.contains(reason) ? reason : 'receiver_loss',
  };

  static CallVideoQualityRequest? fromSignalData(Map<String, dynamic>? data) {
    if (data == null) return null;
    final rawBitrate = data['maxBitrateKbps'];
    int? parsedBitrate;
    if (rawBitrate is int) {
      parsedBitrate = rawBitrate;
    } else if (rawBitrate is num) {
      parsedBitrate = rawBitrate.round();
    } else if (rawBitrate is String) {
      parsedBitrate = int.tryParse(rawBitrate);
    }
    if (parsedBitrate == null || parsedBitrate <= 0) return null;

    final rawFps = data['maxFramerate'];
    int? parsedFps;
    if (rawFps is int) {
      parsedFps = rawFps;
    } else if (rawFps is num) {
      parsedFps = rawFps.round();
    } else if (rawFps is String) {
      parsedFps = int.tryParse(rawFps);
    }

    final rawTtl = data['ttlMs'];
    int parsedTtl = defaultTtlMs;
    if (rawTtl is int) {
      parsedTtl = rawTtl;
    } else if (rawTtl is num) {
      parsedTtl = rawTtl.round();
    } else if (rawTtl is String) {
      parsedTtl = int.tryParse(rawTtl) ?? defaultTtlMs;
    }

    final rawReason = data['reason']?.toString() ?? '';
    final sanitizedReason = allowedReasons.contains(rawReason)
        ? rawReason
        : 'receiver_loss';

    return CallVideoQualityRequest(
      maxBitrateKbps: parsedBitrate.clamp(minBitrateKbps, maxBitrateKbpsBound),
      maxFramerate: parsedFps?.clamp(10, 30),
      ttlMs: parsedTtl.clamp(minTtlMs, maxTtlMs),
      reason: sanitizedReason,
    );
  }
}

/// Sampel statistik arah kirim (outbound) untuk penyesuaian kualitas video pengirim.
/// Tidak pernah membaca `inbound-rtp` (arah terima).
class SenderOutboundStatsSample {
  final double? fractionLost;
  final double? rttMs;
  final double? jitterMs;
  final double? availableOutgoingBitrateKbps;

  /// `true` hanya bila `remote-inbound-rtp` video benar-benar tersedia.
  /// Mencegah absennya umpan balik RTCP video dihitung sebagai sampel baik.
  final bool hasVideoRemoteFeedback;

  /// Sinyal hidup yang tetap ada saat video dijeda di tingkat 4.
  final double? audioFractionLost;
  final double? audioRttMs;
  final double? candidatePairRttMs;

  /// Timestamp laporan `remote-inbound-rtp` (ms) untuk deduplikasi sampel
  /// RTCP stale pada polling 500 ms.
  final int? videoRemoteTimestampMs;
  final int? audioRemoteTimestampMs;

  const SenderOutboundStatsSample({
    required this.fractionLost,
    required this.rttMs,
    this.jitterMs,
    this.availableOutgoingBitrateKbps,
    bool? hasVideoRemoteFeedback,
    this.audioFractionLost,
    this.audioRttMs,
    this.candidatePairRttMs,
    this.videoRemoteTimestampMs,
    this.audioRemoteTimestampMs,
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
  static const int dataSaverMaxLevel = 4;
  static const int appLimitedAvailFloorLevel = 5;

  static int get lowestActiveLevel => ladder.length - 2;
  static int get pausedLevel => ladder.length - 1;

  /// Mengembalikan indeks tingkat terendah (indeks terbesar di `0..lowestActiveLevel`)
  /// yang plafon videonya tidak melebihi [maxBitrateKbps].
  static int levelForMaxBitrateKbps(int maxBitrateKbps) {
    final maxBps = maxBitrateKbps * 1000;
    for (var i = 0; i <= lowestActiveLevel; i++) {
      if (ladder[i].maxBitrate <= maxBps) {
        return i;
      }
    }
    return lowestActiveLevel;
  }

  static const double audioBitrateReserveKbps = 48.0;
  static const double safeVideoBitrateFraction = 0.85;
  static const double climbHeadroomFactor = 1.15;
  static const int samplesToClimb = 4;
  static const int samplesToPauseFromLowestActive = 3;
  static const Duration postRemoteRequestDegradeGrace = Duration(seconds: 4);
  static const Duration postClimbAvailGrace = Duration(seconds: 5);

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

  /// Menentukan interval polling statistik adaptif (500 ms saat lemah/degradasi/reconnecting, 1 detik saat sehat).
  static Duration nextStatsPollInterval({
    required bool isWeakConnection,
    required int currentLevel,
    required int consecutiveBadSamples,
    bool isReconnecting = false,
  }) {
    if (isReconnecting ||
        isWeakConnection ||
        currentLevel >= lowMotionSafeLevel ||
        consecutiveBadSamples > 0) {
      return const Duration(milliseconds: 500);
    }
    return const Duration(seconds: 1);
  }

  final DateTime Function() _clock;
  final Duration _climbCooldown;
  final Duration _pausedRecoveryCooldown;

  bool _dataSaverEnabled;
  int? _remoteRequestFloorLevel;
  DateTime? _remoteRequestExpiresAt;
  int? _remoteRequestMaxBitrateKbps;

  int _initialLevel;
  int _level;
  int _consecutiveBad = 0;
  int _consecutiveGood = 0;
  DateTime? _enteredPausedAt;
  DateTime? _lastDegradedAt;
  DateTime? _lastClimbedAt;
  DateTime? _lastRemoteRequestDegradedAt;
  int? _lastVideoRemoteTimestampMs;
  int? _lastAudioRemoteTimestampMs;
  String? _lastTransitionReason;

  CallSenderQualityController({
    int initialLevel = 0,
    bool dataSaverEnabled = false,
    DateTime Function()? clock,
    Duration climbCooldown = const Duration(seconds: 6),
    Duration pausedRecoveryCooldown = const Duration(seconds: 10),
  }) : _clock = clock ?? DateTime.now,
       _climbCooldown = climbCooldown,
       _pausedRecoveryCooldown = pausedRecoveryCooldown,
       _dataSaverEnabled = dataSaverEnabled,
       _initialLevel = initialLevel.clamp(0, lowestActiveLevel),
       _level = (initialLevel.clamp(0, lowestActiveLevel) <
               (dataSaverEnabled ? dataSaverMaxLevel : 0))
           ? dataSaverMaxLevel
           : initialLevel.clamp(0, lowestActiveLevel);

  int get _dataSaverFloorLevel => _dataSaverEnabled ? dataSaverMaxLevel : 0;

  bool get dataSaverEnabled => _dataSaverEnabled;

  bool get hasActiveRemoteRequest =>
      _remoteRequestExpiresAt != null &&
      _clock().isBefore(_remoteRequestExpiresAt!);

  int? get activeRemoteRequestMaxBitrateKbps =>
      hasActiveRemoteRequest ? _remoteRequestMaxBitrateKbps : null;

  int get _activeRemoteFloorLevel =>
      hasActiveRemoteRequest ? (_remoteRequestFloorLevel ?? 0) : 0;

  int get _effectiveMinLevel =>
      _dataSaverFloorLevel > _activeRemoteFloorLevel
          ? _dataSaverFloorLevel
          : _activeRemoteFloorLevel;

  int get currentLevel => _level;
  CallVideoQualitySpec get currentSpec => ladder[_level];
  bool get isPaused => _level >= pausedLevel;
  int get consecutiveBadCount => _consecutiveBad;
  String? get lastTransitionReason => _lastTransitionReason;

  void _clearExpiredRemoteRequestIfNeeded() {
    final expiresAt = _remoteRequestExpiresAt;
    if (expiresAt != null && !_clock().isBefore(expiresAt)) {
      _remoteRequestFloorLevel = null;
      _remoteRequestExpiresAt = null;
      _remoteRequestMaxBitrateKbps = null;
    }
  }

  /// Menyetel tingkat awal panggilan sebelum media dikirimkan.
  void configureInitialLevel(int level) {
    _initialLevel = level.clamp(0, lowestActiveLevel);
    final floor = _effectiveMinLevel;
    _level = _initialLevel < floor ? floor : _initialLevel;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredPausedAt = null;
    _lastDegradedAt = null;
    _lastClimbedAt = null;
    _lastRemoteRequestDegradedAt = null;
    _lastVideoRemoteTimestampMs = null;
    _lastAudioRemoteTimestampMs = null;
    _lastTransitionReason = null;
  }

  /// Mengaktifkan atau menonaktifkan pembatasan mode hemat data (`250 kbps`).
  /// Saat dinonaktifkan, tingkat dipertahankan agar pemulihan naik bertahap.
  int setDataSaverEnabled(bool enabled) {
    _dataSaverEnabled = enabled;
    if (enabled) {
      if (_level < dataSaverMaxLevel) {
        _level = dataSaverMaxLevel;
        _consecutiveGood = 0;
        _consecutiveBad = 0;
        _lastDegradedAt = _clock();
        _lastTransitionReason = 'data_saver_on';
      }
    } else {
      _consecutiveGood = 0;
      _lastTransitionReason = 'data_saver_off';
    }
    return _level;
  }

  /// Menerapkan permintaan plafon kualitas efemeral dari penerima (`video_quality_request`).
  /// Tingkat dijangkar agar saat permintaan kedaluwarsa, pengirim naik bertahap lewat
  /// histeresis tangga lokal dan tidak melompat langsung ke kualitas tinggi sebelumnya.
  int applyRemoteQualityRequest(CallVideoQualityRequest request) {
    final reqLevel = levelForMaxBitrateKbps(
      request.maxBitrateKbps,
    ).clamp(0, lowestActiveLevel);
    final now = _clock();
    final clampedTtlMs = request.ttlMs.clamp(
      CallVideoQualityRequest.minTtlMs,
      CallVideoQualityRequest.maxTtlMs,
    );
    _clearExpiredRemoteRequestIfNeeded();
    final newExpiry = now.add(Duration(milliseconds: clampedTtlMs));
    final activeFloor = _remoteRequestFloorLevel;
    if (activeFloor != null && reqLevel < activeFloor) {
      // Permintaan lebih longgar tidak boleh melonggarkan batas lebih ketat
      // yang belum kedaluwarsa.
      return _level;
    }
    final activeExpiry = _remoteRequestExpiresAt;
    _remoteRequestFloorLevel = reqLevel;
    _remoteRequestMaxBitrateKbps = request.maxBitrateKbps.clamp(
      CallVideoQualityRequest.minBitrateKbps,
      CallVideoQualityRequest.maxBitrateKbpsBound,
    );
    _remoteRequestExpiresAt =
        (activeFloor == reqLevel &&
            activeExpiry != null &&
            activeExpiry.isAfter(newExpiry))
        ? activeExpiry
        : newExpiry;

    if (_level < reqLevel) {
      _level = reqLevel;
      _consecutiveGood = 0;
      _consecutiveBad = 0;
      _lastDegradedAt = now;
      _lastRemoteRequestDegradedAt = now;
      _lastTransitionReason = 'remote_request_${request.reason}';
    }
    return _level;
  }

  void reset() {
    _remoteRequestFloorLevel = null;
    _remoteRequestExpiresAt = null;
    _remoteRequestMaxBitrateKbps = null;
    final floor = _dataSaverFloorLevel;
    _level = _initialLevel < floor ? floor : _initialLevel;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredPausedAt = null;
    _lastDegradedAt = null;
    _lastClimbedAt = null;
    _lastRemoteRequestDegradedAt = null;
    _lastVideoRemoteTimestampMs = null;
    _lastAudioRemoteTimestampMs = null;
    _lastTransitionReason = null;
  }

  /// Menyinkronkan state adaptif saat pengguna menyalakan kembali kamera lokal.
  /// Jika sebelumnya berada di tingkat jeda, aktifkan lagi pada tingkat aktif terendah.
  /// Selain itu pastikan tidak melompat lebih tinggi dari plafon awal aman jaringan
  /// maupun batas aktif hemat data / permintaan penerima.
  int syncOnCameraEnabled({bool isCellularOrUnknown = false}) {
    _clearExpiredRemoteRequestIfNeeded();
    if (_level >= pausedLevel) {
      _level = lowestActiveLevel;
    } else {
      final safeFloor = initialLevelForNetwork(
        isWifiOrEthernet: !isCellularOrUnknown,
      );
      final effectiveFloor =
          safeFloor > _effectiveMinLevel ? safeFloor : _effectiveMinLevel;
      if (_level < effectiveFloor) {
        _level = effectiveFloor;
      }
    }
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    _enteredPausedAt = null;
    _lastDegradedAt = _clock();
    _lastClimbedAt = null;
    _lastTransitionReason = 'camera_enabled';
    return _level;
  }

  /// Menahan atau menurunkan kualitas saat ICE restart atau pindah jaringan
  /// agar sampel baik pertama tidak langsung melompat ke kualitas tinggi.
  int onIceRestartOrNetworkChange({
    bool isCellularOrUnknown = false,
    String reason = 'ice_restart_hold',
  }) {
    _clearExpiredRemoteRequestIfNeeded();
    _consecutiveBad = 0;
    _consecutiveGood = 0;
    if (_level < pausedLevel) {
      if (_level < lowMotionSafeLevel) {
        _level = _level + 1;
      }
      if (isCellularOrUnknown && _level < conservativeInitialLevel) {
        _level = conservativeInitialLevel;
      }
      if (_level < _effectiveMinLevel) {
        _level = _effectiveMinLevel;
      }
      _level = _level.clamp(0, lowestActiveLevel);
    }
    _lastDegradedAt = _clock();
    _lastClimbedAt = null;
    _lastTransitionReason = reason;
    return _level;
  }

  /// Predikat tunggal RTCP video sehat-valid (dipakai bersama di Blok A dan Blok D).
  static bool isVideoRtcpHealthy(SenderOutboundStatsSample sample) =>
      sample.hasVideoRemoteFeedback &&
      sample.fractionLost != null &&
      sample.rttMs != null &&
      sample.jitterMs != null &&
      sample.fractionLost! < 0.02 &&
      sample.rttMs! < 250.0 &&
      sample.jitterMs! < 35.0;

  /// Predikat penahan `degrade_bitrate_cap` di zona abu-abu jitter 35..60 ms
  /// agar `avail` rendah sementara tidak menurunkan level saat belum kongesti.
  static bool _isVideoRtcpNonCongestedForAvailCap(
    SenderOutboundStatsSample sample,
  ) =>
      sample.hasVideoRemoteFeedback &&
      sample.fractionLost != null &&
      sample.rttMs != null &&
      sample.jitterMs != null &&
      sample.fractionLost! <= 0.05 &&
      sample.rttMs! < 250.0 &&
      sample.jitterMs! <= 60.0;

  /// Sinyal hidup non-video (audio / candidate-pair) hadir & semuanya sehat.
  /// `audioRttMs <= 0` atau `candidatePairRttMs <= 0` bukan sinyal sehat.
  static bool _hasHealthyLiveSignal(SenderOutboundStatsSample sample) {
    final hasAudioLost = sample.audioFractionLost != null;
    final hasAudioRtt = sample.audioRttMs != null && sample.audioRttMs! > 0;
    final hasPairRtt =
        sample.candidatePairRttMs != null && sample.candidatePairRttMs! > 0;
    if (!hasAudioLost && !hasAudioRtt && !hasPairRtt) return false;
    final audioLostOk =
        sample.audioFractionLost == null || sample.audioFractionLost! < 0.02;
    final audioRttOk =
        sample.audioRttMs == null ||
        (sample.audioRttMs! > 0 && sample.audioRttMs! < 250.0);
    final pairRttOk =
        sample.candidatePairRttMs == null ||
        (sample.candidatePairRttMs! > 0 && sample.candidatePairRttMs! < 250.0);
    return audioLostOk && audioRttOk && pairRttOk;
  }

  /// Mengevaluasi sampel arah kirim dan mengembalikan tingkat terbaru (0..7).
  ///
  /// - Bitrate tersedia yang menyempit langsung menurunkan ke tingkat aman dalam 1 sampel.
  /// - Sampel sangat buruk (loss > 8% atau RTT > 500 ms) langsung turun 2 tingkat.
  /// - 2 sampel buruk sedang (loss > 5%, RTT > 400 ms, atau jitter > 60 ms) turun 1 tingkat.
  /// - Naik 1 tingkat membutuhkan 4 sampel baik berurutan + headroom bitrate + climb cooldown,
  ///   dan dibatasi oleh mode hemat data serta permintaan penerima yang masih aktif.
  /// - Pemulihan dari tingkat jeda memakai sinyal hidup (audio/candidate-pair) + cooldown.
  int evaluate(SenderOutboundStatsSample sample) {
    _lastTransitionReason = null;
    _clearExpiredRemoteRequestIfNeeded();
    final isDuplicateVideoRtcp =
        sample.videoRemoteTimestampMs != null &&
        _lastVideoRemoteTimestampMs != null &&
        sample.videoRemoteTimestampMs == _lastVideoRemoteTimestampMs;
    final isDuplicateAudioRtcp =
        sample.audioRemoteTimestampMs != null &&
        _lastAudioRemoteTimestampMs != null &&
        sample.audioRemoteTimestampMs == _lastAudioRemoteTimestampMs;
    if (sample.videoRemoteTimestampMs != null) {
      _lastVideoRemoteTimestampMs = sample.videoRemoteTimestampMs;
    }
    if (sample.audioRemoteTimestampMs != null) {
      _lastAudioRemoteTimestampMs = sample.audioRemoteTimestampMs;
    }

    if (_level >= pausedLevel) {
      return _evaluatePausedRecovery(
        sample,
        isDuplicateVideoRtcp: isDuplicateVideoRtcp,
        isDuplicateAudioRtcp: isDuplicateAudioRtcp,
      );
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
        sample.hasVideoRemoteFeedback &&
        sample.jitterMs != null &&
        sample.jitterMs! > 60.0;
    final isAudioOrPairCongested =
        (sample.audioFractionLost != null && sample.audioFractionLost! > 0.05) ||
        (sample.audioRttMs != null && sample.audioRttMs! > 400.0) ||
        (sample.candidatePairRttMs != null && sample.candidatePairRttMs! > 400.0);
    final hasCongestion =
        isSevere || isModerateLossOrRtt || isHighJitter || isAudioOrPairCongested;
    final isFreshVideoCongested =
        !isDuplicateVideoRtcp &&
        (isSevere || isModerateLossOrRtt || isHighJitter);
    final isFreshAudioCongested =
        !isDuplicateAudioRtcp &&
        ((sample.audioFractionLost != null && sample.audioFractionLost! > 0.05) ||
            (sample.audioRttMs != null && sample.audioRttMs! > 400.0));
    final isFreshPairCongested =
        sample.candidatePairRttMs != null && sample.candidatePairRttMs! > 400.0;
    final hasFreshCongestion =
        isFreshVideoCongested || isFreshAudioCongested || isFreshPairCongested;

    // Kongesti yang hanya berasal dari laporan RTCP stale (timestamp sama pada
    // polling 500 ms) tidak boleh dihitung ulang sebagai sampel buruk baru.
    if (hasCongestion && !hasFreshCongestion) {
      return _level;
    }

    final isHealthyRtcp = isVideoRtcpHealthy(sample);
    final isNonCongestedForAvail = _isVideoRtcpNonCongestedForAvailCap(sample);
    final inPostRemoteRequestGrace =
        _lastRemoteRequestDegradedAt != null &&
        _clock().difference(_lastRemoteRequestDegradedAt!) <
            postRemoteRequestDegradeGrace;
    final inPostClimbGrace =
        _lastClimbedAt != null &&
        _clock().difference(_lastClimbedAt!) < postClimbAvailGrace;

    // A. Penurunan cepat (1 sampel) saat tingkat aktif masih di atas terendah aktif.
    if (_level < lowestActiveLevel) {
      int? immediateTarget;
      String? immediateReason;
      bool seedBadTowardPause = false;
      if (!inPostRemoteRequestGrace &&
          bitrateCapLevel != null &&
          bitrateCapLevel > _level &&
          (!isNonCongestedForAvail || isAudioOrPairCongested)) {
        if (hasCongestion) {
          immediateTarget = bitrateCapLevel;
          immediateReason = 'degrade_bitrate_cap';
          seedBadTowardPause = isBitrateCriticallyStarved;
        } else if (!inPostClimbGrace) {
          // Tidak sehat tanpa bukti kongesti nyata: batas sampai Level 5 (140 kbps)
          // tanpa menanam counter menuju jeda. Ditahan sementara sesudah naik
          // tingkat agar GCC sempat mem-probe bandwidth keluar.
          final cappedTarget = bitrateCapLevel.clamp(
            0,
            appLimitedAvailFloorLevel,
          );
          if (cappedTarget > _level) {
            immediateTarget = cappedTarget;
            immediateReason = 'degrade_bitrate_cap';
          }
        }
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
        _consecutiveBad = seedBadTowardPause ? 1 : 0;
        _lastDegradedAt = _clock();
        _lastTransitionReason = immediateReason;
        return _level;
      }
    }

    // B. Tingkat aktif terendah tetap buruk karena kongesti nyata -> jeda setelah beberapa sampel segar.
    if (_level == lowestActiveLevel && hasFreshCongestion) {
      if (inPostRemoteRequestGrace && !(isSevere && isBitrateCriticallyStarved)) {
        _consecutiveBad = 0;
        return _level;
      }
      final hasHealthyCapacityAtFloor =
          avail != null &&
          avail >= 250.0 &&
          (videoRtt == null || videoRtt < 250.0) &&
          !isAudioOrPairCongested;
      final isHeavyLossAtFloor =
          sample.hasVideoRemoteFeedback && videoLost != null && videoLost > 0.15;
      if (hasHealthyCapacityAtFloor && !isHeavyLossAtFloor) {
        _consecutiveBad = 0;
        return _level;
      }
      final requiredPauseSamples =
          (isBitrateCriticallyStarved || isSevere)
              ? 2
              : samplesToPauseFromLowestActive;
      _consecutiveBad++;
      _consecutiveGood = 0;
      if (_consecutiveBad >= requiredPauseSamples) {
        final now = _clock();
        _level = pausedLevel;
        _enteredPausedAt = now;
        _lastDegradedAt = now;
        _consecutiveBad = 0;
        _lastTransitionReason = (isBitrateCriticallyStarved && hasCongestion)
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
      if (inPostRemoteRequestGrace) {
        _consecutiveBad = 0;
        return _level;
      }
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

    // D. Naik lambat anti-osilasi (dibatasi plafon efektif hemat data / permintaan penerima).
    if (_level > _effectiveMinLevel) {
      final targetLevel = _level - 1;
      final bool canClimb;
      if (isHealthyRtcp && !isAudioOrPairCongested) {
        canClimb = true;
      } else if (!sample.hasVideoRemoteFeedback &&
          !isAudioOrPairCongested &&
          _hasHealthyLiveSignal(sample)) {
        if (targetLevel >= appLimitedAvailFloorLevel) {
          canClimb = true;
        } else {
          canClimb =
              bitrateCapLevel != null && bitrateCapLevel <= targetLevel;
        }
      } else {
        canClimb = false;
      }
      if (canClimb) {
        _consecutiveBad = 0;
        _consecutiveGood++;
        final cooldownElapsed =
            _lastDegradedAt == null ||
            _clock().difference(_lastDegradedAt!) >= _climbCooldown;
        if (_consecutiveGood >= samplesToClimb && cooldownElapsed) {
          _level = targetLevel;
          _consecutiveGood = 0;
          _lastClimbedAt = _clock();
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

  int _evaluatePausedRecovery(
    SenderOutboundStatsSample sample, {
    bool isDuplicateVideoRtcp = false,
    bool isDuplicateAudioRtcp = false,
  }) {
    final hasAnyLiveField =
        sample.audioFractionLost != null ||
        sample.audioRttMs != null ||
        sample.candidatePairRttMs != null;

    if (hasAnyLiveField &&
        sample.candidatePairRttMs == null &&
        isDuplicateAudioRtcp) {
      return _level;
    }
    if (!hasAnyLiveField && isDuplicateVideoRtcp) {
      return _level;
    }

    final bool liveAllGood;
    if (hasAnyLiveField) {
      liveAllGood = _hasHealthyLiveSignal(sample);
    } else if (sample.hasVideoRemoteFeedback &&
        sample.fractionLost != null &&
        sample.rttMs != null) {
      liveAllGood = sample.fractionLost! < 0.02 && sample.rttMs! < 250.0;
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
      _lastClimbedAt = now;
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
    double? remoteInboundVideoTsRaw;
    Map<dynamic, dynamic>? remoteInboundAudio;
    double? remoteInboundAudioTsRaw;
    Map<dynamic, dynamic>? bestPair;
    int bestPairPriority = -1;

    for (final report in reports) {
      if (report.type == 'remote-inbound-rtp') {
        final values = report.values;
        final kind = (values['kind'] ?? values['mediaType'])?.toString();
        if (kind == 'video') {
          remoteInboundVideo = values;
          remoteInboundVideoTsRaw = report.timestamp;
        } else if (kind == 'audio') {
          remoteInboundAudio = values;
          remoteInboundAudioTsRaw = report.timestamp;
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
        final rawAudioRtt = _toDouble(remoteInboundAudio['roundTripTime']);
        if (rawAudioRtt > 0) {
          audioRttMs = _toMillis(rawAudioRtt);
        }
      }
    }

    final double? fractionLost =
        (remoteInboundVideo != null &&
                remoteInboundVideo['fractionLost'] != null)
            ? _toDouble(remoteInboundVideo['fractionLost'])
            : null;
    final double? rttMs =
        (remoteInboundVideo != null &&
                remoteInboundVideo['roundTripTime'] != null)
            ? _toMillis(_toDouble(remoteInboundVideo['roundTripTime']))
            : null;
    final double? jitterMs =
        (remoteInboundVideo != null && remoteInboundVideo['jitter'] != null)
            ? _toMillis(_toDouble(remoteInboundVideo['jitter']))
            : null;
    final hasVideoRemoteFeedback = fractionLost != null && rttMs != null;

    if (!hasVideoRemoteFeedback &&
        remoteInboundAudio == null &&
        availableOutgoingKbps == null &&
        candidatePairRttMs == null) {
      return null;
    }

    final int? videoRemoteTimestampMs = remoteInboundVideoTsRaw != null
        ? _parseTimestampMs(remoteInboundVideoTsRaw)
        : null;
    final int? audioRemoteTimestampMs = remoteInboundAudioTsRaw != null
        ? _parseTimestampMs(remoteInboundAudioTsRaw)
        : null;

    return SenderOutboundStatsSample(
      fractionLost: fractionLost,
      rttMs: rttMs,
      jitterMs: jitterMs,
      availableOutgoingBitrateKbps: availableOutgoingKbps,
      hasVideoRemoteFeedback: hasVideoRemoteFeedback,
      audioFractionLost: audioFractionLost,
      audioRttMs: audioRttMs,
      candidatePairRttMs: candidatePairRttMs,
      videoRemoteTimestampMs: videoRemoteTimestampMs,
      audioRemoteTimestampMs: audioRemoteTimestampMs,
    );
  }

  static int? _parseTimestampMs(double raw) {
    if (raw <= 0) return null;
    if (raw > 1e14) return (raw / 1000).round();
    if (raw < 1e11) return (raw * 1000).round();
    return raw.round();
  }

  static double _toMillis(double raw) => raw <= 10.0 ? raw * 1000.0 : raw;

  static double _toDouble(dynamic v) {
    if (v is double) return v;
    if (v is int) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0.0;
    return 0.0;
  }
}
