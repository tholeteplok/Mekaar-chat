import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/data/services/turn_credentials_service.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';
import 'package:mekaar_chat/features/chat/utils/call_ice_recovery_policy.dart';
import 'package:mekaar_chat/features/chat/utils/call_sender_quality_controller.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeVideoTrack extends Fake implements MediaStreamTrack {
  @override
  final String? kind = 'video';
}

class _FakeVideoSender extends Fake implements RTCRtpSender {
  @override
  final MediaStreamTrack? track = _FakeVideoTrack();

  @override
  RTCRtpParameters parameters = RTCRtpParameters(
    encodings: <RTCRtpEncoding>[RTCRtpEncoding(maxBitrate: 1500000)],
  );

  int setParametersCalls = 0;
  final List<int?> recordedMaxBitrates = <int?>[];

  @override
  Future<bool> setParameters(RTCRtpParameters parameters) async {
    setParametersCalls++;
    final map = parameters.toMap();
    final encodings = map['encodings'] as List<dynamic>;
    final first = encodings.first as Map<String, dynamic>;
    recordedMaxBitrates.add(first['maxBitrate'] as int?);
    this.parameters = parameters;
    return true;
  }
}

class _FakePeerConnection extends Fake implements RTCPeerConnection {
  final List<RTCRtpSender> _senders;
  int restartIceCalls = 0;
  int createOfferCalls = 0;

  _FakePeerConnection({List<RTCRtpSender>? senders})
    : _senders = senders ?? const <RTCRtpSender>[];

  @override
  Future<List<RTCRtpSender>> getSenders() async => _senders;

  @override
  Future<void> restartIce() async {
    restartIceCalls++;
  }

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async {
    createOfferCalls++;
    return RTCSessionDescription('v=0\no=- 1 2 IN IP4 127.0.0.1\n', 'offer');
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}

StatsReport _inboundReport({
  required String id,
  required String kind,
  required int ssrc,
  required int bytes,
  required int packets,
}) => StatsReport(id, 'inbound-rtp', 1000, <String, dynamic>{
  'kind': kind,
  'ssrc': ssrc,
  'bytesReceived': bytes,
  'packetsReceived': packets,
});

List<String> _flattenUrls(Map<String, dynamic> config) {
  final servers = config['iceServers'] as List<Map<String, dynamic>>;
  return servers
      .expand((s) => s['urls'] is List ? (s['urls'] as List) : [s['urls']])
      .map((e) => e.toString())
      .toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    TurnCredentialsService.resetForTest();
    WebRtcConfig.clockOverride = null;
  });

  tearDown(() {
    TurnCredentialsService.resetForTest();
    WebRtcConfig.clockOverride = null;
  });

  group('Tahap 4a — STUN 6->2, iceCandidatePoolSize, TURN UDP, dan pre-warm', () {
    test(
      'buildIceConfiguration memakai tepat 2 STUN dan iceCandidatePoolSize 2',
      () {
        final config = WebRtcConfig.buildIceConfiguration(relayOnly: false);
        expect(config['sdpSemantics'], equals('unified-plan'));
        expect(
          config['iceCandidatePoolSize'],
          equals(WebRtcConfig.defaultIceCandidatePoolSize),
        );
        expect(config['iceCandidatePoolSize'], equals(2));
        expect(config.containsKey('iceTransportPolicy'), isFalse);

        final allUrls = _flattenUrls(config);
        final stunUrls = allUrls.where((u) => u.startsWith('stun:')).toList();
        expect(
          stunUrls,
          equals(<String>[
            'stun:stun.l.google.com:19302',
            'stun:stun.cloudflare.com:3478',
          ]),
        );
        expect(stunUrls.any((u) => u.contains('stun1.')), isFalse);
        expect(stunUrls.any((u) => u.contains('stun2.')), isFalse);
        expect(stunUrls.any((u) => u.contains('stun3.')), isFalse);
        expect(stunUrls.any((u) => u.contains('stun4.')), isFalse);
        // Fallback TCP & OpenRelay tetap dipertahankan
        expect(
          allUrls.any(
            (u) => u.contains('openrelay.metered.ca:443?transport=tcp'),
          ),
          isTrue,
        );
      },
    );

    test(
      'prioritizeUdpTurnUrls mengurutkan UDP -> TCP -> TLS tanpa membuang fallback',
      () {
        final input = <String>[
          '  stun:stun.cloudflare.com:3478  ',
          'turns:turn.cloudflare.com:5349?transport=tcp',
          'turn:turn.cloudflare.com:3478?transport=tcp',
          'turn:turn.cloudflare.com:3478?transport=udp',
          'turn:turn.cloudflare.com:80',
          '',
        ];

        final ordered = WebRtcConfig.prioritizeUdpTurnUrls(input);
        expect(
          ordered,
          equals(<String>[
            'turn:turn.cloudflare.com:3478?transport=udp',
            'turn:turn.cloudflare.com:80',
            'turn:turn.cloudflare.com:3478?transport=tcp',
            'turns:turn.cloudflare.com:5349?transport=tcp',
            'stun:stun.cloudflare.com:3478',
          ]),
        );

        final stripped = WebRtcConfig.prioritizeUdpTurnUrls(
          input,
          stripStun: true,
        );
        expect(stripped.any((u) => u.startsWith('stun:')), isFalse);
        expect(
          stripped,
          equals(<String>[
            'turn:turn.cloudflare.com:3478?transport=udp',
            'turn:turn.cloudflare.com:80',
            'turn:turn.cloudflare.com:3478?transport=tcp',
            'turns:turn.cloudflare.com:5349?transport=tcp',
          ]),
        );
      },
    );

    test(
      'relayOnly menyaring stun dari salinan dynamicTurn tanpa memutasi cache asli',
      () {
        final cached = <String, dynamic>{
          'urls': <String>[
            'stun:stun.cloudflare.com:3478',
            'turns:turn.cloudflare.com:5349?transport=tcp',
            'turn:turn.cloudflare.com:3478?transport=tcp',
            'turn:turn.cloudflare.com:3478?transport=udp',
          ],
          'username': 'cf_u',
          'credential': 'cf_c',
        };
        final originalUrls = List<String>.from(cached['urls'] as List<String>);

        final relayConfig = WebRtcConfig.buildIceConfiguration(
          relayOnly: true,
          dynamicTurn: cached,
        );
        expect(relayConfig['iceTransportPolicy'], equals('relay'));
        expect(relayConfig['iceCandidatePoolSize'], equals(2));

        final relayUrls = _flattenUrls(relayConfig);
        expect(relayUrls.any((u) => u.startsWith('stun:')), isFalse);
        expect(
          relayUrls,
          equals(<String>[
            'turn:turn.cloudflare.com:3478?transport=udp',
            'turn:turn.cloudflare.com:3478?transport=tcp',
            'turns:turn.cloudflare.com:5349?transport=tcp',
          ]),
        );

        // Cache asli tidak boleh termutasi
        expect(cached['urls'], equals(originalUrls));
      },
    );

    test(
      'relayOnly jatuh ke fallback bila dynamicTurn hanya berisi URL stun',
      () {
        final stunOnly = <String, dynamic>{
          'urls': <String>['stun:stun.cloudflare.com:3478'],
          'username': 'cf_u',
          'credential': 'cf_c',
        };

        final config = WebRtcConfig.buildIceConfiguration(
          relayOnly: true,
          dynamicTurn: stunOnly,
        );
        final urls = _flattenUrls(config);
        expect(urls.any((u) => u.startsWith('stun:')), isFalse);
        expect(
          urls.any((u) => u.startsWith('turn:openrelay.metered.ca')),
          isTrue,
        );
      },
    );

    test(
      'prewarm idempoten, deduplikasi dengan fetchIceServerEntry, dan aman saat gagal',
      () async {
        const nowEpoch = 1765000000;
        TurnCredentialsService.clockOverride = () => nowEpoch;
        WebRtcConfig.clockOverride = () => nowEpoch;

        var fetchCount = 0;
        final completer = Completer<Map<String, dynamic>>();
        TurnCredentialsService.fetcherOverride = () {
          fetchCount++;
          return completer.future;
        };

        expect(TurnCredentialsService.hasInFlightFetch, isFalse);
        TurnCredentialsService.prewarm();
        TurnCredentialsService.prewarm();
        expect(TurnCredentialsService.hasInFlightFetch, isTrue);
        expect(fetchCount, equals(1));

        // CallScreen menumpang fetch in-flight yang sama
        final joinedFuture = TurnCredentialsService.fetchIceServerEntry(
          timeout: const Duration(seconds: 3),
        );
        completer.complete(<String, dynamic>{
          'iceServers': <String, dynamic>{
            'urls': <String>[
              'turns:turn.cloudflare.com:5349?transport=tcp',
              'turn:turn.cloudflare.com:3478?transport=udp',
            ],
            'username': 'guest_u',
            'credential': 'guest_c',
          },
          'expiresAt': nowEpoch + 86400,
        });

        final resolved = await joinedFuture;
        expect(resolved, isNotNull);
        expect(resolved!['username'], equals('guest_u'));
        expect(
          resolved['urls'],
          equals(<String>[
            'turn:turn.cloudflare.com:3478?transport=udp',
            'turns:turn.cloudflare.com:5349?transport=tcp',
          ]),
        );
        expect(fetchCount, equals(1));
        expect(TurnCredentialsService.hasInFlightFetch, isFalse);

        // Prewarm lagi saat cache segar tidak memicu request baru
        TurnCredentialsService.prewarm();
        expect(fetchCount, equals(1));

        // Prewarm saat backend error tidak melempar exception
        TurnCredentialsService.clearCache();
        TurnCredentialsService.fetcherOverride = () async =>
            throw Exception('network down');
        expect(() => TurnCredentialsService.prewarm(), returnsNormally);
        await Future<void>.delayed(Duration.zero);
        expect(TurnCredentialsService.cachedEntry, isNull);
        expect(TurnCredentialsService.hasInFlightFetch, isFalse);
      },
    );

    test(
      'diagnostik mencatat turnPrewarmJoined tanpa v=0 atau kebocoran IP',
      () {
        final collector = CallDiagnosticsCollector(
          clock: () => DateTime.utc(2026, 12, 25, 17, 0, 0),
        );
        expect(collector.latestSnapshot.turnPrewarmJoined, isFalse);
        expect(
          collector.toSanitizedReportText(),
          contains('turnPrewarmJoined=false'),
        );

        collector.recordSessionContext(
          turnSource: 'cloudflare',
          turnFetchOutcome: 'fresh',
          turnFetchMs: 42,
          turnPrewarmJoined: true,
          relayOnly: false,
          captureProfile: '1280x720@30',
        );
        final report = collector.toSanitizedReportText();
        expect(report, contains('turnPrewarmJoined=true'));
        expect(report.contains('v=0'), isFalse);

        collector.reset();
        expect(collector.latestSnapshot.turnPrewarmJoined, isFalse);
        expect(
          collector.toSanitizedReportText(),
          contains('turnPrewarmJoined=false'),
        );
      },
    );

    test(
      'guardrail pre-warm terpasang di jalur callee/main isolate dan tidak di background handler',
      () {
        final incomingSrc = File(
          'lib/features/chat/screens/incoming_call_screen.dart',
        ).readAsStringSync();
        expect(incomingSrc, contains('TurnCredentialsService.prewarm();'));

        final listenerSrc = File(
          'lib/features/chat/providers/call_invitation_listener.dart',
        ).readAsStringSync();
        final suppressIdx = listenerSrc.indexOf(
          'if (policyAction == LockedNotificationAction.suppressSilent)',
        );
        final listenerPrewarmIdx = listenerSrc.indexOf(
          'TurnCredentialsService.prewarm();',
        );
        expect(suppressIdx, greaterThan(-1));
        expect(listenerPrewarmIdx, greaterThan(suppressIdx));

        final pushSrc = File(
          'lib/data/services/push_notification_service.dart',
        ).readAsStringSync();
        final bgEndIdx = pushSrc.indexOf('class PushNotificationService');
        final bgSection = pushSrc.substring(0, bgEndIdx);
        expect(bgSection.contains('TurnCredentialsService.prewarm()'), isFalse);
        final fgSuppressIdx = pushSrc.indexOf(
          'if (callAction == LockedNotificationAction.suppressSilent)',
          bgEndIdx,
        );
        final fgPrewarmIdx = pushSrc.indexOf(
          'TurnCredentialsService.prewarm();',
          bgEndIdx,
        );
        expect(fgSuppressIdx, greaterThan(-1));
        expect(fgPrewarmIdx, greaterThan(fgSuppressIdx));

        final mainSrc = File('lib/main.dart').readAsStringSync();
        final routeGateIdx = mainSrc.indexOf('PostUnlockRouteTarget.openRoute');
        final mainPrewarmIdx = mainSrc.indexOf(
          'TurnCredentialsService.prewarm();',
        );
        expect(routeGateIdx, greaterThan(-1));
        expect(mainPrewarmIdx, greaterThan(routeGateIdx));

        // Pastikan timeout callee tetap 3 detik
        final callScreenSrc = File(
          'lib/features/chat/screens/call_screen.dart',
        ).readAsStringSync();
        expect(
          callScreenSrc,
          contains('(widget.isCaller || userRequestedRelay) ? 6 : 3'),
        );
      },
    );
  });

  group('Tahap 4b — Percepatan ICE restart saat disconnected & media berhenti', () {
    test(
      'disconnected_dengan_media_berhenti_mempercepat_ice_restart_sebelum_grace',
      () async {
        final dummyClient = SupabaseClient(
          'https://example.supabase.co',
          'anon',
        );
        final pc = _FakePeerConnection();
        final service = WebRtcSignalingService(
          dummyClient,
          iceDisconnectedGrace: const Duration(seconds: 3),
          iceRestartAttemptTimeout: const Duration(milliseconds: 200),
        );
        service.reconnectChannelOverride = () async {};
        service.sendSignalOverride = (_, _, _) async {};
        service.configureSessionForTest(
          peerConnection: pc,
          myUserId: 'caller-1',
          isCaller: true,
          everConnected: true,
        );

        final detector = CallMediaStallDetector();

        service.handleIceConnectionStateForTest(
          RTCIceConnectionState.RTCIceConnectionStateDisconnected,
        );
        expect(service.isIceDisconnectedWaitingGrace, isTrue);

        final frozenReports = <StatsReport>[
          _inboundReport(
            id: 'a1',
            kind: 'audio',
            ssrc: 101,
            bytes: 5000,
            packets: 50,
          ),
          _inboundReport(
            id: 'v1',
            kind: 'video',
            ssrc: 202,
            bytes: 90000,
            packets: 120,
          ),
        ];
        // Sampel 1: baseline
        expect(detector.evaluate(frozenReports), isFalse);
        // Sampel 2: 0 byte/paket pertama (belum cukup)
        expect(detector.evaluate(frozenReports), isFalse);
        expect(detector.consecutiveStallSamples, equals(1));
        // Sampel 3: 0 byte/paket ke-2 -> stall terkonfirmasi
        expect(detector.evaluate(frozenReports), isTrue);

        expect(service.accelerateDisconnectedIceRestartIfPending(), isTrue);
        await Future<void>.delayed(Duration.zero);
        expect(pc.restartIceCalls, equals(1));
        expect(pc.createOfferCalls, equals(1));
        expect(service.isIceDisconnectedWaitingGrace, isFalse);

        // Pemanggilan ulang saat sudah restart menjadi no-op
        expect(service.accelerateDisconnectedIceRestartIfPending(), isFalse);
        await service.cleanUp();
      },
    );

    test(
      'disconnected_tetapi_audio_masih_mengalir_tidak_mempercepat_restart',
      () async {
        final dummyClient = SupabaseClient(
          'https://example.supabase.co',
          'anon',
        );
        final pc = _FakePeerConnection();
        final service = WebRtcSignalingService(
          dummyClient,
          iceDisconnectedGrace: const Duration(seconds: 3),
        );
        service.reconnectChannelOverride = () async {};
        service.sendSignalOverride = (_, _, _) async {};
        service.configureSessionForTest(
          peerConnection: pc,
          myUserId: 'caller-1',
          isCaller: true,
          everConnected: true,
        );

        final detector = CallMediaStallDetector();
        service.handleIceConnectionStateForTest(
          RTCIceConnectionState.RTCIceConnectionStateDisconnected,
        );
        expect(service.isIceDisconnectedWaitingGrace, isTrue);

        // Video 0 byte (mis. dijeda/kamera mati), tetapi audio tetap mengalir
        expect(
          detector.evaluate(<StatsReport>[
            _inboundReport(
              id: 'a1',
              kind: 'audio',
              ssrc: 101,
              bytes: 1000,
              packets: 10,
            ),
            _inboundReport(
              id: 'v1',
              kind: 'video',
              ssrc: 202,
              bytes: 50000,
              packets: 80,
            ),
          ]),
          isFalse,
        );
        expect(
          detector.evaluate(<StatsReport>[
            _inboundReport(
              id: 'a1',
              kind: 'audio',
              ssrc: 101,
              bytes: 1400,
              packets: 14,
            ),
            _inboundReport(
              id: 'v1',
              kind: 'video',
              ssrc: 202,
              bytes: 50000,
              packets: 80,
            ),
          ]),
          isFalse,
        );
        expect(
          detector.evaluate(<StatsReport>[
            _inboundReport(
              id: 'a1',
              kind: 'audio',
              ssrc: 101,
              bytes: 1800,
              packets: 18,
            ),
            _inboundReport(
              id: 'v1',
              kind: 'video',
              ssrc: 202,
              bytes: 50000,
              packets: 80,
            ),
          ]),
          isFalse,
        );
        expect(detector.consecutiveStallSamples, equals(0));
        expect(pc.restartIceCalls, equals(0));
        expect(service.isIceDisconnectedWaitingGrace, isTrue);
        await service.cleanUp();
      },
    );

    test(
      'connected_bitrate_rendah_atau_freeze_tidak_pernah_memicu_ice_restart',
      () async {
        final dummyClient = SupabaseClient(
          'https://example.supabase.co',
          'anon',
        );
        final pc = _FakePeerConnection();
        final service = WebRtcSignalingService(
          dummyClient,
          iceDisconnectedGrace: const Duration(seconds: 3),
        );
        service.reconnectChannelOverride = () async {};
        service.sendSignalOverride = (_, _, _) async {};
        service.configureSessionForTest(
          peerConnection: pc,
          myUserId: 'caller-1',
          isCaller: true,
          everConnected: true,
        );

        service.handleIceConnectionStateForTest(
          RTCIceConnectionState.RTCIceConnectionStateConnected,
        );
        expect(service.isIceDisconnectedWaitingGrace, isFalse);
        expect(service.accelerateDisconnectedIceRestartIfPending(), isFalse);
        expect(pc.restartIceCalls, equals(0));
        expect(service.totalIceRestartsTriggered, equals(0));
        await service.cleanUp();
      },
    );

    test('ssrc_atau_counter_reset_saat_disconnected_mereset_baseline', () {
      final detector = CallMediaStallDetector();

      expect(
        detector.evaluate(<StatsReport>[
          _inboundReport(
            id: 'a1',
            kind: 'audio',
            ssrc: 101,
            bytes: 5000,
            packets: 50,
          ),
        ]),
        isFalse,
      );
      expect(
        detector.evaluate(<StatsReport>[
          _inboundReport(
            id: 'a1',
            kind: 'audio',
            ssrc: 101,
            bytes: 5000,
            packets: 50,
          ),
        ]),
        isFalse,
      );
      expect(detector.consecutiveStallSamples, equals(1));

      // Counter turun -> reset baseline, bukan stall
      expect(
        detector.evaluate(<StatsReport>[
          _inboundReport(
            id: 'a1',
            kind: 'audio',
            ssrc: 101,
            bytes: 200,
            packets: 2,
          ),
        ]),
        isFalse,
      );
      expect(detector.consecutiveStallSamples, equals(0));

      // SSRC baru -> reset baseline, bukan stall
      expect(
        detector.evaluate(<StatsReport>[
          _inboundReport(
            id: 'a2',
            kind: 'audio',
            ssrc: 999,
            bytes: 200,
            packets: 2,
          ),
        ]),
        isFalse,
      );
      expect(detector.consecutiveStallSamples, equals(0));
    });

    test(
      'pasca_restart_tingkat_rendah_ditahan_diterapkan_ulang_dan_pulih_bertahap',
      () async {
        var now = DateTime.utc(2026, 12, 25, 18, 0, 0);
        final controller = CallSenderQualityController(
          initialLevel: 0,
          clock: () => now,
          climbCooldown: const Duration(seconds: 6),
        );
        final heldLevel = controller.onIceRestartOrNetworkChange(
          isCellularOrUnknown: true,
          reason: 'ice_restart_hold',
        );
        expect(
          heldLevel,
          greaterThanOrEqualTo(
            CallSenderQualityController.conservativeInitialLevel,
          ),
        );

        final sender = _FakeVideoSender();
        final pc = _FakePeerConnection(senders: <RTCRtpSender>[sender]);
        final dummyClient = SupabaseClient(
          'https://example.supabase.co',
          'anon',
        );
        final service = WebRtcSignalingService(dummyClient);
        service.configureSessionForTest(
          peerConnection: pc,
          myUserId: 'caller-1',
          isCaller: true,
          everConnected: true,
        );
        await service.applyVideoQualityLevel(heldLevel);
        final callsBeforeReconnect = sender.setParametersCalls;

        service.handleIceConnectionStateForTest(
          RTCIceConnectionState.RTCIceConnectionStateConnected,
        );
        await Future<void>.delayed(Duration.zero);
        expect(sender.setParametersCalls, greaterThan(callsBeforeReconnect));
        expect(
          sender.recordedMaxBitrates.last,
          equals(CallSenderQualityController.ladder[heldLevel].maxBitrate),
        );

        // Sampel baik pertama tidak langsung melompat ke level 0
        const good = SenderOutboundStatsSample(
          fractionLost: 0.005,
          rttMs: 65,
          jitterMs: 10,
          availableOutgoingBitrateKbps: 2500,
        );
        now = now.add(const Duration(seconds: 1));
        expect(controller.evaluate(good), equals(heldLevel));
        now = now.add(const Duration(seconds: 6));
        controller.evaluate(good);
        now = now.add(const Duration(seconds: 1));
        controller.evaluate(good);
        now = now.add(const Duration(seconds: 1));
        final climbed = controller.evaluate(good);
        expect(climbed, greaterThanOrEqualTo(heldLevel - 1));
        expect(climbed, greaterThan(0));

        // Polling dipercepat 500 ms saat reconnecting meski sebelumnya sehat
        expect(
          CallSenderQualityController.nextStatsPollInterval(
            isWeakConnection: false,
            currentLevel: 0,
            consecutiveBadSamples: 0,
            isReconnecting: true,
          ),
          equals(const Duration(milliseconds: 500)),
        );
        await service.cleanUp();
      },
    );

    test('guardrail_struktural_call_screen_dan_signaling_tetap_utuh', () {
      final callScreenSrc = File(
        'lib/features/chat/screens/call_screen.dart',
      ).readAsStringSync();
      expect(
        RegExp(r'liveRegion:\s*true').allMatches(callScreenSrc).length,
        equals(3),
      );
      expect(callScreenSrc.contains('.getStats('), isFalse);

      final signalingSrc = File(
        'lib/data/services/webrtc_signaling_service.dart',
      ).readAsStringSync();
      expect(
        RegExp(r'\.getStats\(').allMatches(signalingSrc).length,
        equals(1),
      );
    });
  });
}
