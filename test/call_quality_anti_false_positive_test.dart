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

  group('Amendemen panggilan 26 Des 2026 (unit, interleaving, struktural)', () {
    test('regresi_anti_osilasi_avail_rendah_rtcp_sehat', () {
      var now = DateTime.utc(2026, 12, 26, 15, 0, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: 5,
        clock: () => now,
      );
      const healthyLowAvail = SenderOutboundStatsSample(
        fractionLost: 0.0,
        rttMs: 60,
        jitterMs: 10,
        availableOutgoingBitrateKbps: 120,
      );

      // 4 sampel sehat-valid + cooldown 6 dtk -> naik 5 -> 4
      now = now.add(const Duration(seconds: 7));
      for (var i = 0; i < 4; i++) {
        ctrl.evaluate(healthyLowAvail);
      }
      expect(ctrl.currentLevel, 4);

      // Sampel berikutnya tetap avail 120 & RTCP sehat-valid -> TIDAK turun balik ke 5
      expect(ctrl.evaluate(healthyLowAvail), 4);

      // Lanjut 3 sampel lagi -> naik 4 -> 3
      for (var i = 0; i < 3; i++) {
        ctrl.evaluate(healthyLowAvail);
      }
      expect(ctrl.currentLevel, 3);
    });

    test('jitter_absen_dan_audioRtt_0_bukan_sinyal_sehat', () {
      var now = DateTime.utc(2026, 12, 26, 15, 10, 0);
      final extracted = CallSenderQualityController.extractOutboundSample([
        StatsReport('r-v', 'remote-inbound-rtp', 1000, {
          'kind': 'video',
          'fractionLost': 0.0,
          'roundTripTime': 0.05,
          // jitter sengaja absen -> null
        }),
        StatsReport('r-a', 'remote-inbound-rtp', 1000, {
          'kind': 'audio',
          'roundTripTime': 0.0, // 0 bukan sinyal sehat
        }),
      ])!;
      expect(extracted.hasVideoRemoteFeedback, isTrue);
      expect(extracted.jitterMs, isNull);
      expect(extracted.audioRttMs, isNull);

      // Jitter absen + loss/RTT sehat + avail rendah -> turun berbatas level 5 & tidak bisa naik
      final ctrl = CallSenderQualityController(clock: () => now);
      expect(
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 50,
            jitterMs: null,
            availableOutgoingBitrateKbps: 120,
          ),
        ),
        CallSenderQualityController.appLimitedAvailFloorLevel,
      );
      now = now.add(const Duration(seconds: 7));
      for (var i = 0; i < 6; i++) {
        expect(
          ctrl.evaluate(
            const SenderOutboundStatsSample(
              fractionLost: 0.0,
              rttMs: 50,
              jitterMs: null,
              availableOutgoingBitrateKbps: 2000,
            ),
          ),
          CallSenderQualityController.appLimitedAvailFloorLevel,
        );
      }

      // Jitter absen + loss nyata -> tetap degradasi (6 -> 7)
      final lossCtrl = CallSenderQualityController(clock: () => now);
      expect(
        lossCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.10,
            rttMs: 50,
            jitterMs: null,
            availableOutgoingBitrateKbps: 120,
          ),
        ),
        CallSenderQualityController.lowestActiveLevel,
      );
      expect(
        lossCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.10,
            rttMs: 50,
            jitterMs: null,
            availableOutgoingBitrateKbps: 120,
          ),
        ),
        CallSenderQualityController.pausedLevel,
      );

      // audioRttMs 0 tidak memulihkan jeda
      now = now.add(const Duration(seconds: 11));
      for (var i = 0; i < 4; i++) {
        lossCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: null,
            rttMs: null,
            audioRttMs: 0,
          ),
        );
      }
      expect(lossCtrl.isPaused, isTrue);
    });

    test('tanpa_rtcp_video_naik_maks_level_5_atau_headroom_avail', () {
      var now = DateTime.utc(2026, 12, 26, 15, 20, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: 6,
        clock: () => now,
      );
      const liveOnlyNoHeadroom = SenderOutboundStatsSample(
        fractionLost: null,
        rttMs: null,
        audioFractionLost: 0.0,
        audioRttMs: 50,
        availableOutgoingBitrateKbps: 120,
      );
      now = now.add(const Duration(seconds: 7));
      for (var i = 0; i < 4; i++) {
        ctrl.evaluate(liveOnlyNoHeadroom);
      }
      expect(ctrl.currentLevel, 5); // 6 -> 5

      // Tanpa RTCP & tanpa headroom avail: berhenti di Level 5 (tidak naik 5 -> 4)
      now = now.add(const Duration(seconds: 7));
      for (var i = 0; i < 6; i++) {
        expect(ctrl.evaluate(liveOnlyNoHeadroom), 5);
      }

      // Dengan headroom avail cukup -> naik melewati 5 (5 -> 4)
      for (var i = 0; i < 4; i++) {
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: null,
            rttMs: null,
            audioFractionLost: 0.0,
            audioRttMs: 50,
            availableOutgoingBitrateKbps: 1500,
          ),
        );
      }
      expect(ctrl.currentLevel, 4);

      // RTCP hadir tetapi loss 3% + avail besar -> TIDAK naik
      final presentBadCtrl = CallSenderQualityController(
        initialLevel: 5,
        clock: () => now,
      );
      now = now.add(const Duration(seconds: 7));
      for (var i = 0; i < 6; i++) {
        expect(
          presentBadCtrl.evaluate(
            const SenderOutboundStatsSample(
              fractionLost: 0.03,
              rttMs: 80,
              jitterMs: 10,
              availableOutgoingBitrateKbps: 2500,
            ),
          ),
          5,
        );
      }
    });

    test('advisor_relabel_hemat_data_hanya_receiver_low_bitrate', () {
      var now = DateTime.utc(2026, 12, 26, 15, 30, 0);
      final advisor = CallReceiverQualityAdvisor(clock: () => now);
      advisor.buildImmediateDataSaverRequest();

      // Baseline
      now = now.add(const Duration(seconds: 1));
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 1000,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 10,
          framesDecoded: 10,
        ),
        dataSaverEnabled: true,
      );

      // 2 sampel loss nyata > 5% (plafon 250) -> tetap 'receiver_loss' pada interval 2 dtk!
      now = now.add(const Duration(seconds: 1));
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 2000,
          packetsLost: 6,
          packetsReceived: 194,
          bytesReceived: 150000,
          jitterMs: 10,
          framesDecoded: 30,
        ),
        dataSaverEnabled: true,
      );
      now = now.add(const Duration(seconds: 1)); // total 3 dtk >= 2 dtk (< 5 dtk)
      final lossReq = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 3000,
          packetsLost: 12,
          packetsReceived: 288,
          bytesReceived: 200000,
          jitterMs: 10,
          framesDecoded: 50,
        ),
        dataSaverEnabled: true,
      );
      expect(lossReq?.reason, 'receiver_loss');
      expect(lossReq?.maxBitrateKbps, 250);

      // 2 sampel jitter nyata > 65ms (plafon 250) -> tetap 'receiver_jitter' pada interval 2 dtk!
      now = now.add(const Duration(seconds: 1));
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 4000,
          packetsLost: 12,
          packetsReceived: 388,
          bytesReceived: 250000,
          jitterMs: 70,
          framesDecoded: 70,
        ),
        dataSaverEnabled: true,
      );
      now = now.add(const Duration(seconds: 1)); // total 2 dtk sejak lossReq
      final jitterReq = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 5000,
          packetsLost: 12,
          packetsReceived: 488,
          bytesReceived: 300000,
          jitterMs: 70,
          framesDecoded: 90,
        ),
        dataSaverEnabled: true,
      );
      expect(jitterReq?.reason, 'receiver_jitter');
      expect(jitterReq?.maxBitrateKbps, 250);
    });

    test('Struktural kriteria mesin amendemen panggilan', () {
      // 1. Grep `jitterMs = 0.0` di seluruh lib/ == 0
      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();
      for (final f in libFiles) {
        final content = f.readAsStringSync();
        expect(
          content.contains('jitterMs = 0.0'),
          isFalse,
          reason: 'Ditemukan jitterMs = 0.0 di ${f.path}',
        );
      }

      // 2. Field jitterMs bertipe double? & predikat tunggal isVideoRtcpHealthy
      final ctrlSrc = File(
        'lib/features/chat/utils/call_sender_quality_controller.dart',
      ).readAsStringSync();
      expect(ctrlSrc.contains('final double? jitterMs;'), isTrue);
      expect(ctrlSrc.contains('static bool isVideoRtcpHealthy('), isTrue);
      expect(
        RegExp(r'isVideoRtcpHealthy').allMatches(ctrlSrc).length,
        greaterThanOrEqualTo(2),
      );
      expect(
        RegExp(r'jitterMs!\s*<\s*35\.0').allMatches(ctrlSrc).length,
        1,
      );

      // 3. Relabel advisor memeriksa reason == 'receiver_low_bitrate'
      final advSrc = File(
        'lib/features/chat/utils/call_receiver_quality_advisor.dart',
      ).readAsStringSync();
      expect(
        advSrc.contains("candidate.reason == 'receiver_low_bitrate'"),
        isTrue,
      );
    });
  });

  group('Regresi timeline v2-v2 27 Des 2026', () {
    test('dedup_rtcp_stale_500ms_tidak_memicu_l6_ke_l7', () {
      var now = DateTime.utc(2026, 12, 27, 0, 10, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: CallSenderQualityController.lowestActiveLevel,
        clock: () => now,
      );
      // 1 laporan RTCP dengan timestamp sama dibaca berulang 4x pada polling 500ms
      const staleSevere = SenderOutboundStatsSample(
        fractionLost: 0.2,
        rttMs: 550,
        jitterMs: 25,
        availableOutgoingBitrateKbps: 150,
        videoRemoteTimestampMs: 1700000059000,
      );
      for (var i = 0; i < 4; i++) {
        now = now.add(const Duration(milliseconds: 500));
        expect(
          ctrl.evaluate(staleSevere),
          CallSenderQualityController.lowestActiveLevel,
        );
      }
      expect(ctrl.isPaused, isFalse);

      // Laporan RTCP BARU (timestamp berbeda) baru dihitung sebagai sampel ke-2 -> L7
      now = now.add(const Duration(seconds: 1));
      expect(
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.2,
            rttMs: 550,
            jitterMs: 25,
            availableOutgoingBitrateKbps: 150,
            videoRemoteTimestampMs: 1700000060500,
          ),
        ),
        CallSenderQualityController.pausedLevel,
      );
    });

    test('l6_tidak_jeda_ke_l7_saat_kapasitas_sehat_580kbps_rtt_46ms', () {
      var now = DateTime.utc(2026, 12, 27, 0, 12, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: CallSenderQualityController.lowestActiveLevel,
        clock: () => now,
      );
      // 5 laporan RTCP berbeda dengan loss 8% (1 paket di 80 kbps), tapi RTT 46ms & avail 580.9 kbps
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(seconds: 1));
        expect(
          ctrl.evaluate(
            SenderOutboundStatsSample(
              fractionLost: 0.08,
              rttMs: 46,
              jitterMs: 12,
              availableOutgoingBitrateKbps: 580.9,
              videoRemoteTimestampMs: 1700000050000 + i * 1000,
            ),
          ),
          CallSenderQualityController.lowestActiveLevel,
        );
      }
      expect(ctrl.isPaused, isFalse);
    });

    test('double_penalty_t10s_diredam_setelah_remote_request', () {
      var now = DateTime.utc(2026, 12, 27, 0, 14, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: 1,
        clock: () => now,
      );
      final next = ctrl.applyRemoteQualityRequest(
        const CallVideoQualityRequest(
          maxBitrateKbps: 250,
          maxFramerate: 18,
          ttlMs: 10000,
          reason: 'receiver_jitter',
        ),
      );
      expect(next, 4);

      // Selama masa tenang 4 detik pasca remote_request, jitter sedang tidak langsung menurunkan L4->L5
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(seconds: 1));
        expect(
          ctrl.evaluate(
            SenderOutboundStatsSample(
              fractionLost: 0.0,
              rttMs: 46,
              jitterMs: 75,
              availableOutgoingBitrateKbps: 500,
              videoRemoteTimestampMs: 1700000010000 + i * 1000,
            ),
          ),
          4,
        );
      }
    });

    test('zona_jitter_35_60ms_tidak_turun_bitrate_cap_t25s', () {
      var now = DateTime.utc(2026, 12, 27, 0, 16, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: 4,
        clock: () => now,
      );
      // Jitter 45 ms (di antara 35..60 ms) + avail rendah sementara -> tetap Level 4
      expect(
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 46,
            jitterMs: 45,
            availableOutgoingBitrateKbps: 180,
          ),
        ),
        4,
      );
    });

    test('freeze_reconfig_tanpa_loss_t51s_tidak_tembak_80kbps', () {
      var now = DateTime.utc(2026, 12, 27, 0, 18, 0);
      final advisor = CallReceiverQualityAdvisor(clock: () => now);
      // Baseline
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 10,
          freezeCount: 0,
          totalFreezesDurationSec: 0.0,
          framesDecoded: 10,
        ),
        dataSaverEnabled: false,
      );
      // Lewati startup grace 4 detik
      now = now.add(const Duration(seconds: 5));
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 5000,
          packetsLost: 0,
          packetsReceived: 300,
          bytesReceived: 200000,
          jitterMs: 12,
          freezeCount: 0,
          totalFreezesDurationSec: 0.0,
          framesDecoded: 80,
        ),
        dataSaverEnabled: false,
      );

      // 1 freeze reconfig bersih (loss 0, jitter 12 ms, durasi 0.4s) -> null!
      now = now.add(const Duration(seconds: 1));
      expect(
        advisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 6000,
            packetsLost: 0,
            packetsReceived: 320,
            bytesReceived: 210000, // 80 kbps
            jitterMs: 12,
            freezeCount: 1,
            totalFreezesDurationSec: 0.4,
            framesDecoded: 90,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );

      // Freeze bersih ke-2 berurutan -> moderat 250 kbps (L4), bukan 80 kbps (L6)!
      now = now.add(const Duration(seconds: 1));
      final req = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 7000,
          packetsLost: 0,
          packetsReceived: 340,
          bytesReceived: 220000, // 80 kbps
          jitterMs: 12,
          freezeCount: 2,
          totalFreezesDurationSec: 0.8,
          framesDecoded: 100,
        ),
        dataSaverEnabled: false,
      );
      expect(req?.reason, 'receiver_freeze');
      expect(req?.maxBitrateKbps, CallReceiverQualityAdvisor.dataSaverMaxBitrateKbps);
    });
  });

  group('Regresi diagnostik TURN 2 Jan 2027 (Paket A+B)', () {
    test('post_climb_grace_putus_deadlock_l5_l4_app_limited_303kbps', () {
      var now = DateTime.utc(2027, 1, 2, 16, 50, 0);
      final ctrl = CallSenderQualityController(
        initialLevel: 5,
        clock: () => now,
      );
      const healthy = SenderOutboundStatsSample(
        fractionLost: 0.0,
        rttMs: 47.0,
        jitterMs: 12.0,
        availableOutgoingBitrateKbps: 303.2,
      );

      // Naik L5 -> L4 setelah cooldown 6 dtk + 4 sampel sehat
      now = now.add(const Duration(seconds: 7));
      for (var i = 0; i < 4; i++) {
        ctrl.evaluate(healthy);
      }
      expect(ctrl.currentLevel, 4);

      // Segera setelah naik: kondisi persis log diagnostik TURN (loss 3.5%, RTT 47.1, jitter 21.6, avail 303.2) -> tetap L4
      now = now.add(const Duration(seconds: 1));
      expect(
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.035,
            rttMs: 47.1,
            jitterMs: 21.6,
            availableOutgoingBitrateKbps: 303.2,
          ),
        ),
        4,
      );

      // Di dalam masa postClimbAvailGrace (5 dtk), bahkan saat jitter absen (non-kongesti) tidak langsung ditembak balik ke L5
      now = now.add(const Duration(seconds: 1));
      expect(
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.035,
            rttMs: 47.1,
            jitterMs: null,
            availableOutgoingBitrateKbps: 303.2,
          ),
        ),
        4,
      );

      // Kongesti nyata (loss 8%) selama postClimbAvailGrace tetap langsung menurunkan tingkat
      now = now.add(const Duration(milliseconds: 500));
      expect(
        ctrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.08,
            rttMs: 47.1,
            jitterMs: 21.6,
            availableOutgoingBitrateKbps: 303.2,
          ),
        ),
        5,
      );
    });

    test('freeze_turn_loss_3_5_persen_tidak_terjun_ke_140_atau_80kbps', () {
      var now = DateTime.utc(2027, 1, 2, 16, 51, 0);
      final advisor = CallReceiverQualityAdvisor(clock: () => now);
      // Baseline & lewati startup grace 4 dtk
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 12,
          freezeCount: 0,
          totalFreezesDurationSec: 0.0,
          framesDecoded: 10,
        ),
        dataSaverEnabled: false,
      );
      now = now.add(const Duration(seconds: 5));
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 5000,
          packetsLost: 0,
          packetsReceived: 500,
          bytesReceived: 662500, // 900 kbps
          jitterMs: 15,
          freezeCount: 0,
          totalFreezesDurationSec: 0.0,
          framesDecoded: 150,
        ),
        dataSaverEnabled: false,
      );

      // 1 freeze 0.3s dengan loss 3.5% (khas TURN) pada jitter 21.6ms -> null (bukan badai jaringan)
      now = now.add(const Duration(seconds: 1));
      expect(
        advisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 6000,
            packetsLost: 7,
            packetsReceived: 693, // 7/200 = 3.5%
            bytesReceived: 775000, // 900 kbps
            jitterMs: 21.6,
            freezeCount: 1,
            totalFreezesDurationSec: 0.3,
            framesDecoded: 170,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );

      // Freeze jaringan nyata (loss 6%, jitter 70ms) di bitrate 600 kbps -> turun bertahap ke 400 kbps (bukan 140)
      now = now.add(const Duration(seconds: 1));
      final stepped = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 7000,
          packetsLost: 19,
          packetsReceived: 881, // 12/200 = 6%
          bytesReceived: 850000, // 600 kbps
          jitterMs: 70,
          freezeCount: 2,
          totalFreezesDurationSec: 0.7,
          framesDecoded: 190,
        ),
        dataSaverEnabled: false,
      );
      expect(stepped?.reason, 'receiver_freeze');
      expect(stepped?.maxBitrateKbps, 400);

      // 1 dtk kemudian (dalam postFreezeEscalationGrace 3 dtk), freeze susulan di 140 kbps tidak membypass throttle ke 80 kbps
      now = now.add(const Duration(seconds: 1));
      expect(
        advisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 8000,
            packetsLost: 31,
            packetsReceived: 1069, // 12/200 = 6%
            bytesReceived: 867500, // 140 kbps
            jitterMs: 70,
            freezeCount: 3,
            totalFreezesDurationSec: 1.1,
            framesDecoded: 205,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );
    });

    test('freeze_jaringan_nyata_tetap_turun_bertahap_dan_kongesti_berat_tetap_terlindungi', () {
      var now = DateTime.utc(2027, 1, 2, 16, 52, 0);
      final advisor = CallReceiverQualityAdvisor(clock: () => now);
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 12,
          freezeCount: 0,
          totalFreezesDurationSec: 0.0,
          framesDecoded: 10,
        ),
        dataSaverEnabled: false,
      );
      now = now.add(const Duration(seconds: 5));
      advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 5000,
          packetsLost: 0,
          packetsReceived: 300,
          bytesReceived: 350000,
          jitterMs: 20,
          freezeCount: 0,
          totalFreezesDurationSec: 0.0,
          framesDecoded: 120,
        ),
        dataSaverEnabled: false,
      );

      // Freeze berat (loss 10%, jitter 110ms) di 400 kbps -> 140 kbps
      now = now.add(const Duration(seconds: 1));
      final heavy = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 6000,
          packetsLost: 20,
          packetsReceived: 480, // 10%
          bytesReceived: 400000, // 400 kbps
          jitterMs: 110,
          freezeCount: 1,
          totalFreezesDurationSec: 0.5,
          framesDecoded: 135,
        ),
        dataSaverEnabled: false,
      );
      expect(heavy?.reason, 'receiver_freeze');
      expect(heavy?.maxBitrateKbps, 140);

      // Loss ekstrem (> 15%) pada bitrate < 180 kbps tetap segera melindungi ke 80 kbps meski dalam grace
      now = now.add(const Duration(seconds: 1));
      final extreme = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 7000,
          packetsLost: 56,
          packetsReceived: 644, // 36/200 = 18%
          bytesReceived: 415000, // 120 kbps
          jitterMs: 110,
          freezeCount: 2,
          totalFreezesDurationSec: 1.0,
          framesDecoded: 145,
        ),
        dataSaverEnabled: false,
      );
      expect(extreme?.reason, 'receiver_freeze');
      expect(extreme?.maxBitrateKbps, 80);
    });
  });
}
