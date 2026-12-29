import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/webrtc_config.dart';
import 'package:mekaar_chat/data/services/turn_credentials_service.dart';

void main() {
  setUp(() {
    TurnCredentialsService.resetForTest();
    WebRtcConfig.clockOverride = null;
  });

  tearDown(() {
    TurnCredentialsService.resetForTest();
    WebRtcConfig.clockOverride = null;
  });

  group('TurnCredentialsService & WebRtcConfig (Cloudflare TURN)', () {
    test('buildIceConfiguration memprioritaskan Cloudflare TURN dan mengaktifkan relayEnforced', () async {
      const nowEpoch = 1765000000;
      TurnCredentialsService.clockOverride = () => nowEpoch;
      WebRtcConfig.clockOverride = () => nowEpoch;

      TurnCredentialsService.fetcherOverride = () async => <String, dynamic>{
        'iceServers': <String, dynamic>{
          'urls': <String>[
            'stun:stun.cloudflare.com:3478',
            'turn:turn.cloudflare.com:3478?transport=udp',
            'turns:turn.cloudflare.com:5349?transport=tcp',
          ],
          'username': 'cf_user_1',
          'credential': 'cf_cred_1',
        },
        'expiresAt': nowEpoch + 86400,
      };

      final entry = await TurnCredentialsService.fetchIceServerEntry();
      expect(entry, isNotNull);
      expect(WebRtcConfig.hasTurnServer, isFalse);
      expect(WebRtcConfig.hasDynamicTurn, isTrue);
      expect(WebRtcConfig.hasAnyTurnServer, isTrue);
      expect(
        WebRtcConfig.evaluateRelayCallPolicy(userRequestedRelay: true),
        equals(RelayCallDecision.relayEnforced),
      );

      final config = WebRtcConfig.buildIceConfiguration(
        relayOnly: true,
        dynamicTurn: entry,
      );
      expect(config['iceTransportPolicy'], equals('relay'));

      final servers = config['iceServers'] as List<Map<String, dynamic>>;
      final allUrls = servers
          .expand((s) => s['urls'] is List ? (s['urls'] as List) : [s['urls']])
          .map((e) => e.toString())
          .toList();

      expect(
        allUrls.any((u) => u.contains('turn.cloudflare.com')),
        isTrue,
      );
      expect(
        allUrls.any((u) => u.startsWith('turn:openrelay.metered.ca')),
        isFalse,
      );
    });

    test('cache hit dipakai sebelum margin basi 1 jam dan refresh otomatis setelah memasuki margin', () async {
      var currentEpoch = 1765000000;
      const firstExpiry = 1765000000 + 86400;
      var fetchCount = 0;

      TurnCredentialsService.clockOverride = () => currentEpoch;
      WebRtcConfig.clockOverride = () => currentEpoch;

      TurnCredentialsService.fetcherOverride = () async {
        fetchCount++;
        return <String, dynamic>{
          'iceServers': <String, dynamic>{
            'urls': <String>['turn:turn.cloudflare.com:3478?transport=udp'],
            'username': 'cf_user_$fetchCount',
            'credential': 'cf_cred_$fetchCount',
          },
          'expiresAt': currentEpoch + 86400,
        };
      };

      // Fetch pertama
      final first = await TurnCredentialsService.fetchIceServerEntry();
      expect(first?['username'], equals('cf_user_1'));
      expect(fetchCount, equals(1));

      // Masih segar (+22 jam dari awal, masih 2 jam sebelum expiresAt)
      currentEpoch = firstExpiry - TurnCredentialsService.staleMarginSeconds - 10;
      final cached = await TurnCredentialsService.fetchIceServerEntry();
      expect(cached?['username'], equals('cf_user_1'));
      expect(fetchCount, equals(1));
      expect(TurnCredentialsService.cachedEntry, isNotNull);

      // Masuk jendela basi (< 1 jam sebelum kedaluwarsa) -> refresh ulang
      currentEpoch = firstExpiry - TurnCredentialsService.staleMarginSeconds;
      expect(TurnCredentialsService.cachedEntry, isNull);
      final refreshed = await TurnCredentialsService.fetchIceServerEntry();
      expect(refreshed?['username'], equals('cf_user_2'));
      expect(fetchCount, equals(2));
    });

    test('kredensial dinamis kedaluwarsa di-evict otomatis agar tidak memaksa relayOnly pada fallback openrelay', () async {
      var currentEpoch = 1765000000;
      const expiresAt = 1765000000 + 86400;

      TurnCredentialsService.clockOverride = () => currentEpoch;
      WebRtcConfig.clockOverride = () => currentEpoch;

      TurnCredentialsService.fetcherOverride = () async => <String, dynamic>{
        'iceServers': <String, dynamic>{
          'urls': <String>['turn:turn.cloudflare.com:3478?transport=udp'],
          'username': 'cf_user_exp',
          'credential': 'cf_cred_exp',
        },
        'expiresAt': expiresAt,
      };

      await TurnCredentialsService.fetchIceServerEntry();
      expect(WebRtcConfig.hasAnyTurnServer, isTrue);

      // Simulasikan offline setelah melewati expiresAt
      currentEpoch = expiresAt + 5;
      TurnCredentialsService.fetcherOverride = () async => throw Exception('offline');

      final retry = await TurnCredentialsService.fetchIceServerEntry();
      expect(retry, isNull);
      expect(WebRtcConfig.hasDynamicTurn, isFalse);
      expect(WebRtcConfig.hasAnyTurnServer, isFalse);
      expect(
        WebRtcConfig.evaluateRelayCallPolicy(userRequestedRelay: true),
        equals(RelayCallDecision.abortNoPrivateTurn),
      );

      expect(
        () => WebRtcConfig.buildIceConfiguration(relayOnly: true),
        throwsA(isA<RelayTurnUnavailableException>()),
      );
    });

    test('menormalisasi payload JSON String dan menolak payload malform tanpa throw', () async {
      const nowEpoch = 1765000000;
      TurnCredentialsService.clockOverride = () => nowEpoch;
      WebRtcConfig.clockOverride = () => nowEpoch;

      // Payload berbentuk String JSON
      TurnCredentialsService.fetcherOverride = () async => jsonEncode({
        'iceServers': {
          'urls': 'turn:turn.cloudflare.com:3478?transport=udp',
          'username': 'str_user',
          'credential': 'str_cred',
        },
        'expiresAt': nowEpoch + 7200,
      });

      final fromString = await TurnCredentialsService.fetchIceServerEntry();
      expect(fromString?['username'], equals('str_user'));
      expect(fromString?['urls'], equals(['turn:turn.cloudflare.com:3478?transport=udp']));

      // Reset lalu uji payload malform
      TurnCredentialsService.clearCache();
      TurnCredentialsService.fetcherOverride = () async => <String, dynamic>{
        'iceServers': <String, dynamic>{
          'urls': <String>[],
          'username': '',
          'credential': 'abc',
        },
      };

      final malformed = await TurnCredentialsService.fetchIceServerEntry();
      expect(malformed, isNull);
      expect(WebRtcConfig.hasDynamicTurn, isFalse);
    });

    test('clearCache menghapus kredensial dinamis dan memperbarui dynamicTurnVersion', () async {
      const nowEpoch = 1765000000;
      TurnCredentialsService.clockOverride = () => nowEpoch;
      WebRtcConfig.clockOverride = () => nowEpoch;

      TurnCredentialsService.fetcherOverride = () async => <String, dynamic>{
        'iceServers': <String, dynamic>{
          'urls': <String>['turn:turn.cloudflare.com:3478?transport=udp'],
          'username': 'u_logout',
          'credential': 'c_logout',
        },
        'expiresAt': nowEpoch + 86400,
      };

      final vBefore = WebRtcConfig.dynamicTurnVersion.value;
      await TurnCredentialsService.fetchIceServerEntry();
      expect(WebRtcConfig.dynamicTurnVersion.value, greaterThan(vBefore));
      expect(WebRtcConfig.hasDynamicTurn, isTrue);

      final vLoaded = WebRtcConfig.dynamicTurnVersion.value;
      TurnCredentialsService.clearCache();
      expect(WebRtcConfig.hasDynamicTurn, isFalse);
      expect(TurnCredentialsService.cachedEntry, isNull);
      expect(WebRtcConfig.dynamicTurnVersion.value, greaterThan(vLoaded));
    });

    test('deduplikasi in-flight fetch dan timeout mengembalikan null tanpa exception', () async {
      const nowEpoch = 1765000000;
      TurnCredentialsService.clockOverride = () => nowEpoch;
      WebRtcConfig.clockOverride = () => nowEpoch;

      var fetchCount = 0;
      final completer = Completer<Map<String, dynamic>>();
      TurnCredentialsService.fetcherOverride = () {
        fetchCount++;
        return completer.future;
      };

      final f1 = TurnCredentialsService.fetchIceServerEntry(
        timeout: const Duration(milliseconds: 30),
      );
      final f2 = TurnCredentialsService.fetchIceServerEntry(
        timeout: const Duration(seconds: 2),
      );

      expect(fetchCount, equals(1));
      expect(await f1, isNull);

      completer.complete(<String, dynamic>{
        'iceServers': <String, dynamic>{
          'urls': <String>['turn:turn.cloudflare.com:3478?transport=udp'],
          'username': 'dedup_user',
          'credential': 'dedup_cred',
        },
        'expiresAt': nowEpoch + 86400,
      });

      final r2 = await f2;
      expect(r2?['username'], equals('dedup_user'));
      expect(fetchCount, equals(1));
    });

    test('buildStaticTurnUrls menambahkan opsi TCP tanpa duplikasi query', () {
      expect(WebRtcConfig.buildStaticTurnUrls(''), isEmpty);
      expect(
        WebRtcConfig.buildStaticTurnUrls('turn:sg.relay.metered.ca:443'),
        equals([
          'turn:sg.relay.metered.ca:443',
          'turn:sg.relay.metered.ca:443?transport=tcp',
        ]),
      );
      expect(
        WebRtcConfig.buildStaticTurnUrls(
          'turn:sg.relay.metered.ca:443?transport=tcp',
        ),
        equals(['turn:sg.relay.metered.ca:443?transport=tcp']),
      );
      expect(
        WebRtcConfig.buildStaticTurnUrls(
          'turn:sg.relay.metered.ca:443?foo=bar',
        ),
        equals([
          'turn:sg.relay.metered.ca:443?foo=bar',
          'turn:sg.relay.metered.ca:443?foo=bar&transport=tcp',
        ]),
      );
    });

    test('describeTurnSource mengidentifikasi cloudflare, static, openrelay, dan none secara akurat', () {
      expect(
        WebRtcConfig.describeTurnSource({
          'iceServers': [
            {
              'urls': ['stun:stun.cloudflare.com:3478'],
            },
          ],
        }),
        equals('none'),
      );
      expect(
        WebRtcConfig.describeTurnSource(WebRtcConfig.buildIceConfiguration()),
        equals('openrelay'),
      );
      expect(
        WebRtcConfig.describeTurnSource(
          WebRtcConfig.buildIceConfiguration(
            dynamicTurn: {
              'urls': ['turn:turn.cloudflare.com:3478?transport=udp'],
              'username': 'cf_u',
              'credential': 'cf_c',
            },
          ),
        ),
        equals('cloudflare'),
      );
      expect(
        WebRtcConfig.describeTurnSource({
          'iceServers': [
            {
              'urls': [
                'turn:sg.relay.metered.ca:443',
                'turn:sg.relay.metered.ca:443?transport=tcp',
              ],
              'username': 'm_u',
              'credential': 'm_c',
            },
          ],
        }),
        equals('static'),
      );
    });
  });
}
