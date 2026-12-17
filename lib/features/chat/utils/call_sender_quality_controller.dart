import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Sampel statistik arah kirim (outbound) untuk penyesuaian kualitas video pengirim.
/// Tidak pernah membaca `inbound-rtp` (arah terima).
class SenderOutboundStatsSample {
  final double fractionLost;
  final double rttMs;
  final double jitterMs;
  final double? availableOutgoingBitrateKbps;

  const SenderOutboundStatsSample({
    required this.fractionLost,
    required this.rttMs,
    this.jitterMs = 0.0,
    this.availableOutgoingBitrateKbps,
  });
}

/// Konfigurasi encoding video untuk setiap tingkat tangga kualitas adaptif (0..4).
class CallVideoQualitySpec {
  final int level;
  final int? maxBitrate;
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
class CallSenderQualityController {
  static const List<CallVideoQualitySpec> ladder = [
    CallVideoQualitySpec(
      level: 0,
      maxBitrate: null,
      scaleResolutionDownBy: 1.0,
      maxFramerate: 30,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 1,
      maxBitrate: 600000,
      scaleResolutionDownBy: 1.5,
      maxFramerate: 24,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 2,
      maxBitrate: 300000,
      scaleResolutionDownBy: 2.0,
      maxFramerate: 15,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 3,
      maxBitrate: 120000,
      scaleResolutionDownBy: 3.0,
      maxFramerate: 10,
      videoActive: true,
    ),
    CallVideoQualitySpec(
      level: 4,
      maxBitrate: 120000,
      scaleResolutionDownBy: 3.0,
      maxFramerate: 10,
      videoActive: false,
    ),
  ];

  int _level = 0;
  int _consecutiveBad = 0;
  int _consecutiveGood = 0;

  int get currentLevel => _level;
  CallVideoQualitySpec get currentSpec => ladder[_level];

  void reset() {
    _level = 0;
    _consecutiveBad = 0;
    _consecutiveGood = 0;
  }

  /// Mengevaluasi sampel arah kirim dan mengembalikan tingkat terbaru (0..4).
  /// Turun 1 tingkat setelah 2 sampel buruk berurutan; naik 1 tingkat setelah
  /// 3 sampel baik berurutan. Zona tengah mempertahankan tingkat (histeresis).
  int evaluate(SenderOutboundStatsSample sample) {
    final isBad =
        sample.fractionLost > 0.05 ||
        sample.rttMs > 400.0 ||
        (sample.availableOutgoingBitrateKbps != null &&
            sample.availableOutgoingBitrateKbps! < 150.0);

    final isGood =
        sample.fractionLost < 0.02 &&
        sample.rttMs < 250.0 &&
        (sample.availableOutgoingBitrateKbps == null ||
            sample.availableOutgoingBitrateKbps! >= 400.0);

    if (isBad) {
      _consecutiveBad++;
      _consecutiveGood = 0;
      if (_consecutiveBad >= 2) {
        if (_level < 4) {
          _level++;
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
      // Zona tengah (histeresis): tingkat tidak berubah, hitung beruntun direset
      _consecutiveBad = 0;
      _consecutiveGood = 0;
    }

    return _level;
  }

  /// Mengekstrak sampel statistik arah kirim dari daftar [StatsReport] WebRTC:
  /// hanya membaca `remote-inbound-rtp` dan `candidate-pair` terpilih.
  /// Mengembalikan `null` jika statistik arah kirim tidak tersedia.
  static SenderOutboundStatsSample? extractOutboundSample(
    List<StatsReport> reports,
  ) {
    Map<dynamic, dynamic>? remoteInboundVideo;
    double? availableOutgoingKbps;

    for (final report in reports) {
      if (report.type == 'remote-inbound-rtp') {
        final values = report.values;
        final kind = (values['kind'] ?? values['mediaType'])?.toString();
        if (kind == 'video') {
          remoteInboundVideo = values;
        }
      } else if (report.type == 'candidate-pair') {
        final values = report.values;
        final isSelected =
            values['selected'] == true ||
            values['nominated'] == true ||
            values['state']?.toString() == 'succeeded';
        if (isSelected && values['availableOutgoingBitrate'] != null) {
          final bps = _toDouble(values['availableOutgoingBitrate']);
          if (bps > 0) {
            availableOutgoingKbps = bps / 1000.0;
          }
        }
      }
    }

    if (remoteInboundVideo == null && availableOutgoingKbps == null) {
      return null;
    }

    final fractionLost = remoteInboundVideo != null
        ? _toDouble(remoteInboundVideo['fractionLost'])
        : 0.0;
    final rawRtt = remoteInboundVideo != null
        ? _toDouble(remoteInboundVideo['roundTripTime'])
        : 0.0;
    // Standar WebRTC melaporkan RTT dalam detik (mis. 0.25 -> 250 ms)
    final rttMs = rawRtt <= 10.0 ? rawRtt * 1000.0 : rawRtt;
    final rawJitter = remoteInboundVideo != null
        ? _toDouble(remoteInboundVideo['jitter'])
        : 0.0;
    final jitterMs = rawJitter <= 10.0 ? rawJitter * 1000.0 : rawJitter;

    return SenderOutboundStatsSample(
      fractionLost: fractionLost,
      rttMs: rttMs,
      jitterMs: jitterMs,
      availableOutgoingBitrateKbps: availableOutgoingKbps,
    );
  }

  static double _toDouble(dynamic v) {
    if (v is double) return v;
    if (v is int) return v.toDouble();
    if (v is String) return double.tryParse(v) ?? 0.0;
    return 0.0;
  }
}
