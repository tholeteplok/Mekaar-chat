import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/data/services/webrtc_signaling_service.dart';
import 'package:mekaar_chat/features/settings/providers/privacy_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _FakeMediaStreamTrack extends Fake implements MediaStreamTrack {
  @override
  final String? id;

  @override
  final String? kind;

  _FakeMediaStreamTrack({this.id = 'track-1', this.kind = 'audio'});
}

class _FakeMediaStream extends Fake implements MediaStream {
  final List<MediaStreamTrack> _tracks = <MediaStreamTrack>[];

  _FakeMediaStream({List<MediaStreamTrack>? initialTracks}) {
    if (initialTracks != null) {
      _tracks.addAll(initialTracks);
    }
  }

  @override
  Future<void> addTrack(MediaStreamTrack track, {bool addToNative = true}) async {
    _tracks.add(track);
  }

  @override
  List<MediaStreamTrack> getTracks() => List.unmodifiable(_tracks);

  @override
  List<MediaStreamTrack> getAudioTracks() =>
      _tracks.where((t) => t.kind == 'audio').toList();

  @override
  List<MediaStreamTrack> getVideoTracks() =>
      _tracks.where((t) => t.kind == 'video').toList();
}

class _FakeRtcTrackEvent extends Fake implements RTCTrackEvent {
  @override
  final MediaStreamTrack track;

  @override
  final List<MediaStream> streams;

  _FakeRtcTrackEvent({
    required this.track,
    required this.streams,
  });
}

class _FakeRtcPeerConnection extends Fake implements RTCPeerConnection {
  final Future<void> Function()? onSetLocalDescription;

  _FakeRtcPeerConnection({this.onSetLocalDescription});

  @override
  Future<RTCSessionDescription> createOffer([
    Map<String, dynamic>? constraints,
  ]) async {
    return RTCSessionDescription('v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n', 'offer');
  }

  @override
  Future<void> setLocalDescription(RTCSessionDescription description) async {
    await onSetLocalDescription?.call();
  }
}

class _FakeSupabaseClient extends SupabaseClient {
  _FakeSupabaseClient()
    : super('https://example.supabase.co', 'public-anon-key');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('RelayCallsOnlyNotifier ensureLoaded race fix', () {
    test(
      'ensureLoaded memuat nilai true dari SharedPreferences meski tanpa prefs sinkron di konstruktor',
      () async {
        SharedPreferences.setMockInitialValues({
          RelayCallsOnlyNotifier.key: true,
        });

        final notifier = RelayCallsOnlyNotifier();
        // Sebelum _load() selesai, state awal default masih false.
        expect(notifier.state, isFalse);

        final resolved = await notifier.ensureLoaded();
        expect(resolved, isTrue);
        expect(notifier.state, isTrue);
      },
    );

    test(
      'setEnabled sebelum _load selesai tidak tertimpa oleh hasil load lama',
      () async {
        SharedPreferences.setMockInitialValues({
          RelayCallsOnlyNotifier.key: false,
        });

        final notifier = RelayCallsOnlyNotifier();
        await notifier.setEnabled(true);

        final resolved = await notifier.ensureLoaded();
        expect(resolved, isTrue);
        expect(notifier.state, isTrue);
      },
    );
  });

  group('WebRtcConfig.buildIceConfiguration relayOnly STUN exclusion', () {
    test(
      'relayOnly: true menghilangkan server STUN publik dari iceServers dan mempertahankan policy relay',
      () {
        final dynamicTurn = <String, dynamic>{
          'urls': <String>[
            'turn:turn.cloudflare.com:3478?transport=udp',
            'turns:turn.cloudflare.com:5349?transport=tcp',
          ],
          'username': 'cf_user',
          'credential': 'cf_cred',
        };

        final config = WebRtcConfig.buildIceConfiguration(
          relayOnly: true,
          dynamicTurn: dynamicTurn,
        );

        expect(config['iceTransportPolicy'], equals('relay'));

        final servers = config['iceServers'] as List<Map<String, dynamic>>;
        final allUrls = servers
            .expand(
              (s) => s['urls'] is List ? (s['urls'] as List) : [s['urls']],
            )
            .map((e) => e.toString())
            .toList();

        expect(allUrls.any((u) => u.startsWith('stun:stun.l.google.com')), isFalse);
        expect(allUrls.any((u) => u == 'stun:stun.cloudflare.com:3478'), isFalse);
        expect(allUrls.any((u) => u.contains('turn.cloudflare.com')), isTrue);
      },
    );

    test('relayOnly: false tetap menyertakan server STUN publik', () {
      final config = WebRtcConfig.buildIceConfiguration(relayOnly: false);
      expect(config.containsKey('iceTransportPolicy'), isFalse);

      final servers = config['iceServers'] as List<Map<String, dynamic>>;
      final allUrls = servers
          .expand((s) => s['urls'] is List ? (s['urls'] as List) : [s['urls']])
          .map((e) => e.toString())
          .toList();

      expect(allUrls.any((u) => u.startsWith('stun:stun.l.google.com')), isTrue);
    });
  });

  group('WebRtcSignalingService track & ICE candidate fixes', () {
    test(
      'handleTrackEvent tetap merakit remoteStream saat event.streams kosong (Unified Plan)',
      () async {
        final service = WebRtcSignalingService(
          _FakeSupabaseClient(),
          configuration: WebRtcConfig.buildIceConfiguration(),
        );
        service.enableLegacyUnauthenticatedHarnessForTest();
        final createdStream = _FakeMediaStream();
        service.createRemoteStreamOverride = (_) async => createdStream;

        MediaStream? latestRemoteStream;
        var callbackCount = 0;
        service.onRemoteStream = (stream) {
          callbackCount++;
          latestRemoteStream = stream;
        };

        final audioTrack = _FakeMediaStreamTrack(id: 'a-1', kind: 'audio');
        final videoTrack = _FakeMediaStreamTrack(id: 'v-1', kind: 'video');

        service.handleTrackEvent(
          _FakeRtcTrackEvent(track: audioTrack, streams: const []),
        );
        service.handleTrackEvent(
          _FakeRtcTrackEvent(track: videoTrack, streams: const []),
        );

        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(callbackCount, equals(2));
        expect(latestRemoteStream, same(createdStream));
        expect(service.remoteStream, same(createdStream));
        expect(createdStream.getAudioTracks(), hasLength(1));
        expect(createdStream.getVideoTracks(), hasLength(1));
      },
    );

    test(
      'handleTrackEvent memakai event.streams[0] secara langsung bila tersedia',
      () {
        final service = WebRtcSignalingService(
          _FakeSupabaseClient(),
          configuration: WebRtcConfig.buildIceConfiguration(),
        );
        service.enableLegacyUnauthenticatedHarnessForTest();
        final providedStream = _FakeMediaStream(
          initialTracks: [_FakeMediaStreamTrack(id: 'v-2', kind: 'video')],
        );

        MediaStream? latestRemoteStream;
        service.onRemoteStream = (stream) {
          latestRemoteStream = stream;
        };

        service.handleTrackEvent(
          _FakeRtcTrackEvent(
            track: providedStream.getVideoTracks().first,
            streams: [providedStream],
          ),
        );

        expect(service.remoteStream, same(providedStream));
        expect(latestRemoteStream, same(providedStream));
      },
    );

    test(
      'createOfferIfPending membersihkan kandidat basi sebelum setLocalDescription sehingga kandidat baru tidak terhapus',
      () async {
        final service = WebRtcSignalingService(
          _FakeSupabaseClient(),
          configuration: WebRtcConfig.buildIceConfiguration(),
        );
        service.enableLegacyUnauthenticatedHarnessForTest();

        // Simulasikan kandidat basi sebelum offer dibuat.
        service.addLocalCandidateForTest({'candidate': 'stale-candidate'});
        expect(service.localCandidateCount, equals(1));

        service.peerConnectionForTest = _FakeRtcPeerConnection(
          onSetLocalDescription: () async {
            // Kandidat baru muncul saat/tepat setelah setLocalDescription(offer).
            service.addLocalCandidateForTest({
              'candidate': 'candidate:1 1 UDP 1685987071 198.51.100.2 3478 typ relay',
            });
          },
        );

        await service.createOfferIfPending('caller-user-id');

        // Kandidat basi terhapus, namun kandidat relay yang muncul saat setLocalDescription tetap tersimpan.
        expect(service.localCandidateCount, equals(1));
      },
    );
  });
}
