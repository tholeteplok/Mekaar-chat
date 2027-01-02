import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/chat_repository.dart';
import 'package:mekaar_chat/data/services/protocol_v2_decryption_coordinator.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/services/master_session_bootstrap.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Slice A penutup R1–R10 (C2, C4, C5, C6, C7): kepemilikan engine
/// per user. Semua tes perilaku nyata, bukan string-contains.
class _Bridge extends Fake implements ProtocolV2NativeBridge {
  int initCalls = 0;
  int closeCalls = 0;
  final List<BigInt> encryptHandleIds = [];
  final List<String> initUserIds = [];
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
    initUserIds.add(userId);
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
  Future<bool> needsFallbackRotation({required BigInt handleId}) async =>
      false;
  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) async =>
      stagedKeys;
  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async {
    encryptHandleIds.add(handleId);
    return jsonEncode({'v': 2, 'ct': base64Encode(plaintext)});
  }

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
  final tmp = await Directory.systemTemp.createTemp('v2_r4_a_');
  addTearDown(() => tmp.delete(recursive: true));
  return tmp;
}

void _mockPathProvider(Directory tmp) {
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
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    for (final uid in const [
      'u-lama',
      'u-baru',
      'u-owner-a',
      'u-owner-b',
      'u-cleanslate',
      'u-drain-cap',
      'u-quarantine',
      'u-decoy',
      'u-validate',
    ]) {
      await NewDeviceCleanSlateService.instance.writeDecision(
        userId: uid,
        decision: CleanSlateDecision.notNeeded,
      );
    }
  });

  test(
    'interleaving_logout_timeout_login_akun_lain_kirim_v2_sebelum_bootstrap_selesai',
    () async {
      final bridge = _Bridge();
      final tmp = await _tmp();
      _mockPathProvider(tmp);
      final svc = _svc(bridge)
        ..localPhaseTimeoutOverride = const Duration(milliseconds: 100)
        ..retiredCloseRetryBaseDelayOverride = const Duration(
          milliseconds: 10,
        );
      await svc.bootstrapSession(
        userId: 'u-lama',
        dbPath: '${tmp.path}/lama.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      expect(svc.isEngineReadyFor('u-lama'), isTrue);
      expect(svc.engineOwnerUserId, 'u-lama');

      // Logout: penutupan native menggantung melewati batas Dart.
      // Teardown TIDAK sukses diam-diam dan engine terkarantina.
      final closeGate = Completer<void>();
      bridge.closeGate = closeGate;
      await expectLater(
        svc.teardownAtomically(reason: ProtocolV2TeardownReason.logout),
        throwsA(isA<ProtocolV2CloseUnconfirmedException>()),
      );
      expect(svc.isEngineReady, isFalse);
      expect(svc.retiredHandleIdsForTest, contains(BigInt.one));

      // Login akun lain sebelum penutupan lama terkonfirmasi, lalu
      // kirim v2 sebelum bootstrap akun baru selesai: enkripsi
      // tidak pernah memakai engine akun lama (handle 1).
      svc.bindActiveSessionUser('u-baru');
      expect(svc.isEngineReadyFor('u-baru'), isFalse);
      expect(svc.isEngineReadyFor('u-lama'), isFalse);
      svc.localPhaseTimeoutOverride = const Duration(seconds: 2);
      final initGate = Completer<void>();
      bridge.initGate = initGate;
      svc.currentUserIdResolverForTest = () => 'u-baru';
      final repo = ChatRepository(SupabaseService())
        ..protocolV2ServiceOverrideForTest = svc;
      var sendDone = false;
      final send = repo
          .encryptDirectV2OrRejectDowngrade(
            roomId: 'room-1',
            peerUserId: 'peer-1',
            plaintext: const [1, 2, 3],
            knownRoomEncryptionVersion: 2,
          )
          .whenComplete(() => sendDone = true);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(sendDone, isFalse);
      expect(bridge.encryptHandleIds, isEmpty);
      expect(svc.isEngineReadyFor('u-baru'), isFalse);

      closeGate.complete();
      initGate.complete();
      final envelope = await send;
      expect(envelope, isNotEmpty);
      expect(bridge.initUserIds, ['u-lama', 'u-baru']);
      expect(bridge.encryptHandleIds, [BigInt.two]);
      expect(svc.isEngineReadyFor('u-baru'), isTrue);
      expect(svc.engineOwnerUserId, 'u-baru');
    },
  );

  test('ready_hanya_pemilik_engine_user_lain_dikarantina_sinkron', () async {
    final bridge = _Bridge();
    final tmp = await _tmp();
    final svc = _svc(bridge);
    await svc.bootstrapSession(
      userId: 'u-owner-a',
      dbPath: '${tmp.path}/a.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    expect(svc.bootstrapStateNotifier.value.isReady, isTrue);

    // Ganti akun tanpa teardown: ready gugur seketika, engine lama
    // terkarantina dan tidak dapat dipakai enkripsi lagi.
    svc.bindActiveSessionUser('u-owner-b');
    expect(svc.isEngineReady, isFalse);
    expect(svc.isEngineReadyFor('u-owner-a'), isFalse);
    expect(svc.bootstrapStateNotifier.value.isReady, isFalse);
    expect(svc.engineOwnerUserId, isNull);
    await expectLater(
      svc.encryptDirectMessage(
        peerUserId: 'peer-1',
        roomId: 'room-1',
        plaintext: const [1],
      ),
      throwsStateError,
    );
    expect(bridge.encryptHandleIds, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(bridge.closeCalls, greaterThanOrEqualTo(1));
    expect(svc.retiredHandleIdsForTest, isEmpty);
  });

  test('clean_slate_bootstrap_berbatas_waktu_gagal_jujur', () async {
    final bridge = _Bridge();
    final tmp = await _tmp();
    final svc = _svc(bridge)
      ..localPhaseTimeoutOverride = const Duration(milliseconds: 100);
    final hang = Completer<bool>();
    svc.cleanSlateCheckOverrideForTest = (_) => hang.future;

    await svc
        .tryBootstrapForCurrentUser(
          'u-cleanslate',
          force: true,
          dbPathOverride: '${tmp.path}/cs.redb',
        )
        .timeout(const Duration(seconds: 2));
    expect(svc.bootstrapStateNotifier.value.isRunning, isFalse);
    expect(svc.bootstrapStateNotifier.value.hasFailed, isTrue);
    expect(
      svc.bootstrapStateNotifier.value.failureCode,
      ProtocolV2BootstrapFailureCode.timeout,
    );
    expect(bridge.initCalls, 0);
    expect(svc.isEngineReady, isFalse);
    hang.complete(false);
  });

  test('drain_staged_berbatas_entri_per_putaran', () async {
    final bridge = _Bridge()
      ..stagedKeys = [
        for (var i = 0; i < 150; i++)
          PendingStagedEntry.buildDmKey(
            accountId: 'u-drain-cap',
            peerUserId: 'peer-1',
            roomId: 'room-1',
            messageId: 'msg-$i',
          ),
        // Entri akun lain tidak disentuh drain user ini.
        PendingStagedEntry.buildDmKey(
          accountId: 'u-lain',
          peerUserId: 'peer-1',
          roomId: 'room-1',
          messageId: 'msg-lain',
        ),
      ];
    final tmp = await _tmp();
    final svc = _svc(bridge);
    var handled = 0;
    final result = await svc.bootstrapSession(
      userId: 'u-drain-cap',
      dbPath: '${tmp.path}/drain.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
      onPendingStaged: (_) async => handled++,
    );
    expect(handled, ProtocolV2Service.maxStagedDrainEntriesPerRound);
    expect(
      result.pendingStagedDrained,
      ProtocolV2Service.maxStagedDrainEntriesPerRound,
    );
    expect(svc.bootstrapStateNotifier.value.isReady, isTrue);

    // Drain coordinator juga berbatas entri per putaran.
    final coordinator = ProtocolV2DecryptionCoordinator(service: svc);
    var coordinatorHandled = 0;
    final processed = await coordinator.drainPendingStaged(
      onPendingStaged: (_) async => coordinatorHandled++,
    );
    expect(processed, ProtocolV2Service.maxStagedDrainEntriesPerRound);
    expect(coordinatorHandled, ProtocolV2Service.maxStagedDrainEntriesPerRound);
  });

  test('karantina_close_gagal_retry_latar_tidak_permanen', () async {
    // Delapan kegagalan berturut-turut: melewati batas lama 5 retry.
    final bridge = _Bridge()..closeUnconfirmedRemaining = 8;
    final tmp = await _tmp();
    final svc = _svc(bridge)
      ..retiredCloseRetryBaseDelayOverride = const Duration(milliseconds: 10);
    await svc.bootstrapSession(
      userId: 'u-quarantine',
      dbPath: '${tmp.path}/q.redb',
      deviceId: 'dev-1',
      deviceEpoch: 1,
    );
    await expectLater(
      svc.teardownAtomically(reason: ProtocolV2TeardownReason.guestSwitch),
      throwsA(isA<ProtocolV2CloseUnconfirmedException>()),
    );
    expect(svc.isEngineReady, isFalse);
    expect(svc.retiredHandleIdsForTest, {BigInt.one});

    // Retry latar berlanjut sampai terkonfirmasi, bukan berhenti
    // permanen sesudah sejumlah percobaan.
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (svc.retiredHandleIdsForTest.isNotEmpty &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(svc.retiredHandleIdsForTest, isEmpty);
    expect(bridge.closeCalls, greaterThanOrEqualTo(9));
  });

  testWidgets('teardown_decoy_prepare_session_awaited_berbatas', (
    tester,
  ) async {
    late final _Bridge bridge;
    late final ProtocolV2Service svc;
    late final Completer<void> closeGate;
    await tester.runAsync(() async {
      bridge = _Bridge();
      svc = _svc(bridge)
        ..localPhaseTimeoutOverride = const Duration(milliseconds: 100)
        ..retiredCloseRetryBaseDelayOverride = const Duration(
          milliseconds: 10,
        );
      final tmp = await _tmp();
      await svc.bootstrapSession(
        userId: 'u-decoy',
        dbPath: '${tmp.path}/decoy.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      closeGate = Completer<void>();
      bridge.closeGate = closeGate;
    });
    expect(svc.isEngineReady, isTrue);

    late WidgetRef capturedRef;
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) {
                capturedRef = ref;
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      ),
    );
    // Splash guest menunggu prepareSession: teardown decoy di-await
    // berbatas dan kegagalannya dilaporkan (false), bukan unawaited
    // diam-diam; engine sudah tidak dapat dipakai sesudahnya.
    final confirmed = await tester.runAsync(
      () => MasterSessionBootstrap.prepareSession(
        capturedRef,
        isDecoy: true,
        isDuress: false,
        reloadLocalRooms: false,
        triggerPurge: false,
        v2ServiceOverride: svc,
        teardownTimeoutOverride: const Duration(milliseconds: 300),
      ),
    );
    expect(confirmed, isFalse);
    expect(svc.isEngineReady, isFalse);
    expect(svc.retiredHandleIdsForTest, contains(BigInt.one));

    closeGate.complete();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 300)),
    );
    expect(svc.retiredHandleIdsForTest, isEmpty);
  });

  test(
    'validate_pin_guest_teardown_timeout_menolak_transisi_lalu_retry_berhasil',
    () async {
      final bridge = _Bridge();
      final tmp = await _tmp();
      final svc = _svc(bridge)
        ..localPhaseTimeoutOverride = const Duration(milliseconds: 100)
        ..retiredCloseRetryBaseDelayOverride = const Duration(
          milliseconds: 10,
        );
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
      await svc.bootstrapSession(
        userId: 'u-validate',
        dbPath: '${tmp.path}/validate.redb',
        deviceId: 'dev-1',
        deviceEpoch: 1,
      );
      expect(svc.isEngineReady, isTrue);

      final closeGate = Completer<void>();
      bridge.closeGate = closeGate;
      // Await teardown berbatas: transisi guest ditolak jujur saat
      // penutupan belum terkonfirmasi, sesi tetap master.
      expect(
        await notifier
            .validatePIN('333333')
            .timeout(const Duration(seconds: 2)),
        isFalse,
      );
      expect(notifier.state.unlockMode, AuthUnlockMode.master);
      expect(svc.isEngineReady, isFalse);

      closeGate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await notifier.validatePIN('333333'), isTrue);
      expect(notifier.state.unlockMode, AuthUnlockMode.decoy);
      expect(svc.isEngineReady, isFalse);
    },
  );
}
