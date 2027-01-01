import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mekaar_chat/data/models/sos_session_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/sos_repository.dart';
import 'package:mekaar_chat/data/services/aegis_safety_signature_service.dart';
import 'package:mekaar_chat/data/services/local_message_database.dart';
import 'package:mekaar_chat/data/services/sos_streaming_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/sos/providers/sos_provider.dart';
import 'package:mekaar_chat/features/sos/utils/sos_teardown_coordinator.dart';
import 'package:mekaar_chat/features/sos/widgets/emergency_active_banner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;

class _FakeMediaStream extends Fake implements MediaStream {
  @override
  List<MediaStreamTrack> getTracks() => const [];

  @override
  List<MediaStreamTrack> getAudioTracks() => const [];

  @override
  List<MediaStreamTrack> getVideoTracks() => const [];

  @override
  Future<void> dispose() async {}
}

class _SpyPeerConnection extends Fake implements RTCPeerConnection {
  bool closeCalled = false;
  bool disposeCalled = false;

  @override
  set onIceCandidate(Function(RTCIceCandidate candidate)? callback) {}

  @override
  set onConnectionState(Function(RTCPeerConnectionState state)? callback) {}

  @override
  set onTrack(Function(RTCTrackEvent event)? callback) {}

  @override
  Future<void> close() async {
    closeCalled = true;
  }

  @override
  Future<void> dispose() async {
    disposeCalled = true;
  }
}

class _SpySupabaseClient extends Fake implements SupabaseClient {
  int channelCallCount = 0;
  int removeChannelCallCount = 0;

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) {
    channelCallCount++;
    throw StateError('Channel seharusnya tidak dibuat untuk startBroadcast basi: $name');
  }

  @override
  Future<String> removeChannel(RealtimeChannel channel) async {
    removeChannelCallCount++;
    return 'ok';
  }
}

class _RealStartBroadcastTestService extends SosStreamingService {
  _RealStartBroadcastTestService(
    super.client, {
    required super.configuration,
  });

  @override
  Future<MediaStream?> initLocalMedia({
    bool audio = true,
    bool video = true,
    bool isFrontCamera = true,
  }) async {
    return _FakeMediaStream();
  }
}

class _GatedFakeSosStreamingService extends Fake implements SosStreamingService {
  _GatedFakeSosStreamingService({required this.mediaGate});

  final Completer<MediaStream?> mediaGate;
  bool initCalled = false;
  bool startBroadcastCalled = false;
  bool cleanUpCalled = false;
  bool stopStreamCalled = false;

  @override
  Future<MediaStream?> initLocalMedia({
    bool audio = true,
    bool video = true,
    bool isFrontCamera = true,
  }) {
    initCalled = true;
    return mediaGate.future;
  }

  @override
  Future<void> startBroadcast({
    required String sessionId,
    required String myUserId,
    Set<String>? allowedGuardianIds,
    List<String>? viewerUserIds,
    Future<bool> Function(String guardianUserId)? verifyGuardianAuthorized,
  }) async {
    startBroadcastCalled = true;
  }

  @override
  Future<void> cleanUp() async {
    cleanUpCalled = true;
  }

  @override
  Future<void> stopStream(String sessionId, String userId) async {
    stopStreamCalled = true;
  }
}

class _FakePinAuthRepo extends Fake implements AuthRepository {
  @override
  Future<String> getUnlockMode() async => 'master';
}

class _FakePinAuthNotifier extends AuthNotifier {
  _FakePinAuthNotifier() : super(_FakePinAuthRepo()) {
    state = AuthState(
      unlockMode: AuthUnlockMode.master,
      isLoading: false,
      isPinSet: true,
    );
  }

  @override
  Future<bool> validatePIN(String pin, {bool allowDecoy = false}) async => true;
}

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
  Completer<void>? endGate;
  Completer<void>? heartbeatGate;
  Map<String, dynamic>? nextHeartbeatResponse;
  Completer<void>? guardiansGate;
  bool endReturnsTrue = true;
  List<String> activeGuardians = const ['g-1'];
  Set<String> activeMediaGuardians = const {'g-1'};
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
    if (endGate != null) {
      await endGate!.future;
    }
    if (endError != null) throw endError!;
    if (activeSession != null && activeSession!.id == sessionId) {
      if (activeSession!.status != 'active') return false;
      if (!endReturnsTrue) return false;
      activeSession = activeSession!.copyWith(
        status: 'ended',
        endedAt: DateTime.now().toUtc(),
        endedReason: reason,
      );
      return true;
    }
    return false;
  }

  @override
  Future<Map<String, dynamic>?> heartbeatSession(String sessionId) async {
    heartbeatCalls.add(sessionId);
    if (heartbeatGate != null) {
      await heartbeatGate!.future;
    }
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
  Future<List<String>> getMyActiveGuardians() async {
    if (guardiansGate != null) {
      await guardiansGate!.future;
    }
    return activeGuardians;
  }

  @override
  Future<Set<String>> getMyActiveMediaGuardians() async {
    if (guardiansGate != null) {
      await guardiansGate!.future;
    }
    return activeMediaGuardians;
  }

  @override
  Future<void> pingLocation(
    String sessionId,
    double latitude,
    double longitude, {
    double? accuracy,
    String? signature,
    String? publicKey,
    String? canonicalPayload,
  }) async {}

  @override
  Future<Map<String, dynamic>?> getSessionById(String sessionId) async {
    if (activeSession?.id == sessionId) {
      return activeSession!.toJson();
    }
    return null;
  }

  void dispose() {
    sessionStreamController.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('dev.fluttercommunity.plus/sensors/method'),
          (_) async => null,
        );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockStreamHandler(
          const EventChannel('dev.fluttercommunity.plus/sensors/accelerometer'),
          MockStreamHandler.inline(onListen: (_, __) {}),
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
    // K5 / P0 #3: load read-only oleh akun B tidak boleh menghapus entri akun A atau legacy.
    final stored =
        prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey) ?? [];
    expect(stored.length, 2);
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
      ..cancelNativeOverrideForTest = ({userId, generation, generations, cancelEpoch}) async {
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
      ..cancelNativeOverrideForTest = ({userId, generation, generations, cancelEpoch}) async {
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
    SosTeardownCoordinator.instance.cancelNativeBatchOverrideForTest = ({
      userId,
      generation,
      generations,
      cancelEpoch,
    }) async {
      nativeCancelled = true;
      cancelledGen = generation;
    };

    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout_matrix',
      expectedUserId: 'u-alice',
    );
    expect(resetCalled, isTrue);
    expect(nativeCancelled, isTrue);
    // Teardown keluar sesi selalu mengirim global cancel (generation: null)
    // sambil mencatat tombstone per-generasi di prefs.
    expect(cancelledGen, isNull);
    expect(
      await SosTeardownCoordinator.instance.isCancelledTombstone(
        userId: 'u-alice',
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
      // K4: nol pemanggil produksi tanpa expectedUserId.
      final calls = RegExp(
        r'teardownOnSessionExit\(([\s\S]*?)\);',
      ).allMatches(src);
      for (final match in calls) {
        expect(
          match.group(1),
          contains('expectedUserId:'),
          reason: '$path memiliki teardownOnSessionExit tanpa expectedUserId',
        );
      }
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

  test('migrasi 203, manifest boot, Kotlin P1-2/3/4, dan auth teardown P1-7', () {
    final mig203 = File(
      'supabase/migrations/203_sos_ended_reason_rls_and_rpc_fixes.sql',
    ).readAsStringSync();
    // P0: seluruh nilai ended_reason baru masuk CHECK constraint.
    for (final reason in const [
      'manual',
      'timer',
      'inactivity',
      'deduped_migration',
      'auto_ended_idle',
      'auto_ended_max_duration',
      'cancelled_after_dispatch',
      'renew_signature',
    ]) {
      expect(mig203, contains("'$reason'"));
    }
    // P1-1: idempotensi diperiksa SEBELUM cek expiry 30 menit.
    final idempIdx = mig203.indexOf('AND client_request_id = v_req_id');
    final expIdx = mig203.indexOf("interval '30 minutes'");
    expect(idempIdx, greaterThan(0));
    expect(expIdx, greaterThan(idempIdx));
    // P1-2 & P1-6: tolak terminal & retry anti composite-NULL.
    expect(mig203, contains('SOS_REQUEST_ALREADY_TERMINAL'));
    expect(mig203, contains('SOS_START_CONFLICT_RETRY'));
    // P1-5: hapus policy FOR ALL, buat SELECT & UPDATE saja + guard last_seen_at.
    expect(
      mig203,
      contains('DROP POLICY IF EXISTS "Users can manage own SOS sessions"'),
    );
    expect(mig203, contains('FOR SELECT'));
    expect(mig203, contains('FOR UPDATE'));
    expect(mig203, isNot(contains('FOR INSERT')));
    expect(mig203, isNot(contains('FOR DELETE')));
    expect(mig203, contains("now() + interval '1 minute'"));

    // P1-4: RECEIVE_BOOT_COMPLETED & setPersisted(true).
    final manifest =
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('android.permission.RECEIVE_BOOT_COMPLETED'));
    final kt = File(
      'android/app/src/main/kotlin/com/mekaar/mekaar_chat/SosOfflineFlushJobService.kt',
    ).readAsStringSync();
    expect(kt, contains('setPersisted(true)'));
    expect(kt, contains('clearQueueAndVaultFor('));
    expect(kt, contains('evaluateCancel('));
    expect(kt, contains('isReturnedSessionActive('));
    expect(kt, contains('SOS_REQUEST_ALREADY_TERMINAL'));
    expect(kt, contains('showTerminalSosNotification()'));

    // P1-7: kedua signOut langsung di AuthRepository meng-await teardown.
    final authRepo =
        File('lib/data/repositories/auth_repository.dart').readAsStringSync();
    expect(authRepo, contains("reason: 'login_suspended'"));
    expect(authRepo, contains("reason: 'delete_account_empty_uid'"));

    // P1-10: sos_active_screen tidak auto-activate di atas notice terminal/expired.
    final activeScreen =
        File('lib/features/sos/screens/sos_active_screen.dart').readAsStringSync();
    expect(activeScreen, contains('!sosState.endedByServer'));
    expect(activeScreen, contains('!sosState.queueExpiredNotice'));

    // P1-10: SosTerminalNoticeOverlay merender notice global dismissible lintas layar.
    final overlaySrc =
        File('lib/features/sos/widgets/sos_terminal_notice_overlay.dart')
            .readAsStringSync();
    expect(overlaySrc, contains('dismissSosNotice()'));
    final appSrc = File('lib/app.dart').readAsStringSync();
    expect(appSrc, contains('SosTerminalNoticeOverlay('));

    // Migrasi 205: drop policy FOR ALL eksplisit, cek started_at legacy, & normalisasi sos_public_key.
    final mig205 = File(
      'supabase/migrations/205_sos_legacy_insert_expiry_and_policy_hardening.sql',
    ).readAsStringSync();
    expect(
      mig205,
      contains('DROP POLICY IF EXISTS "Users can manage own SOS sessions"'),
    );
    expect(mig205, contains("NEW.started_at < v_now - interval '30 minutes'"));
    expect(mig205, contains("NULLIF(btrim(COALESCE(NEW.sos_public_key, '')), '')"));

    // P1-12: zeroizeAllKeys wajib di-await sebelum generateKeyPair.
    final providerSrc =
        File('lib/features/sos/providers/sos_provider.dart').readAsStringSync();
    expect(
      providerSrc,
      contains('await AegisMemoryGuardService.instance.zeroizeAllKeys();'),
    );
  });

  test('P1-9/P1-10/P1-11/P1-12: resume >30m heartbeat segera, not_found terminal, pending offline end, signPayload gagal, dan dismissSosNotice',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);

    // 1) P1-9: resume sesi >30m tetap set signatureDegraded, kirim heartbeat segera, & tangani not_found.
    repo.activeSession = SOSSession(
      id: 'sos-old-35m',
      userId: 'u-alice',
      startedAt: now.subtract(const Duration(minutes: 35)),
      status: 'active',
      gpsEnabled: false,
      sosPublicKey: 'PINNED-OLD-KEY',
      createdAt: now.subtract(const Duration(minutes: 35)),
    );
    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.needsResumeConfirmation, isTrue);
    expect(notifier.state.signatureDegraded, isTrue);
    expect(repo.heartbeatCalls, contains('sos-old-35m'));

    repo.nextHeartbeatResponse = {
      'updated': false,
      'status': 'not_found',
    };
    await notifier.sendHeartbeatNow('sos-old-35m');
    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.endedByServer, isTrue);
    expect(notifier.state.serverEndedReason, 'not_found');

    // 2) P1-10: dismissSosNotice membersihkan notice global saat idle.
    notifier.dismissSosNotice();
    expect(notifier.state.endedByServer, isFalse);
    expect(notifier.state.queueExpiredNotice, isFalse);

    // 3) P1-12: gagal signPayload mengubah signatureDegraded menjadi true.
    repo.activeSession = SOSSession(
      id: 'sos-sign-fail',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: true,
      sosPublicKey: 'PUB-EXIST',
      createdAt: now,
    );
    notifier.seedActiveSessionForTest(repo.activeSession!);
    expect(notifier.state.signatureDegraded, isFalse);
    await notifier.sendLocationPingForTest(
      sessionId: 'sos-sign-fail',
      userId: 'u-alice',
      latitude: -6.2,
      longitude: 106.8,
      keySlotIdOverride: BigInt.from(999999),
      publicKeyOverride: 'PUB-EXIST',
    );
    expect(notifier.state.signatureDegraded, isTrue);

    // 4) P1-11: pending offline end menutup sesi saat restart alih-alih me-resume SOS.
    SharedPreferences.setMockInitialValues({
      SOSNotifier.pendingSosEndPrefKey: jsonEncode({
        'userId': 'u-alice',
        'sessionId': 'sos-pending-end',
        'reason': 'manual',
      }),
    });
    repo.activeSession = SOSSession(
      id: 'sos-pending-end',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: false,
      createdAt: now,
    );
    final restarted = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now);
    addTearDown(restarted.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(
      repo.endCalls.any((c) => c.sessionId == 'sos-pending-end'),
      isTrue,
    );
    expect(restarted.state.status, SOSStatus.idle);
  });

  test('logout_mid_endSession_in_autoEndCancelledSession_does_not_resurrect_active_streams',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-alice';

    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-mid-logout',
          'client_request_id': 'req-mid-logout',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
      ],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now.add(const Duration(seconds: 20)));
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(notifier.state.status, SOSStatus.queuedOffline);

    final startGate = Completer<void>();
    final endGate = Completer<void>();
    repo.startGate = startGate;
    repo.endGate = endGate;
    repo.endError = Exception('network dropped');

    final flushFuture = notifier.flushPendingSosNowForTest();
    await Future<void>.delayed(Duration.zero);
    final cancelFuture = notifier.endSOS();
    await Future<void>.delayed(Duration.zero);
    startGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Simulasi logout/teardown di tengah endSession yang sedang berjalan.
    activeUid = null;
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout_mid_auto_end',
      expectedUserId: 'u-alice',
    );
    endGate.complete();
    await Future.wait([flushFuture, cancelFuture]);

    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.activeSession, isNull);
    expect(notifier.state.isGpsStreaming, isFalse);
  });

  test('logout_mid_endSOS_error_does_not_resurrect_active_state', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-alice';

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    final active = SOSSession(
      id: 'sos-end-race',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: true,
      createdAt: now,
    );
    repo.activeSession = active;
    notifier.seedActiveSessionForTest(active);

    final endGate = Completer<void>();
    repo.endGate = endGate;
    repo.endError = Exception('offline');

    final endFuture = notifier.endSOS(reason: 'manual');
    await Future<void>.delayed(Duration.zero);

    activeUid = null;
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout_mid_end_sos',
      expectedUserId: 'u-alice',
    );
    endGate.complete();
    await endFuture;

    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.activeSession, isNull);
  });

  test('stale_heartbeat_from_old_session_does_not_kill_new_session', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    final sessionA = SOSSession(
      id: 'sess-A',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: false,
      createdAt: now,
    );
    final sessionB = SOSSession(
      id: 'sess-B',
      userId: 'u-alice',
      startedAt: now.add(const Duration(seconds: 5)),
      status: 'active',
      gpsEnabled: false,
      createdAt: now.add(const Duration(seconds: 5)),
    );

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    notifier.seedActiveSessionForTest(sessionA);

    final hbGate = Completer<void>();
    repo.heartbeatGate = hbGate;
    repo.nextHeartbeatResponse = {
      'updated': false,
      'status': 'ended',
      'ended_reason': 'renew_signature',
    };

    final staleHbFuture = notifier.sendHeartbeatNow('sess-A');
    await Future<void>.delayed(Duration.zero);

    // Sesi baru B aktif sebelum respons heartbeat A kembali.
    notifier.seedActiveSessionForTest(sessionB);
    hbGate.complete();
    await staleHbFuture;

    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.activeSession?.id, 'sess-B');
    expect(notifier.state.endedByServer, isFalse);
  });

  test('failed_reconcile_pending_end_does_not_resume_cancelled_sos_streams',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    final pendingJson = jsonEncode({
      'userId': 'u-alice',
      'sessionId': 'sos-pending-fail',
      'reason': 'manual',
    });
    SharedPreferences.setMockInitialValues({
      SOSNotifier.pendingSosEndPrefKey: pendingJson,
    });
    repo.activeSession = SOSSession(
      id: 'sos-pending-fail',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: true,
      micEnabled: true,
      createdAt: now,
    );
    repo.endError = Exception('still offline');

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.isGpsStreaming, isFalse);
    expect(notifier.state.isAudioStreaming, isFalse);
    expect(notifier.state.isVideoStreaming, isFalse);
    expect(notifier.state.message, contains('gagal disinkronkan'));
    expect(repo.heartbeatCalls, isEmpty);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(SOSNotifier.pendingSosEndPrefKey), pendingJson);
  });

  test('generation_scoped_clear_removes_flushed_batch_and_preserves_newer_generation',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    final oldEntry = jsonEncode({
      'userId': 'u-alice',
      'generation': 'gen-old',
      'client_request_id': 'req-old',
      'gps': true,
      'mic': false,
      'video': false,
      'pressed_at': now.subtract(const Duration(minutes: 2)).toIso8601String(),
    });
    final newerEntry = jsonEncode({
      'userId': 'u-alice',
      'generation': 'gen-new',
      'client_request_id': 'req-new',
      'gps': true,
      'mic': false,
      'video': false,
      'pressed_at': now.toIso8601String(),
    });
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [oldEntry],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now.add(const Duration(minutes: 1)));
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    final startGate = Completer<void>();
    repo.startGate = startGate;
    repo.startError = Exception('SOS_REQUEST_EXPIRED');

    final flushFuture = notifier.flushPendingSosNowForTest();
    await Future<void>.delayed(Duration.zero);

    // Generasi baru masuk selama gen-old sedang di-flush.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(
      SosTeardownCoordinator.pendingSosQueueKey,
      [oldEntry, newerEntry],
    );
    startGate.complete();
    await flushFuture;

    final remaining =
        prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey) ?? [];
    expect(remaining.length, 1);
    expect(remaining.first, contains('"generation":"gen-new"'));
  });

  test('P0: multi_slot_offline_queue_cancel_tombstones_and_clears_all_generations_across_restart',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-slot-1',
          'cancelEpoch': 0,
          'client_request_id': 'req-slot-1',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-slot-2',
          'cancelEpoch': 0,
          'client_request_id': 'req-slot-2',
          'gps': true,
          'mic': true,
          'video': false,
          'pressed_at': now.add(const Duration(seconds: 10)).toIso8601String(),
        }),
      ],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now.add(const Duration(seconds: 20)));
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(notifier.state.status, SOSStatus.queuedOffline);

    await notifier.endSOS(reason: 'manual');
    expect(notifier.state.status, SOSStatus.idle);
    expect(
      await SosTeardownCoordinator.instance.isCancelledTombstone(
        generation: 'gen-slot-1',
      ),
      isTrue,
    );
    expect(
      await SosTeardownCoordinator.instance.isCancelledTombstone(
        generation: 'gen-slot-2',
      ),
      isTrue,
    );

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey), isNull);

    // Simulasi restart dengan antrean lama muncul kembali -> tetap ditolak oleh tombstone.
    await prefs.setStringList(
      SosTeardownCoordinator.pendingSosQueueKey,
      [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-slot-1',
          'cancelEpoch': 0,
          'client_request_id': 'req-slot-1',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
      ],
    );
    final restarted = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now.add(const Duration(seconds: 30)));
    addTearDown(restarted.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(restarted.state.status, SOSStatus.idle);
    expect(repo.startCalls, isEmpty);
  });

  test('P1-8: logout_login_b_mid_notify_in_autoEndCancelledSession_does_not_kill_b_session',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-alice';
    final notifyGate = Completer<void>();

    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [
        jsonEncode({
          'userId': 'u-alice',
          'generation': 'gen-notify-race',
          'client_request_id': 'req-notify-race',
          'gps': true,
          'mic': false,
          'video': false,
          'pressed_at': now.toIso8601String(),
        }),
      ],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now.add(const Duration(seconds: 10)))
      ..onSendSosCancelledNotificationOverrideForTest = ({
        required guardianId,
        required sessionId,
        required reason,
      }) async {
        await notifyGate.future;
      };
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    final startGate = Completer<void>();
    repo.startGate = startGate;
    final flushFuture = notifier.flushPendingSosNowForTest();
    await Future<void>.delayed(Duration.zero);
    final cancelFuture = notifier.endSOS();
    await Future<void>.delayed(Duration.zero);
    startGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Akun A logout, akun B login dan mengaktifkan SOS B sementara notify A masih berjalan.
    activeUid = 'u-bob';
    final bobSession = SOSSession(
      id: 'sos-bob-live',
      userId: 'u-bob',
      startedAt: now,
      status: 'active',
      gpsEnabled: true,
      createdAt: now,
    );
    notifier.seedActiveSessionForTest(bobSession);
    notifyGate.complete();
    await Future.wait([flushFuture, cancelFuture]);

    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.activeSession?.id, 'sos-bob-live');
  });

  test('P1-12: send_location_ping_across_account_switch_aborts_and_does_not_degrade_b',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-bob';

    final bobSession = SOSSession(
      id: 'sos-bob-ping',
      userId: 'u-bob',
      startedAt: now,
      status: 'active',
      gpsEnabled: true,
      sosPublicKey: 'PUB-BOB',
      createdAt: now,
    );
    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 40));
    notifier.seedActiveSessionForTest(bobSession);

    // Ping milik Alice mencoba berjalan saat sesi aktif milik Bob -> wajib ditolak tanpa degrade Bob.
    await notifier.sendLocationPingForTest(
      sessionId: 'sos-alice-old',
      userId: 'u-alice',
      latitude: -6.2,
      longitude: 106.8,
      keySlotIdOverride: BigInt.from(999998),
      publicKeyOverride: 'PUB-ALICE',
    );
    expect(notifier.state.signatureDegraded, isFalse);
    expect(notifier.state.activeSession?.id, 'sos-bob-ping');
  });

  test('P1-10: terminal_notice_persists_across_restart_until_dismissed',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.terminalNoticePrefKey: jsonEncode({
        'userId': 'u-alice',
        'endedByServer': true,
        'queueExpiredNotice': false,
        'reason': 'auto_ended_idle',
        'message': 'Sesi SOS berakhir otomatis oleh server.',
      }),
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.endedByServer, isTrue);
    expect(notifier.state.serverEndedReason, 'auto_ended_idle');

    notifier.dismissSosNotice();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(SosTeardownCoordinator.terminalNoticePrefKey), isNull);
  });

  test('P1-11: corrupt_pending_end_fails_closed_and_blocks_confirmResumeActiveSOS',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    SharedPreferences.setMockInitialValues({
      SOSNotifier.pendingSosEndPrefKey: '{korup-bukan-json',
    });
    repo.activeSession = SOSSession(
      id: 'sos-corrupt-end',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: true,
      micEnabled: true,
      createdAt: now,
    );

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);

    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.isGpsStreaming, isFalse);
    expect(notifier.state.isAudioStreaming, isFalse);

    await notifier.confirmResumeActiveSOS();
    expect(notifier.state.isGpsStreaming, isFalse);
    expect(notifier.state.isAudioStreaming, isFalse);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(SOSNotifier.pendingSosEndPrefKey), '{korup-bukan-json');
  });

  test('sos_clear_repeated_same_epoch_third_offline_flush_still_sends',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    final scheduledPayloads = <Map<String, dynamic>>[];

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now)
      ..scheduleNativeOverrideForTest = (payload) async {
        scheduledPayloads.add(payload);
      };
    addTearDown(notifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    final baseEpoch = notifier.cancelEpochForTest;

    // SOS offline #1 -> clear bergenerasi pada epoch sama.
    expect(
      await notifier.enqueuePendingSosForTest(
        userId: 'u-alice',
        pressedAt: now,
        startEpoch: baseEpoch,
      ),
      isTrue,
    );
    final gen1 = scheduledPayloads.last['generation'] as String;
    await notifier.clearPendingSosForTest(
      userId: 'u-alice',
      generations: [gen1],
      cancelEpoch: baseEpoch,
    );

    // SOS offline #2 -> clear bergenerasi pada epoch sama.
    expect(
      await notifier.enqueuePendingSosForTest(
        userId: 'u-alice',
        pressedAt: now.add(const Duration(seconds: 10)),
        startEpoch: baseEpoch,
      ),
      isTrue,
    );
    final gen2 = scheduledPayloads.last['generation'] as String;
    await notifier.clearPendingSosForTest(
      userId: 'u-alice',
      generations: [gen2],
      cancelEpoch: baseEpoch,
    );

    // Owner epoch tidak boleh naik akibat clear bergenerasi pada epoch yang sama.
    expect(
      await SosTeardownCoordinator.instance.readPersistedOwnerCancelEpoch(
        'u-alice',
      ),
      baseEpoch,
    );

    // SOS offline #3 pada epoch yang sama wajib tetap terjadwal dan terkirim.
    expect(
      await notifier.enqueuePendingSosForTest(
        userId: 'u-alice',
        pressedAt: now.add(const Duration(seconds: 20)),
        startEpoch: baseEpoch,
      ),
      isTrue,
    );
    expect(scheduledPayloads.length, 3);
    final gen3 = scheduledPayloads.last['generation'] as String;
    expect(gen3, isNot(equals(gen1)));
    expect(gen3, isNot(equals(gen2)));

    // Set queuedOffline lalu flush: server wajib menerima startSOS ketiga.
    notifier.state = SOSState(status: SOSStatus.queuedOffline);
    await notifier.flushPendingSosNowForTest();
    expect(repo.startCalls.length, 1);
    expect(notifier.state.status, SOSStatus.active);
  });

  test('sos_late_teardown_of_a_preserves_b_queue_vault_and_notice', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    final nativeCancels = <({String? userId, String? generation, Iterable<String>? generations})>[];

    final bEntry = jsonEncode({
      'userId': 'u-bob',
      'generation': 'gen-b-live',
      'cancelEpoch': 0,
      'client_request_id': 'req-b-live',
      'gps': true,
      'mic': false,
      'video': false,
      'pressed_at': now.toIso8601String(),
    });
    final bNotice = jsonEncode({
      'userId': 'u-bob',
      'endedByServer': true,
      'queueExpiredNotice': false,
      'reason': 'auto_ended_idle',
      'message': 'Notice milik Bob.',
    });
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [bEntry],
      SosTeardownCoordinator.terminalNoticePrefKey: bNotice,
    });

    SosTeardownCoordinator.instance.cancelNativeBatchOverrideForTest = ({
      userId,
      generation,
      generations,
      cancelEpoch,
    }) async {
      nativeCancels.add((
        userId: userId,
        generation: generation,
        generations: generations,
      ));
    };

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-bob')
      ..nowOverrideForTest = (() => now.add(const Duration(seconds: 10)));
    addTearDown(notifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    final bobSession = SOSSession(
      id: 'sos-bob-active',
      userId: 'u-bob',
      startedAt: now,
      status: 'active',
      gpsEnabled: false,
      createdAt: now,
    );
    notifier.seedActiveSessionForTest(bobSession);

    // Teardown A tiba terlambat saat B sudah aktif dan punya antrean + notice.
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'late_teardown_a',
      expectedUserId: 'u-alice',
    );
    // Teardown tanpa owner / cancel native tanpa owner tidak boleh menghapus apa pun.
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'unknown_owner',
      expectedUserId: null,
    );
    await SosTeardownCoordinator.instance.cancelNativeOfflineFlush(
      userId: null,
      generation: null,
      generations: const [],
    );

    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey),
      [bEntry],
    );
    expect(
      prefs.getString(SosTeardownCoordinator.terminalNoticePrefKey),
      bNotice,
    );
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.activeSession?.id, 'sos-bob-active');
    expect(nativeCancels.length, 1);
    expect(nativeCancels.first.userId, 'u-alice');
    expect(
      await SosTeardownCoordinator.instance.isCancelledTombstone(
        userId: 'u-bob',
        generation: 'gen-b-live',
        epoch: 0,
      ),
      isFalse,
    );
  });

  test('sos_queue_load_preserves_other_account_and_mid_await_generation',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);

    final bobEntry = jsonEncode({
      'userId': 'u-bob',
      'generation': 'gen-bob-keep',
      'cancelEpoch': 0,
      'client_request_id': 'req-bob-keep',
      'gps': true,
      'mic': false,
      'video': false,
      'pressed_at': now.toIso8601String(),
    });
    final legacyEntry = jsonEncode({
      'gps': true,
      'mic': false,
      'video': false,
      'pressed_at': now.toIso8601String(),
    });
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.pendingSosQueueKey: [bobEntry, legacyEntry],
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now.add(const Duration(seconds: 5)));
    addTearDown(notifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Load milik Alice tidak boleh menghapus entri Bob maupun entri legacy.
    await notifier.flushPendingSosNowForTest();
    final prefs = await SharedPreferences.getInstance();
    final afterLoad =
        prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey) ?? [];
    expect(afterLoad, contains(bobEntry));
    expect(afterLoad, contains(legacyEntry));

    // Dua penulisan antrean bersamaan (terserialisasi lock) tidak boleh saling menimpa.
    final e1 = notifier.enqueuePendingSosForTest(
      userId: 'u-alice',
      pressedAt: now,
    );
    final e2 = notifier.enqueuePendingSosForTest(
      userId: 'u-alice',
      pressedAt: now.add(const Duration(seconds: 2)),
    );
    final results = await Future.wait([e1, e2]);
    expect(results, [true, true]);

    final afterConcurrent =
        prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey) ?? [];
    expect(afterConcurrent, contains(bobEntry));
    expect(afterConcurrent, contains(legacyEntry));
    final aliceCount = afterConcurrent
        .where((raw) => raw.contains('"userId":"u-alice"'))
        .length;
    expect(aliceCount, 2);
  });

  testWidgets('sos_end_session_false_keeps_active_state_and_honest_ack',
      (tester) async {
    final repo = _HardeningFakeSosRepository()..endReturnsTrue = false;
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    final active = SOSSession(
      id: 'sos-end-false-1',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      gpsEnabled: false,
      createdAt: now,
    );
    repo.activeSession = active;

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => 'u-alice')
      ..nowOverrideForTest = (() => now);
    notifier.seedActiveSessionForTest(active);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authProvider.overrideWith((ref) => _FakePinAuthNotifier()),
          sosProvider.overrideWith((ref) => notifier),
        ],
        child: const MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: true),
            child: Scaffold(body: EmergencyActiveBanner()),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('Akhiri'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Masukkan 6 digit PIN pada MekaarPinVerificationSheet nyata.
    for (var i = 0; i < 6; i++) {
      await tester.tap(find.text('1').last);
      await tester.pump(const Duration(milliseconds: 40));
    }
    // Tunggu Argon2id fallback & penutupan bottom sheet menyelesaikan endSOS().
    for (var i = 0; i < 50; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      if (repo.endCalls.isNotEmpty &&
          find.textContaining('belum terkonfirmasi').evaluate().isNotEmpty) {
        break;
      }
    }

    // Pastikan endSession benar-benar dipanggil dari tombol Akhiri + PIN.
    expect(repo.endCalls.length, 1);

    // State tidak boleh idle, pending-end harus tersimpan, dan tidak ada snackbar sukses.
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.activeSession?.id, 'sos-end-false-1');
    expect(find.textContaining('telah dinonaktifkan'), findsNothing);
    expect(find.textContaining('berhasil dibatalkan'), findsNothing);
    expect(find.textContaining('belum terkonfirmasi'), findsWidgets);

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString(SOSNotifier.pendingSosEndPrefKey), isNotNull);

    // Pastikan cancel antrean tanpa generasi tidak pernah dilaporkan sukses.
    notifier.state = SOSState(status: SOSStatus.queuedOffline);
    final cancelOk = await notifier.endSOS(reason: 'manual');
    expect(cancelOk, isFalse);
    expect(notifier.state.status, SOSStatus.queuedOffline);
  });

  test('sos_audio_broadcast_aborts_when_logout_mid_prepare', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-alice';
    final mediaGate = Completer<MediaStream?>();
    final fakeAudio = _GatedFakeSosStreamingService(mediaGate: mediaGate);

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now)
      ..audioServiceFactoryForTest = (() => fakeAudio);
    addTearDown(notifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 40));

    final active = SOSSession(
      id: 'sos-audio-race',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      micEnabled: true,
      createdAt: now,
    );
    notifier.seedActiveSessionForTest(active);
    final startEpoch = notifier.cancelEpochForTest;

    final startFuture = notifier.startAudioOnlyBroadcastForTest(
      sessionId: active.id,
      ownerUserId: active.userId,
      startEpoch: startEpoch,
    );
    await Future<void>.delayed(Duration.zero);
    expect(fakeAudio.initCalled, isTrue);

    // Logout di tengah persiapan initLocalMedia.
    activeUid = null;
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout_mid_audio_prepare',
      expectedUserId: 'u-alice',
    );
    mediaGate.complete(_FakeMediaStream());
    final started = await startFuture;

    expect(started, isFalse);
    expect(fakeAudio.startBroadcastCalled, isFalse);
    expect(fakeAudio.cleanUpCalled, isTrue);
    expect(notifier.state.isAudioStreaming, isFalse);
  });

  test('sos_offline_entry_after_account_switch_not_dropped_by_stale_epoch',
      () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-alice';

    // K11: owner-epoch persisten Bob = 3, aplikasi mulai sebagai Alice (epoch global 0).
    SharedPreferences.setMockInitialValues({
      SosTeardownCoordinator.ownerCancelEpochPrefKey('u-bob'): 3,
      SosTeardownCoordinator.cancelEpochPrefKey: 0,
    });

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now);
    addTearDown(notifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Logout Alice, login Bob pada proses yang sama (tanpa membuat SOSNotifier baru).
    activeUid = null;
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout_a_before_b',
      expectedUserId: 'u-alice',
    );
    activeUid = 'u-bob';

    // Aktivasi SOS offline Bob (startSOS melempar error jaringan -> fallback enqueue).
    repo.startError = Exception('offline');
    await notifier.activateSOS(gps: true, mic: false, video: false);
    expect(notifier.state.status, SOSStatus.queuedOffline);

    final prefs = await SharedPreferences.getInstance();
    final rawQueue =
        prefs.getStringList(SosTeardownCoordinator.pendingSosQueueKey) ?? [];
    expect(rawQueue.length, 1);
    final bobEntry = jsonDecode(rawQueue.first) as Map<String, dynamic>;
    expect(bobEntry['userId'], 'u-bob');
    expect((bobEntry['cancelEpoch'] as num).toInt(), greaterThanOrEqualTo(3));

    // Flush pertama saat koneksi pulih tidak boleh membuang entri Bob sebagai basi.
    // Call #1 adalah activateSOS yang gagal offline; call #2 adalah flush entri Bob.
    repo.startError = null;
    await notifier.flushPendingSosNowForTest();
    expect(repo.startCalls.length, 2);
    expect(
      repo.startCalls.last.clientRequestId,
      repo.startCalls.first.clientRequestId,
    );
    expect(notifier.state.status, SOSStatus.active);
    expect(notifier.state.activeSession, isNotNull);
  });

  test('sos_audio_broadcast_aborts_when_logout_mid_start_broadcast', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-alice';
    final pcGate = Completer<RTCPeerConnection>();
    final spyPc = _SpyPeerConnection();
    final spyClient = _SpySupabaseClient();
    final states = <SosStreamState>[];

    final realService = _RealStartBroadcastTestService(
      spyClient,
      configuration: const {},
    );
    realService.createPeerConnectionOverride = (_) => pcGate.future;
    realService.onStreamStateChange = states.add;

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now)
      ..audioServiceFactoryForTest = (() => realService);
    addTearDown(notifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 40));

    final active = SOSSession(
      id: 'sos-k9-logout',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      micEnabled: true,
      createdAt: now,
    );
    notifier.seedActiveSessionForTest(active);
    final startEpoch = notifier.cancelEpochForTest;

    final startFuture = notifier.startAudioOnlyBroadcastForTest(
      sessionId: active.id,
      ownerUserId: active.userId,
      startEpoch: startEpoch,
    );
    await Future<void>.delayed(Duration.zero);

    // Logout di tengah await pcFactory (sebelum PC/channel terbentuk).
    activeUid = null;
    await SosTeardownCoordinator.instance.teardownOnSessionExit(
      reason: 'logout_mid_start_broadcast',
      expectedUserId: 'u-alice',
    );
    pcGate.complete(spyPc);
    final started = await startFuture;

    expect(started, isFalse);
    expect(spyPc.closeCalled, isTrue);
    expect(spyPc.disposeCalled, isTrue);
    expect(spyClient.channelCallCount, 0);
    expect(states, isNot(contains(SosStreamState.waitingForViewer)));
    expect(notifier.state.isAudioStreaming, isFalse);
  });

  test('sos_audio_broadcast_aborts_when_end_sos_mid_start_broadcast', () async {
    final repo = _HardeningFakeSosRepository();
    addTearDown(repo.dispose);
    final now = DateTime.utc(2027, 1, 1, 12, 0);
    String? activeUid = 'u-alice';
    final pcGate = Completer<RTCPeerConnection>();
    final spyPc = _SpyPeerConnection();
    final spyClient = _SpySupabaseClient();
    final states = <SosStreamState>[];

    final realService = _RealStartBroadcastTestService(
      spyClient,
      configuration: const {},
    );
    realService.createPeerConnectionOverride = (_) => pcGate.future;
    realService.onStreamStateChange = states.add;

    final notifier = SOSNotifier(repo)
      ..currentUserIdOverrideForTest = (() => activeUid)
      ..nowOverrideForTest = (() => now)
      ..audioServiceFactoryForTest = (() => realService);
    addTearDown(notifier.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 40));

    final active = SOSSession(
      id: 'sos-k9-endsos',
      userId: 'u-alice',
      startedAt: now,
      status: 'active',
      micEnabled: true,
      createdAt: now,
    );
    repo.activeSession = active;
    notifier.seedActiveSessionForTest(active);
    final startEpoch = notifier.cancelEpochForTest;

    final startFuture = notifier.startAudioOnlyBroadcastForTest(
      sessionId: active.id,
      ownerUserId: active.userId,
      startEpoch: startEpoch,
    );
    await Future<void>.delayed(Duration.zero);

    // endSOS dipanggil di tengah await pcFactory di dalam startBroadcast.
    final endFuture = notifier.endSOS(reason: 'manual');
    await Future<void>.delayed(Duration.zero);
    pcGate.complete(spyPc);
    final results = await Future.wait([startFuture, endFuture]);

    expect(results[0], isFalse);
    expect(results[1], isTrue);
    expect(spyPc.closeCalled, isTrue);
    expect(spyPc.disposeCalled, isTrue);
    expect(spyClient.channelCallCount, 0);
    expect(states, isNot(contains(SosStreamState.waitingForViewer)));
    expect(notifier.state.status, SOSStatus.idle);
    expect(notifier.state.isAudioStreaming, isFalse);
  });
}
