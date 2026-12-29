import 'package:flutter_test/flutter_test.dart';

import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/data/repositories/call_repository.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';

void main() {
  group('Temuan #14 & #15 — WebRTC TURN Fallback, Guard Relay & Call Collision', () {
    test('buildIceConfiguration menyertakan fallback TURN openrelay saat TURN_URL kosong (debug) dan fail-closed untuk relayOnly tanpa TURN privat', () {
      expect(WebRtcConfig.hasTurnServer, isFalse);

      final defaultConfig = WebRtcConfig.buildIceConfiguration();
      final servers = defaultConfig['iceServers'] as List<Map<String, dynamic>>;
      final allUrls = servers
          .expand((s) => s['urls'] is List ? (s['urls'] as List) : [s['urls']])
          .map((e) => e.toString())
          .toList();

      expect(
        allUrls.any((u) => u.startsWith('turn:openrelay.metered.ca')),
        isTrue,
      );
      expect(defaultConfig.containsKey('iceTransportPolicy'), isFalse);

      expect(
        () => WebRtcConfig.buildIceConfiguration(
          relayOnly: true,
          includeCachedDynamic: false,
        ),
        throwsA(isA<RelayTurnUnavailableException>()),
      );
      expect(
        WebRtcConfig.evaluateRelayCallPolicy(
          userRequestedRelay: true,
          includeCachedDynamic: false,
        ),
        equals(RelayCallDecision.abortNoPrivateTurn),
      );
      expect(
        WebRtcConfig.evaluateRelayCallPolicy(
          userRequestedRelay: false,
          includeCachedDynamic: false,
        ),
        equals(RelayCallDecision.directAllowed),
      );
    });

    test('isCallRecordActivelyBusy menolak status terminal dan handshake basi (>60 detik), menerima panggilan aktif valid', () {
      final now = DateTime.parse('2026-12-03T12:00:00Z');

      // Status terminal bukan panggilan aktif
      for (final terminal in ['ended', 'missed', 'failed', 'declined', 'busy']) {
        expect(
          CallRepository.isCallRecordActivelyBusy({
            'id': 'c1',
            'status': terminal,
            'updated_at': '2026-12-03T11:59:55Z',
          }, now: now),
          isFalse,
        );
      }

      // Calling/ringing/unconnected-answered basi > 60 detik = zombie
      expect(
        CallRepository.isCallRecordActivelyBusy({
          'id': 'c2',
          'status': 'answered',
          'started_at': null,
          'updated_at': '2026-12-03T11:58:00Z',
        }, now: now),
        isFalse,
      );
      expect(
        CallRepository.isCallRecordActivelyBusy({
          'id': 'c3',
          'status': 'ringing',
          'updated_at': '2026-12-03T11:58:30Z',
        }, now: now),
        isFalse,
      );

      // Handshake segar <= 60 detik = aktif sibuk
      expect(
        CallRepository.isCallRecordActivelyBusy({
          'id': 'c4',
          'status': 'ringing',
          'updated_at': '2026-12-03T11:59:40Z',
        }, now: now),
        isTrue,
      );

      // Panggilan benar-benar tersambung (started_at != null, ended_at == null) tetap sibuk meski sudah 15 menit
      expect(
        CallRepository.isCallRecordActivelyBusy({
          'id': 'c5',
          'status': 'answered',
          'started_at': '2026-12-03T11:45:00Z',
          'updated_at': '2026-12-03T11:45:00Z',
          'ended_at': null,
        }, now: now),
        isTrue,
      );
    });

    test('Temuan #19: resolveCallMediaReadyOnStateChange mempertahankan kontrol saat disconnected dan memulihkan saat connected', () {
      // Skenario init ok -> connected -> disconnected -> connected
      var ready = true;
      ready = resolveCallMediaReadyOnStateChange(
        state: 'connected',
        currentMediaReady: ready,
        hasLocalStream: true,
        isEnding: false,
      );
      expect(ready, isTrue);

      ready = resolveCallMediaReadyOnStateChange(
        state: 'disconnected',
        currentMediaReady: ready,
        hasLocalStream: true,
        isEnding: false,
      );
      expect(ready, isTrue);

      ready = resolveCallMediaReadyOnStateChange(
        state: 'connected',
        currentMediaReady: ready,
        hasLocalStream: true,
        isEnding: false,
      );
      expect(ready, isTrue);

      // Pemulihan defensif jika flag sempat false tapi localStream tersedia saat connected
      expect(
        resolveCallMediaReadyOnStateChange(
          state: 'connected',
          currentMediaReady: false,
          hasLocalStream: true,
          isEnding: false,
        ),
        isTrue,
      );

      // State terminal atau isEnding harus menonaktifkan kontrol
      expect(
        resolveCallMediaReadyOnStateChange(
          state: 'failed',
          currentMediaReady: true,
          hasLocalStream: true,
          isEnding: false,
        ),
        isFalse,
      );
      expect(
        resolveCallMediaReadyOnStateChange(
          state: 'closed',
          currentMediaReady: true,
          hasLocalStream: true,
          isEnding: false,
        ),
        isFalse,
      );
      expect(
        resolveCallMediaReadyOnStateChange(
          state: 'connected',
          currentMediaReady: true,
          hasLocalStream: true,
          isEnding: true,
        ),
        isFalse,
      );
    });
  });
}
