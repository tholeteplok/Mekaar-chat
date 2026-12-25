import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/opt_in_diagnostics_service.dart';
import 'package:mekaar_chat/data/models/message_model.dart';
import 'package:mekaar_chat/features/auth/screens/login_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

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
}
