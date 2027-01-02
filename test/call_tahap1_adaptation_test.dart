import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/utils/call_connection_quality_evaluator.dart';
import 'package:mekaar_chat/features/chat/utils/call_sender_quality_controller.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeTrack extends Fake implements MediaStreamTrack {
  @override
  final String? kind;

  @override
  bool enabled = true;

  _FakeTrack(this.kind);
}

class _FakeRtpSender extends Fake implements RTCRtpSender {
  @override
  final MediaStreamTrack? track;

  @override
  RTCRtpParameters parameters;

  int setParametersCalls = 0;
  int activeInFlightSetParameters = 0;
  int maxConcurrentSetParameters = 0;
  Future<void> Function()? onSetParameters;
  final List<int?> recordedMaxBitrates = [];

  _FakeRtpSender(this.track, this.parameters);

  @override
  Future<bool> setParameters(RTCRtpParameters parameters) async {
    setParametersCalls++;
    activeInFlightSetParameters++;
    if (activeInFlightSetParameters > maxConcurrentSetParameters) {
      maxConcurrentSetParameters = activeInFlightSetParameters;
    }
    try {
      if (onSetParameters != null) {
        await onSetParameters!();
      }
      final map = parameters.toMap();
      final encodings = map['encodings'] as List<dynamic>;
      final first = encodings.first as Map<String, dynamic>;
      recordedMaxBitrates.add(first['maxBitrate'] as int?);
      this.parameters = parameters;
      return true;
    } finally {
      activeInFlightSetParameters--;
    }
  }
}

class _FakePeerConnection extends Fake implements RTCPeerConnection {
  final List<RTCRtpSender> _senders;
  final Completer<List<StatsReport>>? pendingStatsCompleter;

  _FakePeerConnection(this._senders, {this.pendingStatsCompleter});

  @override
  Future<List<RTCRtpSender>> getSenders() async => _senders;

  @override
  Future<List<StatsReport>> getStats([MediaStreamTrack? track]) async {
    if (pendingStatsCompleter != null) {
      return pendingStatsCompleter!.future;
    }
    return const [];
  }

  @override
  Future<void> restartIce() async {}

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async =>
      RTCSessionDescription('v=0\no=- 1 2 IN IP4 127.0.0.1\n', 'offer');

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}

class _FakeSupabaseClient extends SupabaseClient {
  _FakeSupabaseClient()
    : super(
        'https://example.supabase.co',
        'anon-test-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );

  @override
  Future<String> removeChannel(RealtimeChannel channel) async => 'ok';
}

void main() {
  group('Tahap 1 — Matriks Keputusan & Tangga Halus', () {
    test('panggilan_video_turun_cepat_saat_bitrate_tersedia_runtuh', () {
      var now = DateTime.utc(2026, 12, 25, 10, 0, 0);
      final controller = CallSenderQualityController(clock: () => now);

      expect(controller.currentLevel, 0);
      // Varian sehat-valid (dengan jitterMs sehat eksplisit): avail rendah (140/120) tetap Level 0
      final healthyCtrl = CallSenderQualityController(clock: () => now);
      expect(
        healthyCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 90,
            jitterMs: 10.0,
            availableOutgoingBitrateKbps: 140,
          ),
        ),
        0,
      );
      expect(
        healthyCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 90,
            jitterMs: 10.0,
            availableOutgoingBitrateKbps: 120,
          ),
        ),
        0,
      );

      // Varian tidak-sehat-tanpa-kongesti (jitter absen atau RTT tinggi sedang): berhenti di Level 5 (140 kbps)
      final unhealthyCtrl = CallSenderQualityController(clock: () => now);
      expect(
        unhealthyCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.03,
            rttMs: 90,
            jitterMs: null,
            availableOutgoingBitrateKbps: 140,
          ),
        ),
        CallSenderQualityController.appLimitedAvailFloorLevel,
      );
      expect(
        unhealthyCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.03,
            rttMs: 300,
            jitterMs: 10.0,
            availableOutgoingBitrateKbps: 120,
          ),
        ),
        CallSenderQualityController.appLimitedAvailFloorLevel,
      );
      // Varian TURN ringan (loss 3.5% <= 5%, RTT 47 ms, jitter 21.6 ms): tidak jatuh dari L4 ke L5
      final turnCtrl = CallSenderQualityController(
        initialLevel: 4,
        clock: () => now,
      );
      expect(
        turnCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.035,
            rttMs: 47,
            jitterMs: 21.6,
            availableOutgoingBitrateKbps: 303,
          ),
        ),
        4,
      );
      final noRtcpCtrl = CallSenderQualityController(clock: () => now);
      expect(
        noRtcpCtrl.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: null,
            rttMs: null,
            availableOutgoingBitrateKbps: 140,
          ),
        ),
        CallSenderQualityController.appLimitedAvailFloorLevel,
      );

      // Dengan kongesti nyata (loss 6%), avail rendah langsung turun ke Level 6 lalu jeda Level 7.
      final level = controller.evaluate(
        const SenderOutboundStatsSample(
          fractionLost: 0.06,
          rttMs: 90,
          availableOutgoingBitrateKbps: 140,
        ),
      );
      expect(level, CallSenderQualityController.lowestActiveLevel);
      expect(controller.lastTransitionReason, 'degrade_bitrate_cap');
      expect(controller.currentSpec.maxBitrate, 80000);
      expect(controller.currentSpec.videoActive, isTrue);

      // Sampel tercekik ke-2 berurutan dengan kongesti masuk tingkat jeda (7).
      now = now.add(const Duration(milliseconds: 500));
      final paused = controller.evaluate(
        const SenderOutboundStatsSample(
          fractionLost: 0.06,
          rttMs: 90,
          availableOutgoingBitrateKbps: 120,
        ),
      );
      expect(paused, CallSenderQualityController.pausedLevel);
      expect(controller.currentSpec.videoActive, isFalse);

      // Varian avail 650/320 sehat-valid tetap Level 0 (tidak turun karena avail application-limited)
      final midController = CallSenderQualityController(clock: () => now);
      expect(
        midController.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 80,
            jitterMs: 10.0,
            availableOutgoingBitrateKbps: 650,
          ),
        ),
        0,
      );
      expect(
        midController.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 80,
            jitterMs: 10.0,
            availableOutgoingBitrateKbps: 320,
          ),
        ),
        0,
      );
    });

    test('panggilan_video_tidak_di_atas_kapasitas_tersedia', () {
      for (final availKbps in const <double>[
        40,
        100,
        160,
        179,
        200,
        280,
        349,
        450,
        699,
        900,
        1200,
        2000,
      ]) {
        final required =
            CallSenderQualityController.requiredLevelForAvailableBitrate(
              availKbps,
            );
        expect(
          required,
          inInclusiveRange(0, CallSenderQualityController.lowestActiveLevel),
        );
        final budget = CallSenderQualityController.safeVideoBudgetKbps(
          availKbps,
        );
        final specKbps =
            CallSenderQualityController.ladder[required].maxBitrate / 1000.0;
        if (required < CallSenderQualityController.lowestActiveLevel) {
          expect(
            specKbps,
            lessThanOrEqualTo(budget),
            reason:
                'Pada available=$availKbps kbps (budget=$budget), level $required ($specKbps kbps) melebihi kapasitas aman',
          );
        }
        if (availKbps < 180) {
          expect(required, CallSenderQualityController.lowestActiveLevel);
        } else if (availKbps < 350) {
          expect(required, greaterThanOrEqualTo(4));
        } else if (availKbps < 700) {
          expect(required, greaterThanOrEqualTo(2));
        }
      }
    });

    test('panggilan_video_jitter_tinggi_menurunkan_tingkat', () {
      var now = DateTime.utc(2026, 12, 25, 10, 5, 0);
      final controller = CallSenderQualityController(clock: () => now);
      const jitterOnlyBad = SenderOutboundStatsSample(
        fractionLost: 0.01,
        rttMs: 120,
        jitterMs: 75,
        availableOutgoingBitrateKbps: 2000,
      );

      // 1 sampel jitter > 60 ms belum menurunkan tingkat
      expect(controller.evaluate(jitterOnlyBad), 0);
      expect(controller.consecutiveBadCount, 1);

      // Sampel ke-2 berurutan menurunkan 1 tingkat dengan alasan degrade_jitter
      now = now.add(const Duration(seconds: 1));
      expect(controller.evaluate(jitterOnlyBad), 1);
      expect(controller.lastTransitionReason, 'degrade_jitter');
    });

    test('panggilan_video_turun_dua_tingkat_saat_loss_atau_rtt_ekstrem', () {
      var now = DateTime.utc(2026, 12, 25, 10, 10, 0);
      final lossController = CallSenderQualityController(clock: () => now);
      expect(
        lossController.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.12,
            rttMs: 100,
            availableOutgoingBitrateKbps: 2000,
          ),
        ),
        2,
      );
      expect(lossController.lastTransitionReason, 'degrade_severe');

      final rttController = CallSenderQualityController(
        initialLevel: 1,
        clock: () => now,
      );
      expect(
        rttController.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.01,
            rttMs: 560,
            availableOutgoingBitrateKbps: 2000,
          ),
        ),
        3,
      );
      expect(rttController.lastTransitionReason, 'degrade_severe');

      // Pada level 5, severe berhenti dulu di lowestActiveLevel (6), tidak langsung jeda (7)
      final nearFloor = CallSenderQualityController(
        initialLevel: 5,
        clock: () => now,
      );
      expect(
        nearFloor.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.15,
            rttMs: 700,
          ),
        ),
        CallSenderQualityController.lowestActiveLevel,
      );
    });

    test('panggilan_video_naik_lambat_tanpa_osilasi', () {
      var now = DateTime.utc(2026, 12, 25, 10, 15, 0);
      final controller = CallSenderQualityController(
        initialLevel: 3,
        clock: () => now,
        climbCooldown: const Duration(seconds: 6),
      );
      const good = SenderOutboundStatsSample(
        fractionLost: 0.005,
        rttMs: 70,
        jitterMs: 12,
        availableOutgoingBitrateKbps: 2200,
      );
      const moderateBad = SenderOutboundStatsSample(
        fractionLost: 0.06,
        rttMs: 120,
        jitterMs: 20,
        availableOutgoingBitrateKbps: 2200,
      );

      // Bergantian baik/buruk tidak membuat naik-turun
      for (var i = 0; i < 6; i++) {
        now = now.add(const Duration(seconds: 2));
        expect(controller.evaluate(i.isEven ? good : moderateBad), 3);
      }

      // Sampel netral mereset hitungan buruk beruntun dari akhir loop bergantian
      now = now.add(const Duration(seconds: 1));
      expect(
        controller.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.03,
            rttMs: 280,
            jitterMs: 40,
            availableOutgoingBitrateKbps: 2200,
          ),
        ),
        3,
      );

      // Trigger penurunan agar climbCooldown 6 dtk aktif (3 -> 4)
      now = now.add(const Duration(seconds: 1));
      expect(controller.evaluate(moderateBad), 3);
      now = now.add(const Duration(seconds: 1));
      expect(controller.evaluate(moderateBad), 4);

      // 4 sampel baik pada +1..+4 dtk belum cukup karena cooldown 6 dtk belum lewat
      for (var i = 0; i < 4; i++) {
        now = now.add(const Duration(seconds: 1));
        expect(controller.evaluate(good), 4);
      }

      // Lewat cooldown 6 dtk -> naik satu tingkat (4 -> 3)
      now = now.add(const Duration(seconds: 2));
      expect(controller.evaluate(good), 3);
      expect(controller.lastTransitionReason, 'recover');
    });

    test('panggilan_video_audio_tetap_prioritas', () async {
      final audioSender = _FakeRtpSender(
        _FakeTrack('audio'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(
              active: true,
              priority: RTCPriorityType.high,
              networkPriority: RTCPriorityType.high,
            ),
          ],
        ),
      );
      final videoSender = _FakeRtpSender(
        _FakeTrack('video'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.low),
          ],
        ),
      );
      final signaling = WebRtcSignalingService(_FakeSupabaseClient());
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([audioSender, videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );

      for (var level = 0; level <= CallSenderQualityController.pausedLevel; level++) {
        await signaling.applyVideoQualityLevel(level);
      }
      expect(audioSender.setParametersCalls, 0);
      expect(audioSender.parameters.encodings!.single.active, isTrue);
      expect(
        audioSender.parameters.encodings!.single.priority,
        RTCPriorityType.high,
      );
      expect(
        audioSender.parameters.encodings!.single.networkPriority,
        RTCPriorityType.high,
      );
      await signaling.cleanUp();
    });

    test('panggilan_video_candidate_pair_terpilih_tepat', () {
      final sample = CallSenderQualityController.extractOutboundSample([
        StatsReport('transport-0', 'transport', 1000, {
          'selectedCandidatePairId': 'pair-selected',
        }),
        StatsReport('pair-other-succeeded', 'candidate-pair', 1000, {
          'state': 'succeeded',
          'nominated': true,
          'availableOutgoingBitrate': 5000000,
          'currentRoundTripTime': 0.02,
        }),
        StatsReport('pair-selected', 'candidate-pair', 1000, {
          'state': 'succeeded',
          'availableOutgoingBitrate': 310000,
          'currentRoundTripTime': 0.24,
        }),
      ]);
      expect(sample, isNotNull);
      expect(sample!.availableOutgoingBitrateKbps, closeTo(310.0, 0.01));
      expect(sample.candidatePairRttMs, closeTo(240.0, 0.01));
    });

    test('plafon_awal_konservatif_seluler_vs_wifi', () {
      expect(isWifiOrEthernetConnectivity([ConnectivityResult.wifi]), isTrue);
      expect(
        isWifiOrEthernetConnectivity([ConnectivityResult.ethernet]),
        isTrue,
      );
      expect(
        isWifiOrEthernetConnectivity([ConnectivityResult.mobile]),
        isFalse,
      );
      expect(isWifiOrEthernetConnectivity(const []), isFalse);

      final cellularLevel = CallSenderQualityController.initialLevelForNetwork(
        isWifiOrEthernet: false,
      );
      final wifiLevel = CallSenderQualityController.initialLevelForNetwork(
        isWifiOrEthernet: true,
      );
      expect(cellularLevel, CallSenderQualityController.conservativeInitialLevel);
      expect(CallSenderQualityController.ladder[cellularLevel].maxBitrate, 600000);
      expect(wifiLevel, CallSenderQualityController.wifiInitialLevel);
      expect(CallSenderQualityController.ladder[wifiLevel].maxBitrate, 900000);

      final cellularController = CallSenderQualityController();
      cellularController.configureInitialLevel(cellularLevel);
      expect(cellularController.currentLevel, 2);
      cellularController.reset();
      expect(cellularController.currentLevel, 2);

      final signaling = WebRtcSignalingService(
        _FakeSupabaseClient(),
        initialVideoQualityLevel: cellularLevel,
      );
      expect(signaling.currentVideoQualityLevel, 2);
    });

    test('degradation_preference_ab_maintain_framerate_dan_balanced', () async {
      expect(
        WebRtcSignalingService.resolveVideoDegradationPreference(
          'maintain-framerate',
        ),
        RTCDegradationPreference.MAINTAIN_FRAMERATE,
      );
      expect(
        WebRtcSignalingService.resolveVideoDegradationPreference('balanced'),
        RTCDegradationPreference.BALANCED,
      );
      expect(
        WebRtcSignalingService.resolveVideoDegradationPreference(
          'maintain-resolution',
        ),
        RTCDegradationPreference.MAINTAIN_RESOLUTION,
      );
      expect(
        WebRtcSignalingService.resolveVideoDegradationPreference('unknown'),
        RTCDegradationPreference.MAINTAIN_FRAMERATE,
      );

      for (final mode in const [
        (
          pref: RTCDegradationPreference.MAINTAIN_FRAMERATE,
          wire: 'maintain-framerate',
        ),
        (pref: RTCDegradationPreference.BALANCED, wire: 'balanced'),
      ]) {
        final videoSender = _FakeRtpSender(
          _FakeTrack('video'),
          RTCRtpParameters(
            encodings: [
              RTCRtpEncoding(active: true, priority: RTCPriorityType.low),
            ],
          ),
        );
        final signaling = WebRtcSignalingService(
          _FakeSupabaseClient(),
          videoDegradationPreference: mode.pref,
        );
        signaling.configureSessionForTest(
          peerConnection: _FakePeerConnection([videoSender]),
          myUserId: 'caller-1',
          isCaller: true,
        );
        await signaling.applyVideoQualityLevel(2);
        expect(videoSender.parameters.degradationPreference, mode.pref);
        expect(
          videoSender.parameters.toMap()['degradationPreference'],
          mode.wire,
        );
        expect(
          await signaling.getActiveVideoDegradationPreference(),
          mode.pref.name,
        );
        await signaling.cleanUp();
      }
    });

    test('apply_video_quality_tidak_menyamakan_lapisan_simulcast', () async {
      final simulcastSender = _FakeRtpSender(
        _FakeTrack('video'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(rid: 'q', maxBitrate: 150000, scaleResolutionDownBy: 4.0),
            RTCRtpEncoding(rid: 'h', maxBitrate: 450000, scaleResolutionDownBy: 2.0),
            RTCRtpEncoding(rid: 'f', maxBitrate: 1200000, scaleResolutionDownBy: 1.0),
          ],
        ),
      );
      final signaling = WebRtcSignalingService(_FakeSupabaseClient());
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([simulcastSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );

      await signaling.applyVideoQualityLevel(5);
      expect(simulcastSender.setParametersCalls, 0);
      expect(simulcastSender.parameters.encodings![0].maxBitrate, 150000);
      expect(simulcastSender.parameters.encodings![1].maxBitrate, 450000);
      expect(simulcastSender.parameters.encodings![2].maxBitrate, 1200000);
      await signaling.cleanUp();
    });

    test('interval_polling_adaptif_500ms_lemah_1000ms_sehat', () {
      expect(
        CallSenderQualityController.nextStatsPollInterval(
          isWeakConnection: false,
          currentLevel: 1,
          consecutiveBadSamples: 0,
        ),
        const Duration(seconds: 1),
      );
      expect(
        CallSenderQualityController.nextStatsPollInterval(
          isWeakConnection: true,
          currentLevel: 1,
          consecutiveBadSamples: 0,
        ),
        const Duration(milliseconds: 500),
      );
      expect(
        CallSenderQualityController.nextStatsPollInterval(
          isWeakConnection: false,
          currentLevel: CallSenderQualityController.lowMotionSafeLevel,
          consecutiveBadSamples: 0,
        ),
        const Duration(milliseconds: 500),
      );
      expect(
        CallSenderQualityController.nextStatsPollInterval(
          isWeakConnection: false,
          currentLevel: 1,
          consecutiveBadSamples: 1,
        ),
        const Duration(milliseconds: 500),
      );
    });
  });

  group('Tahap 1 — Tes Interleaving & Struktural', () {
    test('freeze_lalu_ice_restart_tidak_kembali_kualitas_penuh', () async {
      var now = DateTime.utc(2026, 12, 25, 11, 0, 0);
      final controller = CallSenderQualityController(
        initialLevel: 1,
        clock: () => now,
        climbCooldown: const Duration(seconds: 6),
      );
      final evaluator = CallConnectionQualityEvaluator();
      final holdEvents = <String>[];

      final videoSender = _FakeRtpSender(
        _FakeTrack('video'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.low),
          ],
        ),
      );
      final signaling = WebRtcSignalingService(_FakeSupabaseClient());
      signaling.reconnectChannelOverride = () async {};
      signaling.sendSignalOverride = (_, _, _) async {};
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );
      signaling.onIceRestartOrNetworkChanged = (reason) {
        holdEvents.add(reason);
        evaluator.resetBaselineKeepWeakState();
        final heldLevel = controller.onIceRestartOrNetworkChange(
          isCellularOrUnknown: false,
          reason: 'ice_restart_hold',
        );
        unawaited(signaling.applyVideoQualityLevel(heldLevel));
      };

      // Baseline lemah dulu di evaluator
      evaluator.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 10,
        ),
      );
      evaluator.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 1000,
          packetsLost: 20,
          packetsReceived: 180,
          bytesReceived: 110000,
          jitterMs: 70,
        ),
      );
      expect(
        evaluator.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 2000,
            packetsLost: 40,
            packetsReceived: 260,
            bytesReceived: 120000,
            jitterMs: 80,
          ),
        ),
        isTrue,
      );

      // Satu sampel buruk ekstrem -> 1 -> 3
      expect(
        controller.evaluate(
          const SenderOutboundStatsSample(fractionLost: 0.12, rttMs: 550),
        ),
        3,
      );

      // ICE restart terjadi -> tahan & turun 1 tingkat (3 -> 4), isWeak tetap true
      signaling.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateFailed,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(holdEvents, hasLength(1));
      expect(controller.currentLevel, 4);
      expect(evaluator.isWeak, isTrue);

      // Sambungan pulih lalu sampel baik pertama tiba -> tidak melompat ke level 0
      signaling.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      now = now.add(const Duration(seconds: 1));
      expect(
        controller.evaluate(
          const SenderOutboundStatsSample(
            fractionLost: 0.0,
            rttMs: 60,
            jitterMs: 5,
            availableOutgoingBitrateKbps: 2500,
          ),
        ),
        4,
      );
      expect(signaling.currentVideoQualityLevel, 4);
      await signaling.cleanUp();
    });

    test('pindah_wifi_seluler_saat_video_tingkat_rendah', () async {
      var now = DateTime.utc(2026, 12, 25, 11, 10, 0);
      final controller = CallSenderQualityController(
        initialLevel: CallSenderQualityController.wifiInitialLevel,
        clock: () => now,
      );
      final videoSender = _FakeRtpSender(
        _FakeTrack('video'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.low),
          ],
        ),
      );
      final signaling = WebRtcSignalingService(
        _FakeSupabaseClient(),
        initialVideoQualityLevel: CallSenderQualityController.wifiInitialLevel,
      );
      signaling.reconnectChannelOverride = () async {};
      signaling.sendSignalOverride = (_, _, _) async {};
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );
      signaling.onIceRestartOrNetworkChanged = (reason) {
        final held = controller.onIceRestartOrNetworkChange(
          isCellularOrUnknown: true,
          reason: 'network_change',
        );
        unawaited(signaling.applyVideoQualityLevel(held));
      };

      // Inisialisasi tanda tangan jaringan awal lalu pindah Wi-Fi -> seluler
      signaling.notifyNetworkChanged('wifi');
      signaling.notifyNetworkChanged('mobile');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.currentLevel, 2); // konservatif seluler 600 kbps
      expect(signaling.currentVideoQualityLevel, 2);

      // Pindah saat sudah di tingkat rendah (5) tetap aktif (video tidak dimatikan)
      controller.evaluate(
        const SenderOutboundStatsSample(
          fractionLost: 0.0,
          rttMs: 90,
          availableOutgoingBitrateKbps: 220,
        ),
      );
      expect(controller.currentLevel, 5);
      signaling.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      signaling.notifyNetworkChanged('wifi');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(controller.currentLevel, 5);
      expect(controller.currentSpec.videoActive, isTrue);

      await signaling.cleanUp();
    });

    test('kamera_dimatikan_saat_adaptasi_berjalan', () async {
      final controller = CallSenderQualityController();
      expect(
        shouldRunOutboundVideoStatsPolling(
          isVideoCall: true,
          isConnected: true,
          isVideoOn: false,
          isAppInBackground: false,
          isEnding: false,
          isDisposed: false,
        ),
        isFalse,
      );
      expect(
        shouldRunInboundVideoStatsPolling(
          isVideoCall: true,
          isConnected: true,
          isEnding: false,
          isDisposed: false,
        ),
        isTrue,
      );

      // Kamera dimatikan saat berada di tingkat 0, dinyalakan kembali di seluler -> tingkat aman 2 (600 kbps)
      expect(
        controller.syncOnCameraEnabled(isCellularOrUnknown: true),
        CallSenderQualityController.conservativeInitialLevel,
      );
      expect(controller.lastTransitionReason, 'camera_enabled');
    });

    test('panggilan_berakhir_saat_get_stats_tertunda_dan_set_parameters_serial', () async {
      final statsCompleter = Completer<List<StatsReport>>();
      final gateFirstSet = Completer<void>();
      var callIndex = 0;

      final videoSender = _FakeRtpSender(
        _FakeTrack('video'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.low),
          ],
        ),
      );
      videoSender.onSetParameters = () async {
        callIndex++;
        if (callIndex == 1) {
          await gateFirstSet.future;
        }
      };

      final signaling = WebRtcSignalingService(_FakeSupabaseClient());
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection(
          [videoSender],
          pendingStatsCompleter: statsCompleter,
        ),
        myUserId: 'caller-1',
        isCaller: true,
      );

      // Serialisasi setParameters tanpa tumpang tindih
      final f1 = signaling.applyVideoQualityLevel(2);
      final f2 = signaling.applyVideoQualityLevel(5);
      await Future<void>.delayed(Duration.zero);
      expect(videoSender.activeInFlightSetParameters, 1);

      final statsFuture = signaling.getPeerStats();
      gateFirstSet.complete();
      await Future.wait([f1, f2]);
      expect(videoSender.maxConcurrentSetParameters, 1);
      expect(videoSender.recordedMaxBitrates.last, 140000);

      // Panggilan berakhir sebelum getStats selesai
      await signaling.cleanUp();
      statsCompleter.complete([
        StatsReport('pair-1', 'candidate-pair', 2000, {
          'selected': true,
          'availableOutgoingBitrate': 80000,
        }),
      ]);
      await statsFuture;

      final callsBeforePostCleanup = videoSender.setParametersCalls;
      await signaling.applyVideoQualityLevel(6);
      expect(videoSender.setParametersCalls, callsBeforePostCleanup);
    });

    test('Struktural: simulcast guard & tanpa hardcode 640/480 di signaling', () {
      final signalingSrc = File(
        'lib/data/services/webrtc_signaling_service.dart',
      ).readAsStringSync();
      expect(signalingSrc.contains('selectSingleStreamVideoEncodings'), isTrue);
      expect(RegExp(r'\b(640|480)\b').hasMatch(signalingSrc), isFalse);
      expect(
        signalingSrc.contains('CALL_VIDEO_DEGRADATION_PREFERENCE'),
        isTrue,
      );
    });
  });
}
