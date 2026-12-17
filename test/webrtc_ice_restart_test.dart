import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeMediaStreamTrack extends Fake implements MediaStreamTrack {
  @override
  final String? id;
  @override
  final String? kind;

  _FakeMediaStreamTrack({required this.id, required this.kind});

  @override
  Future<void> stop() async {}
}

class _FakeMediaStream extends Fake implements MediaStream {
  final List<MediaStreamTrack> _tracks;
  _FakeMediaStream(this._tracks);

  @override
  List<MediaStreamTrack> getTracks() => _tracks;

  @override
  Future<void> dispose() async {}
}

class _FakePeerConnection extends Fake implements RTCPeerConnection {
  int restartIceCalls = 0;
  int createOfferCalls = 0;
  int createAnswerCalls = 0;
  final List<Map<String, dynamic>?> offerConstraintsHistory = [];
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
    offerConstraintsHistory.add(constraints);
    _offerSeq++;
    return RTCSessionDescription('v=0\no=- $_offerSeq 2 IN IP4 127.0.0.1\n', 'offer');
  }

  @override
  Future<RTCSessionDescription> createAnswer([
    Map<String, dynamic>? constraints,
  ]) async {
    createAnswerCalls++;
    return RTCSessionDescription('v=0\no=- $_offerSeq 2 IN IP4 127.0.0.1\n', 'answer');
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {}

  @override
  Future<void> setRemoteDescription(RTCSessionDescription description) async {}

  @override
  Future<void> addCandidate(RTCIceCandidate candidate) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {}
}

void main() {
  group('Tugas 1 — ICE Restart saat Pindah Jaringan', () {
    test('panggilan_pindah_jaringan_ice_restart_pulih', () async {
      final dummyClient = SupabaseClient('https://example.supabase.co', 'anon');

      // 1. Matriks: {suara, video} x {pemanggil pindah, penerima pindah} x {Wi-Fi->seluler, seluler->Wi-Fi}
      for (final isVideo in const [false, true]) {
        for (final mover in const ['caller', 'callee']) {
          for (final transition in const [
            ('wifi', 'mobile'),
            ('mobile', 'wifi'),
          ]) {
            final callerPc = _FakePeerConnection();
            final calleePc = _FakePeerConnection();
            final caller = WebRtcSignalingService(
              dummyClient,
              iceDisconnectedGrace: const Duration(milliseconds: 20),
              iceRestartAttemptTimeout: const Duration(milliseconds: 200),
              iceRestartRetryDelay: const Duration(milliseconds: 20),
              maxIceRestartAttempts: 3,
            );
            final callee = WebRtcSignalingService(
              dummyClient,
              iceDisconnectedGrace: const Duration(milliseconds: 20),
              iceRestartAttemptTimeout: const Duration(milliseconds: 200),
              iceRestartRetryDelay: const Duration(milliseconds: 20),
              maxIceRestartAttempts: 3,
            );

            final tracks = <MediaStreamTrack>[
              _FakeMediaStreamTrack(id: 'a1', kind: 'audio'),
              if (isVideo) _FakeMediaStreamTrack(id: 'v1', kind: 'video'),
            ];
            caller.localStream = _FakeMediaStream(tracks);
            callee.localStream = _FakeMediaStream(tracks);

            final callerStates = <String>[];
            final calleeStates = <String>[];
            caller.onCallStateChange = callerStates.add;
            callee.onCallStateChange = calleeStates.add;

            var callerReconnected = false;
            var calleeReconnected = false;
            caller.reconnectChannelOverride = () async {
              callerReconnected = true;
            };
            callee.reconnectChannelOverride = () async {
              calleeReconnected = true;
            };

            final callerSignals = <Map<String, dynamic>>[];
            final calleeSignals = <Map<String, dynamic>>[];

            caller.sendSignalOverride = (senderId, type, data) async {
              final msg = {
                'sender': senderId,
                'signal_type': type,
                'type': type,
                'data': data,
              };
              callerSignals.add(msg);
              await callee.handleSignalForTest(msg, 'callee-1', false);
            };
            callee.sendSignalOverride = (senderId, type, data) async {
              final msg = {
                'sender': senderId,
                'signal_type': type,
                'type': type,
                'data': data,
              };
              calleeSignals.add(msg);
              await caller.handleSignalForTest(msg, 'caller-1', true);
            };

            caller.configureSessionForTest(
              peerConnection: callerPc,
              myUserId: 'caller-1',
              isCaller: true,
            );
            callee.configureSessionForTest(
              peerConnection: calleePc,
              myUserId: 'callee-1',
              isCaller: false,
            );

            // Seed jaringan awal sebelum pindah
            caller.notifyNetworkChanged(transition.$1);
            callee.notifyNetworkChanged(transition.$1);

            // Pindahkan jaringan di sisi penguji
            if (mover == 'caller') {
              caller.notifyNetworkChanged(transition.$2);
            } else {
              callee.notifyNetworkChanged(transition.$2);
            }
            await Future<void>.delayed(const Duration(milliseconds: 20));

            // Verifikasi anti-glare: hanya pemanggil membuat offer dengan IceRestart: true
            expect(callerPc.restartIceCalls, 1);
            expect(callerPc.createOfferCalls, 1);
            expect(
              callerPc.offerConstraintsHistory.single?['mandatory']?['IceRestart'],
              isTrue,
            );
            expect(calleePc.createOfferCalls, 0);
            expect(calleePc.createAnswerCalls, 1);

            if (mover == 'caller') {
              expect(callerReconnected, isTrue);
            } else {
              expect(calleeReconnected, isTrue);
              expect(
                calleeSignals.any((s) => s['signal_type'] == 'ice_restart_request'),
                isTrue,
              );
            }

            // ICE pulih menjadi connected
            caller.handleIceConnectionStateForTest(
              RTCIceConnectionState.RTCIceConnectionStateConnected,
            );
            callee.handleIceConnectionStateForTest(
              RTCIceConnectionState.RTCIceConnectionStateConnected,
            );
            expect(callerStates.contains('reconnecting'), isTrue);
            expect(callerStates.last, 'connected');
            expect(calleeStates.last, 'connected');

            // Tidak ada metadata/nama baru pada sinyal offer/ice_restart_request
            for (final s in callerSignals.where((e) => e['signal_type'] == 'offer')) {
              final data = s['data'] as Map<String, dynamic>;
              expect(data.keys.toSet(), {'sdp', 'type'});
            }

            await caller.cleanUp();
            await callee.cleanUp();
          }
        }
      }

      // 2. Kedua sisi pindah bersamaan -> hanya 1 offer saja (tanpa glare)
      {
        final callerPc = _FakePeerConnection();
        final calleePc = _FakePeerConnection();
        final caller = WebRtcSignalingService(
          dummyClient,
          iceRestartAttemptTimeout: const Duration(milliseconds: 200),
          maxIceRestartAttempts: 3,
        );
        final callee = WebRtcSignalingService(
          dummyClient,
          iceRestartAttemptTimeout: const Duration(milliseconds: 200),
          maxIceRestartAttempts: 3,
        );
        caller.localStream = _FakeMediaStream([
          _FakeMediaStreamTrack(id: 'a1', kind: 'audio'),
        ]);
        callee.localStream = _FakeMediaStream([
          _FakeMediaStreamTrack(id: 'a2', kind: 'audio'),
        ]);
        caller.reconnectChannelOverride = () async {};
        callee.reconnectChannelOverride = () async {};
        caller.sendSignalOverride = (senderId, type, data) async {
          await callee.handleSignalForTest(
            {'sender': senderId, 'signal_type': type, 'data': data},
            'callee-1',
            false,
          );
        };
        callee.sendSignalOverride = (senderId, type, data) async {
          await caller.handleSignalForTest(
            {'sender': senderId, 'signal_type': type, 'data': data},
            'caller-1',
            true,
          );
        };
        caller.configureSessionForTest(
          peerConnection: callerPc,
          myUserId: 'caller-1',
          isCaller: true,
        );
        callee.configureSessionForTest(
          peerConnection: calleePc,
          myUserId: 'callee-1',
          isCaller: false,
        );

        caller.notifyNetworkChanged('wifi');
        callee.notifyNetworkChanged('wifi');
        caller.notifyNetworkChanged('mobile');
        callee.notifyNetworkChanged('mobile');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(callerPc.createOfferCalls, 1);
        expect(calleePc.createOfferCalls, 0);
        await caller.cleanUp();
        await callee.cleanUp();
      }

      // 3. Jaringan hilang total melewati batas percobaan -> berakhir rapi berketerangan
      {
        final callerPc = _FakePeerConnection();
        final caller = WebRtcSignalingService(
          dummyClient,
          iceDisconnectedGrace: const Duration(milliseconds: 10),
          iceRestartAttemptTimeout: const Duration(milliseconds: 25),
          iceRestartRetryDelay: const Duration(milliseconds: 10),
          maxIceRestartAttempts: 2,
        );
        caller.reconnectChannelOverride = () async {};
        caller.sendSignalOverride = (_, _, _) async {};
        caller.configureSessionForTest(
          peerConnection: callerPc,
          myUserId: 'caller-1',
          isCaller: true,
        );

        final states = <String>[];
        String? failedReason;
        caller.onCallStateChange = states.add;
        caller.onIceRestartFailed = (reason) => failedReason = reason;

        caller.handleIceConnectionStateForTest(
          RTCIceConnectionState.RTCIceConnectionStateFailed,
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));

        expect(caller.iceRestartAttempts, 2);
        expect(states.last, 'failed');
        expect(failedReason, 'Koneksi terputus');
        expect(isCallStatusReconnectingState('reconnecting'), isTrue);
        expect(localizedCallStatusLabel('reconnecting'), 'Menyambung kembali...');

        await caller.cleanUp();
      }
    });
  });
}
