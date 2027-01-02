import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';
import 'package:mekaar_chat/features/chat/widgets/chat_bottom_area.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Bridge implements ProtocolV2NativeBridge {
  int initCalls = 0;
  int closeCalls = 0;
  Completer<void>? initGate;
  Object? initError;

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initCalls++;
    if (initGate != null) await initGate!.future;
    if (initError != null) throw initError!;
    return BigInt.from(initCalls);
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    closeCalls++;
  }

  @override
  Future<String> exportSignedBundleJson({
    required BigInt handleId,
    required String deviceId,
    required int deviceEpoch,
  }) async => jsonEncode({
    'serial': 1,
    'device_epoch': deviceEpoch,
    'identity': {
      'x25519': List<int>.filled(32, 1),
      'ed25519': List<int>.filled(32, 2),
    },
    'pq_pk': List<int>.filled(1184, 3),
    'signature': List<int>.filled(64, 4),
  });

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) async => jsonEncode({
    'olm_one_time_keys': [
      {
        'key_id': 'otk-1',
        'public_key': List<int>.filled(32, 5),
        'signature': List<int>.filled(64, 6),
      },
    ],
    'olm_fallback_key': {
      'key_id': 'fb-1',
      'public_key': List<int>.filled(32, 7),
      'signature': List<int>.filled(64, 8),
    },
  });

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) async {}
  @override
  Future<bool> needsFallbackRotation({required BigInt handleId}) async =>
      false;
  @override
  Future<String> rotateFallbackKeyJson({
    required BigInt handleId,
    required String deviceId,
  }) async => '{}';
  @override
  Future<bool> resetPeerSession({
    required BigInt handleId,
    required String peerUserId,
  }) async => false;
  @override
  Future<String> computeSafetyNumber({
    required BigInt handleId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
  }) async => '12345';
  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) async => true;
  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async => jsonEncode({'v': 2, 'ct': base64Encode(plaintext)});
  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) async => const [];
  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) async => true;
  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      const [];
  @override
  Future<List<int>> sealSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> plaintext,
  }) async => plaintext;
  @override
  Future<List<int>> openSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> blob,
  }) async => blob;
  @override
  Future<({List<int> x25519, List<int> ed25519})> getLocalIdentity(
    BigInt handleId,
  ) async =>
      (x25519: List<int>.filled(32, 1), ed25519: List<int>.filled(32, 2));
  @override
  Future<V2VerifiedCallBundle> verifySignedIdentityBundle({
    required String bundleJson,
    required String expectedUserId,
    required int minExpectedEpoch,
    required int minExpectedSerial,
  }) => throw UnimplementedError();
  @override
  Future<List<int>> signCallSdpV2({
    required BigInt handleId,
    required CallSdpV2CanonicalInput payload,
  }) => throw UnimplementedError();
  @override
  Future<bool> verifyCallSdpV2({
    required CallSdpV2CanonicalInput payload,
    required List<int> signature,
  }) => throw UnimplementedError();
}

class _Transport implements ProtocolV2RemoteTransport {
  Object? publishError;
  int publishCalls = 0;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => {
    'olm_otk_count': 50,
    'bundle_serial': 1,
    'has_olm_fallback': true,
  };
  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async => 1;
  @override
  Future<void> publishPrekeyBundle({
    required String deviceId,
    required int deviceEpoch,
    required int bundleSerial,
    required String identityX25519,
    required String identityEd25519,
    required String pqPk,
    required String bundleSignature,
    required List<Map<String, String>> olmOtks,
    required List<Map<String, String>> pqOpks,
    Map<String, String>? olmFallback,
  }) async {
    publishCalls++;
    if (publishError != null) throw publishError!;
  }

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) =>
      throw UnimplementedError();
  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async => null;
  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async => null;
  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async =>
      const PeerBundleLookupResult(status: PeerBundleLookupStatus.notFound);
  @override
  Future<bool> hasPeerBundle(String targetProfileId) async => false;
  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async => true;
}

ProtocolV2Service _svc(_Bridge bridge, _Transport transport) {
  final svc = ProtocolV2Service(
    bridge: bridge,
    transport: transport,
    secureStorage: const FlutterSecureStorage(),
  );
  svc.protocolV2EnabledOverride = true;
  return svc;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
    ProtocolV2Service.instance.sessionEligibilityGuard = null;
    for (final uid in const [
      'u-guest',
      'u-pub',
      'u-run',
      'u-timeout',
      'u-teardown',
      'u-corrupt',
      'u-redb',
      'u-control',
    ]) {
      await NewDeviceCleanSlateService.instance.writeDecision(
        userId: uid,
        decision: CleanSlateDecision.notNeeded,
      );
    }
  });

  tearDown(() {
    ProtocolV2Service.instance.protocolV2EnabledOverride = null;
    ProtocolV2Service.instance.sessionEligibilityGuard = null;
    ProtocolV2Service.instance.bootstrapStateNotifier.value =
        const ProtocolV2BootstrapState.idle();
  });

  test('guest_guard_and_null_guard_never_open_engine', () async {
    final bridge = _Bridge();
    final svc = _svc(bridge, _Transport())
      ..sessionEligibilityGuard = (_) => false;
    await svc.tryBootstrapForCurrentUser('u-guest', force: true);
    expect(bridge.initCalls, 0);
    expect(svc.isEngineReady, isFalse);

    final ok = await svc.retryBootstrap(userIdOverride: 'u-guest');
    expect(ok, isFalse);
    expect(bridge.initCalls, 0);
    expect(
      svc.bootstrapStateNotifier.value.failureCode,
      ProtocolV2BootstrapFailureCode.sessionNotEligible,
    );
    expect(
      svc.bootstrapStateNotifier.value.safeReasonLabel.toLowerCase(),
      isNot(contains('koneksi')),
    );

    // Instance produksi tanpa guard = fail-closed, bukan fail-open.
    final prod = ProtocolV2Service.instance
      ..protocolV2EnabledOverride = true
      ..sessionEligibilityGuard = null;
    final prodOk = await prod.retryBootstrap(userIdOverride: 'u-guest');
    expect(prodOk, isFalse);
    expect(prod.isEngineReady, isFalse);
    expect(
      prod.bootstrapStateNotifier.value.failureCode,
      ProtocolV2BootstrapFailureCode.sessionNotEligible,
    );
  });

  test('publish_failure_needs_sync_not_overwritten_by_try_bootstrap',
      () async {
    final bridge = _Bridge();
    // Transport refill memaksa publish; publish gagal offline.
    final transport = _RefillTransport()
      ..publishError = const SocketException('offline');
    final tmp = await Directory.systemTemp.createTemp('v2_r1_pub2_');
    addTearDown(() => tmp.delete(recursive: true));
    final svc = _svc(bridge, transport);
    await svc.tryBootstrapForCurrentUser(
      'u-pub',
      force: true,
      dbPathOverride: '${tmp.path}/v2.redb',
    );
    expect(svc.isEngineReady, isTrue);
    expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
    expect(svc.needsNetworkPublishSync, isTrue);

    transport.publishError = null;
    final synced = await svc.syncPendingPublishWhenOnline('u-pub');
    expect(synced, isTrue);
    expect(svc.needsNetworkPublishSync, isFalse);
  });

  test('retry_running_is_synchronous_from_tap', () async {
    final bridge = _Bridge();
    final gate = Completer<void>();
    bridge.initGate = gate;
    final tmp = await Directory.systemTemp.createTemp('v2_r1_run_');
    addTearDown(() => tmp.delete(recursive: true));
    final svc = _svc(bridge, _Transport());
    // Seed args lewat bootstrapSession yang menggantung di init.
    final first = svc.bootstrapSession(
      userId: 'u-run',
      dbPath: '${tmp.path}/v2.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    expect(svc.bootstrapStateNotifier.value.isRunning, isTrue);
    gate.complete();
    await first;
    expect(svc.isEngineReady, isTrue);

    // Ketukan Coba Lagi: running terlihat sinkron sebelum await apa pun.
    await svc.teardownAtomically(reason: ProtocolV2TeardownReason.autoLock);
    final retryFuture = svc.retryBootstrap(userIdOverride: 'u-run');
    expect(svc.bootstrapStateNotifier.value.isRunning, isTrue);
    await retryFuture;
  });

  test('ensure_timeout_cancels_job_engine_not_open_over_failed', () async {
    final bridge = _Bridge();
    final gate = Completer<void>();
    bridge.initGate = gate;
    final tmp = await Directory.systemTemp.createTemp('v2_r1_timeout_');
    addTearDown(() => tmp.delete(recursive: true));
    final svc = _svc(bridge, _Transport())
      ..localPhaseTimeoutOverride = const Duration(milliseconds: 100);

    await expectLater(
      svc.bootstrapSession(
        userId: 'u-timeout',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      ),
      throwsA(
        isA<ProtocolV2BootstrapException>().having(
          (e) => e.code,
          'code',
          ProtocolV2BootstrapFailureCode.timeout,
        ),
      ),
    );
    expect(svc.bootstrapStateNotifier.value.hasFailed, isTrue);
    expect(
      svc.bootstrapStateNotifier.value.failureCode,
      ProtocolV2BootstrapFailureCode.timeout,
    );

    // Job di belakang timeout akhirnya selesai: handle basi ditutup,
    // engine tidak terbuka di atas state failed.
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(svc.isEngineReady, isFalse);
    expect(bridge.closeCalls, greaterThanOrEqualTo(1));
    expect(svc.bootstrapStateNotifier.value.hasFailed, isTrue);
  });

  test('teardown_atomic_markers_sos_guest_logout', () async {
    final bridge = _Bridge();
    final tmp = await Directory.systemTemp.createTemp('v2_r1_teardown_');
    addTearDown(() => tmp.delete(recursive: true));
    final svc = _svc(bridge, _Transport());
    await svc.bootstrapSession(
      userId: 'u-teardown',
      dbPath: '${tmp.path}/v2.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    expect(svc.isEngineReady, isTrue);

    await svc.teardownAtomically(reason: ProtocolV2TeardownReason.sos);
    expect(svc.isEngineReady, isFalse);
    expect(svc.teardownMarker, ProtocolV2TeardownReason.sos);
    expect(svc.bootstrapStateNotifier.value.hasFailed, isFalse);

    // Bootstrap-dulu berikutnya dalam sesi sama membuka ulang.
    await svc.tryBootstrapForCurrentUser(
      'u-teardown',
      force: true,
      dbPathOverride: '${tmp.path}/v2.redb',
    );
    expect(svc.isEngineReady, isTrue);
    expect(svc.teardownMarker, isNull);

    // Status koreksi: failed lama kalah oleh engine yang terbuka.
    svc.bootstrapStateNotifier.value = const ProtocolV2BootstrapState.failed(
      'Batas waktu inisialisasi habis',
      code: ProtocolV2BootstrapFailureCode.timeout,
    );
    svc.reconcileBootstrapStateWithEngine();
    expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
    expect(svc.needsNetworkPublishSync, isTrue);

    await svc.teardownAtomically(
      reason: ProtocolV2TeardownReason.guestSwitch,
    );
    expect(svc.isEngineReady, isFalse);
    expect(svc.teardownMarker, ProtocolV2TeardownReason.guestSwitch);

    await svc.teardownAtomically(reason: ProtocolV2TeardownReason.autoLock);
    expect(svc.teardownMarker, ProtocolV2TeardownReason.autoLock);
  });

  test('typed_causes_at_source_not_substring_guess', () async {
    FlutterSecureStorage.setMockInitialValues({
      'protocol_v2_store_key_u-corrupt': 'bukan-base64!!',
    });
    final tmp = await Directory.systemTemp.createTemp('v2_r1_typed_');
    addTearDown(() => tmp.delete(recursive: true));
    final svc = _svc(_Bridge(), _Transport());
    await expectLater(
      svc.bootstrapSession(
        userId: 'u-corrupt',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      ),
      throwsA(
        isA<ProtocolV2BootstrapException>().having(
          (e) => e.code,
          'code',
          ProtocolV2BootstrapFailureCode.keystoreCorrupt,
        ),
      ),
    );
    expect(
      svc.bootstrapStateNotifier.value.failureCode,
      ProtocolV2BootstrapFailureCode.keystoreCorrupt,
    );

    final bridge = _Bridge()
      ..initError = StateError('REDB_HANDLE_AUTH_MISMATCH: mismatch');
    final svc2 = _svc(bridge, _Transport());
    await expectLater(
      svc2.bootstrapSession(
        userId: 'u-redb',
        dbPath: '${tmp.path}/v2b.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      ),
      throwsA(
        isA<ProtocolV2BootstrapException>().having(
          (e) => e.code,
          'code',
          ProtocolV2BootstrapFailureCode.redbLocked,
        ),
      ),
    );

    // Teks bebas yang menyebut koneksi tidak ditebak jadi sebab jaringan.
    expect(
      ProtocolV2Service.classifyBootstrapFailure(
        StateError('NETWORK TIMEOUT KEYSTORE redb rpc'),
      ),
      ProtocolV2BootstrapFailureCode.unknown,
    );
    expect(
      ProtocolV2Service.classifyBootstrapFailureCode('apa pun'),
      'Inisialisasi lokal',
    );
  });

  test('composer_gate_reaches_bootstrap_first_and_status_correction', () {
    expect(
      composerCanSendForStatus(
        isGroup: false,
        status: E2eeRoomStatus.v2Preparing,
        ownIdentityBlocked: false,
      ),
      isTrue,
    );
    expect(
      composerCanSendForStatus(
        isGroup: false,
        status: E2eeRoomStatus.v2BootstrapFailed,
        ownIdentityBlocked: false,
      ),
      isTrue,
    );
    expect(
      composerCanSendForStatus(
        isGroup: false,
        status: E2eeRoomStatus.v2DowngradeBlocked,
        ownIdentityBlocked: false,
      ),
      isFalse,
    );
    expect(
      composerCanSendForStatus(
        isGroup: true,
        status: E2eeRoomStatus.groupV2Blocked,
        ownIdentityBlocked: false,
      ),
      isFalse,
    );

    ProtocolV2Service.instance.protocolV2EnabledOverride = true;
    ProtocolV2Service.instance.bootstrapStateNotifier.value =
        const ProtocolV2BootstrapState.idle();
    final notifier = E2eeRoomStatusNotifier('room-r3-preparing');
    addTearDown(notifier.dispose);
    notifier.configureForRoom(isGroup: false, encryptionVersion: 2);
    expect(notifier.state, E2eeRoomStatus.v2Preparing);

    ProtocolV2Service.instance.protocolV2EnabledOverride = false;
    final notifierOff = E2eeRoomStatusNotifier('room-r3-flag-off');
    addTearDown(notifierOff.dispose);
    notifierOff.configureForRoom(isGroup: false, encryptionVersion: 2);
    expect(notifierOff.state, E2eeRoomStatus.v2DowngradeBlocked);
  });

  test('control_encrypt_bootstraps_before_rejecting', () async {
    final bridge = _Bridge();
    final tmp = await Directory.systemTemp.createTemp('v2_r2_control_');
    addTearDown(() => tmp.delete(recursive: true));
    final svc = _svc(bridge, _Transport());
    // Buka lalu tutup engine (penanda SOS) agar encrypt wajib
    // bootstrap-dulu sebelum menolak.
    await svc.bootstrapSession(
      userId: 'u-control',
      dbPath: '${tmp.path}/v2.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    await svc.teardownAtomically(reason: ProtocolV2TeardownReason.sos);
    expect(svc.isEngineReady, isFalse);
    svc.currentUserIdResolverForTest = () => 'u-control';
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => tmp.path,
        );
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
    });
    final repo = ChatRepository(SupabaseService())
      ..protocolV2ServiceOverrideForTest = svc;
    final initBefore = bridge.initCalls;
    final out = await repo.encryptDirectV2OrRejectDowngrade(
      roomId: 'room-v2',
      peerUserId: 'peer-1',
      plaintext: utf8.encode('halo'),
      knownRoomEncryptionVersion: 2,
    );
    expect(out, contains('"v":2'));
    expect(svc.isEngineReady, isTrue);
    expect(bridge.initCalls, greaterThan(initBefore));
  });
}

class _RefillTransport extends _Transport {
  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async => {
    'olm_otk_count': 0,
    'bundle_serial': null,
    'has_olm_fallback': false,
  };
}
