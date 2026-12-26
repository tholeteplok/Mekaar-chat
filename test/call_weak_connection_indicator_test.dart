import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/utils/call_connection_quality_evaluator.dart';

void main() {
  group('Tugas 2 — Fungsi murni CallConnectionQualityEvaluator (histeresis 2 sampel)', () {
    VideoInboundStatsSample makeSample({
      required int tSec,
      required int lost,
      required int recv,
      required int bytes,
      required double jitterMs,
    }) {
      return VideoInboundStatsSample(
        timestampMs: tSec * 1000,
        packetsLost: lost,
        packetsReceived: recv,
        bytesReceived: bytes,
        jitterMs: jitterMs,
      );
    }

    test('1 sampel buruk tidak memicu; 2 sampel buruk berurutan memicu lemah (loss > 5%, jitter > 50ms, bitrate < 150kbps)', () {
      // Uji ambang packet loss > 5%
      final lossEval = CallConnectionQualityEvaluator();
      expect(
        lossEval.evaluate(makeSample(tSec: 0, lost: 0, recv: 100, bytes: 100000, jitterMs: 10)),
        isFalse,
      );
      // Sampel buruk 1: loss = 10 / (10 + 90) = 10% (> 5%), bitrate sehat 400 kbps
      expect(
        lossEval.evaluate(makeSample(tSec: 2, lost: 10, recv: 190, bytes: 200000, jitterMs: 15)),
        isFalse,
      );
      // Sampel buruk 2: loss = 10 / 100 = 10% -> masuk lemah!
      expect(
        lossEval.evaluate(makeSample(tSec: 4, lost: 20, recv: 280, bytes: 300000, jitterMs: 15)),
        isTrue,
      );

      // Uji ambang jitter > 50ms
      final jitterEval = CallConnectionQualityEvaluator();
      jitterEval.evaluate(makeSample(tSec: 0, lost: 0, recv: 100, bytes: 100000, jitterMs: 10));
      expect(
        jitterEval.evaluate(makeSample(tSec: 2, lost: 0, recv: 200, bytes: 200000, jitterMs: 55)),
        isFalse,
      );
      expect(
        jitterEval.evaluate(makeSample(tSec: 4, lost: 0, recv: 300, bytes: 300000, jitterMs: 60)),
        isTrue,
      );

      // Uji adegan statis bitrate rendah (100 kbps) TANPA gejala kongesti -> TIDAK memicu lemah
      final staticEval = CallConnectionQualityEvaluator();
      staticEval.evaluate(makeSample(tSec: 0, lost: 0, recv: 100, bytes: 100000, jitterMs: 10));
      expect(
        staticEval.evaluate(makeSample(tSec: 2, lost: 0, recv: 200, bytes: 125000, jitterMs: 10)),
        isFalse,
      );
      expect(
        staticEval.evaluate(makeSample(tSec: 4, lost: 0, recv: 300, bytes: 150000, jitterMs: 10)),
        isFalse,
      );

      // Uji aliran benar-benar macet (< 35 kbps && deltaFramesDecoded == 0) -> memicu lemah
      final stallEval = CallConnectionQualityEvaluator();
      stallEval.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 10,
          bytesReceived: 10000,
          jitterMs: 5,
          framesDecoded: 20,
        ),
      );
      expect(
        stallEval.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 2000,
            packetsLost: 0,
            packetsReceived: 12,
            bytesReceived: 12000, // 8 kbps
            jitterMs: 5,
            framesDecoded: 20,
          ),
        ),
        isFalse,
      );
      expect(
        stallEval.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 4000,
            packetsLost: 0,
            packetsReceived: 14,
            bytesReceived: 14000, // 8 kbps
            jitterMs: 5,
            framesDecoded: 20,
          ),
        ),
        isTrue,
      );
    });

    test('zona histeresis tidak mengubah keadaan; 2 sampel baik berurutan memulihkan', () {
      final eval = CallConnectionQualityEvaluator();
      eval.evaluate(makeSample(tSec: 0, lost: 0, recv: 100, bytes: 100000, jitterMs: 10));
      eval.evaluate(makeSample(tSec: 2, lost: 0, recv: 200, bytes: 120000, jitterMs: 60));
      expect(
        eval.evaluate(makeSample(tSec: 4, lost: 0, recv: 300, bytes: 140000, jitterMs: 60)),
        isTrue,
      );

      // Zona histeresis (loss 3%, jitter 40ms, bitrate 200 kbps) -> tetap lemah!
      // 2s: deltaBytes 50000 -> 200 kbps, deltaLost 3, deltaRecv 97 -> 3%
      expect(
        eval.evaluate(makeSample(tSec: 6, lost: 3, recv: 397, bytes: 190000, jitterMs: 40)),
        isTrue,
      );

      // 1 sampel baik (loss 0%, jitter 15ms, bitrate 400 kbps = 100000 bytes/2s) -> belum pulih!
      expect(
        eval.evaluate(makeSample(tSec: 8, lost: 3, recv: 497, bytes: 290000, jitterMs: 15)),
        isTrue,
      );

      // Sampel baik ke-2 -> pulih!
      expect(
        eval.evaluate(makeSample(tSec: 10, lost: 3, recv: 597, bytes: 390000, jitterMs: 12)),
        isFalse,
      );

      // Reset mengosongkan riwayat
      eval.evaluate(makeSample(tSec: 12, lost: 10, recv: 600, bytes: 400000, jitterMs: 70));
      eval.reset();
      expect(eval.isWeak, isFalse);
    });

    test('extractVideoInboundSample membaca inbound-rtp video dan mengonversi jitter detik ke ms', () {
      final reports = [
        StatsReport('audio-1', 'inbound-rtp', 1700000000.0, {
          'kind': 'audio',
          'packetsLost': 50,
          'packetsReceived': 100,
          'bytesReceived': 5000,
          'jitter': 0.08,
        }),
        StatsReport('video-1', 'inbound-rtp', 1700000002.0, {
          'kind': 'video',
          'packetsLost': 4,
          'packetsReceived': 96,
          'bytesReceived': 120000,
          'jitter': 0.045,
        }),
      ];

      final sample = CallConnectionQualityEvaluator.extractVideoInboundSample(reports);
      expect(sample, isNotNull);
      expect(sample!.packetsLost, 4);
      expect(sample.packetsReceived, 96);
      expect(sample.bytesReceived, 120000);
      expect(sample.jitterMs, closeTo(45.0, 0.01));
    });

    test('ssrc_berubah_atau_counter_reset_tidak_memicu_koneksi_lemah', () {
      final eval = CallConnectionQualityEvaluator();
      // Baseline sehat pada SSRC 1001
      expect(
        eval.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 0,
            packetsLost: 0,
            packetsReceived: 100,
            bytesReceived: 100000,
            jitterMs: 10,
            ssrc: 1001,
          ),
        ),
        isFalse,
      );
      expect(
        eval.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 2000,
            packetsLost: 0,
            packetsReceived: 200,
            bytesReceived: 250000,
            jitterMs: 10,
            ssrc: 1001,
          ),
        ),
        isFalse,
      );

      // SSRC berganti pasca ICE restart -> re-baseline, bukan 0 kbps lemah
      expect(
        eval.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 4000,
            packetsLost: 0,
            packetsReceived: 5,
            bytesReceived: 5000,
            jitterMs: 10,
            ssrc: 2002,
          ),
        ),
        isFalse,
      );
      // Sampel kedua dengan SSRC yang sama turun lagi counter -> re-baseline lagi
      expect(
        eval.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 6000,
            packetsLost: 0,
            packetsReceived: 2,
            bytesReceived: 2000,
            jitterMs: 10,
            ssrc: 2002,
          ),
        ),
        isFalse,
      );

      // Ekstraksi ssrc dari StatsReport
      final extracted = CallConnectionQualityEvaluator.extractVideoInboundSample([
        StatsReport('v1', 'inbound-rtp', 1700000008.0, {
          'kind': 'video',
          'ssrc': 3003,
          'packetsLost': 0,
          'packetsReceived': 10,
          'bytesReceived': 10000,
          'jitter': 0.01,
        }),
      ]);
      expect(extracted?.ssrc, 3003);
    });
  });

  group('Tugas 2 — Widget & Guardrail Struktural Chip "Koneksi lemah"', () {
    testWidgets('CallWeakConnectionChip merender teks "Koneksi lemah" + Semantics liveRegion', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.darkTheme(),
          home: const Scaffold(
            body: Center(child: CallWeakConnectionChip()),
          ),
        ),
      );
      expect(find.byKey(const Key('call_weak_connection_chip')), findsOneWidget);
      expect(find.text('Koneksi lemah'), findsOneWidget);
      final semantics = tester.getSemantics(find.byType(CallWeakConnectionChip));
      expect(semantics.label, 'Koneksi lemah');
    });

    test('Struktural: getStats() hanya dipanggil 1 tempat di lib/ dan timer dibersihkan', () {
      final libDir = Directory('lib');
      final getStatsMatches = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is File && entity.path.endsWith('.dart')) {
          final content = entity.readAsStringSync();
          if (content.contains('.getStats(')) {
            getStatsMatches.add(entity.path.replaceAll('\\', '/'));
          }
        }
      }
      expect(getStatsMatches, ['lib/data/services/webrtc_signaling_service.dart']);

      final callScreen =
          File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(callScreen.contains('_statsPollTimer?.cancel()'), isTrue);
      expect(callScreen.contains('if (isVideoCall && isWeakConnection)'), isTrue);
    });
  });
}
