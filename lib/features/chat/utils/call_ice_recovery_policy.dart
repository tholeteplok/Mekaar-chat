import 'package:flutter_webrtc/flutter_webrtc.dart';

/// Detektor murni berhentinya aliran media masuk (`inbound-rtp`) selama
/// kondisi ICE `disconnected` menunggu jendela grace.
///
/// Menganggap media berhenti (*stalled*) hanya bila **seluruh** track inbound
/// aktif (audio dan video) yang teramati tidak mengalami penambahan
/// `bytesReceived` maupun `packetsReceived` selama minimal
/// [minConsecutiveStallSamples] sampel berturut-turut. Bila video dijeda
/// tetapi audio tetap mengalir, hasilnya selalu `false`.
class CallMediaStallDetector {
  static const int defaultMinConsecutiveStallSamples = 2;

  final int _minConsecutiveStallSamples;
  Map<String, ({int bytes, int packets})> _prevByTrack =
      <String, ({int bytes, int packets})>{};
  int _consecutiveStallSamples = 0;

  CallMediaStallDetector({
    int minConsecutiveStallSamples = defaultMinConsecutiveStallSamples,
  }) : _minConsecutiveStallSamples = minConsecutiveStallSamples < 1
           ? 1
           : minConsecutiveStallSamples;

  int get consecutiveStallSamples => _consecutiveStallSamples;

  void reset() {
    _prevByTrack = <String, ({int bytes, int packets})>{};
    _consecutiveStallSamples = 0;
  }

  /// Mengevaluasi laporan [StatsReport] dari titik `getStats()` tunggal.
  /// Mengembalikan `true` hanya bila seluruh jalur media inbound yang sama
  /// berhenti bergerak selama minimal [minConsecutiveStallSamples] kali.
  bool evaluate(List<StatsReport> reports) {
    final current = _extractInboundTrackCounters(reports);
    if (current.isEmpty) {
      return false;
    }
    if (_prevByTrack.isEmpty) {
      _prevByTrack = current;
      _consecutiveStallSamples = 0;
      return false;
    }

    var commonTrackCount = 0;
    var anyRegressed = false;
    var anyProgressed = false;

    for (final entry in current.entries) {
      final prev = _prevByTrack[entry.key];
      if (prev == null) continue;
      commonTrackCount++;
      if (entry.value.bytes < prev.bytes ||
          entry.value.packets < prev.packets) {
        anyRegressed = true;
        break;
      }
      if (entry.value.bytes > prev.bytes ||
          entry.value.packets > prev.packets) {
        anyProgressed = true;
      }
    }

    _prevByTrack = current;

    if (commonTrackCount == 0 || anyRegressed || anyProgressed) {
      _consecutiveStallSamples = 0;
      return false;
    }

    _consecutiveStallSamples++;
    return _consecutiveStallSamples >= _minConsecutiveStallSamples;
  }

  static Map<String, ({int bytes, int packets})> _extractInboundTrackCounters(
    List<StatsReport> reports,
  ) {
    final result = <String, ({int bytes, int packets})>{};
    for (final report in reports) {
      if (report.type != 'inbound-rtp') continue;
      final values = report.values;
      final kind = (values['kind'] ?? values['mediaType'])
          ?.toString()
          .trim()
          .toLowerCase();
      if (kind != 'audio' && kind != 'video') continue;
      final bytes = _toNonNegativeInt(values['bytesReceived']);
      final packets = _toNonNegativeInt(values['packetsReceived']);
      if (bytes == null && packets == null) continue;
      final ssrc = values['ssrc']?.toString().trim();
      final key = (ssrc != null && ssrc.isNotEmpty)
          ? '$kind:$ssrc'
          : '$kind:${report.id}';
      result[key] = (bytes: bytes ?? 0, packets: packets ?? 0);
    }
    return result;
  }

  static int? _toNonNegativeInt(dynamic raw) {
    if (raw == null) return null;
    if (raw is int) return raw < 0 ? null : raw;
    if (raw is num) {
      if (!raw.isFinite || raw < 0) return null;
      return raw.toInt();
    }
    if (raw is String) {
      final parsed = num.tryParse(raw.trim());
      if (parsed == null || !parsed.isFinite || parsed < 0) return null;
      return parsed.toInt();
    }
    return null;
  }
}
