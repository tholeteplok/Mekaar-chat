import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Snapshot statistik `inbound-rtp` video pada satu titik waktu polling.
@immutable
class VideoInboundStatsSample {
  final int timestampMs;
  final int packetsLost;
  final int packetsReceived;
  final int bytesReceived;
  final double jitterMs;
  final int? ssrc;
  final int? freezeCount;
  final double? totalFreezesDurationSec;
  final int? framesDecoded;

  const VideoInboundStatsSample({
    required this.timestampMs,
    required this.packetsLost,
    required this.packetsReceived,
    required this.bytesReceived,
    required this.jitterMs,
    this.ssrc,
    this.freezeCount,
    this.totalFreezesDurationSec,
    this.framesDecoded,
  });
}

/// Evaluator murni kualitas koneksi panggilan video berbasis WebRTC `inbound-rtp`
/// dengan histeresis 2 sampel berurutan (anti-kedip).
///
/// Ambang masuk keadaan lemah (2 sampel berurutan memenuhi salah satu):
/// - Packet loss interval > 5% (`> 0.05`)
/// - Jitter > 50 ms
/// - Bitrate masuk < 150 kbps
///
/// Ambang keluar dari keadaan lemah (2 sampel berurutan memenuhi semuanya):
/// - Packet loss interval < 2% (`< 0.02`)
/// - Jitter < 30 ms
/// - Bitrate masuk >= 300 kbps
class CallConnectionQualityEvaluator {
  VideoInboundStatsSample? _previous;
  bool _isWeak = false;
  int _consecutiveBad = 0;
  int _consecutiveGood = 0;

  bool get isWeak => _isWeak;

  void reset() {
    _previous = null;
    _isWeak = false;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
  }

  /// Menghapus sampel pembanding dan hitungan beruntun tanpa mengubah status
  /// `isWeak` saat ICE restart atau pindah jaringan agar delta lama tidak
  /// mencemari evaluasi pasca-restart.
  void resetBaselineKeepWeakState() {
    _previous = null;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
  }

  /// Mengevaluasi [sample] terbaru terhadap sampel sebelumnya dan mengembalikan
  /// status `isWeak` terkini.
  bool evaluate(VideoInboundStatsSample sample) {
    final prev = _previous;
    _previous = sample;
    if (prev == null) return _isWeak;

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
      // SSRC berganti / counter reset (mis. pasca ICE restart):
      // jadikan sampel ini baseline baru tanpa memicu false-positive lemah.
      _consecutiveBad = 0;
      _consecutiveGood = 0;
      return _isWeak;
    }

    final elapsedMs = sample.timestampMs - prev.timestampMs;
    if (elapsedMs <= 0) return _isWeak;

    final deltaLost = (sample.packetsLost - prev.packetsLost).clamp(0, 1 << 30);
    final deltaReceived = (sample.packetsReceived - prev.packetsReceived).clamp(
      0,
      1 << 30,
    );
    final totalPackets = deltaLost + deltaReceived;
    final lossRatio = totalPackets > 0 ? deltaLost / totalPackets : 0.0;

    final deltaBytes = (sample.bytesReceived - prev.bytesReceived).clamp(
      0,
      1 << 40,
    );
    final bitrateKbps = (deltaBytes * 8.0) / elapsedMs; // bit/ms == kbps
    final jitterMs = sample.jitterMs;

    final deltaFreezeCount =
        (sample.freezeCount != null && prev.freezeCount != null)
        ? (sample.freezeCount! - prev.freezeCount!).clamp(0, 1 << 20)
        : 0;
    final deltaFreezeDurationSec =
        (sample.totalFreezesDurationSec != null &&
            prev.totalFreezesDurationSec != null)
        ? (sample.totalFreezesDurationSec! - prev.totalFreezesDurationSec!)
              .clamp(0.0, 3600.0)
        : 0.0;
    final hasNewFreeze = deltaFreezeCount > 0 || deltaFreezeDurationSec >= 0.3;

    final bool isStalled;
    if (sample.framesDecoded != null && prev.framesDecoded != null) {
      final deltaFrames = (sample.framesDecoded! - prev.framesDecoded!).clamp(
        0,
        1 << 30,
      );
      isStalled = bitrateKbps < 35.0 && deltaFrames == 0;
    } else {
      // Platform tanpa framesDecoded: hanya tandai macet bila aliran benar-benar berhenti.
      isStalled = bitrateKbps < 15.0 && deltaReceived == 0;
    }

    final isBadSample =
        lossRatio > 0.05 || jitterMs > 50.0 || hasNewFreeze || isStalled;
    final isGoodSample =
        lossRatio < 0.02 && jitterMs < 30.0 && !hasNewFreeze && !isStalled;

    if (isBadSample) {
      _consecutiveBad++;
      _consecutiveGood = 0;
      if (_consecutiveBad >= 2) {
        _isWeak = true;
      }
    } else if (isGoodSample) {
      _consecutiveGood++;
      _consecutiveBad = 0;
      if (_consecutiveGood >= 2) {
        _isWeak = false;
      }
    } else {
      // Zona histeresis: keadaan tidak berubah, hitung beruntun direset
      _consecutiveBad = 0;
      _consecutiveGood = 0;
    }

    return _isWeak;
  }

  /// Mengekstrak sampel `inbound-rtp` video dari daftar [StatsReport] WebRTC.
  static VideoInboundStatsSample? extractVideoInboundSample(
    List<StatsReport> reports, {
    int? fallbackTimestampMs,
  }) {
    for (final report in reports) {
      if (report.type != 'inbound-rtp') continue;
      final values = report.values;
      final kind = (values['kind'] ?? values['mediaType'])?.toString();
      if (kind != 'video') continue;

      final ts = _parseTimestampMs(report.timestamp) ??
          fallbackTimestampMs ??
          DateTime.now().millisecondsSinceEpoch;
      final lost = _toInt(values['packetsLost']);
      final received = _toInt(values['packetsReceived']);
      final bytes = _toInt(values['bytesReceived']);
      // Standar WebRTC melaporkan jitter dalam detik (mis. 0.045 -> 45 ms)
      final rawJitter = _toDouble(values['jitter']);
      final jitterMs = rawJitter <= 10.0 ? rawJitter * 1000.0 : rawJitter;
      final ssrc = _toNullableInt(values['ssrc']);
      final freezeCount = _toNullableInt(values['freezeCount']);
      final rawFreezesDur = values['totalFreezesDuration'];
      final totalFreezesDurationSec = rawFreezesDur != null
          ? _toDouble(rawFreezesDur)
          : null;
      final framesDecoded = _toNullableInt(values['framesDecoded']);

      return VideoInboundStatsSample(
        timestampMs: ts,
        packetsLost: lost,
        packetsReceived: received,
        bytesReceived: bytes,
        jitterMs: jitterMs,
        ssrc: ssrc,
        freezeCount: freezeCount,
        totalFreezesDurationSec: totalFreezesDurationSec,
        framesDecoded: framesDecoded,
      );
    }
    return null;
  }

  static int? _parseTimestampMs(dynamic raw) {
    if (raw is num) {
      final v = raw.toDouble();
      if (v <= 0) return null;
      // Detik/mikrodetik vs milidetik
      if (v > 1e14) return (v / 1000).round();
      if (v < 1e11) return (v * 1000).round();
      return v.round();
    }
    return null;
  }

  static int? _toNullableInt(dynamic v) {
    if (v == null) return null;
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v.toString());
  }

  static int _toInt(dynamic v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }

  static double _toDouble(dynamic v) {
    if (v is double) return v;
    if (v is num) return v.toDouble();
    return double.tryParse(v?.toString() ?? '') ?? 0.0;
  }
}
