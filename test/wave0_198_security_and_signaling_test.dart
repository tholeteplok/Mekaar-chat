import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/data/models/sos_session_model.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/data/services/sos_streaming_service.dart';
import 'package:mekaar_chat/data/services/turn_credentials_service.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/providers/call_state_provider.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _RecordingSosRepository extends Fake implements SOSRepository {
  final List<String> events;

  _RecordingSosRepository(this.events);

  @override
  Future<SOSSession?> getActiveSOS() async => null;

  @override
  Future<bool> endSession(String sessionId, {String reason = 'manual'}) async {
    events.add('db:endSession:$sessionId:$reason');
    return true;
  }

  @override
  Future<Set<String>> getMyActiveMediaGuardians() async => <String>{};
}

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
  final List<String> events;
  final Future<ChannelResponse> Function(String event, Map<String, dynamic> payload)?
      onSendBroadcast;

  _FakeRealtimeChannel({
    required this.channelTopic,
    required this.opts,
    List<String>? events,
    this.onSendBroadcast,
  })  : events = events ?? <String>[],
        super(channelTopic, RealtimeClient('ws://localhost:1234/realtime'));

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
  }) async {
    final sigType = payload['signal_type'] ?? payload['type'] ?? event;
    events.add('send:$sigType');
    if (onSendBroadcast != null) {
      return onSendBroadcast!(event, payload);
    }
    return ChannelResponse.ok;
  }

  @override
  Future<String> unsubscribe([Duration? timeout]) async => 'ok';
}

class _RecordingSupabaseClient extends SupabaseClient {
  final List<_FakeRealtimeChannel> createdChannels = [];
  final List<String> events = [];
  Future<ChannelResponse> Function(String event, Map<String, dynamic> payload)?
      onSendBroadcast;

  _RecordingSupabaseClient()
    : super('https://example.supabase.co', 'public-anon-key');

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) {
    final ch = _FakeRealtimeChannel(
      channelTopic: name,
      opts: opts,
      events: events,
      onSendBroadcast: onSendBroadcast,
    );
    createdChannels.add(ch);
    return ch;
  }

  @override
  Future<String> removeChannel(RealtimeChannel channel) async {
    final topic = channel is _FakeRealtimeChannel ? channel.channelTopic : '';
    events.add('removeChannel:$topic');
    return 'ok';
  }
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
      service.enableLegacyUnauthenticatedHarnessForTest();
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

      // Pengirim asing, null, non-string, atau session_id berbeda ditolak tanpa crash
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': 'stranger', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': null, 'signal_type': 'stream_ended', 'data': {}},
        'victim-1',
      );
      await sos.handleSignalForTest(
        {'session_id': 'sos-1', 'sender_id': 12345, 'signal_type': 'guardian_joined', 'data': {}},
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

    test('Interleaving 2c: SosStreamingService viewer & WebRtcSignalingService callee menolak pengirim asing/self/session salah', () async {
      final client = _RecordingSupabaseClient();
      final pcSos = _FakePeerConnection();
      final sosViewer = SosStreamingService(client);
      sosViewer.configureViewerForTest(
        peerConnection: pcSos,
        sessionId: 'sos-v1',
        expectedOwnerUserId: 'owner-legit',
      );

      await sosViewer.handleSignalForTest(
        {'session_id': 'sos-v1', 'sender_id': 'stranger', 'signal_type': 'offer', 'data': {'sdp': 'v=0\r\n'}},
        'guardian-1',
      );
      await sosViewer.handleSignalForTest(
        {'session_id': 'sos-v1', 'sender_id': 'guardian-1', 'signal_type': 'offer', 'data': {'sdp': 'v=0\r\n'}},
        'guardian-1',
      );
      await sosViewer.handleSignalForTest(
        {'session_id': 'wrong-sos', 'sender_id': 'owner-legit', 'signal_type': 'offer', 'data': {'sdp': 'v=0\r\n'}},
        'guardian-1',
      );
      expect(pcSos.setRemoteDescriptionCalls, equals(0));

      await sosViewer.handleSignalForTest(
        {'session_id': 'sos-v1', 'sender_id': 'owner-legit', 'signal_type': 'offer', 'data': {'sdp': 'v=0\r\n'}},
        'guardian-1',
      );
      expect(pcSos.setRemoteDescriptionCalls, equals(1));
      await sosViewer.cleanUp();

      final pcCall = _FakePeerConnection();
      final callSig = WebRtcSignalingService(client);
      callSig.configureSessionForTest(
        peerConnection: pcCall,
        myUserId: 'callee-1',
        isCaller: false,
        expectedPeerUserId: 'caller-legit',
        everConnected: false,
      );
      await callSig.handleSignalForTest(
        {'sender': 'stranger', 'signal_type': 'offer', 'data': {'sdp': 'v=0\r\n', 'type': 'offer'}},
        'callee-1',
        false,
      );
      await callSig.handleSignalForTest(
        {'sender': 'callee-1', 'signal_type': 'offer', 'data': {'sdp': 'v=0\r\n', 'type': 'offer'}},
        'callee-1',
        false,
      );
      await callSig.handleSignalForTest(
        {'sender': '   ', 'signal_type': 'offer', 'data': {'sdp': 'v=0\r\n', 'type': 'offer'}},
        'callee-1',
        false,
      );
      expect(pcCall.setRemoteDescriptionCalls, equals(0));
      await callSig.cleanUp();
    });

    test('Interleaving 3: ActiveCallHangupCoordinator & guardrail pencabutan perangkat di tengah panggilan', () async {
      final coordinator = ActiveCallHangupCoordinator.instance;
      coordinator.resetForTest();
      var hangupRan = false;
      coordinator.registerHangupHandler(() async {
        hangupRan = true;
      });
      await coordinator.hangupActiveCallBeforeSignOut();
      expect(hangupRan, isTrue);
      expect(coordinator.hasActiveHandler, isFalse);

      // Timeout/error tidak boleh memblokir proses signOut
      coordinator.registerHangupHandler(() async => throw StateError('network down'));
      await coordinator.hangupActiveCallBeforeSignOut();
      expect(coordinator.hasActiveHandler, isFalse);

      final incomingSrc = File('lib/features/chat/screens/incoming_call_screen.dart').readAsStringSync();
      expect(incomingSrc, contains('opts: const RealtimeChannelConfig(private: true)'));
      expect(incomingSrc, contains('AuthChangeEvent.signedOut'));
      expect(incomingSrc, isNot(contains('Supabase.instance.client.removeChannel')));
      expect(incomingSrc.indexOf('await _releaseSignalingChannel();'), lessThan(incomingSrc.indexOf('Navigator.pushReplacementNamed(')));

      final callSrc = File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(callSrc, contains('_watchAuthStateForDeviceRevocation()'));
      expect(callSrc, contains('AuthChangeEvent.signedOut'));
      expect(callSrc, contains('ActiveCallHangupCoordinator.instance.registerHangupHandler'));
      expect(callSrc, contains('RelayCallDecision.abortNoPrivateTurn'));
      expect(callSrc, contains('Panggilan dibatalkan: server relay tidak tersedia.'));
      expect(callSrc.contains('_currentCallId ?? widget.roomId'), isFalse);
      expect(
        callSrc.indexOf('sendHangupSignalBestEffort(userId)'),
        lessThan(callSrc.indexOf('.endCall(callId,')),
      );
      final initCatchIdx = callSrc.indexOf("Panggilan gagal disiapkan");
      final initCatchBlock = callSrc.substring(initCatchIdx, initCatchIdx + 320);
      expect(initCatchBlock, contains('_runUnifiedTerminal('));
      expect(initCatchBlock, contains('sendRemoteHangup: true'));
      expect(initCatchBlock, contains("dbStatusIfNotConnected: 'failed'"));
    });

    test('Interleaving 4: orang asing menyuntikkan sinyal di tengah panggilan aktif tetap ditolak', () async {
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
        everConnected: true,
      );

      await service.handleSignalForTest(
        {'sender': 'stranger', 'signal_type': 'ice_restart_request', 'data': {}},
        'caller-1',
        true,
      );
      await service.handleSignalForTest(
        {'sender': 'stranger', 'signal_type': 'hangup', 'data': {}},
        'caller-1',
        true,
      );
      await service.handleSignalForTest(
        {'sender': 'stranger', 'signal_type': 'media_state', 'data': {'muted': true}},
        'caller-1',
        true,
      );
      expect(hangupCalled, equals(0));
      expect(pc.createOfferCalls, equals(0));
      await service.cleanUp();
    });

    test('Interleaving 5: hangup/stopStream sesudah status terminal tetap menyelesaikan cleanup tanpa throw', () async {
      final client = _RecordingSupabaseClient()
        ..onSendBroadcast = (_, _) async => throw StateError('RLS 42501 terminal');
      final pc = _FakePeerConnection();
      final sos = SosStreamingService(client);
      sos.createPeerConnectionOverride = (_) async => pc;
      await sos.startBroadcast(
        sessionId: ' sos-term ',
        myUserId: 'victim-1',
        allowedGuardianIds: {'g-1'},
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await sos.stopStream(' sos-term ', 'victim-1');
      final sendEndIdx = client.events.indexOf('send:stream_ended');
      final removeIdx = client.events.indexOf('removeChannel:sos_stream:sos-term');
      expect(sendEndIdx, greaterThanOrEqualTo(0));
      expect(removeIdx, greaterThan(sendEndIdx));

      final callSig = WebRtcSignalingService(client);
      callSig.sendSignalOverride = (_, _, _) async => throw StateError('terminal');
      await callSig.sendHangupSignalBestEffort('caller-1');
      await callSig.cleanUp();
    });

    test('Interleaving 6: guardian baru di tengah SOS re-check DB sekali & aman dari race verifier', () async {
      final client = _RecordingSupabaseClient();
      final pc = _FakePeerConnection();
      var dbCalls = <String>[];
      final gBCompleter = Completer<bool>();

      final sos = SosStreamingService(client);
      sos.configureBroadcastForTest(
        peerConnection: pc,
        sessionId: 'sos-mid',
        allowedGuardianIds: {'guardian-a'},
        verifyGuardianAuthorized: (id) async {
          dbCalls.add(id);
          if (id == 'guardian-b') return gBCompleter.future;
          if (id == 'guardian-new') return true;
          return false;
        },
      );

      // Pengirim tak berizin di-spam 3x -> DB hanya dicek 1 kali
      for (var i = 0; i < 3; i++) {
        await sos.handleSignalForTest(
          {'session_id': 'sos-mid', 'sender_id': 'stranger-x', 'signal_type': 'guardian_joined', 'data': {}},
          'victim-1',
        );
      }
      expect(dbCalls.where((id) => id == 'stranger-x').length, equals(1));
      expect(sos.activeViewerUserId, isNull);

      // Race: guardian-b mulai await verifier, lalu guardian-a mengunci viewer terlebih dulu
      final pendingB = sos.handleSignalForTest(
        {'session_id': 'sos-mid', 'sender_id': 'guardian-b', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      await Future<void>.delayed(Duration.zero);
      await sos.handleSignalForTest(
        {'session_id': 'sos-mid', 'sender_id': 'guardian-a', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      expect(sos.activeViewerUserId, equals('guardian-a'));

      // Verifier guardian-b selesai true -> DILARANG menimpa lock guardian-a
      gBCompleter.complete(true);
      await pendingB;
      expect(sos.activeViewerUserId, equals('guardian-a'));
      await sos.cleanUp();

      // Sesi baru: guardian baru diberi izin media di tengah sesi -> lolos & dikunci tanpa re-query DB
      final sos2 = SosStreamingService(client);
      var newCalls = 0;
      sos2.configureBroadcastForTest(
        peerConnection: _FakePeerConnection(),
        sessionId: 'sos-mid-2',
        allowedGuardianIds: {},
        verifyGuardianAuthorized: (id) async {
          newCalls++;
          return id == 'guardian-new';
        },
      );
      await sos2.handleSignalForTest(
        {'session_id': 'sos-mid-2', 'sender_id': 'guardian-new', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      await sos2.handleSignalForTest(
        {'session_id': 'sos-mid-2', 'sender_id': 'guardian-new', 'signal_type': 'guardian_joined', 'data': {}},
        'victim-1',
      );
      expect(newCalls, equals(1));
      expect(sos2.activeViewerUserId, equals('guardian-new'));
      await sos2.cleanUp();
    });

    test('WebRtcConfig.buildIceConfiguration tidak mencemari cache global tanpa expiry', () {
      final invalidStun = <String, dynamic>{
        'urls': <String>['stun:stun.cloudflare.com:3478'],
        'username': 'u',
        'credential': 'c',
      };
      WebRtcConfig.buildIceConfiguration(
        relayOnly: false,
        dynamicTurn: invalidStun,
        includeCachedDynamic: true,
      );
      expect(WebRtcConfig.hasDynamicTurn, isFalse);
      expect(WebRtcConfig.hasAnyTurnServer, isFalse);
    });

    test(
      'guardian_recheck_ditolak_tidak_terkunci_permanen_izin_tiba_belakangan',
      () async {
        final client = _RecordingSupabaseClient();
        final pc = _FakePeerConnection();
        var fakeNow = DateTime.parse('2026-12-29T10:00:00Z');
        var granted = false;
        var dbCalls = 0;
        var viewerJoinedCalls = 0;

        final sos = SosStreamingService(client);
        sos.clockOverride = () => fakeNow;
        sos.deniedRecheckCooldown = const Duration(seconds: 15);
        sos.onViewerJoined = () => viewerJoinedCalls++;
        sos.configureBroadcastForTest(
          peerConnection: pc,
          sessionId: 'sos-late-perm',
          allowedGuardianIds: {},
          verifyGuardianAuthorized: (id) async {
            dbCalls++;
            return granted && id == 'guardian-late';
          },
        );

        // Penolakan pertama -> cooldown aktif; spam dalam cooldown tidak membanjiri DB.
        for (var i = 0; i < 3; i++) {
          await sos.handleSignalForTest(
            {
              'session_id': 'sos-late-perm',
              'sender_id': 'guardian-late',
              'signal_type': 'guardian_joined',
              'data': {},
            },
            'victim-1',
          );
        }
        expect(dbCalls, equals(1));
        expect(sos.activeViewerUserId, isNull);
        expect(sos.recheckedGuardianIdsForTest, contains('guardian-late'));

        // Interleaving: izin baru diberikan saat masih di dalam cooldown -> tetap ditahan.
        granted = true;
        fakeNow = fakeNow.add(const Duration(seconds: 10));
        await sos.handleSignalForTest(
          {
            'session_id': 'sos-late-perm',
            'sender_id': 'guardian-late',
            'signal_type': 'guardian_joined',
            'data': {},
          },
          'victim-1',
        );
        expect(dbCalls, equals(1));
        expect(sos.activeViewerUserId, isNull);

        // Lewati cooldown -> re-check ulang berhasil, viewer terkunci & offer dibuat.
        fakeNow = fakeNow.add(const Duration(seconds: 6));
        expect(sos.recheckedGuardianIdsForTest, isEmpty);
        await sos.handleSignalForTest(
          {
            'session_id': 'sos-late-perm',
            'sender_id': 'guardian-late',
            'signal_type': 'guardian_joined',
            'data': {},
          },
          'victim-1',
        );
        expect(dbCalls, equals(2));
        expect(sos.activeViewerUserId, equals('guardian-late'));
        expect(viewerJoinedCalls, equals(1));
        expect(pc.createOfferCalls, equals(1));

        // Retry setelah diizinkan tidak memicu query DB tambahan.
        await sos.handleSignalForTest(
          {
            'session_id': 'sos-late-perm',
            'sender_id': 'guardian-late',
            'signal_type': 'guardian_joined',
            'data': {},
          },
          'victim-1',
        );
        expect(dbCalls, equals(2));
        await sos.cleanUp();
      },
    );

    test(
      'guardian_recheck_error_sesaat_tidak_terkunci_permanen',
      () async {
        final client = _RecordingSupabaseClient();
        final pc = _FakePeerConnection();
        var fakeNow = DateTime.parse('2026-12-29T11:00:00Z');
        var failNetwork = true;
        var dbCalls = 0;

        final sos = SosStreamingService(client);
        sos.clockOverride = () => fakeNow;
        sos.deniedRecheckCooldown = const Duration(seconds: 15);
        sos.transientErrorRetryCooldown = const Duration(seconds: 3);
        sos.configureBroadcastForTest(
          peerConnection: pc,
          sessionId: 'sos-transient-err',
          allowedGuardianIds: {},
          verifyGuardianAuthorized: (id) async {
            dbCalls++;
            if (failNetwork) {
              throw StateError('transient DB timeout');
            }
            return id == 'guardian-ok';
          },
        );

        await sos.handleSignalForTest(
          {
            'session_id': 'sos-transient-err',
            'sender_id': 'guardian-ok',
            'signal_type': 'guardian_joined',
            'data': {},
          },
          'victim-1',
        );
        expect(dbCalls, equals(1));
        expect(sos.activeViewerUserId, isNull);

        // Retry segera dalam backoff error 3s tetap ditahan tanpa memukul DB.
        fakeNow = fakeNow.add(const Duration(seconds: 2));
        await sos.handleSignalForTest(
          {
            'session_id': 'sos-transient-err',
            'sender_id': 'guardian-ok',
            'signal_type': 'guardian_joined',
            'data': {},
          },
          'victim-1',
        );
        expect(dbCalls, equals(1));

        // Setelah backoff error sesaat (>3s, masih <15s cooldown penolakan penuh),
        // jaringan pulih -> retry berhasil dan viewer terkunci.
        failNetwork = false;
        fakeNow = fakeNow.add(const Duration(seconds: 2));
        await sos.handleSignalForTest(
          {
            'session_id': 'sos-transient-err',
            'sender_id': 'guardian-ok',
            'signal_type': 'guardian_joined',
            'data': {},
          },
          'victim-1',
        );
        expect(dbCalls, equals(2));
        expect(sos.activeViewerUserId, equals('guardian-ok'));
        await sos.cleanUp();
      },
    );

    test(
      'urutan_stream_ended_jalur_audio_dan_video_identik_sebelum_terminal',
      () async {
        final timeline = <String>[];
        final audioClient = _RecordingSupabaseClient()
          ..onSendBroadcast = (_, payload) async {
            timeline.add('audio:send:${payload['signal_type']}');
            return ChannelResponse.ok;
          };
        final videoClient = _RecordingSupabaseClient()
          ..onSendBroadcast = (_, payload) async {
            timeline.add('video:send:${payload['signal_type']}');
            return ChannelResponse.ok;
          };
        final audioSos = SosStreamingService(audioClient)
          ..createPeerConnectionOverride = (_) async => _FakePeerConnection();
        final videoSos = SosStreamingService(videoClient)
          ..createPeerConnectionOverride = (_) async => _FakePeerConnection();

        await audioSos.startBroadcast(
          sessionId: 'sos-order-audio',
          myUserId: 'victim-1',
          allowedGuardianIds: {'g-1'},
        );
        await videoSos.startBroadcast(
          sessionId: 'sos-order-video',
          myUserId: 'victim-1',
          allowedGuardianIds: {'g-1'},
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));

        final repo = _RecordingSosRepository(timeline);
        final notifier = SOSNotifier(repo);
        addTearDown(notifier.dispose);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final nowUtc = DateTime.parse('2026-12-29T12:00:00Z');
        final session = SOSSession(
          id: 'sos-order-1',
          userId: 'victim-1',
          startedAt: nowUtc,
          status: 'active',
          micEnabled: true,
          videoEnabled: true,
          createdAt: nowUtc,
        );
        Future<void> videoStopper(String sid, String uid) async {
          await videoSos.stopStream('sos-order-video', uid);
          timeline.add('video:stopped');
        }

        notifier.registerVideoBroadcastStopper(videoStopper);
        notifier.seedActiveSessionForTest(
          session,
          audioBroadcastService: audioSos,
          isAudioStreaming: true,
          isVideoStreaming: true,
        );

        await notifier.endSOS(reason: 'manual');

        final audioEndIdx = timeline.indexOf('audio:send:stream_ended');
        final videoEndIdx = timeline.indexOf('video:send:stream_ended');
        final dbEndIdx = timeline.indexOf('db:endSession:sos-order-1:manual');

        expect(audioEndIdx, greaterThanOrEqualTo(0));
        expect(videoEndIdx, greaterThanOrEqualTo(0));
        expect(dbEndIdx, greaterThan(audioEndIdx));
        expect(dbEndIdx, greaterThan(videoEndIdx));
        expect(
          audioClient.events.indexOf('removeChannel:sos_stream:sos-order-audio'),
          greaterThan(audioClient.events.indexOf('send:stream_ended')),
        );
        expect(
          videoClient.events.indexOf('removeChannel:sos_stream:sos-order-video'),
          greaterThan(videoClient.events.indexOf('send:stream_ended')),
        );

        final videoScreenSrc = File(
          'lib/features/sos/screens/video_emergency_screen.dart',
        ).readAsStringSync();
        expect(videoScreenSrc, contains('registerVideoBroadcastStopper('));
        expect(videoScreenSrc, contains('await _stopVideoBroadcast();'));
        expect(videoScreenSrc, isNot(contains('_streamingService?.cleanUp();')));
        expect(videoScreenSrc, contains('unregisterVideoBroadcastStopper('));
      },
    );
  });
}
