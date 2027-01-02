import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_storage_usage_service.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/utils/call_connection_quality_evaluator.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';
import 'package:mekaar_chat/features/chat/utils/call_receiver_quality_advisor.dart';
import 'package:mekaar_chat/features/chat/utils/call_sender_quality_controller.dart';
import 'package:mekaar_chat/features/chat/widgets/call_e2ee_badge.dart';
import 'package:mekaar_chat/features/settings/providers/privacy_provider.dart';
import 'package:mekaar_chat/features/settings/screens/storage_settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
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
        'anon-test-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );

  @override
  Future<String> removeChannel(RealtimeChannel channel) async => 'ok';
}

class _StubStorageService extends LocalStorageUsageService {
  _StubStorageService() : super(userId: 'u1');

  @override
  Future<LocalStorageUsageSnapshot> measureStorageOverview({
    required bool isDecoyDatabase,
    required VaultSpace vaultSpace,
    required bool isDuressSession,
  }) async {
    return const LocalStorageUsageSnapshot(
      mediaCacheBytes: 1024,
      mediaCacheFileCount: 1,
    );
  }

  @override
  Future<AutoCacheCleanInterval> loadAutoCleanInterval({
    String? accountId,
  }) async => AutoCacheCleanInterval.oneWeek;

  @override
  Future<DateTime?> loadLastCleanedAt({String? accountId}) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Tahap 2 — Permintaan Kualitas Penerima & Mode Hemat Data', () {
    test('panggilan_video_permintaan_penerima_membatasi_sender', () {
      var now = DateTime.utc(2026, 12, 25, 13, 0, 0);
      final controller = CallSenderQualityController(
        initialLevel: 0,
        clock: () => now,
        climbCooldown: const Duration(seconds: 6),
      );

      // Validasi parsing & clamping payload cacat/ekstrem
      final parsed = CallVideoQualityRequest.fromSignalData({
        'maxBitrateKbps': 140,
        'maxFramerate': 99,
        'ttlMs': 999999,
        'reason': 'unknown_injected_reason',
      })!;
      expect(parsed.maxBitrateKbps, 140);
      expect(parsed.maxFramerate, 30);
      expect(parsed.ttlMs, CallVideoQualityRequest.maxTtlMs);
      expect(parsed.reason, 'receiver_loss');
      expect(
        CallVideoQualityRequest.fromSignalData({'maxBitrateKbps': -10}),
        isNull,
      );

      // Permintaan 140 kbps (tingkat 5) menang atas tingkat lokal 0
      final capped = controller.applyRemoteQualityRequest(
        const CallVideoQualityRequest(
          maxBitrateKbps: 140,
          maxFramerate: 15,
          ttlMs: 10000,
          reason: 'receiver_freeze',
        ),
      );
      expect(capped, 5);
      expect(controller.hasActiveRemoteRequest, isTrue);
      expect(controller.activeRemoteRequestMaxBitrateKbps, 140);
      expect(controller.lastTransitionReason, 'remote_request_receiver_freeze');

      const good = SenderOutboundStatsSample(
        fractionLost: 0.005,
        rttMs: 70,
        jitterMs: 10,
        availableOutgoingBitrateKbps: 2200,
      );

      // Selama belum kedaluwarsa, bahkan banyak sampel sehat tidak naik di atas tingkat 5
      for (var i = 0; i < 6; i++) {
        now = now.add(const Duration(seconds: 1));
        expect(controller.evaluate(good), 5);
      }

      // Lewat TTL 10 detik: batas dilepas, tapi naik bertahap (5 -> 4), tidak melompat ke 0
      now = now.add(const Duration(seconds: 5));
      expect(controller.evaluate(good), 5);
      expect(controller.hasActiveRemoteRequest, isFalse);
      expect(controller.activeRemoteRequestMaxBitrateKbps, isNull);
      expect(controller.evaluate(good), 5);
      expect(controller.evaluate(good), 5);
      expect(controller.evaluate(good), 4);
    });

    test('permintaan_penerima_tiba_saat_set_parameters', () async {
      var now = DateTime.utc(2026, 12, 25, 13, 10, 0);
      final controller = CallSenderQualityController(
        initialLevel: 0,
        clock: () => now,
      );
      final gateFirstSet = Completer<void>();
      var callIdx = 0;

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
      videoSender.onSetParameters = () async {
        callIdx++;
        if (callIdx == 1) {
          await gateFirstSet.future;
        }
      };

      final signaling = WebRtcSignalingService(_FakeSupabaseClient());
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([audioSender, videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );
      signaling.onRemoteVideoQualityRequest = (req) {
        final next = controller.applyRemoteQualityRequest(req);
        unawaited(signaling.applyVideoQualityLevel(next));
      };

      // Mulai apply tingkat lama 600 kbps (tingkat 2)
      final oldApply = signaling.applyVideoQualityLevel(2);
      await Future<void>.delayed(Duration.zero);
      expect(videoSender.activeInFlightSetParameters, 1);

      // Tepat di tengah setParameters, sinyal video_quality_request 140 kbps tiba
      await signaling.handleSignalForTest(
        {
          'sender': 'callee-1',
          'signal_type': 'video_quality_request',
          'data': {
            'maxBitrateKbps': 140,
            'maxFramerate': 15,
            'ttlMs': 10000,
            'reason': 'receiver_freeze',
          },
        },
        'caller-1',
        true,
      );

      gateFirstSet.complete();
      await oldApply;
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(videoSender.maxConcurrentSetParameters, 1);
      expect(videoSender.recordedMaxBitrates.last, 140000);
      expect(audioSender.setParametersCalls, 0);
      expect(audioSender.parameters.encodings!.single.active, isTrue);
      expect(
        audioSender.parameters.encodings!.single.priority,
        RTCPriorityType.high,
      );

      await signaling.cleanUp();
    });

    test('advisor_penerima_deteksi_freeze_loss_jitter_throttle_dan_ssrc_reset', () {
      var now = DateTime.utc(2026, 12, 25, 13, 20, 0);
      final advisor = CallReceiverQualityAdvisor(clock: () => now);

      // Ekstraksi field freezeCount, totalFreezesDurationSec, framesDecoded
      final extracted = CallConnectionQualityEvaluator.extractVideoInboundSample(
        [
          StatsReport('v-1', 'inbound-rtp', 1700000000.0, {
            'kind': 'video',
            'ssrc': 101,
            'packetsLost': 0,
            'packetsReceived': 100,
            'bytesReceived': 200000,
            'jitter': 0.01,
            'freezeCount': 1,
            'totalFreezesDuration': 0.4,
            'framesDecoded': 50,
          }),
        ],
      )!;
      expect(extracted.freezeCount, 1);
      expect(extracted.totalFreezesDurationSec, closeTo(0.4, 0.001));
      expect(extracted.framesDecoded, 50);

      // Baseline awal -> tidak mengirim
      expect(advisor.evaluate(extracted, dataSaverEnabled: false), isNull);

      // Freeze bersih di masa pemanasan awal (<= 4 dtk) tidak memicu permintaan
      now = now.add(const Duration(seconds: 1));
      expect(
        advisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 1700000001000,
            packetsLost: 0,
            packetsReceived: 200,
            bytesReceived: 250000, // 400 kbps
            jitterMs: 15,
            ssrc: 101,
            freezeCount: 2,
            totalFreezesDurationSec: 0.7,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );

      // Freeze baru dengan gejala jaringan (jitter > 65 ms) pada bitrate 400 kbps -> bertahap ke 250 kbps
      now = now.add(const Duration(seconds: 4));
      final freezeReq = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 1700000005000,
          packetsLost: 0,
          packetsReceived: 300,
          bytesReceived: 450000, // 400 kbps
          jitterMs: 70,
          ssrc: 101,
          freezeCount: 3,
          totalFreezesDurationSec: 1.2,
        ),
        dataSaverEnabled: false,
      );
      expect(freezeReq?.maxBitrateKbps, 250);
      expect(freezeReq?.reason, 'receiver_freeze');

      // Throttle 2 detik: freeze serupa 1 detik kemudian ditahan
      now = now.add(const Duration(seconds: 1));
      expect(
        advisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 1700000006000,
            packetsLost: 0,
            packetsReceived: 400,
            bytesReceived: 500000,
            jitterMs: 70,
            ssrc: 101,
            freezeCount: 4,
            totalFreezesDurationSec: 1.7,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );

      // Masih di dalam postFreezeEscalationGrace (1.5 dtk < 3 dtk): tidak langsung membypass ke 80 kbps
      now = now.add(const Duration(milliseconds: 500));
      expect(
        advisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 1700000006500,
            packetsLost: 0,
            packetsReceived: 420,
            bytesReceived: 505000, // 80 kbps
            jitterMs: 70,
            ssrc: 101,
            freezeCount: 5,
            totalFreezesDurationSec: 2.3,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );

      // Setelah melewati postFreezeEscalationGrace (>= 3 dtk), freeze jaringan berat <180 kbps turun ke 80 kbps
      now = now.add(const Duration(seconds: 2));
      final escalationReq = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 1700000008500,
          packetsLost: 0,
          packetsReceived: 440,
          bytesReceived: 525000, // 80 kbps
          jitterMs: 70,
          ssrc: 101,
          freezeCount: 6,
          totalFreezesDurationSec: 2.8,
        ),
        dataSaverEnabled: false,
      );
      expect(escalationReq?.maxBitrateKbps, 80);

      // Reset SSRC -> baseline baru, tidak memicu permintaan palsu
      now = now.add(const Duration(seconds: 5));
      expect(
        advisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 1700000011500,
            packetsLost: 0,
            packetsReceived: 5,
            bytesReceived: 5000,
            jitterMs: 10,
            ssrc: 202,
            freezeCount: 0,
            totalFreezesDurationSec: 0.0,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );

      // Mode hemat data mengirim refresh 250 kbps (receiver_data_saver) setelah interval 5 dtk
      now = now.add(const Duration(seconds: 1));
      final dsReq = advisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 1700000012500,
          packetsLost: 0,
          packetsReceived: 105,
          bytesReceived: 105000,
          jitterMs: 10,
          ssrc: 202,
          freezeCount: 0,
          totalFreezesDurationSec: 0.0,
        ),
        dataSaverEnabled: true,
      );
      expect(dsReq?.maxBitrateKbps, 250);
      expect(dsReq?.reason, 'receiver_data_saver');

      // 2 sampel loss sedang (6%) memicu permintaan 250 kbps
      final modAdvisor = CallReceiverQualityAdvisor(clock: () => now);
      modAdvisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 0,
          packetsLost: 0,
          packetsReceived: 100,
          bytesReceived: 100000,
          jitterMs: 10,
        ),
        dataSaverEnabled: false,
      );
      expect(
        modAdvisor.evaluate(
          const VideoInboundStatsSample(
            timestampMs: 1000,
            packetsLost: 6,
            packetsReceived: 194,
            bytesReceived: 200000,
            jitterMs: 15,
          ),
          dataSaverEnabled: false,
        ),
        isNull,
      );
      final modReq = modAdvisor.evaluate(
        const VideoInboundStatsSample(
          timestampMs: 2000,
          packetsLost: 12,
          packetsReceived: 288,
          bytesReceived: 300000,
          jitterMs: 15,
        ),
        dataSaverEnabled: false,
      );
      expect(modReq?.maxBitrateKbps, 250);
      expect(modReq?.reason, 'receiver_loss');
    });

    test('mode_hemat_data_dua_arah_dan_audio_tetap_prioritas', () async {
      SharedPreferences.setMockInitialValues({});
      final notifier = CallDataSaverNotifier();
      expect(await notifier.ensureLoaded(), isFalse);
      await notifier.setEnabled(true);
      expect(notifier.state, isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(CallDataSaverNotifier.key), isTrue);

      await notifier.toggle();
      expect(notifier.state, isFalse);
      expect(prefs.getBool(CallDataSaverNotifier.key), isFalse);

      // Plafon terkunci di tingkat 4 (250 kbps) saat hemat data aktif
      var now = DateTime.utc(2026, 12, 25, 13, 30, 0);
      final controller = CallSenderQualityController(
        initialLevel: 1,
        dataSaverEnabled: true,
        clock: () => now,
      );
      expect(controller.currentLevel, CallSenderQualityController.dataSaverMaxLevel);
      expect(controller.currentSpec.maxBitrate, 250000);
      expect(controller.currentSpec.maxFramerate, 18);

      // Dorong ke jeda lalu pulihkan: 7 -> 6 -> 5 -> 4 dan BERHENTI di 4
      const bad = SenderOutboundStatsSample(fractionLost: 0.2, rttMs: 600);
      while (!controller.isPaused) {
        now = now.add(const Duration(seconds: 1));
        controller.evaluate(bad);
      }
      expect(controller.currentLevel, CallSenderQualityController.pausedLevel);

      const good = SenderOutboundStatsSample(
        fractionLost: 0.005,
        rttMs: 70,
        jitterMs: 10,
        availableOutgoingBitrateKbps: 2200,
      );
      now = now.add(const Duration(seconds: 10));
      for (var i = 0; i < 3; i++) {
        controller.evaluate(good);
      }
      expect(controller.currentLevel, 6);

      for (final expected in const [5, 4, 4]) {
        now = now.add(const Duration(seconds: 6));
        for (var i = 0; i < 4; i++) {
          controller.evaluate(good);
        }
        expect(controller.currentLevel, expected);
      }

      // Kirim sinyal dua arah video_quality_request dan pastikan audio tidak disentuh
      final channel = _RecordingRealtimeChannel();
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
      signaling.setChannelForTest(channel);
      signaling.configureSessionForTest(
        peerConnection: _FakePeerConnection([audioSender, videoSender]),
        myUserId: 'caller-1',
        isCaller: true,
      );

      final advisor = CallReceiverQualityAdvisor(clock: () => now);
      await signaling.sendVideoQualityRequest(
        'caller-1',
        advisor.buildImmediateDataSaverRequest(),
      );
      await signaling.applyVideoQualityLevel(
        CallSenderQualityController.dataSaverMaxLevel,
      );

      expect(channel.sentMessages.single.payload['signal_type'], 'video_quality_request');
      expect(channel.sentMessages.single.payload['data']['maxBitrateKbps'], 250);
      expect(audioSender.setParametersCalls, 0);
      expect(audioSender.parameters.encodings!.single.active, isTrue);
      expect(
        audioSender.parameters.encodings!.single.priority,
        RTCPriorityType.high,
      );
      await signaling.cleanUp();
    });

    test('saran_hemat_data_tetap_tampil_sampai_diaktifkan_atau_ditutup', () {
      var now = DateTime.utc(2026, 12, 25, 14, 0, 0);
      final tracker = CallDataSaverSuggestionTracker(clock: () => now);
      bool poll({bool saver = false, bool weak = true}) => tracker.evaluate(
        isVideoCall: true,
        isConnected: true,
        isCellular: true,
        isDataSaverActive: saver,
        isSignalWeak: weak,
      );
      expect(poll(), isFalse);
      now = now.add(const Duration(seconds: 6));
      expect(poll(), isTrue);
      for (var i = 0; i < 5; i++) {
        now = now.add(const Duration(milliseconds: 500));
        expect(poll(), isTrue, reason: 'polling ke-$i harus tetap tampil');
      }
      // Sinyal membaik sesaat: banner tidak hilang sendiri.
      now = now.add(const Duration(seconds: 1));
      expect(poll(weak: false), isTrue);
      // Setelah diaktifkan, hilang dan tidak muncul lagi.
      expect(poll(saver: true), isFalse);
      now = now.add(const Duration(seconds: 30));
      expect(poll(), isFalse);
    });

    test(
      'permintaan_longgar_tidak_melonggarkan_plafon_ketat_yang_belum_kedaluwarsa',
      () {
        var now = DateTime.utc(2026, 12, 25, 14, 10, 0);
        final controller = CallSenderQualityController(
          initialLevel: 0,
          clock: () => now,
          climbCooldown: const Duration(seconds: 6),
        );
        controller.applyRemoteQualityRequest(
          const CallVideoQualityRequest(
            maxBitrateKbps: 80,
            maxFramerate: 12,
            ttlMs: 10000,
            reason: 'receiver_freeze',
          ),
        );
        final strictCap = controller.activeRemoteRequestMaxBitrateKbps;
        final strictLevel = controller.currentLevel;
        now = now.add(const Duration(seconds: 5));
        controller.applyRemoteQualityRequest(
          const CallVideoQualityRequest(
            maxBitrateKbps: 250,
            maxFramerate: 18,
            ttlMs: 10000,
            reason: 'receiver_data_saver',
          ),
        );
        expect(controller.activeRemoteRequestMaxBitrateKbps, strictCap);
        expect(controller.currentLevel, strictLevel);
        // Sampai TTL ketat habis (t+10s) batas ketat tetap berlaku.
        now = now.add(const Duration(seconds: 4));
        expect(controller.hasActiveRemoteRequest, isTrue);
        expect(controller.activeRemoteRequestMaxBitrateKbps, strictCap);
        // Sesudah habis, tidak ada batas aktif.
        now = now.add(const Duration(seconds: 2));
        expect(controller.hasActiveRemoteRequest, isFalse);
      },
    );

    testWidgets(

      'saran_otomatis_seluler_lemah_sekali_per_sesi_dan_efemeral',
      (tester) async {
        var now = DateTime.utc(2026, 12, 25, 13, 40, 0);
        final tracker = CallDataSaverSuggestionTracker(clock: () => now);

        // Wi-Fi lemah tidak pernah memicu saran
        expect(
          tracker.evaluate(
            isVideoCall: true,
            isConnected: true,
            isCellular: false,
            isDataSaverActive: false,
            isSignalWeak: true,
          ),
          isFalse,
        );
        // Seluler lemah < 6 dtk belum memicu saran
        expect(
          tracker.evaluate(
            isVideoCall: true,
            isConnected: true,
            isCellular: true,
            isDataSaverActive: false,
            isSignalWeak: true,
          ),
          isFalse,
        );
        now = now.add(const Duration(seconds: 6));
        expect(
          tracker.evaluate(
            isVideoCall: true,
            isConnected: true,
            isCellular: true,
            isDataSaverActive: false,
            isSignalWeak: true,
          ),
          isTrue,
        );
        tracker.dismiss();
        now = now.add(const Duration(seconds: 20));
        expect(
          tracker.evaluate(
            isVideoCall: true,
            isConnected: true,
            isCellular: true,
            isDataSaverActive: false,
            isSignalWeak: true,
          ),
          isFalse,
        );

        // Widget banner tanpa BackdropFilter
        var accepted = false;
        var dismissed = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: Scaffold(
              body: CallDataSaverSuggestionBanner(
                onAccept: () => accepted = true,
                onDismiss: () => dismissed = true,
              ),
            ),
          ),
        );
        expect(find.byType(BackdropFilter), findsNothing);
        await tester.tap(find.byKey(const Key('call_data_saver_suggestion_accept')));
        await tester.tap(find.byKey(const Key('call_data_saver_suggestion_dismiss')));
        expect(accepted, isTrue);
        expect(dismissed, isTrue);

        // Toggle efemeral di CallE2eeBadge bottom sheet
        bool? toggledValue;
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: Scaffold(
              body: CallE2eeBadge(
                callId: 'c1',
                myUserId: 'u1',
                remoteUserId: 'u2',
                chatName: 'Mika',
                isCallDataSaverEnabled: false,
                onToggleCallDataSaver: (v) => toggledValue = v,
              ),
            ),
          ),
        );
        await tester.tap(find.byType(CallE2eeBadge));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('call_sheet_data_saver_switch')));
        await tester.pump();
        expect(toggledValue, isTrue);

        // Tile di StorageSettingsScreen
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final dataSaverNotifier = CallDataSaverNotifier(prefs);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              callDataSaverProvider.overrideWith((_) => dataSaverNotifier),
            ],
            child: MaterialApp(
              theme: MekaarTheme.darkTheme(),
              home: StorageSettingsScreen(storageService: _StubStorageService()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('storage_call_data_saver_tile')),
          200,
        );
        expect(find.text(MekaarCopy.callDataSaverTitle), findsOneWidget);
        await tester.tap(
          find.byKey(const ValueKey('storage_call_data_saver_tile')),
        );
        await tester.pump();
        expect(dataSaverNotifier.state, isTrue);
      },
    );

    testWidgets(
      'keadaan_audio_saja_jujur_dan_diagnostik_tahap2',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: const Scaffold(
              body: CallRemoteVideoPlaceholder(
                chatName: 'Mika',
                videoState: CallVideoMediaState.pausedWeakSignal,
              ),
            ),
          ),
        );
        expect(
          find.text('Sinyal lemah — video dijeda, suara tetap aktif.'),
          findsOneWidget,
        );

        final collector = CallDiagnosticsCollector(
          clock: () => DateTime.utc(2026, 12, 25, 13, 50, 0),
        );
        collector.setDataSaverEnabled(true);
        collector.recordRemoteQualityCap(140, receivedNew: true);
        collector.recordLocalQualityRequestSent();
        final report = collector.toSanitizedReportText();
        expect(report, contains('dataSaverEnabled=true'));
        expect(report, contains('remoteQualityCapKbps=140'));
        expect(report, contains('remoteQualityReqSent=1 received=1'));

        final signalingSrc = File(
          'lib/data/services/webrtc_signaling_service.dart',
        ).readAsStringSync();
        expect(RegExp(r'\b(640|480)\b').hasMatch(signalingSrc), isFalse);
      },
    );
  });
}
