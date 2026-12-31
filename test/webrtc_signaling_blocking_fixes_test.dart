import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeTrack extends Fake implements MediaStreamTrack {
  @override
  final String? id;
  @override
  final String? kind;

  _FakeTrack({required this.id, required this.kind});

  @override
  Future<void> stop() async {}
}

class _FakeStream extends Fake implements MediaStream {
  final List<MediaStreamTrack> _tracks;
  _FakeStream(this._tracks);

  @override
  List<MediaStreamTrack> getTracks() => _tracks;

  @override
  Future<void> dispose() async {}
}

class _FakePeerConnection extends Fake implements RTCPeerConnection {
  int restartIceCalls = 0;
  int createOfferCalls = 0;
  int addCandidateCalls = 0;
  bool throwOnAddCandidate = false;
  int _offerSeq = 0;

  @override
  Future<void> restartIce() async {
    restartIceCalls++;
  }

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async {
    createOfferCalls++;
    _offerSeq++;
    return RTCSessionDescription(
      'v=0\no=- $_offerSeq 2 IN IP4 127.0.0.1\n',
      'offer',
    );
  }

  @override
  Future<RTCSessionDescription> createAnswer([
    Map<String, dynamic>? constraints,
  ]) async {
    return RTCSessionDescription(
      'v=0\no=- $_offerSeq 2 IN IP4 127.0.0.1\n',
      'answer',
    );
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {}

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {
    addCandidateCalls++;
    if (throwOnAddCandidate) {
      throw Exception('ICE addCandidate gagal sementara');
    }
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
  final int instanceIndex;
  final List<({String event, Map<String, dynamic> payload})> sentMessages = [];
  final void Function(_FakeRealtimeChannel channel, void Function(RealtimeSubscribeStatus status, Object? error) callback)?
      onSubscribeCallback;
  void Function(RealtimeSubscribeStatus status, Object? error)? _subscribeListener;
  int subscribeCalls = 0;
  int unsubscribeCalls = 0;
  int broadcastListenerCount = 0;

  _FakeRealtimeChannel({
    required this.channelTopic,
    required this.instanceIndex,
    this.onSubscribeCallback,
  }) : super(channelTopic, RealtimeClient('ws://localhost:1234/realtime'));

  @override
  RealtimeChannel onBroadcast({
    required String event,
    required void Function(Map<String, dynamic> payload) callback,
  }) {
    broadcastListenerCount++;
    return this;
  }

  @override
  RealtimeChannel subscribe([
    void Function(RealtimeSubscribeStatus status, Object? error)? callback,
    Duration? timeout,
  ]) {
    subscribeCalls++;
    _subscribeListener = callback;
    if (callback != null) {
      if (onSubscribeCallback != null) {
        onSubscribeCallback!(this, callback);
      } else {
        callback(RealtimeSubscribeStatus.subscribed, null);
      }
    }
    return this;
  }

  void emitStatus(RealtimeSubscribeStatus status, [Object? error]) {
    _subscribeListener?.call(status, error);
  }

  @override
  Future<ChannelResponse> sendBroadcastMessage({
    required String event,
    required Map<String, dynamic> payload,
  }) async {
    sentMessages.add((event: event, payload: payload));
    return ChannelResponse.ok;
  }

  @override
  Future<String> unsubscribe([Duration? timeout]) async {
    unsubscribeCalls++;
    return 'ok';
  }
}

class _ScriptedSupabaseClient extends SupabaseClient {
  final List<String> requestedTopics = [];
  final List<_FakeRealtimeChannel> createdChannels = [];
  final List<String> removedTopics = [];
  final void Function(_FakeRealtimeChannel channel, void Function(RealtimeSubscribeStatus status, Object? error) callback)?
      onSubscribe;

  _ScriptedSupabaseClient({this.onSubscribe})
    : super('https://example.supabase.co', 'public-anon-key');

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) {
    requestedTopics.add(name);
    final ch = _FakeRealtimeChannel(
      channelTopic: name,
      instanceIndex: createdChannels.length,
      onSubscribeCallback: onSubscribe,
    );
    createdChannels.add(ch);
    return ch;
  }

  @override
  Future<String> removeChannel(RealtimeChannel channel) async {
    if (channel is _FakeRealtimeChannel) {
      removedTopics.add(channel.channelTopic);
    }
    return 'ok';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Commit 1 — Bug blokir signaling (B4)', () {
    test('reconnect_ice_restart_memakai_topik_kanal_aktual', () async {
      const callId = 'call-123';
      final expectedTopic = WebRtcSignalingService.callChannelTopic(callId);
      expect(expectedTopic, equals('room_call:call-123'));

      final client = _ScriptedSupabaseClient();
      final pc = _FakePeerConnection();
      final service = WebRtcSignalingService(
        client,
        channelRetryDelay: const Duration(milliseconds: 5),
        channelSubscribeMaxRetries: 2,
        iceRestartAttemptTimeout: const Duration(milliseconds: 200),
        iceRestartRetryDelay: const Duration(milliseconds: 10),
      );
      service.localStream = _FakeStream([_FakeTrack(id: 'a1', kind: 'audio')]);
      service.configureSessionForTest(
        peerConnection: pc,
        myUserId: 'caller-1',
        isCaller: true,
        channelTopic: expectedTopic,
      );
      final initialChannel =
          client.channel(expectedTopic) as _FakeRealtimeChannel;
      service.setChannelForTest(initialChannel);
      initialChannel.subscribe((_, _) {});

      // Tanpa reconnectChannelOverride / sendSignalOverride: uji jalur reconnect asli
      service.notifyNetworkChanged('wifi');
      service.notifyNetworkChanged('mobile');
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(service.activeChannelTopic, equals(expectedTopic));
      expect(client.requestedTopics, isNotEmpty);
      expect(
        client.requestedTopics.every((t) => t == expectedTopic),
        isTrue,
        reason:
            'Semua kanal reconnect harus memakai topik aktual $expectedTopic, bukan call_room_*',
      );
      expect(client.createdChannels.length, greaterThanOrEqualTo(2));

      final reconnectedChannel = client.createdChannels.last;
      expect(reconnectedChannel.channelTopic, equals(expectedTopic));
      expect(reconnectedChannel.broadcastListenerCount, greaterThan(0));
      expect(
        reconnectedChannel.sentMessages.any(
          (m) => m.payload['signal_type'] == 'offer',
        ),
        isTrue,
      );
      expect(pc.restartIceCalls, 1);

      await service.cleanUp();
    });

    test('retry_subscribe_tidak_membunuh_panggilan', () async {
      // Matriks 1: gagal percobaan 0 & 1 lalu berhasil percobaan 2 -> semua error non-fatal
      final errors = <Object>[];
      final client = _ScriptedSupabaseClient(
        onSubscribe: (channel, callback) {
          if (channel.instanceIndex < 2) {
            scheduleMicrotask(
              () => callback(
                RealtimeSubscribeStatus.timedOut,
                StateError('timeout percobaan ${channel.instanceIndex}'),
              ),
            );
          } else {
            scheduleMicrotask(
              () => callback(RealtimeSubscribeStatus.subscribed, null),
            );
          }
        },
      );
      final service = WebRtcSignalingService(
        client,
        channelRetryDelay: const Duration(milliseconds: 5),
        channelSubscribeMaxRetries: 2,
      );
      service.onError = errors.add;
      service.configureSessionForTest(
        peerConnection: _FakePeerConnection(),
        myUserId: 'caller-1',
        isCaller: true,
        channelTopic: WebRtcSignalingService.callChannelTopic('retry-ok'),
      );
      service.markChannelDisconnectedForTest(true);

      await service.ensureSignalingChannelReadyForTest();

      expect(client.createdChannels, hasLength(3));
      expect(errors, hasLength(2));
      for (final err in errors) {
        expect(err, isA<WebRtcSignalingError>());
        expect(
          (err as WebRtcSignalingError).code,
          WebRtcSignalingErrorCode.channelSubscribeRetry,
        );
        expect(isFatalWebRtcSignalingError(err), isFalse);
      }

      await service.cleanUp();

      // Matriks 2: retry habis pada start awal -> fatal (channelSubscribeFailed)
      final exhaustedErrors = <Object>[];
      final failClient = _ScriptedSupabaseClient(
        onSubscribe: (channel, callback) {
          scheduleMicrotask(
            () => callback(
              RealtimeSubscribeStatus.channelError,
              StateError('kanal gagal'),
            ),
          );
        },
      );
      final failService = WebRtcSignalingService(
        failClient,
        channelRetryDelay: const Duration(milliseconds: 5),
        channelSubscribeMaxRetries: 2,
      );
      failService.enableLegacyUnauthenticatedHarnessForTest();
      failService.createPeerConnectionOverride = (_) async =>
          _FakePeerConnection();
      failService.onError = exhaustedErrors.add;

      await expectLater(
        () => failService.startSignaling(
          roomId: 'room-1',
          callId: 'retry-fail',
          myUserId: 'caller-1',
          expectedPeerUserId: 'callee-1',
          isCaller: true,
          isVideo: true,
        ),
        throwsA(isA<WebRtcSignalingError>()),
      );

      expect(
        exhaustedErrors
            .whereType<WebRtcSignalingError>()
            .where((e) => e.code == WebRtcSignalingErrorCode.channelSubscribeRetry)
            .length,
        2,
      );
      final finalError = exhaustedErrors.last as WebRtcSignalingError;
      expect(finalError.code, WebRtcSignalingErrorCode.channelSubscribeFailed);
      expect(isFatalWebRtcSignalingError(finalError), isTrue);

      await failService.cleanUp();
    });

    test('add_candidate_gagal_tidak_membunuh_panggilan', () async {
      final pc = _FakePeerConnection()..throwOnAddCandidate = true;
      final errors = <Object>[];
      final service = WebRtcSignalingService(_ScriptedSupabaseClient());
      service.onError = errors.add;
      service.configureSessionForTest(
        peerConnection: pc,
        myUserId: 'caller-1',
        isCaller: true,
        everConnected: true,
      );

      // Satu kali gagal
      await service.handleSignalForTest(
        {
          'sender': 'callee-1',
          'signal_type': 'candidate',
          'data': {'candidate': 'cand-1', 'sdpMid': '0', 'sdpMLineIndex': 0},
        },
        'caller-1',
        true,
      );
      // Gagal berulang
      await service.handleSignalForTest(
        {
          'sender': 'callee-1',
          'signal_type': 'candidate',
          'data': {'candidate': 'cand-2', 'sdpMid': '0', 'sdpMLineIndex': 0},
        },
        'caller-1',
        true,
      );

      expect(pc.addCandidateCalls, 2);
      expect(errors, hasLength(2));
      for (final err in errors) {
        expect(err, isA<WebRtcSignalingError>());
        expect(
          (err as WebRtcSignalingError).code,
          WebRtcSignalingErrorCode.addCandidateFailed,
        );
        expect(isFatalWebRtcSignalingError(err), isFalse);
      }

      // Pesan substring 'subscribe'/'ice'/'gagal' di error biasa tetap bukan fatal
      expect(
        isFatalWebRtcSignalingError(
          StateError('subscribe ice gagal sementara'),
        ),
        isFalse,
      );

      await service.cleanUp();
    });

    test('state_reconnecting_tidak_ditimpa_disconnected_saat_ice_restart', () async {
      final pc = _FakePeerConnection();
      final states = <String>[];
      String? restartFailedReason;
      final service = WebRtcSignalingService(
        _ScriptedSupabaseClient(),
        iceDisconnectedGrace: const Duration(milliseconds: 25),
        iceRestartAttemptTimeout: const Duration(milliseconds: 60),
        iceRestartRetryDelay: const Duration(milliseconds: 10),
        maxIceRestartAttempts: 2,
      );
      service.reconnectChannelOverride = () async {};
      service.sendSignalOverride = (_, _, _) async {};
      service.onCallStateChange = states.add;
      service.onIceRestartFailed = (r) => restartFailedReason = r;
      service.configureSessionForTest(
        peerConnection: pc,
        myUserId: 'caller-1',
        isCaller: true,
        everConnected: true,
      );

      var mediaReady = true;
      void applyState(String s) {
        states.add(s);
        mediaReady = resolveCallMediaReadyOnStateChange(
          state: s,
          currentMediaReady: mediaReady,
          hasLocalStream: true,
          isEnding: false,
        );
      }

      service.onCallStateChange = applyState;

      // Picu ICE restart aktif
      service.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateFailed,
      );
      expect(service.isIceRestartInProgress, isTrue);

      // Matriks: disconnected/failed/connected dari PeerConnection selama restart aktif
      service.handleConnectionStateForTest(
        RTCPeerConnectionState.RTCPeerConnectionStateDisconnected,
      );
      service.handleConnectionStateForTest(
        RTCPeerConnectionState.RTCPeerConnectionStateFailed,
      );
      service.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateFailed,
      );
      service.handleConnectionStateForTest(
        RTCPeerConnectionState.RTCPeerConnectionStateConnected,
      );

      expect(states, isNotEmpty);
      expect(states.contains('disconnected'), isFalse);
      expect(states.contains('failed'), isFalse);
      expect(states.last, 'reconnecting');
      expect(mediaReady, isTrue);

      // Saat ICE benar-benar connected kembali -> pulih
      service.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );
      expect(states.last, 'connected');
      expect(mediaReady, isTrue);

      // Saat restart menyerah (habis 2 percobaan) -> failed sampai ke UI & mengunci kontrol
      states.clear();
      service.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateFailed,
      );
      await Future<void>.delayed(const Duration(milliseconds: 220));
      expect(service.iceRestartAttempts, 2);
      expect(states.last, 'failed');
      expect(restartFailedReason, 'Koneksi terputus');
      expect(mediaReady, isFalse);

      await service.cleanUp();
    });

    test('drop_websocket_saat_media_jalan_panggilan_tetap_hidup', () async {
      final errors = <Object>[];
      final states = <String>[];
      final pc = _FakePeerConnection();
      final client = _ScriptedSupabaseClient();
      final service = WebRtcSignalingService(
        client,
        channelRetryDelay: const Duration(milliseconds: 5),
        channelSubscribeMaxRetries: 2,
        iceRestartAttemptTimeout: const Duration(milliseconds: 200),
      );
      service.enableLegacyUnauthenticatedHarnessForTest();
      service.createPeerConnectionOverride = (_) async => pc;
      service.onError = errors.add;
      service.onCallStateChange = states.add;
      await service.startSignaling(
        roomId: 'room-ws',
        callId: 'ws-drop',
        myUserId: 'caller-1',
        expectedPeerUserId: 'callee-1',
        isCaller: true,
        isVideo: true,
      );
      service.handleIceConnectionStateForTest(
        RTCIceConnectionState.RTCIceConnectionStateConnected,
      );

      final initial = client.createdChannels.single;
      // Kanal sudah subscribed lalu putus sementara
      initial.emitStatus(
        RealtimeSubscribeStatus.channelError,
        StateError('ws dropped'),
      );
      expect(errors, hasLength(1));
      expect(
        (errors.single as WebRtcSignalingError).code,
        WebRtcSignalingErrorCode.channelDisconnected,
      );
      expect(isFatalWebRtcSignalingError(errors.single), isFalse);

      // Saat ICE restart, reconnect memakai topik aktual dan offer terkirim
      service.notifyNetworkChanged('wifi');
      service.notifyNetworkChanged('mobile');
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final latest = client.createdChannels.last;
      expect(latest.channelTopic, 'room_call:ws-drop');
      expect(
        latest.sentMessages.any((m) => m.payload['signal_type'] == 'offer'),
        isTrue,
      );
      expect(states.contains('failed'), isFalse);

      await service.cleanUp();
    });

    test('ice_restart_dan_error_subscribe_bersamaan', () async {
      final errors = <Object>[];
      final states = <String>[];
      String? failedReason;
      final pc = _FakePeerConnection();
      final client = _ScriptedSupabaseClient(
        onSubscribe: (channel, callback) {
          scheduleMicrotask(
            () => callback(
              RealtimeSubscribeStatus.timedOut,
              StateError('reconnect timed out'),
            ),
          );
        },
      );
      final service = WebRtcSignalingService(
        client,
        channelRetryDelay: const Duration(milliseconds: 5),
        channelSubscribeMaxRetries: 1,
        iceRestartAttemptTimeout: const Duration(milliseconds: 40),
        iceRestartRetryDelay: const Duration(milliseconds: 10),
        maxIceRestartAttempts: 2,
      );
      service.onError = errors.add;
      service.onCallStateChange = states.add;
      service.onIceRestartFailed = (r) => failedReason = r;
      service.configureSessionForTest(
        peerConnection: pc,
        myUserId: 'caller-1',
        isCaller: true,
        channelTopic: WebRtcSignalingService.callChannelTopic('race-call'),
      );

      service.notifyNetworkChanged('wifi');
      service.notifyNetworkChanged('mobile');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      // Tidak ada error subscribe fatal yang memutus panggilan sebelum ICE restart menyerah
      expect(errors.any(isFatalWebRtcSignalingError), isFalse);
      // Setelah seluruh percobaan ICE restart habis -> failed jujur
      expect(states.first, 'reconnecting');
      expect(states.last, 'failed');
      expect(failedReason, 'Koneksi terputus');

      await service.cleanUp();
    });

    test('panggilan_berakhir_saat_retry_subscribe_berjalan', () async {
      final errors = <Object>[];
      final client = _ScriptedSupabaseClient(
        onSubscribe: (channel, callback) {
          scheduleMicrotask(
            () => callback(
              RealtimeSubscribeStatus.timedOut,
              StateError('masih retry'),
            ),
          );
        },
      );
      final service = WebRtcSignalingService(
        client,
        channelRetryDelay: const Duration(milliseconds: 40),
        channelSubscribeMaxRetries: 2,
      );
      service.onError = errors.add;
      service.configureSessionForTest(
        peerConnection: _FakePeerConnection(),
        myUserId: 'caller-1',
        isCaller: true,
        channelTopic: WebRtcSignalingService.callChannelTopic('cleanup-retry'),
      );
      service.markChannelDisconnectedForTest(true);

      final reconnectFuture = service.ensureSignalingChannelReadyForTest();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await service.cleanUp();
      await reconnectFuture;

      expect(errors.any(isFatalWebRtcSignalingError), isFalse);
      final countAfterCleanup = client.createdChannels.length;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(client.createdChannels.length, countAfterCleanup);
    });

    test('Struktural: satu sumber topik kanal panggilan dan tanpa cek substring fatal di CallScreen', () {
      final libDir = Directory('lib');
      final callRoomLegacy = <String>[];
      final roomCallLiterals = <String>[];

      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          final trimmed = line.trim();
          if (trimmed.startsWith('//')) continue;
          if (line.contains('call_room_')) {
            callRoomLegacy.add('$normalized:${i + 1}: $trimmed');
          }
          if (line.contains('room_call:')) {
            roomCallLiterals.add('$normalized:${i + 1}: $trimmed');
          }
        }
      }

      expect(
        callRoomLegacy,
        isEmpty,
        reason: 'Dilarang ada literal topik lama call_room_:\n${callRoomLegacy.join('\n')}',
      );
      expect(
        roomCallLiterals,
        hasLength(1),
        reason: 'Hanya boleh ada 1 literal room_call: sebagai sumber tunggal:\n${roomCallLiterals.join('\n')}',
      );
      expect(
        roomCallLiterals.single.startsWith(
          'lib/data/services/webrtc_signaling_service.dart:',
        ),
        isTrue,
      );

      final callScreenSrc =
          File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      expect(callScreenSrc.contains("contains('subscribe')"), isFalse);
      expect(callScreenSrc.contains("contains('ice')"), isFalse);
      expect(callScreenSrc.contains("contains('gagal')"), isFalse);
      expect(callScreenSrc.contains('isFatalWebRtcSignalingError'), isTrue);
    });
  });
}
