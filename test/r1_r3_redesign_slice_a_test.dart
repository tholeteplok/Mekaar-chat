import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:mekaar_chat/features/guardian/screens/swap_guardian_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Desain ulang R1–R3 slice A: kepemilikan generasi single-flight
/// retry (C1–C3/C8), penolakan sesi + drain staged (C4), karantina
/// close native belum terkonfirmasi (C5), teardown guest terpusat di
/// transisi sesi termasuk regresi guest PIN swap guardian (C6).
/// Semua tes perilaku nyata, bukan string-contains.
class _Bridge extends Fake implements ProtocolV2NativeBridge {
  int initCalls = 0;
  int closeCalls = 0;
  Completer<void>? initGate;
  Completer<void>? closeGate;
  int closeUnconfirmedRemaining = 0;
  List<String> stagedKeys = const [];

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    initCalls++;
    if (initGate != null) await initGate!.future;
    return BigInt.from(initCalls);
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    closeCalls++;
    if (closeGate != null) await closeGate!.future;
    if (closeUnconfirmedRemaining > 0) {
      closeUnconfirmedRemaining--;
      throw ProtocolV2CloseUnconfirmedException(handleId);
    }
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
  Future<bool> needsFallbackRotation({required BigInt handleId}) async => false;
  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      stagedKeys;
  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async => jsonEncode({'v': 2, 'ct': base64Encode(plaintext)});
  @override
  Future<({List<int> x25519, List<int> ed25519})> getLocalIdentity(
    BigInt handleId,
  ) async =>
      (x25519: List<int>.filled(32, 1), ed25519: List<int>.filled(32, 2));
}

class _Transport extends Fake implements ProtocolV2RemoteTransport {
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
  }) async {}
  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async => null;
  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async => null;
}

class _AuthRepo extends Fake implements AuthRepository {
  String? savedMode;

  @override
  Future<Map<String, dynamic>> getPinLockout() async => {
    'attempts': 0,
    'lockedUntil': null,
  };
  @override
  Future<String> getUnlockMode() async => 'master';
  @override
  Future<bool> isPINSet() async => true;
  @override
  Future<bool> validatePIN(String pin) async => pin == '111111';
  @override
  Future<bool> validateDecoyPIN(String pin) async => pin == '333333';
  @override
  Future<void> clearPinLockout() async {}
  @override
  Future<void> saveUnlockMode(String mode) async => savedMode = mode;
  @override
  Future<void> savePinLockout(int attempts, DateTime? lockedUntil) async {}
  @override
  Future<DateTime> getServerTime() async => DateTime.utc(2027, 1, 2);
}

/// Secure storage in-memory: bebas platform channel sehingga setup
/// bootstrap juga jalan di dalam `tester.runAsync` widget test.
class _MemorySecureStorage extends FlutterSecureStorage {
  final Map<String, String> _values = {};

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _values[key];

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      _values.remove(key);
    } else {
      _values[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async => _values.remove(key);
}

ProtocolV2Service _svc(_Bridge bridge) {
  final svc = ProtocolV2Service(
    bridge: bridge,
    transport: _Transport(),
    secureStorage: _MemorySecureStorage(),
  );
  svc.protocolV2EnabledOverride = true;
  return svc;
}

Future<Directory> _tmp() async {
  final tmp = await Directory.systemTemp.createTemp('v2_slice_a_');
  addTearDown(() => tmp.delete(recursive: true));
  return tmp;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    for (final uid in const [
      'u-join',
      'u-timeout-retry',
      'u-reject',
      'u-drain',
      'u-close',
      'u-close-timeout',
      'u-guest-swap',
      'u-guest-widget',
    ]) {
      await NewDeviceCleanSlateService.instance.writeDecision(
        userId: uid,
        decision: CleanSlateDecision.notNeeded,
      );
    }
  });

  test(
    'interleaving_retry_vs_inflight_joins_live_job_without_cancelling',
    () async {
      final bridge = _Bridge();
      final gate = Completer<void>();
      bridge.initGate = gate;
      final tmp = await _tmp();
      final svc = _svc(bridge);

      final boot = svc.tryBootstrapForCurrentUser(
        'u-join',
        force: true,
        dbPathOverride: '${tmp.path}/v2.redb',
      );
      expect(svc.bootstrapStateNotifier.value.isRunning, isTrue);
      expect(svc.hasLiveBootstrapJobForTest, isTrue);

      // Coba Lagi di tengah bootstrap in-flight: bergabung ke job yang
      // sama, TIDAK menaikkan generasi/membatalkannya (C3).
      final retry = svc.retryBootstrap(userIdOverride: 'u-join');
      expect(svc.bootstrapStateNotifier.value.isRunning, isTrue);
      expect(svc.hasLiveBootstrapJobForTest, isTrue);

      gate.complete();
      await boot;
      expect(await retry, isTrue);
      expect(bridge.initCalls, 1);
      expect(svc.isEngineReady, isTrue);
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
      expect(svc.hasLiveBootstrapJobForTest, isFalse);
    },
  );

  test(
    'coba_lagi_sesudah_timeout_menjalankan_bootstrap_baru_dan_sebab_benar',
    () async {
      final bridge = _Bridge();
      final gate = Completer<void>();
      bridge.initGate = gate;
      final tmp = await _tmp();
      final svc = _svc(bridge)
        ..localPhaseTimeoutOverride = const Duration(milliseconds: 100);
      // Retry tidak membawa dbPathOverride: ia menyelesaikan direktori
      // dukungan aplikasi seperti produksi.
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

      await svc.tryBootstrapForCurrentUser(
        'u-timeout-retry',
        force: true,
        dbPathOverride: '${tmp.path}/v2.redb',
      );
      expect(svc.bootstrapStateNotifier.value.hasFailed, isTrue);
      expect(
        svc.bootstrapStateNotifier.value.failureCode,
        ProtocolV2BootstrapFailureCode.timeout,
      );
      expect(svc.hasLiveBootstrapJobForTest, isFalse);

      // Coba Lagi sesudah timeout: job baru benar-benar diklaim
      // sinkron (bukan bergabung ke job basi yang dibatalkan, C2/C8).
      svc.localPhaseTimeoutOverride = const Duration(seconds: 2);
      final retry = svc.retryBootstrap(userIdOverride: 'u-timeout-retry');
      expect(svc.bootstrapStateNotifier.value.isRunning, isTrue);
      expect(svc.hasLiveBootstrapJobForTest, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 50));
      gate.complete();
      expect(await retry, isTrue);
      // Init lama yang basi ditutup, init baru membuka engine.
      expect(bridge.initCalls, 2);
      expect(bridge.closeCalls, greaterThanOrEqualTo(1));
      expect(svc.isEngineReady, isTrue);
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
    },
  );

  test(
    'running_tanpa_job_dikoreksi_dan_penolakan_sesi_tidak_failed_saat_engine_terbuka',
    () async {
      final bridge = _Bridge();
      final tmp = await _tmp();
      final svc = _svc(bridge);
      await svc.bootstrapSession(
        userId: 'u-reject',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      expect(svc.isEngineReady, isTrue);

      // Sesi ditolak guard tetapi engine terbuka: bukan failed (C4).
      svc.sessionEligibilityGuard = (_) => false;
      final initBefore = bridge.initCalls;
      expect(await svc.retryBootstrap(userIdOverride: 'u-reject'), isTrue);
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
      expect(svc.bootstrapStateNotifier.value.hasFailed, isFalse);
      expect(bridge.initCalls, initBefore);

      // `running` tanpa job pemilik tidak macet (C1).
      svc.bootstrapStateNotifier.value =
          const ProtocolV2BootstrapState.running();
      svc.reconcileBootstrapStateWithEngine();
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);

      await svc.teardownAtomically(
        reason: ProtocolV2TeardownReason.guestSwitch,
      );
      svc.bootstrapStateNotifier.value =
          const ProtocolV2BootstrapState.running();
      svc.reconcileBootstrapStateWithEngine();
      expect(
        svc.bootstrapStateNotifier.value.phase,
        ProtocolV2BootstrapPhase.idle,
      );
    },
  );

  test('drain_staged_timeout_tidak_menyandera_running', () async {
    final bridge = _Bridge()
      ..stagedKeys = [
        PendingStagedEntry.buildDmKey(
          accountId: 'u-drain',
          peerUserId: 'peer-1',
          roomId: 'room-1',
          messageId: 'msg-1',
        ),
      ];
    final tmp = await _tmp();
    final svc = _svc(bridge)
      ..localPhaseTimeoutOverride = const Duration(milliseconds: 100);
    final hang = Completer<void>();

    final result = await svc.bootstrapSession(
      userId: 'u-drain',
      dbPath: '${tmp.path}/v2.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
      onPendingStaged: (_) => hang.future,
    );
    expect(result.enabled, isTrue);
    expect(svc.isEngineReady, isTrue);
    expect(svc.bootstrapStateNotifier.value.isRunning, isFalse);
    expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
    hang.complete();
  });

  test(
    'close_belum_terkonfirmasi_dikarantina_lalu_retry_latar_menutup',
    () async {
      final bridge = _Bridge()..closeUnconfirmedRemaining = 1;
      final tmp = await _tmp();
      final svc = _svc(bridge);
      await svc.bootstrapSession(
        userId: 'u-close',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      expect(svc.isEngineReady, isTrue);

      // Penutupan belum terkonfirmasi bukan sukses diam-diam (C5).
      await expectLater(
        svc.teardownAtomically(
          reason: ProtocolV2TeardownReason.guestSwitch,
        ),
        throwsA(isA<ProtocolV2CloseUnconfirmedException>()),
      );
      // Bool close false dihormati: Dart tidak memegang engine, handle
      // terkarantina dan tidak dapat dipakai lagi (C5).
      expect(svc.isEngineReady, isFalse);
      expect(svc.retiredHandleIdsForTest, {BigInt.one});
      await expectLater(
        svc.encryptDirectMessage(
          peerUserId: 'peer-1',
          roomId: 'room-1',
          plaintext: const [1, 2, 3],
        ),
        throwsStateError,
      );

      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(bridge.closeCalls, 2);
      expect(svc.retiredHandleIdsForTest, isEmpty);
    },
  );

  test('close_timeout_dart_membatasi_teardown_dan_mengarantina', () async {
    final bridge = _Bridge();
    final gate = Completer<void>();
    bridge.closeGate = gate;
    final tmp = await _tmp();
    final svc = _svc(bridge)
      ..localPhaseTimeoutOverride = const Duration(milliseconds: 100);
    await svc.bootstrapSession(
      userId: 'u-close-timeout',
      dbPath: '${tmp.path}/v2.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );

    // lock_handle/close native menggantung: teardown tetap selesai
    // dalam batas Dart, handle terkarantina (C5).
    await expectLater(
      svc
          .teardownAtomically(reason: ProtocolV2TeardownReason.guestSwitch)
          .timeout(const Duration(seconds: 2)),
      throwsA(isA<ProtocolV2CloseUnconfirmedException>()),
    );
    expect(svc.isEngineReady, isFalse);
    expect(svc.retiredHandleIdsForTest, {BigInt.one});

    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(svc.retiredHandleIdsForTest, isEmpty);
  });

  test(
    'guest_pin_swap_guardian_ditolak_guest_pin_transisi_menutup_engine',
    () async {
      final bridge = _Bridge();
      final tmp = await _tmp();
      final svc = _svc(bridge);
      final repo = _AuthRepo();
      final notifier = AuthNotifier(repo);
      addTearDown(notifier.dispose);
      await notifier.initializationComplete;
      notifier.protocolV2ServiceOverrideForTest = svc;
      notifier.state = AuthState(
        isLoading: false,
        isPinSet: true,
        unlockMode: AuthUnlockMode.master,
      );
      svc.sessionEligibilityGuard = (_) =>
          notifier.state.unlockMode == AuthUnlockMode.master;
      await svc.bootstrapSession(
        userId: 'u-guest-swap',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      expect(svc.isEngineReady, isTrue);

      // Jalur swap guardian (allowDecoy: false): PIN guest ditolak,
      // sesi tetap master dan engine tetap terbuka untuk master.
      expect(await notifier.validatePIN('333333', allowDecoy: false), isFalse);
      expect(notifier.state.unlockMode, AuthUnlockMode.master);
      expect(svc.isEngineReady, isTrue);
      expect(repo.savedMode, isNull);

      // PIN master pada jalur yang sama diterima tanpa transisi.
      expect(await notifier.validatePIN('111111', allowDecoy: false), isTrue);
      expect(notifier.state.unlockMode, AuthUnlockMode.master);
      expect(svc.isEngineReady, isTrue);

      // PIN guest pada pintu transisi sesi: teardown terpusat menutup
      // engine SEBELUM sesi guest aktif (P0 C6).
      expect(await notifier.validatePIN('333333'), isTrue);
      expect(notifier.state.unlockMode, AuthUnlockMode.decoy);
      expect(repo.savedMode, 'decoy');
      expect(svc.isEngineReady, isFalse);
      expect(svc.teardownMarker, ProtocolV2TeardownReason.guestSwitch);

      // Bootstrap di sesi guest tidak membuka engine lagi.
      final initBefore = bridge.initCalls;
      await svc.tryBootstrapForCurrentUser(
        'u-guest-swap',
        force: true,
        dbPathOverride: '${tmp.path}/v2.redb',
      );
      expect(bridge.initCalls, initBefore);
      expect(svc.isEngineReady, isFalse);
    },
  );

  testWidgets('guest_pin_swap_guardian_widget_tidak_mengubah_sesi', (
    tester,
  ) async {
    late final ProtocolV2Service svc;
    late final _AuthRepo repo;
    late final AuthNotifier notifier;
    // Setup async nyata (IO/bootstrap) di luar zona fake-async widget;
    // objeknya juga dibuat di sana agar future internalnya hidup di
    // zona nyata, bukan zona fake.
    await tester.runAsync(() async {
      svc = _svc(_Bridge());
      repo = _AuthRepo();
      notifier = AuthNotifier(repo);
      final tmp = await _tmp();
      notifier.protocolV2ServiceOverrideForTest = svc;
      notifier.state = AuthState(
        isLoading: false,
        isPinSet: true,
        unlockMode: AuthUnlockMode.master,
      );
      await svc.bootstrapSession(
        userId: 'u-guest-widget',
        dbPath: '${tmp.path}/v2.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
    });
    // ProviderScope yang membuang notifier saat widget dilepas.
    expect(svc.isEngineReady, isTrue);

    final guardian = Guardian(
      id: 'g-1',
      ownerId: 'u-guest-widget',
      guardianId: 'peer-1',
      name: 'Peer',
      email: 'peer@example.com',
      permissions: const {'gps': true},
      storageOption: 'stream_only',
      status: 'active',
      createdAt: DateTime.utc(2027, 1, 2),
      updatedAt: DateTime.utc(2027, 1, 2),
    );
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authProvider.overrideWith((ref) => notifier)],
        child: MaterialApp(home: SwapGuardianScreen(guardian: guardian)),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    final continueButton = find.text('Lanjutkan & Konfirmasi dengan PIN');
    await tester.ensureVisible(continueButton);
    await tester.tap(continueButton);
    await tester.pump(const Duration(milliseconds: 300));

    // Masukkan PIN guest 333333 di layar swap guardian sungguhan.
    for (var i = 0; i < 6; i++) {
      await tester.tap(find.text('3'));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.textContaining('PIN salah'), findsWidgets);
    expect(notifier.state.unlockMode, AuthUnlockMode.master);
    expect(repo.savedMode, isNull);
    expect(svc.isEngineReady, isTrue);
  });
}
