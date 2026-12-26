import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/features/chat/utils/call_connection_quality_evaluator.dart';
import 'package:mekaar_chat/features/chat/utils/call_receiver_quality_advisor.dart';
import 'package:mekaar_chat/features/chat/utils/call_sender_quality_controller.dart';

void main() {
  group('Evaluator anti false-positive (Opsi A)', () {
    test('statis 100 kbps sehat tidak lemah; pulih di bawah plafon 250 kbps; null frames aman; SSRC reset', () {
      final ev = CallConnectionQualityEvaluator();
      // Statis 100 kbps, loss 0, jitter 10, frames berjalan -> tetap false
      expect(
        ev.evaluate(const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 10,
          ssrc: 1,
          framesDecoded: 10,
        )),
        isFalse,
      );
      for (var i = 1; i <= 4; i++) {
        expect(
          ev.evaluate(VideoInboundStatsSample(
            timestampMs: i * 1000,
            packetsLost: 0,
            packetsReceived: 100 + i * 20,
            bytesReceived: 100000 + i * 12500, // 100 kbps
            jitterMs: 10,
            ssrc: 1,
            framesDecoded: 10 + i * 15,
          )),
          isFalse,
        );
      }

      // Lemah karena loss nyata lalu pulih pada bitrate 180 kbps (di bawah plafon 250 kbps)
      ev.evaluate(const VideoInboundStatsSample(
        timestampMs: 5000,
        packetsLost: 10,
        packetsReceived: 200,
        bytesReceived: 170000,
        jitterMs: 15,
        ssrc: 1,
        framesDecoded: 85,
      ));
      expect(
        ev.evaluate(const VideoInboundStatsSample(
          timestampMs: 6000,
          packetsLost: 20,
          packetsReceived: 220,
          bytesReceived: 192500,
          jitterMs: 15,
          ssrc: 1,
          framesDecoded: 100,
        )),
        isTrue,
      );
      // 2 sampel baik @ 180 kbps -> pulih!
      ev.evaluate(const VideoInboundStatsSample(
        timestampMs: 7000,
        packetsLost: 20,
        packetsReceived: 260,
        bytesReceived: 215000, // 180 kbps
        jitterMs: 12,
        ssrc: 1,
        framesDecoded: 118,
      ));
      expect(
        ev.evaluate(const VideoInboundStatsSample(
          timestampMs: 8000,
          packetsLost: 20,
          packetsReceived: 300,
          bytesReceived: 237500, // 180 kbps
          jitterMs: 12,
          ssrc: 1,
          framesDecoded: 136,
        )),
        isFalse,
      );

      // Platform tanpa framesDecoded (null) pada 100 kbps & paket masuk -> tidak false-positive
      final nullFramesEv = CallConnectionQualityEvaluator();
      nullFramesEv.evaluate(const VideoInboundStatsSample(
        timestampMs: 0,
        packetsLost: 0,
        packetsReceived: 50,
        bytesReceived: 50000,
        jitterMs: 10,
        ssrc: 2,
      ));
      expect(
        nullFramesEv.evaluate(const VideoInboundStatsSample(
          timestampMs: 2000,
          packetsLost: 0,
          packetsReceived: 70,
          bytesReceived: 75000, // 100 kbps
          jitterMs: 10,
          ssrc: 2,
        )),
        isFalse,
      );
      expect(
        nullFramesEv.evaluate(const VideoInboundStatsSample(
          timestampMs: 4000,
          packetsLost: 0,
          packetsReceived: 90,
          bytesReceived: 100000, // 100 kbps
          jitterMs: 10,
          ssrc: 2,
        )),
        isFalse,
      );

      // SSRC reset tidak memicu lemah
      expect(
        nullFramesEv.evaluate(const VideoInboundStatsSample(
          timestampMs: 5000,
          packetsLost: 0,
          packetsReceived: 1,
          bytesReceived: 500,
          jitterMs: 5,
          ssrc: 99,
        )),
        isFalse,
      );
    });
  });

  group('Advisor anti false-positive & label refresh hemat data', () {
    test('rendah sehat tidak meminta; hemat data refresh 5 detik berlabel receiver_data_saver', () {
      var now = DateTime.utc(2026, 12, 26, 14, 0, 0);
      final advisor = CallReceiverQualityAdvisor(clock: () => now);
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 50,
          bytesReceived: 50000,
          jitterMs: 10,
          framesDecoded: 10,
        ),
        dataSaverEnabled: false,
      );
      // 100 kbps sehat selama 2 sampel -> null
      for (var i = 1; i <= 2; i++) {
        now = now.add(const Duration(seconds: 1));
        expect(
          advisor.evaluate(
            VideoInboundStatsSample(
              timestampMs: i * 1000,
              packetsLost: 0,
              packetsReceived: 50 + i * 20,
              bytesReceived: 50000 + i * 12500,
              jitterMs: 10,
              framesDecoded: 10 + i * 15,
            ),
            dataSaverEnabled: false,
          ),
          isNull,
        );
      }

      // Hemat data aktif + loss moderat 3% + bitrate 180 kbps -> refresh 250 berlabel receiver_data_saver
      final dsAdvisor = CallReceiverQualityAdvisor(clock: () => now);
      final initialDs = dsAdvisor.buildImmediateDataSaverRequest();
      expect(initialDs.reason, 'receiver_data_saver');
      expect(initialDs.maxBitrateKbps, 250);

      now = now.add(const Duration(seconds: 1));
      dsAdvisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 1000,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 12,
          framesDecoded: 20,
        ),
        dataSaverEnabled: true,
      );
      // 2 detik sejak initialDs (< 5 detik interval refresh data saver) -> ditahan
      now = now.add(const Duration(seconds: 1));
      dsAdvisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 2000,
          packetsLost: 3,
          packetsReceived: 197,
          bytesReceived: 122500, // 180 kbps, loss 3%
          jitterMs: 12,
          framesDecoded: 35,
        ),
        dataSaverEnabled: true,
      );
      now = now.add(const Duration(seconds: 1));
      expect(
        dsAdvisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 3000,
            packetsLost: 6,
            packetsReceived: 294,
            bytesReceived: 145000, // 180 kbps, loss 3%
            jitterMs: 12,
            framesDecoded: 50,
          ),
          dataSaverEnabled: true,
        ),
        isNull,
      );
      // Setelah >= 5 detik -> terkirim dengan label receiver_data_saver
      now = now.add(const Duration(seconds: 3));
      final refresh = dsAdvisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 6000,
          packetsLost: 9,
          packetsReceived: 391,
          bytesReceived: 212500,
          jitterMs: 12,
          framesDecoded: 95,
        ),
        dataSaverEnabled: true,
      );
      expect(refresh?.reason, 'receiver_data_saver');
      expect(refresh?.maxBitrateKbps, 250);
    });
  });

  group('Controller Opsi A & RTCP null safety', () {
    test('extractOutboundSample membedakan field RTCP null vs 0.0', () {
      final sample = CallSenderQualityController.extractOutboundSample([
        StatsReport('r-v', 'remote-inbound-rtp', 1000, {
          'kind': 'video',
          // fractionLost & roundTripTime sengaja tidak ada
        }),
        StatsReport('cp', 'candidate-pair', 1000, {
          'nominated': true,
          'state': 'succeeded',
          'currentRoundTripTime': 0.05,
        }),
      ]);
      expect(sample, isNotNull);
      expect(sample!.hasVideoRemoteFeedback, isFalse);
      expect(sample.fractionLost, isNull);
      expect(sample.rttMs, isNull);
      expect(sample.candidatePairRttMs, closeTo(50, 0.1));
    });

    test('pemulihan jeda tidak terblokir avail rendah/null & tidak langsung jeda lagi', () {
      var now = DateTime.utc(2026, 12, 26, 14, 10, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: 6,
        clock: () => now,
      );
      // Masuk jeda karena kongesti nyata
      for (var i = 0; i < 2; i++) {
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.1,
            rttMs: 550,
            availableOutgoingBitrateKbps: 100,
          ),
        );
      }
      expect(ctrl.isPaused, isTrue);

      // Lewati cooldown 10 detik, 3 sampel sehat dengan avail < 180 (mic bisu) -> pulih!
      now = now.add(const Duration(seconds: 11));
      for (var i = 0; i < 3; i++) {
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: null,
            rttMs: null,
            audioFractionLost: 0.0,
            audioRttMs: 40,
            candidatePairRttMs: 40,
            availableOutgoingBitrateKbps: 90,
          ),
        );
      }
      expect(ctrl.isPaused, isFalse);
      expect(ctrl.currentLevel, CallSenderQualityController.lowestActiveLevel);

      // Sampel berikutnya dengan avail 90 TANPA kongesti tidak menjatuhkan kembali ke jeda
      ctrl.evaluate(
        const SenderOutboundStatsSample(
          fractionLost: 0.0,
          rttMs: 40,
          jitterMs: 5,
          availableOutgoingBitrateKbps: 90,
        ),
      );
      expect(ctrl.isPaused, isFalse);
      expect(ctrl.currentLevel, CallSenderQualityController.lowestActiveLevel);

      // Setelah 4 sampel RTCP sehat & cooldown 6 dtk -> naik bertahap walau avail rendah
      now = now.add(const Duration(seconds: 7));
      for (var i = 0; i < 4; i++) {
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 40,
            jitterMs: 5,
            availableOutgoingBitrateKbps: 90,
          ),
        );
      }
      expect(ctrl.currentLevel, 5);
    });

    test('Struktural: tidak ada bitrate rendah tanpa gerbang gejala di evaluator/advisor', () {
      final evalSrc = File(
        'lib/features/chat/utils/call_connection_quality_evaluator.dart',
      ).readAsStringSync();
      final advSrc = File(
        'lib/features/chat/utils/call_receiver_quality_advisor.dart',
      ).readAsStringSync();
      expect(evalSrc.contains('bitrateKbps < 150.0'), isFalse);
      expect(evalSrc.contains('bitrateKbps >= 300.0'), isFalse);
      expect(evalSrc.contains('isStalled'), isTrue);
      expect(advSrc.contains('hasAnyCongestionSymptom && bitrateKbps < 120.0'), isTrue);
      expect(advSrc.contains('hasAnyCongestionSymptom && bitrateKbps < 220.0'), isTrue);
    });
  });
}
