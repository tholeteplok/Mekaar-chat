import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/data/services/turn_credentials_service.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';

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
}
