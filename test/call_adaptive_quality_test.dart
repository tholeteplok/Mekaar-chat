import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/utils/call_sender_quality_controller.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeTrack extends Fake implements MediaStreamTrack {
  @override
  final String? kind;
  _FakeTrack(this.kind);
}

class _FakeRtpSender extends Fake implements RTCRtpSender {
  @override
  final MediaStreamTrack? track;

  @override
  RTCRtpParameters parameters;

  int setParametersCalls = 0;

  _FakeRtpSender(this.track, this.parameters);

  @override
  Future<bool> setParameters(RTCRtpParameters parameters) async {
    setParametersCalls++;
    this.parameters = parameters;
    return true;
  }
}

class _FakePeerConnection extends Fake implements RTCPeerConnection {
  final List<RTCRtpSender> _senders;
  _FakePeerConnection(this._senders);

  @override
  Future<List<RTCRtpSender>> getSenders() async => _senders;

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

void main() {
  group('Tugas 2 — Kualitas Adaptif Sinyal Lemah', () {
    test('panggilan_sinyal_lemah_suara_diprioritaskan', () async {
      var now = DateTime.utc(2026, 12, 25, 12, 0, 0);
      final controller = CallSenderQualityController(clock: () => now);
      int evalWithTick(SenderOutboundStatsSample sample) {
        now = now.add(const Duration(seconds: 2));
        return controller.evaluate(sample);
      }

      // 1. Sinyal bagus tetap tingkat 0
      const good = SenderOutboundStatsSample(
        fractionLost: 0.005,
        rttMs: 80.0,
        jitterMs: 10.0,
        availableOutgoingBitrateKbps: 2200.0,
      );
      for (var i = 0; i < 5; i++) {
        expect(evalWithTick(good), 0);
      }

      // 2. Statistik inbound-rtp lemah saja tanpa statistik arah kirim -> null, tingkat tidak turun
      final inboundOnlyReports = [
        StatsReport('inbound-1', 'inbound-rtp', 1000, {
          'kind': 'video',
          'packetsLost': 500,
          'packetsReceived': 100,
          'bytesReceived': 1000,
          'jitter': 0.2,
        }),
      ];
      expect(
        CallSenderQualityController.extractOutboundSample(inboundOnlyReports),
        isNull,
      );
      expect(controller.currentLevel, 0);

      // 3. Ekstraksi remote-inbound-rtp + candidate-pair arah kirim
      final outboundReports = [
        StatsReport('remote-in-1', 'remote-inbound-rtp', 2000, {
          'kind': 'video',
          'fractionLost': 0.08,
          'roundTripTime': 0.45,
          'jitter': 0.03,
        }),
        StatsReport('pair-1', 'candidate-pair', 2000, {
          'selected': true,
          'availableOutgoingBitrate': 120000,
        }),
      ];
      final extracted = CallSenderQualityController.extractOutboundSample(
        outboundReports,
      );
      expect(extracted, isNotNull);
      expect(extracted!.fractionLost, closeTo(0.08, 0.001));
      expect(extracted.rttMs, closeTo(450.0, 0.01));
      expect(extracted.availableOutgoingBitrateKbps, closeTo(120.0, 0.01));

      // 4. Tangga turun 0 -> 1 -> 2 -> 3 -> 4 -> 5 -> 6 -> 7 (jeda)
      // Trigger A: fractionLost > 0.05 (2 sampel berurutan -> turun 1 tingkat)
      const badLoss = SenderOutboundStatsSample(fractionLost: 0.06, rttMs: 100);
      expect(evalWithTick(badLoss), 0);
      expect(evalWithTick(badLoss), 1);

      // Zona tengah histeresis tidak mengubah tingkat & mereset hitungan beruntun
      const middle = SenderOutboundStatsSample(
        fractionLost: 0.03,
        rttMs: 300,
      );
      expect(evalWithTick(badLoss), 1); // 1 sampel buruk
      expect(evalWithTick(middle), 1); // reset oleh histeresis
      expect(evalWithTick(badLoss), 1); // baru 1 lagi
      expect(evalWithTick(badLoss), 2); // 2 berurutan -> 2

      // Trigger B: rttMs > 400 (2 -> 3)
      const badRtt = SenderOutboundStatsSample(fractionLost: 0.0, rttMs: 420);
      expect(evalWithTick(badRtt), 2);
      expect(evalWithTick(badRtt), 3);

      // Trigger C: availableOutgoingBitrate < 180 kbps DENGAN kongesti nyata (loss 6%)
      // langsung lompat ke tingkat aktif terendah (6), lalu sampel tercekik berikutnya masuk jeda (7).
      const badBitrate = SenderOutboundStatsSample(
        fractionLost: 0.06,
        rttMs: 100,
        availableOutgoingBitrateKbps: 140,
      );
      expect(evalWithTick(badBitrate), CallSenderQualityController.lowestActiveLevel);
      expect(evalWithTick(badBitrate), CallSenderQualityController.pausedLevel);
      expect(controller.currentSpec.videoActive, isFalse);

      // 5. Terapkan ke WebRtcSignalingService: tingkat jeda hanya nonaktifkan video, audio tetap high & active
      final audioSender = _FakeRtpSender(
        _FakeTrack('audio'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.high),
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
      final pc = _FakePeerConnection([audioSender, videoSender]);
      final signaling = WebRtcSignalingService(
        SupabaseClient(
          'https://example.supabase.co',
          'anon',
          authOptions: const AuthClientOptions(autoRefreshToken: false),
        ),
      );
      signaling.reconnectChannelOverride = () async {};
      signaling.sendSignalOverride = (_, _, _) async {};
      signaling.configureSessionForTest(
        peerConnection: pc,
        myUserId: 'caller-1',
        isCaller: true,
      );

      await signaling.applyVideoQualityLevel(
        CallSenderQualityController.pausedLevel,
      );
      expect(videoSender.parameters.encodings!.single.active, isFalse);
      expect(videoSender.parameters.encodings!.single.maxBitrate, 80000);
      expect(
        videoSender.parameters.encodings!.single.scaleResolutionDownBy,
        5.0,
      );
      expect(
        videoSender.parameters.degradationPreference,
        RTCDegradationPreference.MAINTAIN_FRAMERATE,
      );
      expect(
        videoSender.parameters.toMap()['degradationPreference'],
        'maintain-framerate',
      );
      expect(audioSender.parameters.encodings!.single.active, isTrue);
      expect(
        audioSender.parameters.encodings!.single.priority,
        RTCPriorityType.high,
      );
      expect(audioSender.setParametersCalls, 0);

      // Tingkat bertahan melewati ICE restart
      signaling.notifyNetworkChanged('wifi');
      signaling.notifyNetworkChanged('mobile');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      signaling.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        signaling.currentVideoQualityLevel,
        CallSenderQualityController.pausedLevel,
      );

      // 6. Pemulihan bertahap 7 -> 6 -> 5 -> 4 -> 3 -> 2 -> 1 -> 0
      const strongGood = SenderOutboundStatsSample(
        fractionLost: 0.005,
        rttMs: 80.0,
        jitterMs: 10.0,
        availableOutgoingBitrateKbps: 2200.0,
      );
      now = now.add(const Duration(seconds: 10));
      // Keluar dari jeda (7 -> 6) butuh 3 sampel baik setelah cooldown 10 detik
      expect(evalWithTick(strongGood), CallSenderQualityController.pausedLevel);
      expect(evalWithTick(strongGood), CallSenderQualityController.pausedLevel);
      expect(
        evalWithTick(strongGood),
        CallSenderQualityController.lowestActiveLevel,
      );

      // Naik tiap tingkat aktif (6 -> 5 -> ... -> 0) butuh 4 sampel baik + cooldown 6 detik
      for (final expectedNext in const [5, 4, 3, 2, 1, 0]) {
        now = now.add(const Duration(seconds: 6));
        expect(evalWithTick(strongGood), expectedNext + 1);
        expect(evalWithTick(strongGood), expectedNext + 1);
        expect(evalWithTick(strongGood), expectedNext + 1);
        expect(evalWithTick(strongGood), expectedNext);
      }

      await signaling.applyVideoQualityLevel(0);
      final level0Enc = videoSender.parameters.encodings!.single;
      expect(level0Enc.active, isTrue);
      expect(level0Enc.maxBitrate, 1500000);
      expect(level0Enc.toMap()['maxBitrate'], 1500000);
      expect(level0Enc.maxFramerate, 30);
      expect(level0Enc.scaleResolutionDownBy, 1.0);

      // 7. Inspeksi SDP Opus tidak mengubah SDP
      const sampleSdp =
          'v=0\r\na=rtpmap:111 opus/48000/2\r\na=fmtp:111 minptime=10;useinbandfec=1\r\n';
      signaling.recordSdpFingerprintsForTest(localSdp: sampleSdp);
      expect(
        signaling.lastLocalOpusFmtp,
        'a=fmtp:111 minptime=10;useinbandfec=1',
      );

      await signaling.cleanUp();
    });
  });
}
