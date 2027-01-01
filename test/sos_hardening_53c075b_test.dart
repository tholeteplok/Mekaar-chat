import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/sos_session_model.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/data/services/aegis_safety_signature_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/utils/sos_teardown_coordinator.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _HardeningFakeSosRepository extends SOSRepository {
  _HardeningFakeSosRepository() : super(SupabaseService());

  SOSSession? activeSession;
  final List<
      ({
        bool gps,
        bool mic,
        bool video,
        String? sosPublicKey,
        String? clientRequestId,
        DateTime? pressedAt,
      })> startCalls = [];
  final List<({String sessionId, String reason})> endCalls = [];
  final List<String> heartbeatCalls = [];
  final StreamController<SOSSession?> sessionStreamController =
      StreamController<SOSSession?>.broadcast();

  Object? startError;
  Object? endError;
  Object? heartbeatError;
  Completer<void>? startGate;
  Map<String, dynamic>? nextHeartbeatResponse;
  bool endReturnsTrue = true;
  List<String> activeGuardians = const ['g-1'];
  int _seq = 0;

  @override
  Future<SOSSession> startSOS({
    bool gps = true,
    bool mic = false,
    bool video = false,
    String? sosPublicKey,
    String? clientRequestId,
    DateTime? pressedAt,
  }) async {
    startCalls.add((
      gps: gps,
      mic: mic,
      video: video,
      sosPublicKey: sosPublicKey,
      clientRequestId: clientRequestId,
      pressedAt: pressedAt,
    ));
    if (startGate != null) {
      await startGate!.future;
    }
    if (startError != null) {
      throw startError!;
    }
    if (activeSession != null && activeSession!.status == 'active') {
      // Simulasi RPC start_sos idempoten: kembalikan sesi aktif yang ada.
      if (activeSession!.sosPublicKey == null &&
          sosPublicKey != null &&
          sosPublicKey.isNotEmpty) {
        activeSession = activeSession!.copyWith(sosPublicKey: sosPublicKey);
      }
      return activeSession!;
    }
    final now = DateTime.now().toUtc();
    _seq++;
    activeSession = SOSSession(
      id: 'sos-sess-$_seq',
      userId: 'u-alice',
      startedAt: now,
      pressedAt: pressedAt ?? now,
      lastSeenAt: now,
      clientRequestId: clientRequestId,
      status: 'active',
      gpsEnabled: gps,
      micEnabled: mic,
      videoEnabled: video,
      sosPublicKey: sosPublicKey,
      createdAt: now,
    );
    return activeSession!;
  }

  @override
  Future<bool> endSession(String sessionId, {String reason = 'manual'}) async {
    endCalls.add((sessionId: sessionId, reason: reason));
    if (endError != null) throw endError!;
    if (activeSession != null && activeSession!.id == sessionId) {
      if (activeSession!.status != 'active') return false;
      activeSession = activeSession!.copyWith(
        status: 'ended',
        endedAt: DateTime.now().toUtc(),
        endedReason: reason,
      );
      return endReturnsTrue;
    }
    return false;
  }

  @override
  Future<Map<String, dynamic>?> heartbeatSession(String sessionId) async {
    heartbeatCalls.add(sessionId);
    if (heartbeatError != null) throw heartbeatError!;
    return nextHeartbeatResponse ??
        {
          'updated': true,
          'status': 'active',
          'last_seen_at': DateTime.now().toUtc().toIso8601String(),
        };
  }

  @override
  Future<SOSSession?> getActiveSOS() async {
    return activeSession?.status == 'active' ? activeSession : null;
  }

  @override
  Stream<SOSSession?> streamSessionById(String sessionId) {
    return sessionStreamController.stream;
  }

  @override
  Future<List<String>> getMyActiveGuardians() async => activeGuardians;

  void dispose() {
    sessionStreamController.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/sensors/method'),
          (_) async => null,
        );
    SosTeardownCoordinator.instance.resetForTest();
    AegisSafetySignatureService.instance.clearPinnedSessions();
  });

  tearDown(() {
    SosTeardownCoordinator.instance.resetForTest();
    AegisSafetySignatureService.instance.clearPinnedSessions();
  });

  test('sos_queue_of_account_a_never_sent_as_account_b', () async {
    final now = DateTime.utc(2027, 1, 1, 10, 0);
    // Antrean milik akun A + entri legacy tanpa userId.
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-account-a',
          'generation': 'gen-a',
          'client_request_id': 'req-a',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
        jsonEncode({
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
      ],
    });

    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-account-b')
      ..nowOverrideForTest = (() => now.add(const Duration(minutes: 1)));
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    await notifier.flushPendingSosNowForTest();
    expect(repo.startCalls, isEmpty);
    expect(notifier.state.status, SOSStatus.idle);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey), isNull);
  });

  test('stationary_victim_heartbeat_keeps_sos_active', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 10, 0);
    final active = SOSSession(
      id: 'sos-hb-1',
      userId: 'u-alice',
      startedAt: now,
      lastSeenAt: now,
      status: 'active',
      gpsEnabled: false,
      createdAt: now,
    );
    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice');
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    notifier.seedActiveSessionForTest(active);
    // Heartbeat gagal sementara lalu pulih — sesi tetap aktif.
    repo.heartbeatError = Exception('network glitch');
    await notifier.sendHeartbeatNow('sos-hb-1');
    expect(notifier.state.status, SOSStatus.active);
    expect(repo.heartbeatCalls, ['sos-hb-1']);

    repo.heartbeatError = null;
    await notifier.sendHeartbeatNow('sos-hb-1');
    expect(notifier.state.status, SOSStatus.active);
    expect(repo.heartbeatCalls.length, 2);

    // Heartbeat mengembalikan status terminal server -> UI langsung update.
    repo.nextHeartbeatResponse = {
      'updated': false,
      'status': 'auto_ended',
      'ended_reason': 'auto_ended_idle',
    };
    await notifier.sendHeartbeatNow('sos-hb-1');
    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.endedByServer, isTrue);
    expect(notifier.state.serverEndedReason, 'auto_ended_idle');
  });

  test('server_auto_ended_updates_victim_ui', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice');
    addTearDown(notifier.dispose);

    await notifier.activateSOS(gps: false, mic: false, video: false);
    expect(notifier.state.status, SOSStatus.active);
    final active = notifier.state.activeSession!;

    // Server menutup sesi secara otomatis saat aplikasi terbuka.
    repo.sessionStreamController.add(
      active.copyWith(
        status: 'auto_ended',
        endedAt: DateTime.now().toUtc(),
        endedReason: 'auto_ended_idle',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.endedByServer, isTrue);
    expect(notifier.state.serverEndedReason, 'auto_ended_idle');
    expect(notifier.state.message, contains('berakhir otomatis'));
  });

  test('cancel_during_native_dispatch_does_not_create_active_sos', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final cancelledAlerts = <({String guardianId, String sessionId, String reason})>[];
    final nativeCancels = <({String? generation, int? cancelEpoch})>[];
    final now = DateTime.utc(2027, 1, 1, 10, 0);

    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-race-1',
          'client_request_id': 'req-race-1',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
      ],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now.add(const Duration(seconds: 30)))
      ..cancelNativeOverrideForTest = ({generation, cancelEpoch}) async {
        nativeCancels.add((generation: generation, cancelEpoch: cancelEpoch));
      }
      ..onSendSosCancelledNotificationOverrideForTest = ({
        required guardianId,
        required sessionId,
        required reason,
      }) async {
        cancelledAlerts.add((
          guardianId: guardianId,
          sessionId: sessionId,
          reason: reason,
        ));
      };
    addTearDown(notifier.dispose);

    // Tunggu inisialisasi mendeteksi queuedOffline.
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(notifier.state.status, SOSStatus.queuedOffline);

    // Mulai flush namun tahan RPC `start_sos` di gate.
    final gate = Completer<void>();
    repo.startGate = gate;
    final flushFuture = notifier.flushPendingSosNowForTest();
    await Future<void>.delayed(Duration.zero);

    // Korban menekan Batal di tengah RPC dispatch.
    final cancelFuture = notifier.endSOS();
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await Future.wait([flushFuture, cancelFuture]);

    expect(notifier.state.status, SOSStatus.idle);
    expect(repo.endCalls, isNotEmpty);
    expect(repo.endCalls.first.reason, 'cancelled_after_dispatch');
    expect(cancelledAlerts.length, 1);
    expect(cancelledAlerts.first.reason, 'cancelled_after_dispatch');
    expect(nativeCancels, isNotEmpty);
  });

  test('dart_and_native_flush_create_one_active_sos', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 10, 0);
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-idem-1',
          'client_request_id': 'req-idem-1',
          'sos_public_key': 'PUBKEY-IDEM',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
      ],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now.add(const Duration(minutes: 1)));
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    await notifier.flushPendingSosNowForTest();
    final firstSessionId = notifier.state.activeSession?.id;
    expect(firstSessionId, isNotNull);
    expect(repo.startCalls.first.clientRequestId, 'req-idem-1');
    expect(repo.startCalls.first.sosPublicKey, 'PUBKEY-IDEM');

    // Panggilan kedua dengan RPC idempoten tetap menghasilkan sesi yang sama.
    final second = await repo.startSOS(
      gps: true,
      clientRequestId: 'req-idem-1',
      sosPublicKey: 'PUBKEY-IDEM',
      pressedAt: now,
    );
    expect(second.id, firstSessionId);
  });

  test('stale_queued_sos_expires_in_dart_and_native', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final oldPressedAt = DateTime.utc(2027, 1, 1, 9, 0);
    final now = oldPressedAt.add(const Duration(minutes: 31));
    final cancels = <int?>[];

    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-stale-1',
          'client_request_id': 'req-stale-1',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': oldPressedAt.toIso8601String(),
        }),
      ],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now)
      ..cancelNativeOverrideForTest = ({generation, cancelEpoch}) async {
        cancels.add(cancelEpoch);
      };
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    await notifier.flushPendingSosNowForTest();

    expect(repo.startCalls, isEmpty);
    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.queueExpiredNotice, isTrue);
    expect(notifier.state.message, contains('kedaluwarsa'));
    expect(cancels, isNotEmpty);

    // Pastikan Kotlin juga menegakkan expiry 30 menit + tombstone sebelum POST.
    final kt = File(
      'android/app/src/main/kotlin/com/mekaar/mekaar_chat/SosOfflineFlushJobService.kt',
    ).readAsStringSync();
    expect(kt, contains('QUEUE_EXPIRY_MS = 30L * 60L * 1000L'));
    expect(kt, contains('if (nowMs > expiresAtMs)'));
    expect(kt, contains('SOS_REQUEST_EXPIRED'));
    expect(kt, contains('isDispatchAllowed('));
  });

  test('restart_with_pinned_sos_key_is_explicitly_degraded_or_renewed',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 10, 0);
    // Sesi aktif di server punya sos_public_key ter-pin, sementara RAM baru kosong (pasca-restart).
    repo.activeSession = SOSSession(
      id: 'sos-pinned-restart',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: false,
      sosPublicKey: 'SERVER-PINNED-KEY-B64',
      createdAt: now,
    );

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now.add(const Duration(minutes: 2)));
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.signatureDegraded, isTrue);
    expect(
      notifier.state.activeSession?.sosPublicKey,
      'SERVER-PINNED-KEY-B64',
    );

    // Korban secara sadar memilih mulai sesi baru -> sesi lama diakhiri dengan renew_signature.
    await notifier.renewPinnedSessionForSignature();
    expect(
      repo.endCalls.any(
        (c) =>
            c.sessionId == 'sos-pinned-restart' &&
            c.reason == 'renew_signature',
      ),
      isTrue,
    );
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.activeSession?.id, isNot('sos-pinned-restart'));
    expect(notifier.state.signatureDegraded, isFalse);
  });

  test('verifySessionPingDetailed membedakan verifiedPinned, verifiedTofu, unsignedDegraded, mismatch',
      () async {
    final sigSvc = AegisSafetySignatureService.instance;
    final kp = await sigSvc.generateKeyPair();
    final nowIso = '2027-01-01T10:00:00.000Z';
    final canonical = AegisSafetySignatureService.buildCanonicalPayload(
      senderId: 'u-alice',
      timestamp: DateTime.parse(nowIso),
      latitude: -6.2,
      longitude: 106.8,
      emergencyType: 'sos',
    );
    final signature = await sigSvc.signPayload(
      canonicalPayload: canonical,
      keySlotId: kp.keySlotId,
    );

    // 1. Unsigned / degraded
    expect(
      await sigSvc.verifySessionPingDetailed(
        sessionId: 's-1',
        expectedSenderId: 'u-alice',
        sessionPublicKeyB64: kp.publicKeyB64,
        ping: {
          'latitude': -6.2,
          'longitude': 106.8,
          'timestamp': nowIso,
        },
      ),
      SosPingSignatureStatus.unsignedDegraded,
    );

    // 2. Verified pinned (server pin cocok)
    expect(
      await sigSvc.verifySessionPingDetailed(
        sessionId: 's-2',
        expectedSenderId: 'u-alice',
        sessionPublicKeyB64: kp.publicKeyB64,
        ping: {
          'latitude': -6.2,
          'longitude': 106.8,
          'timestamp': nowIso,
          'signature': signature,
          'public_key': kp.publicKeyB64,
          'canonical_payload': canonical,
        },
      ),
      SosPingSignatureStatus.verifiedPinned,
    );

    // 3. Verified TOFU (belum ada server pin)
    expect(
      await sigSvc.verifySessionPingDetailed(
        sessionId: 's-3',
        expectedSenderId: 'u-alice',
        sessionPublicKeyB64: null,
        ping: {
          'latitude': -6.2,
          'longitude': 106.8,
          'timestamp': nowIso,
          'signature': signature,
          'public_key': kp.publicKeyB64,
          'canonical_payload': canonical,
        },
      ),
      SosPingSignatureStatus.verifiedTofu,
    );

    // 4. Mismatch (kunci berbeda dari pin server)
    final otherKp = await sigSvc.generateKeyPair();
    expect(
      await sigSvc.verifySessionPingDetailed(
        sessionId: 's-4',
        expectedSenderId: 'u-alice',
        sessionPublicKeyB64: otherKp.publicKeyB64,
        ping: {
          'latitude': -6.2,
          'longitude': 106.8,
          'timestamp': nowIso,
          'signature': signature,
          'public_key': kp.publicKeyB64,
          'canonical_payload': canonical,
        },
      ),
      SosPingSignatureStatus.mismatch,
    );
  });

  test('teardown matriks: membersihkan antrean, menaikkan epoch, dan memanggil cancel native',
      () async {
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-td-1',
          'gps': true,
          'pressed_at': DateTime.utc(2027, 1, 1, 10, 0).toIso8601String(),
        }),
      ],
    });
    var resetCalled = false;
    var nativeCancelled = false;
    String? cancelledGen;
    SosTeardownCoordinator.instance.registerNotifierReset(() async {
      resetCalled = true;
    });
    SosTeardownCoordinator.instance.cancelNativeOverrideForTest = ({
      generation,
      cancelEpoch,
    }) async {
      nativeCancelled = true;
      cancelledGen = generation;
    };

    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout_matrix',
    );
    expect(resetCalled, isTrue);
    expect(nativeCancelled, isTrue);
    expect(cancelledGen, 'gen-td-1');
    expect(
      await SosTeardownCoordinator.instance.isCancelledTombstone(
        generation: 'gen-td-1',
      ),
      isTrue,
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey), isNull);

    // Pastikan mode decoy tidak bocor antrean Master.
    expect(LocalMessageDatabase.instance.isDecoy, isFalse);
  });

  test('struktural: teardown semua jalur keluar, RPC idempoten Dart+Kotlin, migrasi 202, dan flag tetap false',
      () {
    for (final path in const [
      'lib/features/auth/providers/auth_provider.dart',
      'lib/data/repositories/auth_repository.dart',
      'lib/data/services/device_command_handler.dart',
      'lib/features/auth/providers/password_change_alert_listener.dart',
      'lib/features/auth/screens/new_password_screen.dart',
      'lib/features/auth/screens/splash_screen.dart',
    ]) {
      final src = File(path).readAsStringSync();
      expect(
        src,
        contains('SosTeardownCoordinator.instance.teardownOnSessionExit('),
        reason: '$path wajib memanggil teardown SOS bersama',
      );
    }

    final repoSrc = File('lib/data/repositories/sos_repository.dart').readAsStringSync();
    expect(repoSrc, contains(".rpc('start_sos'"));
    expect(repoSrc, contains(".rpc(\n      'heartbeat_sos'"));
    expect(repoSrc, contains(".eq('status', 'active')\n        .select('id, status')"));
    expect(repoSrc, isNot(contains(".from('sos_sessions')\n        .insert(")));

    final providerSrc = File('lib/features/sos/providers/sos_provider.dart').readAsStringSync();
    expect(providerSrc, contains('streamSessionById(sessionId)'));
    expect(providerSrc, contains('service.client.rest.url'));
    expect(providerSrc, contains('LocalMessageDatabase.instance.isDecoy'));

    final ktSrc = File(
      'android/app/src/main/kotlin/com/mekaar/mekaar_chat/SosOfflineFlushJobService.kt',
    ).readAsStringSync();
    expect(ktSrc, contains('/rest/v1/rpc/start_sos'));
    expect(ktSrc, isNot(contains('URL("\$supabaseUrl/rest/v1/sos_sessions")')));
    expect(ktSrc, contains('.commit()'));

    final migSrc = File(
      'supabase/migrations/202_sos_idempotency_heartbeat_and_expiry_hardening.sql',
    ).readAsStringSync();
    final dedupeIdx = migSrc.indexOf('ROW_NUMBER() OVER');
    final uniqIdx = migSrc.indexOf('uidx_sos_sessions_one_active_per_user');
    expect(dedupeIdx, greaterThan(0));
    expect(uniqIdx, greaterThan(dedupeIdx));
    expect(migSrc, contains('CREATE OR REPLACE FUNCTION public.start_sos('));
    expect(migSrc, contains('CREATE OR REPLACE FUNCTION public.heartbeat_sos('));
    expect(migSrc, contains('auto_end_stale_sos_sessions('));

    final v2Src = File('lib/data/services/protocol_v2_service.dart').readAsStringSync();
    expect(v2Src, contains("defaultValue: false"));
  });
}
