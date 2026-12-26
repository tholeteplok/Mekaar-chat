import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';
import 'package:mekaar_chat/features/chat/widgets/call_e2ee_badge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Tahap 0 — CallDiagnosticsCollector & privasi efemeral', () {
    test('diagnostik_ekstrak_codec_outbound_inbound_freeze_dan_jitter_buffer', () {
      var now = DateTime.utc(2026, 12, 25, 12, 0, 0);
      final collector = CallDiagnosticsCollector(clock: () => now);
      collector.recordSessionContext(
        turnSource: 'cloudflare',
        turnFetchOutcome: 'fresh',
        turnFetchMs: 420,
        relayOnly: false,
        captureProfile: '1280x720@30',
      );
      collector.recordConnected();
      collector.setDegradationPreference('balanced');
      collector.setOpusFmtp(
        local: 'a=fmtp:111 minptime=10;useinbandfec=1',
        remote: 'a=fmtp:111 minptime=10;useinbandfec=1',
      );

      // Tick 1: baseline
      final tick1 = [
        StatsReport('codec-v-out', 'codec', 1700000000.0, {
          'mimeType': 'video/H264',
          'payloadType': 96,
          'clockRate': 90000,
          'sdpFmtpLine': 'profile-level-id=42e01f',
        }),
        StatsReport('codec-v-in', 'codec', 1700000000.0, {
          'mimeType': 'video/VP8',
          'payloadType': 98,
          'clockRate': 90000,
        }),
        StatsReport('codec-a', 'codec', 1700000000.0, {
          'mimeType': 'audio/opus',
          'payloadType': 111,
          'clockRate': 48000,
          'channels': 2,
        }),
        StatsReport('out-v', 'outbound-rtp', 1700000000.0, {
          'kind': 'video',
          'ssrc': 101,
          'codecId': 'codec-v-out',
          'bytesSent': 100000,
          'frameWidth': 1280,
          'frameHeight': 720,
          'framesPerSecond': 24.0,
          'framesEncoded': 240,
          'retransmittedPacketsSent': 5,
          'nackCount': 3,
          'pliCount': 1,
          'firCount': 0,
          'qualityLimitationReason': 'bandwidth',
          'encoderImplementation': 'MediaCodec-HW',
        }),
        StatsReport('out-a', 'outbound-rtp', 1700000000.0, {
          'kind': 'audio',
          'codecId': 'codec-a',
        }),
        StatsReport('in-v', 'inbound-rtp', 1700000000.0, {
          'kind': 'video',
          'ssrc': 202,
          'codecId': 'codec-v-in',
          'bytesReceived': 200000,
          'frameWidth': 640,
          'frameHeight': 360,
          'framesPerSecond': 20.0,
          'framesDecoded': 200,
          'framesDropped': 4,
          'freezeCount': 2,
          'totalFreezesDuration': 1.8,
          'jitterBufferDelay': 1.0,
          'jitterBufferEmittedCount': 20,
          'nackCount': 7,
          'pliCount': 2,
          'firCount': 1,
          'keyFramesDecoded': 5,
          'decoderImplementation': 'libvpx-SW',
        }),
        StatsReport('in-a', 'inbound-rtp', 1700000000.0, {
          'kind': 'audio',
          'codecId': 'codec-a',
        }),
        StatsReport('rin-v', 'remote-inbound-rtp', 1700000000.0, {
          'kind': 'video',
          'fractionLost': 0.04,
          'roundTripTime': 0.12,
          'jitter': 0.025,
        }),
        StatsReport('rin-a', 'remote-inbound-rtp', 1700000000.0, {
          'kind': 'audio',
          'fractionLost': 0.01,
          'roundTripTime': 0.08,
          'jitter': 0.015,
        }),
      ];
      collector.ingestStats(tick1);

      // Tick 2 (+2s): delta bytes & delta jitterBufferDelay
      now = now.add(const Duration(seconds: 2));
      final tick2 = [
        StatsReport('codec-v-out', 'codec', 1700000002.0, {
          'mimeType': 'video/H264',
          'payloadType': 96,
          'clockRate': 90000,
          'sdpFmtpLine': 'profile-level-id=42e01f',
        }),
        StatsReport('codec-v-in', 'codec', 1700000002.0, {
          'mimeType': 'video/VP8',
          'payloadType': 98,
          'clockRate': 90000,
        }),
        StatsReport('out-v', 'outbound-rtp', 1700000002.0, {
          'kind': 'video',
          'ssrc': 101,
          'codecId': 'codec-v-out',
          'bytesSent': 300000, // +200000 B / 2s = 800 kbps
          'frameWidth': 1280,
          'frameHeight': 720,
          'framesPerSecond': 24.0,
          'framesEncoded': 288,
          'retransmittedPacketsSent': 9,
          'nackCount': 4,
          'pliCount': 2,
          'firCount': 0,
          'qualityLimitationReason': 'cpu',
          'encoderImplementation': 'MediaCodec-HW',
        }),
        StatsReport('in-v', 'inbound-rtp', 1700000002.0, {
          'kind': 'video',
          'ssrc': 202,
          'codecId': 'codec-v-in',
          'bytesReceived': 325000, // +125000 B / 2s = 500 kbps
          'frameWidth': 640,
          'frameHeight': 360,
          'framesPerSecond': 22.0,
          'framesDecoded': 244,
          'framesDropped': 6,
          'freezeCount': 3,
          'totalFreezesDuration': 2.5,
          'jitterBufferDelay': 1.8, // delta 0.8s
          'jitterBufferEmittedCount': 30, // delta 10 -> 80 ms avg
          'nackCount': 9,
          'pliCount': 3,
          'firCount': 1,
          'keyFramesDecoded': 6,
          'decoderImplementation': 'libvpx-SW',
        }),
      ];

      final snap = collector.ingestStats(tick2);
      expect(snap.videoOutboundCodec?.mimeType, 'video/H264');
      expect(snap.videoOutboundCodec?.payloadType, 96);
      expect(snap.videoInboundCodec?.mimeType, 'video/VP8');
      expect(snap.audioOutboundCodec?.mimeType, 'audio/opus');
      expect(snap.audioInboundCodec?.mimeType, 'audio/opus');
      expect(snap.outboundVideo?.bitrateKbps, closeTo(800.0, 0.1));
      expect(snap.outboundVideo?.qualityLimitationReason, 'cpu');
      expect(snap.outboundVideo?.encoderImplementation, 'MediaCodec-HW');
      expect(snap.outboundVideo?.retransmittedPacketsSent, 9);
      expect(snap.inboundVideo?.bitrateKbps, closeTo(500.0, 0.1));
      expect(snap.inboundVideo?.freezeCount, 3);
      expect(snap.inboundVideo?.totalFreezesDurationSec, closeTo(2.5, 0.01));
      expect(snap.inboundVideo?.avgJitterBufferDelayMs, closeTo(80.0, 0.1));
      expect(snap.inboundVideo?.framesDecoded, 244);
      expect(snap.inboundVideo?.framesDropped, 6);
      expect(snap.inboundVideo?.keyFramesDecoded, 6);
      expect(snap.inboundVideo?.decoderImplementation, 'libvpx-SW');
      expect(snap.remoteInboundVideo?.rttMs, closeTo(120.0, 0.1));
      expect(snap.remoteInboundAudio?.rttMs, closeTo(80.0, 0.1));
    });

    test('diagnostik_candidate_pair_terpilih_tepat_tanpa_ip', () {
      final collector = CallDiagnosticsCollector(
        clock: () => DateTime.utc(2026, 12, 25, 12, 0, 0),
      );

      final snap = collector.ingestStats([
        StatsReport('tr-1', 'transport', 1700000000.0, {
          'selectedCandidatePairId': 'pair-active',
        }),
        StatsReport('loc-active', 'local-candidate', 1700000000.0, {
          'candidateType': 'relay',
          'protocol': 'udp',
          'relayProtocol': 'udp',
          'ip': '203.0.113.10',
          'address': '203.0.113.10',
          'port': 51234,
          'url': 'turn:turn.example.com:3478',
        }),
        StatsReport('rem-active', 'remote-candidate', 1700000000.0, {
          'candidateType': 'srflx',
          'protocol': 'udp',
          'ip': '198.51.100.77',
          'port': 60001,
        }),
        StatsReport('pair-active', 'candidate-pair', 1700000000.0, {
          'localCandidateId': 'loc-active',
          'remoteCandidateId': 'rem-active',
          'state': 'succeeded',
          'currentRoundTripTime': 0.085,
          'availableOutgoingBitrate': 750000,
          'availableIncomingBitrate': 680000,
        }),
        // Pair decoy di akhir daftar dengan flag succeeded tidak boleh menang
        StatsReport('loc-decoy', 'local-candidate', 1700000000.0, {
          'candidateType': 'host',
          'protocol': 'tcp',
          'ip': '10.0.0.2',
        }),
        StatsReport('pair-decoy', 'candidate-pair', 1700000000.0, {
          'localCandidateId': 'loc-decoy',
          'state': 'succeeded',
          'currentRoundTripTime': 0.01,
          'availableOutgoingBitrate': 5000000,
        }),
      ]);

      final pair = snap.selectedPair!;
      expect(pair.localCandidateType, 'relay');
      expect(pair.remoteCandidateType, 'srflx');
      expect(pair.protocol, 'udp');
      expect(pair.relayProtocol, 'udp');
      expect(pair.currentRoundTripTimeMs, closeTo(85.0, 0.1));
      expect(pair.availableOutgoingBitrateKbps, closeTo(750.0, 0.1));
      expect(pair.availableIncomingBitrateKbps, closeTo(680.0, 0.1));

      final text = collector.toSanitizedReportText();
      expect(text.contains('203.0.113.10'), isFalse);
      expect(text.contains('198.51.100.77'), isFalse);
      expect(text.contains('51234'), isFalse);
      expect(text.contains('60001'), isFalse);
      expect(text.contains('turn.example.com'), isFalse);
    });

    test('diagnostik_bebas_ip_sdp_penuh_dan_identitas', () {
      final collector = CallDiagnosticsCollector(
        clock: () => DateTime.utc(2026, 12, 25, 12, 0, 0),
      );

      // Suntikkan token sensitif ke field string liar
      collector.ingestStats([
        StatsReport('out-v', 'outbound-rtp', 1700000000.0, {
          'kind': 'video',
          'encoderImplementation':
              'HW 192.168.10.22:50000 2001:db8::1 turn:secret.host:3478',
        }),
      ]);

      final sanitized = collector.toSanitizedReportText();
      expect(sanitized.contains('192.168.10.22'), isFalse);
      expect(sanitized.contains('50000'), isFalse);
      expect(sanitized.contains('2001:db8::1'), isFalse);
      expect(sanitized.contains('a=candidate:'), isFalse);
      expect(sanitized.contains('v=0'), isFalse);
      expect(sanitized.contains('c=IN '), isFalse);
      expect(sanitized.contains('a=fingerprint:'), isFalse);

      final direct = CallDiagnosticsCollector.sanitizeDiagnosticText(
        [
          'v=0',
          'o=- 123 2 IN IP4 127.0.0.1',
          'c=IN IP4 203.0.113.9',
          'a=fingerprint:sha-256 AA:BB:CC',
          'a=candidate:1 1 UDP 2122252543 10.0.0.5 54321 typ host',
          'pair=udp host=198.51.100.4:443 ipv6=fe80::1ff:fe23:4567:890a',
          'url=turns://relay.internal:5349',
        ].join('\n'),
      );
      expect(direct.contains('v=0'), isFalse);
      expect(direct.contains('o=-'), isFalse);
      expect(direct.contains('c=IN '), isFalse);
      expect(direct.contains('a=fingerprint:'), isFalse);
      expect(direct.contains('a=candidate:'), isFalse);
      expect(direct.contains('198.51.100.4'), isFalse);
      expect(direct.contains('fe80::1ff:fe23:4567:890a'), isFalse);
      expect(direct.contains('relay.internal'), isFalse);
    });

    test('diagnostik_timeline_tangga_dan_ice_restart_terbatas', () {
      var now = DateTime.utc(2026, 12, 25, 12, 0, 0);
      final collector = CallDiagnosticsCollector(
        clock: () => now,
        maxTransitions: 20,
      );
      collector.recordSessionContext(
        turnSource: 'cloudflare',
        turnFetchOutcome: 'cache',
        turnFetchMs: null,
        relayOnly: true,
        captureProfile: '1280x720@30',
      );
      collector.recordConnected();

      for (var i = 0; i < 25; i++) {
        now = now.add(const Duration(seconds: 2));
        collector.recordLadderTransition(
          fromLevel: i % 4,
          toLevel: (i + 1) % 4,
          reason: i.isEven ? 'degrade' : 'recover',
        );
      }

      final restartAt = now.subtract(const Duration(seconds: 6));
      collector.recordIceRestart(totalAttempts: 2, timestamp: restartAt);

      final snap = collector.latestSnapshot;
      expect(snap.transitions, hasLength(20));
      expect(snap.transitions.first.elapsedSec, 12);
      expect(snap.transitions.last.elapsedSec, 50);
      expect(snap.connectedElapsedSec, 50);
      expect(snap.iceRestartCount, 2);
      expect(snap.lastIceRestartElapsedSec, 6);
      expect(snap.turnFetchOutcome, 'cache');
      expect(snap.relayOnly, isTrue);

      collector.reset();
      final resetSnap = collector.latestSnapshot;
      expect(resetSnap.transitions, isEmpty);
      expect(resetSnap.iceRestartCount, 0);
      expect(resetSnap.connectedElapsedSec, isNull);
      expect(resetSnap.turnSource, 'unknown');
    });
  });

  group('Tahap 0 — Tombol salin diagnostik di CallE2eeBadge', () {
    testWidgets(
      'CallE2eeBadge menyembunyikan tombol salin bila builder null dan menyalin ringkasan saat disediakan',
      (tester) async {
        String? copiedText;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
              if (call.method == 'Clipboard.setData') {
                final args = call.arguments as Map<dynamic, dynamic>;
                copiedText = args['text'] as String?;
              }
              return null;
            });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(SystemChannels.platform, null);
        });

        // 1. Tanpa builder -> tidak ada tombol salin
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: const Scaffold(
              body: CallE2eeBadge(
                callId: 'c1',
                myUserId: 'u1',
                remoteUserId: 'u2',
                chatName: 'Mika',
                sdpFingerprint: null,
              ),
            ),
          ),
        );
        await tester.tap(find.byType(CallE2eeBadge));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('call_copy_diagnostics_button')), findsNothing);
        await tester.tap(find.text('Mengerti'));
        await tester.pumpAndSettle();

        // 2. Dengan builder -> tombol salin muncul & menyalin ke clipboard
        const sampleReport = '=== Mekaar Call Diagnostics ===\nturnSource=cloudflare';
        await tester.pumpWidget(
          MaterialApp(
            theme: MekaarTheme.darkTheme(),
            home: Scaffold(
              body: CallE2eeBadge(
                callId: 'c1',
                myUserId: 'u1',
                remoteUserId: 'u2',
                chatName: 'Mika',
                sdpFingerprint: null,
                diagnosticsSummaryBuilder: () => sampleReport,
              ),
            ),
          ),
        );
        await tester.tap(find.byType(CallE2eeBadge));
        await tester.pumpAndSettle();
        final copyBtn = find.byKey(const Key('call_copy_diagnostics_button'));
        expect(copyBtn, findsOneWidget);
        await tester.tap(copyBtn);
        await tester.pumpAndSettle();
        expect(copiedText, sampleReport);
      },
    );
  });

  group('Tahap 0 — Guardrail struktural', () {
    test('Hanya 1 titik getStats() dan kolektor diagnostik murni tanpa jaringan/disk', () {
      final libDir = Directory('lib');
      final getStatsSites = <String>[];
      for (final entity in libDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final normalized = entity.path.replaceAll('\\', '/');
        final content = entity.readAsStringSync();
        if (content.contains('.getStats(')) {
          getStatsSites.add(normalized);
        }
      }
      expect(getStatsSites, ['lib/data/services/webrtc_signaling_service.dart']);

      final collectorSrc = File(
        'lib/features/chat/utils/call_diagnostics_collector.dart',
      ).readAsStringSync();
      // Pastikan kedua pembangun CallDiagnosticsSnapshot menyertakan kelima field agregat.
      final snapshotCtorCount = RegExp(
        r'CallDiagnosticsSnapshot\(\s*videoOutboundCodec:',
      ).allMatches(collectorSrc).length;
      expect(snapshotCtorCount, 2);
      for (final field in const [
        'totalLadderTransitions: _totalLadderTransitions,',
        'avgRttMs: _computedAvgRttMs,',
        'avgLossPctX10: _computedAvgLossPctX10,',
        'avgJitterMs: _computedAvgJitterMs,',
        'maxFreezeCount: _maxFreezeCount,',
      ]) {
        expect(
          RegExp(RegExp.escape(field)).allMatches(collectorSrc).length,
          2,
          reason: 'Field $field wajib ada di ingestStats dan _rebuildMetadataSnapshot',
        );
      }
      for (final forbidden in const [
        'supabase',
        'package:http',
        'sqflite',
        'shared_preferences',
        'dart:io',
      ]) {
        expect(collectorSrc.contains(forbidden), isFalse);
      }
    });

    test('telemetri_agregat_bertahan_setelah_rebuild_metadata', () {
      final collector = CallDiagnosticsCollector();
      collector.ingestStats([
        StatsReport('r-v', 'remote-inbound-rtp', 1000, {
          'kind': 'video',
          'roundTripTime': 0.085,
          'fractionLost': 0.025,
          'jitter': 0.018,
        }),
        StatsReport('in-v', 'inbound-rtp', 1000, {
          'kind': 'video',
          'freezeCount': 4,
        }),
      ]);

      // recordRemoteQualityCap memicu _rebuildMetadataSnapshot() setiap polling
      collector.recordRemoteQualityCap(250, receivedNew: true);
      var snap = collector.latestSnapshot;
      expect(snap.avgRttMs, 85);
      expect(snap.avgLossPctX10, 25);
      expect(snap.avgJitterMs, 18);
      expect(snap.maxFreezeCount, 4);
      expect(snap.remoteQualityRequestsReceived, 1);

      // recordLadderTransition juga memicu _rebuildMetadataSnapshot() tanpa ingestStats lanjutan
      collector.recordLadderTransition(
        fromLevel: 1,
        toLevel: 4,
        reason: 'degrade_bitrate_cap',
      );
      snap = collector.latestSnapshot;
      expect(snap.totalLadderTransitions, 1);
      expect(snap.avgRttMs, 85);
      expect(snap.avgLossPctX10, 25);
      expect(snap.avgJitterMs, 18);
      expect(snap.maxFreezeCount, 4);
    });
  });
}
