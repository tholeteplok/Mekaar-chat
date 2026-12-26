import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' hide MessageType;
import 'package:mekaar_chat/core/services/opt_in_diagnostics_service.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/auth/screens/login_screen.dart';
import 'package:mekaar_chat/features/chat/screens/call_screen.dart';
import 'package:mekaar_chat/features/chat/utils/call_diagnostics_collector.dart';
import 'package:mekaar_chat/features/settings/screens/diagnostics_settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    final svc = OptInDiagnosticsService.instance;
    svc.rpcOverride = null;
    svc.updateSessionGate(
      isAuthenticated: false,
      isPinUnlocked: false,
      isDecoy: false,
      isGuest: false,
    );
    svc.setOptIn(false);
  });

  group('Opt-In Diagnostics Service & Builders', () {
    test('bucket 3B-Penuh memetakan RAM, CPU, OS, room, dan decrypt_jobs secara akurat', () {
      expect(DiagnosticDeviceTier.bucketRamBytes(3 * 1024 * 1024 * 1024), 'lte_4gb');
      expect(DiagnosticDeviceTier.bucketRamBytes(8 * 1024 * 1024 * 1024), '6_8gb');
      expect(DiagnosticDeviceTier.bucketRamBytes(12 * 1024 * 1024 * 1024), 'gte_12gb');
      expect(DiagnosticDeviceTier.bucketRamBytes(null), 'unknown');

      expect(DiagnosticDeviceTier.bucketCpuCores(4), 'lte_4');
      expect(DiagnosticDeviceTier.bucketCpuCores(8), '6_8');
      expect(DiagnosticDeviceTier.bucketCpuCores(12), 'gt_8');

      expect(DiagnosticDeviceTier.bucketAndroidSdk(30), 'lte_11');
      expect(DiagnosticDeviceTier.bucketAndroidSdk(33), '12_13');
      expect(DiagnosticDeviceTier.bucketAndroidSdk(35), '14_plus');

      expect(DiagnosticDeviceTier.bucketDecryptJobs(null), 'excluded');
      expect(DiagnosticDeviceTier.bucketDecryptJobs(3), '1_5');
    });

    test('allowlist membuang field liar dan menormalisasi enum tidak dikenal', () {
      final payload = DiagnosticsPayloadBuilder.buildCallPayload(
        tier: const DiagnosticDeviceTier(
          appVersion: '2.16.11',
          platform: 'android',
          osBucket: '14_plus',
          ramBucket: '6_8gb',
          cpuCoresBucket: '6_8',
        ),
        callKind: 'video',
        connected: true,
        videoCodec: 'weird_codec',
        extraIgnoredFields: const {
          'user_id': 'secret',
          'room_id': 'secret_room',
          'ip': '1.2.3.4',
        },
      );
      expect(payload.containsKey('user_id'), isFalse);
      expect(payload.containsKey('room_id'), isFalse);
      expect(payload.containsKey('ip'), isFalse);
      expect(payload['video_codec'], 'none');
    });

    test('sample payload berasal dari builder allowlist yang sama', () {
      final callSample = DiagnosticsPayloadBuilder.buildSampleCallPayload();
      final chatSample = DiagnosticsPayloadBuilder.buildSampleChatPayload();

      expect(
        callSample.keys.every(DiagnosticsPayloadBuilder.callAllowlist.contains),
        isTrue,
      );
      expect(
        chatSample.keys.every(DiagnosticsPayloadBuilder.chatAllowlist.contains),
        isTrue,
      );
    });

    test('diagnostik_chat_tidak_menghitung_decoy_dan_vault', () async {
      final svc = OptInDiagnosticsService.instance;
      final calls = <String>[];
      svc.rpcOverride = (name, _) async => calls.add(name);

      svc.setOptIn(true);
      // Sesi belum unlocked / decoy / guest -> tidak boleh hitung & tidak boleh kirim
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: true,
        isDecoy: true,
        isGuest: false,
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.text,
        success: true,
        isExcludedRoom: false,
      );
      expect(svc.chatCollector.hasActivity, isFalse);

      // Sesi Guest -> tidak boleh hitung
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: true,
        isDecoy: false,
        isGuest: true,
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.text,
        success: true,
        isExcludedRoom: false,
      );
      expect(svc.chatCollector.hasActivity, isFalse);

      // Sesi Master, tapi vault / system / location / viewOnce -> diabaikan
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: true,
        isDecoy: false,
        isGuest: false,
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.text,
        success: true,
        isExcludedRoom: true, // vault
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.system,
        success: true,
        isExcludedRoom: false,
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.location,
        success: true,
        isExcludedRoom: false,
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.text,
        success: true,
        isExcludedRoom: false,
        isViewOnce: true,
      );
      expect(svc.chatCollector.hasActivity, isFalse);
      expect(await svc.flushChatDiagnostics(), isFalse);
      expect(calls, isEmpty);
    });

    test('diagnostik_chat_bukan_per_pesan', () async {
      final svc = OptInDiagnosticsService.instance;
      final sent = <(String, Map<String, dynamic>)>[];
      svc.rpcOverride = (name, payload) async => sent.add((name, payload));

      svc.setOptIn(true);
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: true,
        isDecoy: false,
        isGuest: false,
      );

      for (var i = 0; i < 5; i++) {
        svc.chatCollector.recordSend(
          isGroup: i >= 3,
          encryptionVersion: 2,
          type: MessageType.text,
          success: true,
          isExcludedRoom: false,
          latencyMs: 120,
        );
      }

      expect(await svc.flushChatDiagnostics(), isTrue);
      expect(sent, hasLength(1));
      expect(sent.single.$1, 'submit_chat_diagnostic');
      expect(sent.single.$2['scope'], 'mixed');
      expect(sent.single.$2['send_attempts'], 5);
      expect(sent.single.$2['send_ok'], 5);
      expect(sent.single.$2['send_lat_lt250ms'], 5);
    });

    test('diagnostik_kategori_baru_tidak_menumpang_switch', () {
      expect(DiagnosticCategory.values, [
        DiagnosticCategory.call,
        DiagnosticCategory.chat,
      ]);
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec.contains('sentry_flutter'), isFalse);
      expect(pubspec.contains('firebase_analytics'), isFalse);
      expect(pubspec.contains('mixpanel'), isFalse);
    });

    test('switch mati di tengah jendela membuang penghitung & nol RPC', () async {
      final svc = OptInDiagnosticsService.instance;
      final sent = <String>[];
      svc.rpcOverride = (name, _) async => sent.add(name);
      svc.setOptIn(true);
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: true,
        isDecoy: false,
        isGuest: false,
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.text,
        success: true,
        isExcludedRoom: false,
      );
      svc.setOptIn(false);
      expect(svc.chatCollector.hasActivity, isFalse);
      expect(await svc.flushChatDiagnostics(), isFalse);
      expect(sent, isEmpty);
    });
  });

  group('LoginScreen 8A-Daftar-Saja widget test', () {
    testWidgets('mode Daftar menampilkan checkbox S&K lalu switch diagnostik; mode Masuk bersih', (tester) async {
      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(home: LoginScreen()),
        ),
      );
      await tester.pumpAndSettle();

      // Mode Masuk (default): bersih tanpa checkbox S&K maupun switch diagnostik
      expect(find.byKey(const ValueKey('auth_terms_checkbox')), findsNothing);
      expect(find.byKey(const ValueKey('auth_diagnostics_switch')), findsNothing);

      // Pindah ke mode Daftar
      await tester.ensureVisible(find.text('Daftar'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Daftar'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('auth_terms_checkbox')), findsOneWidget);
      expect(find.byKey(const ValueKey('auth_terms_link')), findsOneWidget);
      expect(find.byKey(const ValueKey('auth_diagnostics_switch')), findsOneWidget);
      expect(find.byKey(const ValueKey('auth_diagnostics_sample_button')), findsOneWidget);

      final sw = tester.widget<Switch>(find.byKey(const ValueKey('auth_diagnostics_switch')));
      expect(sw.value, isFalse);
    });
  });

  test('Struktural bebas identitas di opt_in_diagnostics_service.dart', () {
    final src = File('lib/core/services/opt_in_diagnostics_service.dart').readAsStringSync();
    expect(src.contains("'user_id'"), isFalse);
    expect(src.contains("'room_id'"), isFalse);
    expect(src.contains("'message_id'"), isFalse);
    expect(src.contains("'username'"), isFalse);
  });

  group('Penyambungan 7 titik diagnostik (unit, interleaving, struktural)', () {
    test('fail-closed saat vaultScopeKnown false & mengecualikan vault/guardian', () {
      final svc = OptInDiagnosticsService.instance;
      svc.setOptIn(true);
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: true,
        isDecoy: false,
        isGuest: false,
      );
      svc.resetExcludedScope();
      expect(svc.isRoomExcluded('room-normal'), isTrue);

      svc.updateExcludedScope(
        vaultScopeKnown: true,
        vaultedRoomIds: {'room-vault'},
        vaultedUserIds: {'user-vault'},
        guardianRoomIds: {'room-guardian'},
      );
      expect(svc.isRoomExcluded('room-normal'), isFalse);
      expect(svc.isRoomExcluded('room-vault'), isTrue);
      expect(svc.isRoomExcluded('room-other', peerUserId: 'user-vault'), isTrue);
      expect(svc.isRoomExcluded('room-guardian'), isTrue);
      expect(svc.isRoomExcluded('room-normal', isGuardianRoom: true), isTrue);
      expect(svc.isRoomExcluded(null), isTrue);
    });

    test('flushChatDiagnostics bebas race saat gate ditutup segera sesudahnya', () async {
      final svc = OptInDiagnosticsService.instance;
      final sent = <(String, Map<String, dynamic>)>[];
      svc.rpcOverride = (name, payload) async => sent.add((name, payload));

      svc.setOptIn(true);
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: true,
        isDecoy: false,
        isGuest: false,
      );
      svc.chatCollector.recordSend(
        isGroup: false,
        encryptionVersion: 2,
        type: MessageType.text,
        success: true,
        isExcludedRoom: false,
      );

      final flushFuture = svc.flushChatDiagnostics();
      // Simulasi auto-lock 2A segera menutup gate
      svc.updateSessionGate(
        isAuthenticated: true,
        isPinUnlocked: false,
        isDecoy: false,
        isGuest: false,
      );
      expect(await flushFuture, isTrue);
      expect(sent, hasLength(1));
      expect(sent.single.$1, 'submit_chat_diagnostic');
      expect(sent.single.$2['send_ok'], 1);
      expect(svc.chatCollector.hasActivity, isFalse);
    });

    test('classifySendFailureStage memetakan error bertipe tanpa string mentah', () {
      expect(
        OptInDiagnosticsService.classifySendFailureStage(
          const AuthException('jwt expired'),
          activeStage: 'insert',
        ),
        'auth',
      );
      expect(
        OptInDiagnosticsService.classifySendFailureStage(
          const SocketException('offline'),
          activeStage: 'insert',
        ),
        'network',
      );
      expect(
        OptInDiagnosticsService.classifySendFailureStage(
          const PostgrestException(message: 'denied', code: '42501'),
          activeStage: 'insert',
        ),
        'permission',
      );
      expect(
        OptInDiagnosticsService.classifySendFailureStage(
          const PostgrestException(message: 'boom', code: '23505'),
          activeStage: 'insert',
        ),
        'insert',
      );
      expect(
        OptInDiagnosticsService.classifySendFailureStage(
          Exception('secret detail'),
          activeStage: 'encrypt',
        ),
        'encrypt',
      );
      expect(
        OptInDiagnosticsService.classifySendFailureStage(
          Exception('upload fail'),
          activeStage: 'upload',
        ),
        'upload',
      );
    });

    test('CallDiagnosticsCollector menghitung totalLadderTransitions dan rata-rata stats', () {
      final collector = CallDiagnosticsCollector();
      for (var i = 0; i < 25; i++) {
        collector.recordLadderTransition(
          fromLevel: i % 5,
          toLevel: (i + 1) % 5,
          reason: 'test',
        );
      }
      collector.ingestStats([
        StatsReport('r1', 'remote-inbound-rtp', 1000, {
          'kind': 'video',
          'roundTripTime': 0.08,
          'fractionLost': 0.02,
          'jitter': 0.015,
        }),
        StatsReport('in1', 'inbound-rtp', 1000, {
          'kind': 'video',
          'freezeCount': 3,
        }),
      ]);
      collector.ingestStats([
        StatsReport('r2', 'remote-inbound-rtp', 2000, {
          'kind': 'video',
          'roundTripTime': 0.12,
          'fractionLost': 0.04,
          'jitter': 0.025,
        }),
        StatsReport('in2', 'inbound-rtp', 2000, {
          'kind': 'video',
          'freezeCount': 5,
        }),
      ]);

      final snap = collector.latestSnapshot;
      expect(snap.totalLadderTransitions, 25);
      expect(snap.transitions.length, 20);
      expect(snap.avgRttMs, 100);
      expect(snap.avgLossPctX10, 30);
      expect(snap.avgJitterMs, 20);
      expect(snap.maxFreezeCount, 5);
    });

    test('Struktural 7 metode diagnostik tersambung di luar opt_in_diagnostics_service.dart', () {
      final requiredMethods = [
        'updateSessionGate(',
        'recordSend(',
        'recordDecrypt(',
        'recordInboxTiming(',
        'recordRealtimeEvent(',
        'recordMediaTransfer(',
        'submitCallDiagnostic(',
      ];
      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .where((f) => !f.path.replaceAll('\\', '/').endsWith('lib/core/services/opt_in_diagnostics_service.dart'))
          .toList();
      final combined = libFiles.map((f) => f.readAsStringSync()).join('\n');
      for (final method in requiredMethods) {
        expect(
          combined.contains(method),
          isTrue,
          reason: 'Metode $method harus memiliki pemanggil aktif di lib/',
        );
      }
    });
  });

  group('Perbaikan flag pra-hubung & layar Log Diagnostik', () {
    test('diagnostik_pra_hubung_teknis_terkirim', () {
      for (final stage in [
        'permission',
        'turn_fetch',
        'signaling',
        'ice',
        'peer_timeout',
        'other',
      ]) {
        final d = resolveCallDiagnosticSubmissionDecision(
          wasConnected: false,
          isNormalPreConnectCancelOrDecline: false,
          recordedFailureStage: stage,
        );
        expect(d.shouldSubmit, isTrue, reason: 'stage=$stage');
        expect(d.failureStage, stage);
      }
      final fallback = resolveCallDiagnosticSubmissionDecision(
        wasConnected: false,
        isNormalPreConnectCancelOrDecline: false,
        recordedFailureStage: 'none',
      );
      expect(fallback.shouldSubmit, isTrue);
      expect(fallback.failureStage, 'other');
    });

    test('diagnostik_pra_hubung_normal_ditahan', () {
      final d = resolveCallDiagnosticSubmissionDecision(
        wasConnected: false,
        isNormalPreConnectCancelOrDecline: true,
        recordedFailureStage: 'none',
      );
      expect(d.shouldSubmit, isFalse);
    });

    test('diagnostik_teknis_menang_atas_batal', () {
      for (final stage in ['permission', 'ice', 'signaling', 'peer_timeout']) {
        final d = resolveCallDiagnosticSubmissionDecision(
          wasConnected: false,
          isNormalPreConnectCancelOrDecline: true,
          recordedFailureStage: stage,
        );
        expect(d.shouldSubmit, isTrue, reason: 'stage=$stage');
        expect(d.failureStage, stage);
      }
    });

    test('Struktural Tugas 1: tepat 3 titik flag normal & 0 di _finishCall', () {
      final src = File('lib/features/chat/screens/call_screen.dart').readAsStringSync();
      final matches = RegExp(r'_isNormalPreConnectCancelOrDecline\s*=\s*true')
          .allMatches(src)
          .length;
      expect(matches, 3);

      final finishStart = src.indexOf('void _finishCall(');
      expect(finishStart, greaterThan(-1));
      final finishEnd = src.indexOf('void _popOnce()', finishStart);
      expect(finishEnd, greaterThan(finishStart));
      final finishBody = src.substring(finishStart, finishEnd);
      expect(finishBody.contains('_isNormalPreConnectCancelOrDecline'), isFalse);
    });

    test('Struktural Tugas 2: settings_screen & keunikan key diagnostik', () {
      final settingsSrc =
          File('lib/features/settings/screens/settings_screen.dart').readAsStringSync();
      expect(settingsSrc.contains('settings_diagnostics_switch'), isFalse);
      expect(settingsSrc.contains('settings_diagnostics_sample_button'), isFalse);
      expect(settingsSrc.contains('Lihat contoh data'), isFalse);
      expect(
        RegExp(r'AppRoutes\.diagnosticsSettings').allMatches(settingsSrc).length,
        greaterThanOrEqualTo(2),
      );

      final diagSrc =
          File('lib/features/settings/screens/diagnostics_settings_screen.dart')
              .readAsStringSync();
      expect(diagSrc.contains('settings_diagnostics_switch'), isTrue);
      expect(diagSrc.contains('settings_diagnostics_sample_button'), isTrue);
      expect(diagSrc.contains('isGuestActive'), isFalse);
      expect(diagSrc.contains('isDecoyActive'), isFalse);

      final libFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .toList();
      final combined = libFiles.map((f) => f.readAsStringSync()).join('\n');
      expect(
        RegExp(r'settings_diagnostics_switch').allMatches(combined).length,
        1,
      );
      expect(
        RegExp(r'settings_diagnostics_sample_button').allMatches(combined).length,
        1,
      );
    });

    testWidgets('DiagnosticsSettingsScreen toggle & contoh data berfungsi', (tester) async {
      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(home: DiagnosticsSettingsScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Log Diagnostik'), findsOneWidget);
      final swFinder = find.byKey(const ValueKey('settings_diagnostics_switch'));
      expect(swFinder, findsOneWidget);

      await tester.tap(swFinder);
      await tester.pumpAndSettle();
      expect(OptInDiagnosticsService.instance.optInEnabled, isTrue);

      await tester.tap(swFinder);
      await tester.pumpAndSettle();
      expect(OptInDiagnosticsService.instance.optInEnabled, isFalse);

      final sampleFinder =
          find.byKey(const ValueKey('settings_diagnostics_sample_button'));
      await tester.ensureVisible(sampleFinder);
      await tester.tap(sampleFinder);
      await tester.pumpAndSettle();
      expect(find.text('Contoh Data Diagnostik'), findsOneWidget);
    });
  });
}
