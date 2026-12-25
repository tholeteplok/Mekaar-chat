import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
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

/// Fake sender yang meniru perilaku native `flutter_webrtc` 1.8.0
/// (`PeerConnectionObserver.java:913-914` & `FlutterWebRTCPlugin.m:3022-3024`):
/// hanya memperbarui `maxBitrateBps` bila key `'maxBitrate'` ada dan non-null di `toMap()`.
class _NativeMirrorRtpSender extends Fake implements RTCRtpSender {
  @override
  final MediaStreamTrack? track;

  @override
  RTCRtpParameters parameters;

  int? nativeMaxBitrateBps;
  int? nativeMaxFramerate;
  double? nativeScaleDownBy;
  bool nativeActive = true;
  RTCPriorityType? nativeNetworkPriority;
  int setParametersCalls = 0;

  _NativeMirrorRtpSender(this.track, this.parameters);

  @override
  Future<bool> setParameters(RTCRtpParameters parameters) async {
    setParametersCalls++;
    final map = parameters.toMap();
    final encodings = map['encodings'] as List<dynamic>;
    final enc = encodings.first as Map<String, dynamic>;
    if (enc['active'] != null) nativeActive = enc['active'] as bool;
    if (enc['maxBitrate'] != null) {
      nativeMaxBitrateBps = enc['maxBitrate'] as int;
    }
    if (enc['maxFramerate'] != null) {
      nativeMaxFramerate = enc['maxFramerate'] as int;
    }
    if (enc['scaleResolutionDownBy'] != null) {
      nativeScaleDownBy = (enc['scaleResolutionDownBy'] as num).toDouble();
    }
    if (enc['networkPriority'] != null) {
      nativeNetworkPriority = parameters.encodings!.first.networkPriority;
    }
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
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}

class _RecordingRealtimeChannel extends RealtimeChannel {
  final List<({String event, Map<String, dynamic> payload})> sentMessages = [];

  _RecordingRealtimeChannel()
    : super('room_call:test', RealtimeClient('ws://localhost:1234/realtime'));

  @override
  Future<ChannelResponse> sendBroadcastMessage({
    required String event,
    required Map<String, dynamic> payload,
  }) async {
    sentMessages.add((event: event, payload: payload));
    return ChannelResponse.ok;
  }

  @override
  Future<String> unsubscribe([Duration? timeout]) async => 'ok';
}

class _FakeSupabaseClient extends SupabaseClient {
  _FakeSupabaseClient()
    : super(
        'https://example.supabase.co',
        'public-anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );

  @override
  Future<String> removeChannel(RealtimeChannel channel) async => 'ok';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Commit 2 — Kualitas dasar (B1, B2, B5, B6)', () {
    test('tingkat_nol_plafon_angka_tidak_null', () async {
      // Semua tingkat tangga wajib memiliki maxBitrate eksplisit non-null
      expect(CallSenderQualityController.ladder, hasLength(5));
      for (final spec in CallSenderQualityController.ladder) {
        expect(spec.maxBitrate, greaterThan(0));
      }

      // Tingkat 0 = 1.500 kbps, skala 1.0 (~1280x720)
      final l0 = CallSenderQualityController.ladder[0];
      expect(l0.maxBitrate, 1500000);
      expect(l0.scaleResolutionDownBy, 1.0);
      expect(l0.maxFramerate, 30);

      // Resolusi 720p tiap tingkat di bawah 0 tidak lebih besar dari basis lama (427x320, 320x240, 213x160)
      final oldBounds = {
        1: (427.0, 320.0),
        2: (320.0, 240.0),
        3: (213.0, 160.0),
        4: (213.0, 160.0),
      };
      for (final entry in oldBounds.entries) {
        final spec = CallSenderQualityController.ladder[entry.key];
        final w = 1280.0 / spec.scaleResolutionDownBy;
        final h = 720.0 / spec.scaleResolutionDownBy;
        expect(w, lessThanOrEqualTo(entry.value.$1 + 0.5));
        expect(h, lessThanOrEqualTo(entry.value.$2 + 0.5));
      }

      // Bukti via fake sender mirip native Android/iOS: turun ke 1 (600 kbps) lalu pulih ke 0 -> benar-benar 1.500 kbps
      final videoSender = _NativeMirrorRtpSender(
        _FakeTrack('video'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.low),
          ],
        ),
      );
      final audioSender = _NativeMirrorRtpSender(
        _FakeTrack('audio'),
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.high),
          ],
        ),
      );
      final signaling = WebRtcSignalingService(
        _FakeSupabaseClient(),
        configuration: WebRtcConfig.buildIceConfiguration(),
      );
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([audioSender, videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );

      await signaling.applyVideoQualityLevel(1);
      expect(videoSender.nativeMaxBitrateBps, 600000);
      expect(videoSender.nativeScaleDownBy, 3.0);
      expect(videoSender.nativeMaxFramerate, 24);
      expect(videoSender.nativeNetworkPriority, RTCPriorityType.low);

      await signaling.applyVideoQualityLevel(0);
      expect(videoSender.nativeMaxBitrateBps, 1500000);
      expect(videoSender.nativeScaleDownBy, 1.0);
      expect(videoSender.nativeMaxFramerate, 30);
      expect(videoSender.nativeActive, isTrue);
      expect(audioSender.setParametersCalls, 0);

      await signaling.cleanUp();
    });

    test('constraint_capture_720p_kompatibel_ios', () {
      final videoConstraints =
          WebRtcSignalingService.buildMediaConstraints(videoEnabled: true);
      expect(videoConstraints['audio'], isTrue);
      final video = videoConstraints['video'] as Map<String, dynamic>;

      // Angka bulat langsung diterima Android (GetUserMediaImpl) & iOS (FlutterRTCMediaStream)
      expect(video['width'], isA<int>());
      expect(video['height'], isA<int>());
      expect(video['frameRate'], isA<int>());
      expect(video['width'], 1280);
      expect(video['height'], 720);
      expect(video['frameRate'], 30);
      expect(video['facingMode'], 'user');

      final audioOnly =
          WebRtcSignalingService.buildMediaConstraints(videoEnabled: false);
      expect(audioOnly['video'], isFalse);
    });

    testWidgets('media_state_video_dijeda_dan_kamera_mati_sampai_ke_penerima', (
      tester,
    ) async {
      final service = WebRtcSignalingService(
        _FakeSupabaseClient(),
        configuration: WebRtcConfig.buildIceConfiguration(),
      );
      final channel = _RecordingRealtimeChannel();
      service.setChannelForTest(channel);
      service.configureSessionForTest(
        peerConnection: _FakePeerConnection([]),
        myUserId: 'callee-1',
        isCaller: false,
      );

      final receivedVideoStates = <CallVideoMediaState>[];
      service.onRemoteVideoStateChanged = receivedVideoStates.add;

      // Matriks resolver lokal (aktif / dijeda sinyal / kamera mati / background)
      expect(
        resolveLocalVideoMediaState(
          isVideoCall: true,
          isVideoOn: true,
          isAppInBackground: false,
          isVideoPausedByWeakSignal: false,
        ),
        CallVideoMediaState.active,
      );
      expect(
        resolveLocalVideoMediaState(
          isVideoCall: true,
          isVideoOn: true,
          isAppInBackground: false,
          isVideoPausedByWeakSignal: true,
        ),
        CallVideoMediaState.pausedWeakSignal,
      );
      expect(
        resolveLocalVideoMediaState(
          isVideoCall: true,
          isVideoOn: false,
          isAppInBackground: false,
          isVideoPausedByWeakSignal: false,
        ),
        CallVideoMediaState.cameraOff,
      );
      expect(
        resolveLocalVideoMediaState(
          isVideoCall: true,
          isVideoOn: true,
          isAppInBackground: true,
          isVideoPausedByWeakSignal: false,
        ),
        CallVideoMediaState.cameraOff,
      );

      // Kirim status ke kanal
      await service.sendMediaState(
        'caller-1',
        micMuted: false,
        videoState: CallVideoMediaState.pausedWeakSignal,
      );
      await service.sendMediaState(
        'caller-1',
        micMuted: false,
        videoState: CallVideoMediaState.cameraOff,
      );
      await service.sendMediaState(
        'caller-1',
        micMuted: false,
        videoState: CallVideoMediaState.active,
      );
      expect(channel.sentMessages, hasLength(3));
      expect(
        channel.sentMessages[0].payload['data'],
        {'micMuted': false, 'videoState': 'paused_weak_signal'},
      );
      expect(
        channel.sentMessages[1].payload['data'],
        {'micMuted': false, 'videoState': 'camera_off'},
      );
      expect(
        channel.sentMessages[2].payload['data'],
        {'micMuted': false, 'videoState': 'active'},
      );

      // Penerima memproses payload media_state
      await service.handleSignalForTest(
        {
          'sender': 'caller-1',
          'signal_type': 'media_state',
          'data': {
            'micMuted': false,
            'videoState': 'paused_weak_signal',
            'unknownExtraField': 'ignored',
          },
        },
        'callee-1',
        false,
      );
      expect(service.remoteVideoState, CallVideoMediaState.pausedWeakSignal);

      await service.handleSignalForTest(
        {
          'sender': 'caller-1',
          'signal_type': 'media_state',
          'data': {'micMuted': false, 'videoState': 'camera_off'},
        },
        'callee-1',
        false,
      );
      expect(service.remoteVideoState, CallVideoMediaState.cameraOff);

      // Nilai videoState asing diabaikan tanpa error dan tidak menimpa state
      await service.handleSignalForTest(
        {
          'sender': 'caller-1',
          'signal_type': 'media_state',
          'data': {'micMuted': true, 'videoState': 'nilai_masa_depan'},
        },
        'callee-1',
        false,
      );
      expect(service.remoteVideoState, CallVideoMediaState.cameraOff);
      expect(service.remoteMicMuted, isTrue);

      // Klien lama tanpa field videoState tidak melempar error
      await service.handleSignalForTest(
        {
          'sender': 'caller-1',
          'signal_type': 'media_state',
          'data': {'micMuted': false},
        },
        'callee-1',
        false,
      );
      expect(service.remoteVideoState, CallVideoMediaState.cameraOff);
      expect(service.remoteMicMuted, isFalse);

      // Widget placeholder untuk pausedWeakSignal dan cameraOff
      await tester.pumpWidget(
        MaterialApp(
          theme: MekaarTheme.darkTheme(),
          home: const Scaffold(
            body: Column(
              children: [
                CallRemoteVideoPlaceholder(
                  chatName: 'Mika',
                  videoState: CallVideoMediaState.pausedWeakSignal,
                ),
                CallRemoteVideoPlaceholder(
                  chatName: 'Budi',
                  videoState: CallVideoMediaState.cameraOff,
                ),
              ],
            ),
          ),
        ),
      );
      expect(
        find.text('Video Mika dijeda sementara karena sinyal lemah'),
        findsOneWidget,
      );
      expect(find.text('Kamera Budi dimatikan'), findsOneWidget);

      await service.cleanUp();
      expect(service.remoteVideoState, CallVideoMediaState.active);
    });

    test('tingkat_empat_tidak_naik_dari_sampel_tanpa_umpan_balik', () {
      var now = DateTime.utc(2026, 12, 25, 12, 0, 0);
      final controller = CallSenderQualityController(clock: () => now);
      int evalWithTick(SenderOutboundStatsSample sample) {
        now = now.add(const Duration(seconds: 2));
        return controller.evaluate(sample);
      }

      // Pada tingkat 1, sampel hanya candidate-pair bitrate tinggi tanpa remote-inbound-rtp video -> TIDAK naik
      const bad = SenderOutboundStatsSample(fractionLost: 0.1, rttMs: 500);
      evalWithTick(bad);
      evalWithTick(bad);
      expect(controller.currentLevel, 1);

      final bitrateOnlyReports = [
        StatsReport('pair-1', 'candidate-pair', 2000, {
          'selected': true,
          'availableOutgoingBitrate': 900000,
        }),
      ];
      final bitrateOnly =
          CallSenderQualityController.extractOutboundSample(bitrateOnlyReports)!;
      expect(bitrateOnly.hasVideoRemoteFeedback, isFalse);
      expect(bitrateOnly.fractionLost, isNull);
      expect(bitrateOnly.rttMs, isNull);
      for (var i = 0; i < 6; i++) {
        expect(evalWithTick(bitrateOnly), 1);
      }

      // Dorong sampai tingkat 4
      for (var i = 0; i < 6; i++) {
        evalWithTick(bad);
      }
      expect(controller.currentLevel, 4);

      // Setelah melewati cooldown, bitrate-only TANPA RTT/audio tetap TIDAK menaikkan tingkat 4
      now = now.add(const Duration(seconds: 20));
      for (var i = 0; i < 6; i++) {
        expect(evalWithTick(bitrateOnly), 4);
      }
    });

    test('tingkat_empat_pulih_saat_sinyal_kembali', () {
      var now = DateTime.utc(2026, 12, 25, 12, 0, 0);
      final controller = CallSenderQualityController(
        clock: () => now,
        level4RecoveryCooldown: const Duration(seconds: 10),
      );
      int evalWithTick(SenderOutboundStatsSample sample) {
        now = now.add(const Duration(seconds: 2));
        return controller.evaluate(sample);
      }

      // Masuk ke tingkat 4
      const bad = SenderOutboundStatsSample(fractionLost: 0.12, rttMs: 600);
      for (var i = 0; i < 8; i++) {
        evalWithTick(bad);
      }
      expect(controller.currentLevel, 4);

      // Matriks 1: tanpa remote-inbound-rtp video, namun candidate-pair buruk -> tetap 4
      final badPairSample = CallSenderQualityController.extractOutboundSample([
        StatsReport('t1', 'transport', 2000, {
          'selectedCandidatePairId': 'pair-good-prio',
        }),
        StatsReport('pair-good-prio', 'candidate-pair', 2000, {
          'state': 'succeeded',
          'availableOutgoingBitrate': 120000,
          'currentRoundTripTime': 0.5,
        }),
        // Pair lain dengan bitrate tinggi di akhir daftar tidak boleh menang
        StatsReport('pair-decoy', 'candidate-pair', 2000, {
          'state': 'succeeded',
          'availableOutgoingBitrate': 2000000,
          'currentRoundTripTime': 0.05,
        }),
      ])!;
      expect(badPairSample.availableOutgoingBitrateKbps, closeTo(120.0, 0.01));
      for (var i = 0; i < 6; i++) {
        expect(evalWithTick(badPairSample), 4);
      }

      // Matriks 2: RTT audio buruk walau candidate-pair sehat -> tetap 4
      final badAudioRtt = CallSenderQualityController.extractOutboundSample([
        StatsReport('audio-r', 'remote-inbound-rtp', 2000, {
          'kind': 'audio',
          'fractionLost': 0.01,
          'roundTripTime': 0.38,
        }),
        StatsReport('pair-1', 'candidate-pair', 2000, {
          'selected': true,
          'availableOutgoingBitrate': 900000,
          'currentRoundTripTime': 0.08,
        }),
      ])!;
      for (var i = 0; i < 4; i++) {
        expect(evalWithTick(badAudioRtt), 4);
      }

      // Matriks 3: cooldown belum lewat -> 3 sampel sehat belum menaikkan tingkat 4
      final freshController = CallSenderQualityController(
        clock: () => now,
        level4RecoveryCooldown: const Duration(seconds: 10),
      );
      for (var i = 0; i < 8; i++) {
        now = now.add(const Duration(seconds: 2));
        freshController.evaluate(bad);
      }
      expect(freshController.currentLevel, 4);

      final healthyLiveWithStaleVideoBad =
          CallSenderQualityController.extractOutboundSample([
        // Snapshot lama video remote-inbound-rtp beku di nilai buruk (tidak boleh deadlock)
        StatsReport('video-stale', 'remote-inbound-rtp', 2000, {
          'kind': 'video',
          'fractionLost': 0.25,
          'roundTripTime': 0.8,
        }),
        StatsReport('audio-live', 'remote-inbound-rtp', 2000, {
          'kind': 'audio',
          'fractionLost': 0.005,
          'roundTripTime': 0.07,
        }),
        StatsReport('pair-live', 'candidate-pair', 2000, {
          'selected': true,
          'availableOutgoingBitrate': 900000,
          'currentRoundTripTime': 0.07,
        }),
      ])!;

      // 3 sampel pada +2, +4, +6 detik (< 10 dtk cooldown) -> tetap 4
      for (var i = 0; i < 3; i++) {
        now = now.add(const Duration(seconds: 2));
        expect(freshController.evaluate(healthyLiveWithStaleVideoBad), 4);
      }
      // Setelah melewati cooldown (>= 10 dtk) -> pulih 4 -> 3 (tidak langsung 0)
      now = now.add(const Duration(seconds: 4));
      expect(freshController.evaluate(healthyLiveWithStaleVideoBad), 3);
    });

    test('kamera_mati_polling_inbound_tetap_jalan', () {
      expect(
        shouldRunInboundVideoStatsPolling(
          isVideoCall: true,
          isConnected: true,
          isEnding: false,
          isDisposed: false,
        ),
        isTrue,
      );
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

      // Evaluator inbound tetap mendeteksi koneksi masuk lemah meski kamera lokal mati
      final eval = CallConnectionQualityEvaluator();
      eval.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 10,
        ),
      );
      eval.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 2000,
          packetsLost: 15,
          packetsReceived: 185,
          bytesReceived: 150000,
          jitterMs: 65,
        ),
      );
      expect(
        eval.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 4000,
            packetsLost: 30,
            packetsReceived: 270,
            bytesReceived: 200000,
            jitterMs: 70,
          ),
        ),
        isTrue,
      );
    });

    test('kamera_dinyalakan_lagi_video_terkirim', () async {
      final controller = CallSenderQualityController();
      const bad = SenderOutboundStatsSample(fractionLost: 0.2, rttMs: 600);
      for (var i = 0; i < 8; i++) {
        controller.evaluate(bad);
      }
      expect(controller.currentLevel, 4);

      final videoTrack = _FakeTrack('video');
      final videoSender = _NativeMirrorRtpSender(
        videoTrack,
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: false, priority: RTCPriorityType.low),
          ],
        ),
      );
      final signaling = WebRtcSignalingService(_FakeSupabaseClient());
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );

      await signaling.applyVideoQualityLevel(4);
      expect(videoSender.nativeActive, isFalse);

      // Kamera dinyalakan kembali: sinkronisasi langsung tanpa menunggu evaluasi polling berikutnya
      final syncedLevel = controller.syncOnCameraEnabled();
      expect(syncedLevel, 3);
      videoTrack.enabled = true;
      await signaling.applyVideoQualityLevel(syncedLevel);

      expect(videoSender.nativeActive, isTrue);
      expect(videoSender.nativeMaxBitrateBps, 120000);
      expect(videoSender.nativeScaleDownBy, 6.0);
      expect(signaling.currentVideoQualityLevel, 3);

      await signaling.cleanUp();
    });

    test('masuk_tingkat_empat_lalu_kamera_dimatikan_dinyalakan', () async {
      final controller = CallSenderQualityController();
      final channel = _RecordingRealtimeChannel();
      final videoTrack = _FakeTrack('video');
      final videoSender = _NativeMirrorRtpSender(
        videoTrack,
        RTCRtpParameters(
          encodings: [
            RTCRtpEncoding(active: true, priority: RTCPriorityType.low),
          ],
        ),
      );
      final signaling = WebRtcSignalingService(_FakeSupabaseClient());
      signaling.setChannelForTest(channel);
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );

      // 1. Masuk tingkat 4 -> pausedWeakSignal
      const bad = SenderOutboundStatsSample(fractionLost: 0.2, rttMs: 500);
      for (var i = 0; i < 8; i++) {
        controller.evaluate(bad);
      }
      expect(controller.currentLevel, 4);
      await signaling.applyVideoQualityLevel(4);
      videoTrack.enabled = false;
      await signaling.sendMediaState(
        'caller-1',
        micMuted: false,
        videoState: resolveLocalVideoMediaState(
          isVideoCall: true,
          isVideoOn: true,
          isAppInBackground: false,
          isVideoPausedByWeakSignal: true,
        ),
      );

      // 2. Pengguna mematikan kamera -> cameraOff
      await signaling.sendMediaState(
        'caller-1',
        micMuted: false,
        videoState: resolveLocalVideoMediaState(
          isVideoCall: true,
          isVideoOn: false,
          isAppInBackground: false,
          isVideoPausedByWeakSignal: false,
        ),
      );

      // 3. Pengguna menyalakan kembali kamera -> active + tingkat 3 + enc.active=true
      final synced = controller.syncOnCameraEnabled();
      videoTrack.enabled = true;
      await signaling.applyVideoQualityLevel(synced);
      await signaling.sendMediaState(
        'caller-1',
        micMuted: false,
        videoState: resolveLocalVideoMediaState(
          isVideoCall: true,
          isVideoOn: true,
          isAppInBackground: false,
          isVideoPausedByWeakSignal: false,
        ),
      );

      expect(
        channel.sentMessages.map((m) => m.payload['data']['videoState']).toList(),
        ['paused_weak_signal', 'camera_off', 'active'],
      );
      expect(videoSender.nativeActive, isTrue);
      expect(videoTrack.enabled, isTrue);
      expect(videoSender.nativeMaxBitrateBps, 120000);

      await signaling.cleanUp();
    });

    test('Struktural: tanpa maxBitrate null, tanpa ideal int, dan tanpa 640x480 di jalur panggilan aktif', () {
      final controllerSrc = File(
        'lib/features/chat/utils/call_sender_quality_controller.dart',
      ).readAsStringSync();
      expect(
        RegExp(r'maxBitrate\s*:\s*null').hasMatch(controllerSrc),
        isFalse,
      );

      final libDir = Directory('lib');
      final idealIntMatches = <String>[];
      final getStatsSites = <String>[];
      final applyQualitySites = <String>[];

      final idealIntRegex = RegExp(r"'ideal'\s*:\s*\d+");
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        final content = entity.readAsStringSync();
        if (idealIntRegex.hasMatch(content)) {
          idealIntMatches.add(normalized);
        }
        if (content.contains('.getStats(')) {
          getStatsSites.add(normalized);
        }
        if (content.contains('Future<void> applyVideoQualityLevel(')) {
          applyQualitySites.add(normalized);
        }
      }

      expect(idealIntMatches, isEmpty);
      expect(getStatsSites, ['lib/data/services/webrtc_signaling_service.dart']);
      expect(
        applyQualitySites,
        ['lib/data/services/webrtc_signaling_service.dart'],
      );

      final signalingSrc = File(
        'lib/data/services/webrtc_signaling_service.dart',
      ).readAsStringSync();
      expect(RegExp(r'\b(640|480)\b').hasMatch(signalingSrc), isFalse);
    });
  });
}
