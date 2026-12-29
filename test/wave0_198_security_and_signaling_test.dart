import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/data/services/sos_streaming_service.dart';
import 'package:mekaar_chat/data/services/turn_credentials_service.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakePeerConnection extends Fake implements RTCPeerConnection {
  int createOfferCalls = 0;
  int createAnswerCalls = 0;
  int setRemoteDescriptionCalls = 0;
  int addCandidateCalls = 0;

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async {
    createOfferCalls++;
    return RTCSessionDescription('v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n', 'offer');
  }

  @override
  Future<RTCSessionDescription> createAnswer([
    Map<String, dynamic>? constraints,
  ]) async {
    createAnswerCalls++;
    return RTCSessionDescription('v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n', 'answer');
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {
    setRemoteDescriptionCalls++;
  }

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    addCandidateCalls++;
  }

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}

  @override
  Function(RTCIceCandidate candidate)? onIceCandidate;

  @override
  Function(RTCTrackEvent event)? onTrack;

  @override
  Function(RTCPeerConnectionState state)? onConnectionState;

  @override
  Function(RTCIceConnectionState state)? onIceConnectionState;
}

class _FakeRealtimeChannel extends RealtimeChannel {
  final String channelTopic;
  final RealtimeChannelConfig opts;

  _FakeRealtimeChannel({
    required this.channelTopic,
    required this.opts,
  }) : super(channelTopic, RealtimeClient('ws://localhost:1234/realtime'));

  @override
  RealtimeChannel onBroadcast({
    required String event,
    required void Function(Map<String, dynamic> payload) callback,
  }) => this;

  @override
  RealtimeChannel subscribe([
    void Function(RealtimeSubscribeStatus status, Object? error)? callback,
    Duration? timeout,
  ]) {
    scheduleMicrotask(() => callback?.call(RealtimeSubscribeStatus.subscribed, null));
    return this;
  }

  @override
  Future<ChannelResponse> sendBroadcastMessage({
    required String event,
    required Map<String, dynamic> payload,
  }) async => ChannelResponse.ok;

  @override
  Future<String> unsubscribe([Duration? timeout]) async => 'ok';
}

class _RecordingSupabaseClient extends SupabaseClient {
  final List<_FakeRealtimeChannel> createdChannels = [];

  _RecordingSupabaseClient()
    : super('https://example.supabase.co', 'public-anon-key');

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) {
    final ch = _FakeRealtimeChannel(channelTopic: name, opts: opts);
    createdChannels.add(ch);
    return ch;
  }

  @override
  Future<String> removeChannel(RealtimeChannel channel) async => 'ok';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    TurnCredentialsService.resetForTest();
    WebRtcConfig.resetForTest();
  });

  tearDown(() {
    TurnCredentialsService.resetForTest();
    WebRtcConfig.resetForTest();
  });

  group('Migration 198 SQL contract', () {
    final sqlFile = File(
      'supabase/migrations/198_wave0_realtime_user_devices_and_call_auth.sql',
    );

    test('policy67_sos_stream_bocor: tidak ada negasi NOT (topic LIKE dan tepat 4 policy positif', () {
      expect(sqlFile.existsSync(), isTrue);
      final sql = sqlFile.readAsStringSync();

      expect(sql.contains('NOT (topic LIKE'), isFalse);
      expect(sql, contains("realtime.topic() LIKE 'room\\_call:%' ESCAPE '\\'"));
      expect(sql, contains("realtime.topic() LIKE 'sos\\_stream:%' ESCAPE '\\'"));
      expect(sql, contains('public.is_call_pair_unblocked(c.id)'));
      expect(sql, contains('public.is_user_active()'));
      expect(
        RegExp(r'CREATE POLICY\s+').allMatches(sql).length,
        equals(4),
      );
    });

    test('user_devices_patch_langsung: mencabut INSERT/UPDATE/DELETE dan 3 policy tulis lama', () {
      final sql = sqlFile.readAsStringSync();
      expect(sql, contains('DROP POLICY IF EXISTS "Users can insert own devices" ON public.user_devices;'));
      expect(sql, contains('DROP POLICY IF EXISTS "Users can update own devices" ON public.user_devices;'));
      expect(sql, contains('DROP POLICY IF EXISTS "Users can delete own devices" ON public.user_devices;'));
      expect(
        sql,
        contains('REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.user_devices FROM PUBLIC, anon, authenticated;'),
      );

      // Pastikan nol tulis langsung ke user_devices di lib/
      final libDir = Directory('lib');
      final directWrites = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final content = entity.readAsStringSync();
        if (RegExp(
          r"""\.from\(\s*['"]user_devices['"]\s*\)\s*\.(insert|update|upsert|delete)""",
        ).hasMatch(content)) {
          directWrites.add(entity.path);
        }
      }
      expect(directWrites, isEmpty);
    });

    test('is_call_authorized bebas oracle, membatasi room normal/guardian, dan rate limit', () {
      final sql = sqlFile.readAsStringSync();
      expect(sql, contains('CREATE TABLE IF NOT EXISTS public.call_auth_rate_limits'));
      expect(sql, contains('IF p_caller_id IS DISTINCT FROM v_uid THEN'));
      expect(sql, contains("cr.room_type IN ('normal', 'guardian')"));
      expect(sql, contains('IF v_attempt_count > 20 THEN'));
      expect(sql, contains('RETURN FALSE;'));
    });
  });

  group('relayonly_fail_open & release openrelay guard', () {
    test('evaluateRelayCallPolicy abortNoPrivateTurn saat TURN privat tidak tersedia', () {
      expect(
        WebRtcConfig.evaluateRelayCallPolicy(
          userRequestedRelay: true,
          dynamicTurn: null,
          includeCachedDynamic: false,
        ),
        equals(RelayCallDecision.abortNoPrivateTurn),
      );
      expect(
        WebRtcConfig.evaluateRelayCallPolicy(
          userRequestedRelay: false,
          dynamicTurn: null,
          includeCachedDynamic: false,
        ),
        equals(RelayCallDecision.directAllowed),
      );
    });

    test('buildIceConfiguration(relayOnly: true) melempar RelayTurnUnavailableException bila kosong atau stun-only', () {
      expect(
        () => WebRtcConfig.buildIceConfiguration(
          relayOnly: true,
          dynamicTurn: null,
          includeCachedDynamic: false,
        ),
        throwsA(isA<RelayTurnUnavailableException>()),
      );

      final stunOnly = <String, dynamic>{
        'urls': <String>['stun:stun.cloudflare.com:3478'],
        'username': 'cf_u',
        'credential': 'cf_c',
      };
      expect(
        () => WebRtcConfig.buildIceConfiguration(
          relayOnly: true,
          dynamicTurn: stunOnly,
          includeCachedDynamic: false,
        ),
        throwsA(isA<RelayTurnUnavailableException>()),
      );
    });

    test('simulasi release build tidak memuat openrelay.metered.ca', () {
      WebRtcConfig.allowOpenRelayFallbackOverride = false;
      final config = WebRtcConfig.buildIceConfiguration(
        relayOnly: false,
        includeCachedDynamic: false,
      );
      final servers = config['iceServers'] as List<Map<String, dynamic>>;
      final allUrls = servers
          .expand((s) => s['urls'] is List ? (s['urls'] as List) : [s['urls']])
          .map((e) => e.toString())
          .toList();

      expect(allUrls.any((u) => u.contains('openrelay.metered.ca')), isFalse);
      expect(WebRtcConfig.describeTurnSource(config), equals('none'));
    });

    test('guardrail sumber: literal openrelay.metered.ca hanya berada di bawah kDebugMode', () {
      final src = File('lib/core/constants/webrtc_config.dart').readAsStringSync();
      expect(src, contains('else if (kDebugMode && (allowOpenRelayFallbackOverride ?? true))'));
      expect(src, contains("if (kDebugMode && turnUrls.any((u) => u.contains('openrelay.metered.ca')))"));
    });

    test('defense-in-depth: onIceCandidate membuang host dan srflx saat isRelayOnly aktif', () async {
      final client = _RecordingSupabaseClient();
      final pc = _FakePeerConnection();
      final sent = <Map<String, dynamic>>[];

      final service = WebRtcSignalingService(
        client,
        configuration: WebRtcConfig.buildIceConfiguration(
          relayOnly: true,
          dynamicTurn: {
            'urls': ['turn:turn.cloudflare.com:3478?transport=udp'],
            'username': 'u',
            'credential': 'c',
          },
          includeCachedDynamic: false,
        ),
      );
      service.createPeerConnectionOverride = (_) async => pc;
      service.sendSignalOverride = (_, type, data) async {
        sent.add({'type': type, 'data': data});
      };

      await service.startSignaling(
        roomId: 'r-1',
        callId: 'c-1',
        myUserId: 'caller-1',
        expectedPeerUserId: 'callee-1',
        isCaller: true,
        isVideo: true,
      );

      expect(client.createdChannels, isNotEmpty);
      expect(client.createdChannels.last.opts.private, isTrue);

      pc.onIceCandidate?.call(RTCIceCandidate('candidate:1 1 UDP 2122252543 192.168.1.5 5000 typ host', '0', 0));
      pc.onIceCandidate?.call(RTCIceCandidate('candidate:2 1 UDP 1686052607 203.0.113.5 5001 typ srflx', '0', 0));
      pc.onIceCandidate?.call(RTCIceCandidate('candidate:3 1 UDP 41885439 198.51.100.2 3478 typ relay', '0', 0));

      final candSignals = sent.where((e) => e['type'] == 'candidate').toList();
      expect(candSignals, hasLength(1));
      expect((candSignals.first['data'] as Map)['candidate'], contains('typ relay'));
      expect(service.localCandidateCount, equals(1));

      await service.cleanUp();
    });
  });

  group('Interleaving 1..3 — Wave 0', () {
    test('Interleaving 1: TURN tiba sesudah timeout tetap abortNoPrivateTurn tanpa crash', () async {
      const nowEpoch = 1765000000;
      TurnCredentialsService.clockOverride = () => nowEpoch;
      WebRtcConfig.clockOverride = () => nowEpoch;

      final completer = Completer<Map<String, dynamic>>();
      TurnCredentialsService.fetcherOverride = () => completer.future;

      final timedOutResult = await TurnCredentialsService.fetchIceServerEntry(
        timeout: const Duration(milliseconds: 25),
      );
      expect(timedOutResult, isNull);

      // Kredensial tiba terlambat sesudah timeout
      completer.complete({
        'iceServers': {
          'urls': ['turn:turn.cloudflare.com:3478?transport=udp'],
          'username': 'late_u',
          'credential': 'late_c',
        },
        'expiresAt': nowEpoch + 14400,
      });
      await Future<void>.delayed(const Duration(milliseconds: 10));

      // Evaluasi dengan hasil timeout (includeCachedDynamic: false) tetap fail-closed
      expect(
        WebRtcConfig.evaluateRelayCallPolicy(
          userRequestedRelay: true,
          dynamicTurn: timedOutResult,
          includeCachedDynamic: false,
        ),
        equals(RelayCallDecision.abortNoPrivateTurn),
      );
      // Cache tetap terisi aman untuk panggilan berikutnya
      expect(TurnCredentialsService.cachedEntry?['username'], equals('late_u'));
    });

    test('Interleaving 2a: payload signaling pengirim asing ditolak di tengah handshake panggilan', () async {
      final client = _RecordingSupabaseClient();
      final pc = _FakePeerConnection();
      var hangupCalled = 0;

      final service = WebRtcSignalingService(client);
      service.onHangup = () => hangupCalled++;
      service.configureSessionForTest(
        peerConnection: pc,
        myUserId: 'caller-1',
        isCaller: true,
        expectedPeerUserId: 'callee-legit',
        everConnected: false,
      );

      // Pengirim asing menyuntikkan answer, candidate, dan hangup
      await service.handleSignalForTest(
        {'sender': 'stranger', 'signal_type': 'answer', 'data': {'sdp': 'fake', 'type': 'answer'}},
        'caller-1',
        true,
      );
      await service.handleSignalForTest(
        {'sender': 'stranger', 'signal_type': 'candidate', 'data': {'candidate': 'fake', 'sdpMid': '0', 'sdpMLineIndex': 0}},
        'caller-1',
        true,
      );
      await service.handleSignalForTest(
        {'sender': 'stranger', 'signal_type': 'hangup', 'data': {}},
        'caller-1',
        true,
      );
      await service.handleSignalForTest(
        {'sender': null, 'signal_type': 'hangup', 'data': {}},
        'caller-1',
        true,
      );

      expect(pc.setRemoteDescriptionCalls, equals(0));
      expect(pc.addCandidateCalls, equals(0));
      expect(hangupCalled, equals(0));

      // Lawan sah mengirim answer -> diterima
      await service.handleSignalForTest(
        {'sender': 'callee-legit', 'signal_type': 'answer', 'data': {'sdp': 'v=0\r\n', 'type': 'answer'}},
        'caller-1',
        true,
      );
      expect(pc.setRemoteDescriptionCalls, equals(1));
      await service.cleanUp();
    });

    test('Interleaving 2b: SosStreamingService menolak pengirim asing/null/session_id salah dan mengunci viewer sah', () async {
      final client = _RecordingSupabaseClient();
      final pc = _FakePeerConnection();
      var viewerJoinedCount = 0;

      final sos = SosStreamingService(client);
      sos.onViewerJoined = () => viewerJoinedCount++;
      sos.configureBroadcastForTest(
        peerConnection: pc,
        sessionId: 'sos-1',
        allowedGuardianIds: {'guardian-a'},
        verifyGuardianAuthorized: (_) async => false,
      );

      // Pengirim asing, null, atau session_id berbeda ditolak
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': 'stranger', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': null, 'signal_type': 'stream_ended', 'data': {}},
        'victim-1',
      );
      await sos.handleSignalForTest(
        {'session_id': 'sos-other', 'sender_id': 'guardian-a', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      expect(viewerJoinedCount, equals(0));
      expect(sos.activeViewerUserId, isNull);

      // Guardian A yang sah bergabung dan terkunci
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': 'guardian-a', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      expect(viewerJoinedCount, equals(1));
      expect(sos.activeViewerUserId, equals('guardian-a'));

      // Guardian B mencoba menyuntikkan candidate/stream_ended di tengah handshake -> ditolak
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': 'guardian-b', 'signal_type': 'candidate', 'data': {'candidate': 'fake'}},
        'victim-1',
      );
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': 'guardian-b', 'signal_type': 'stream_ended', 'data': {}},
        'victim-1',
      );
      expect(sos.activeViewerUserId, equals('guardian-a'));

      await sos.cleanUp();
    });

    test('Interleaving 3: guardrail teardown IncomingCallScreen, CallScreen hangup order, dan auth signedOut', () {
      final incomingSrc = File('lib/features/chat/screens/incoming_call_screen.dart').readAsStringSync();
      expect(incomingSrc, contains('opts: const RealtimeChannelConfig(private: true)'));
      expect(incomingSrc.indexOf('await _releaseSignalingChannel();'), lessThan(incomingSrc.indexOf('Navigator.pushReplacementNamed(')));

      final callSrc = File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(callSrc, contains('_watchAuthStateForDeviceRevocation()'));
      expect(callSrc, contains('AuthChangeEvent.signedOut'));
      expect(callSrc, contains('RelayCallDecision.abortNoPrivateTurn'));
      expect(callSrc, contains('Panggilan dibatalkan: server relay tidak tersedia.'));
      expect(
        RegExp(
          r'startSignaling\([\s\S]{0,200}_currentCallId \?\? widget\.roomId',
        ).hasMatch(callSrc),
        isFalse,
      );
      expect(
        callSrc.indexOf('sendHangupSignalBestEffort(userId)'),
        lessThan(callSrc.indexOf('.endCall(_currentCallId!')),
      );
    });
  });
}
