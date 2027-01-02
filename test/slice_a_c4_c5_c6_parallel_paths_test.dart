import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/protocol_v2_service.dart';
import 'package:mekaar_chat/features/auth/services/new_device_clean_slate_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Slice A penutup sisa PARTIAL C4/C5/C6 (basis 1a90e96c):
/// - C4: bind ganti akun saat init in-flight menaikkan generasi;
///   ready/failed user lama tidak menempel ke sesi baru.
/// - C5: close Rust `false` hanya untuk handle yang masih terdaftar
///   (tes Rust di protocol_v2_api.rs); handle tak terdaftar = tertutup.
/// - C6: prepareSession `false` memblokir navigasi guest di semua
///   pintu; resume guest di app.dart tidak melempar unhandled.
class _Bridge extends Fake implements ProtocolV2NativeBridge {
  int initCalls = 0;
  int closeCalls = 0;
  final List<String> initUserIds = [];
  final List<BigInt> closedHandleIds = [];
  Completer<void>? initGate;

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
    closedHandleIds.add(handleId);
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
      const [];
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
  svc.retiredCloseRetryBaseDelayOverride = const Duration(milliseconds: 10);
  return svc;
}

Future<Directory> _tmp() async {
  final tmp = await Directory.systemTemp.createTemp('v2_slice_a_');
  addTearDown(() => tmp.delete(recursive: true));
  return tmp;
}

Future<void> _waitInitStarted(_Bridge bridge) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (bridge.initCalls == 0 && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(bridge.initCalls, greaterThan(0), reason: 'init harus in-flight');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    for (final uid in const ['u-a', 'u-b', 'u-c', 'u-d', 'u-e', 'u-f']) {
      await NewDeviceCleanSlateService.instance.writeDecision(
        userId: uid,
        decision: CleanSlateDecision.notNeeded,
      );
    }
  });

  test(
    'c4_bind_ganti_akun_saat_init_in_flight_menaikkan_generasi_ready_lama_tidak_menempel',
    () async {
      final bridge = _Bridge();
      final tmp = await _tmp();
      final svc = _svc(bridge);
      var currentAuth = 'u-a';
      svc.sessionEligibilityGuard = (uid) => uid == currentAuth;

      final gate = Completer<void>();
      bridge.initGate = gate;
      final bootstrapA = svc.tryBootstrapForCurrentUser(
        'u-a',
        force: true,
        dbPathOverride: '${tmp.path}/a.redb',
      );
      await _waitInitStarted(bridge);
      expect(svc.bootstrapStateNotifier.value.isRunning, isTrue);

      // Ganti akun di tengah init: generasi job A gugur seketika,
      // state running milik A tidak lagi tampil untuk sesi B.
      currentAuth = 'u-b';
      svc.bindActiveSessionUser('u-b');
      expect(svc.sessionUserId, 'u-b');
      expect(
        svc.bootstrapStateNotifier.value.isRunning,
        isFalse,
        reason: 'running job user lama harus gugur saat bind ganti akun',
      );
      expect(svc.bootstrapStateNotifier.value.isReady, isFalse);
      expect(svc.hasLiveBootstrapJobForTest, isFalse);

      gate.complete();
      bridge.initGate = null;
      await bootstrapA.timeout(const Duration(seconds: 2));

      // Engine A yang akhirnya terbuka tidak terpasang/ready untuk
      // siapa pun dan ditutup, bukan dikarantina menggantung.
      expect(svc.isEngineReady, isFalse);
      expect(svc.isEngineReadyFor('u-a'), isFalse);
      expect(svc.isEngineReadyFor('u-b'), isFalse);
      expect(svc.engineOwnerUserId, isNull);
      expect(
        svc.bootstrapStateNotifier.value.isReady,
        isFalse,
        reason: 'ready user lama tidak boleh menempel ke sesi baru',
      );
      expect(
        svc.bootstrapStateNotifier.value.hasFailed,
        isFalse,
        reason: 'failed user lama tidak boleh menempel ke sesi baru',
      );
      expect(bridge.closedHandleIds, contains(BigInt.one));
      expect(svc.retiredHandleIdsForTest, isEmpty);

      // Bootstrap akun baru sesudahnya berjalan normal.
      await svc
          .tryBootstrapForCurrentUser(
            'u-b',
            force: true,
            dbPathOverride: '${tmp.path}/b.redb',
          )
          .timeout(const Duration(seconds: 2));
      expect(svc.isEngineReadyFor('u-b'), isTrue);
      expect(svc.engineOwnerUserId, 'u-b');
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);

      // Pintu paralel basi: retry/bootstrap user lama yang tiba
      // sesudah ganti akun tidak boleh mengikat sesi kembali ke
      // user lama atau mengarantina engine akun aktif.
      await svc.tryBootstrapForCurrentUser(
        'u-a',
        force: true,
        dbPathOverride: '${tmp.path}/a.redb',
      );
      expect(svc.sessionUserId, 'u-b');
      expect(svc.isEngineReadyFor('u-b'), isTrue);
      expect(svc.engineOwnerUserId, 'u-b');
      expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
    },
  );

  test('c4_bind_null_saat_init_in_flight_menggugurkan_job_lama', () async {
    final bridge = _Bridge();
    final tmp = await _tmp();
    final svc = _svc(bridge);
    var currentAuth = 'u-c';
    svc.sessionEligibilityGuard = (uid) => uid == currentAuth;

    final gate = Completer<void>();
    bridge.initGate = gate;
    final bootstrap = svc.tryBootstrapForCurrentUser(
      'u-c',
      force: true,
      dbPathOverride: '${tmp.path}/c.redb',
    );
    await _waitInitStarted(bridge);

    currentAuth = '';
    svc.bindActiveSessionUser(null);
    expect(svc.sessionUserId, isNull);
    expect(svc.bootstrapStateNotifier.value.isRunning, isFalse);
    expect(svc.hasLiveBootstrapJobForTest, isFalse);

    gate.complete();
    await bootstrap.timeout(const Duration(seconds: 2));
    expect(svc.isEngineReady, isFalse);
    expect(svc.engineOwnerUserId, isNull);
    expect(svc.bootstrapStateNotifier.value.isReady, isFalse);
    expect(bridge.closedHandleIds, contains(BigInt.one));
  });

  test('c4_bind_user_sama_saat_init_in_flight_tidak_membatalkan', () async {
    final bridge = _Bridge();
    final tmp = await _tmp();
    final svc = _svc(bridge);
    svc.sessionEligibilityGuard = (uid) => uid == 'u-d';

    final gate = Completer<void>();
    bridge.initGate = gate;
    final bootstrap = svc.tryBootstrapForCurrentUser(
      'u-d',
      force: true,
      dbPathOverride: '${tmp.path}/d.redb',
    );
    await _waitInitStarted(bridge);
    // Pintu paralel yang mengikat user yang sama (auth listener,
    // kirim-cek-pemilik) tidak boleh menggugurkan job hidup.
    svc.bindActiveSessionUser('u-d');
    svc.bindActiveSessionUser(' u-d ');
    expect(svc.bootstrapStateNotifier.value.isRunning, isTrue);
    expect(svc.hasLiveBootstrapJobForTest, isTrue);

    gate.complete();
    await bootstrap.timeout(const Duration(seconds: 2));
    expect(svc.isEngineReadyFor('u-d'), isTrue);
    expect(svc.bootstrapStateNotifier.value.isReady, isTrue);
  });

  test(
    'c4_ensure_initialized_langsung_bind_ganti_akun_handle_tidak_terpasang',
    () async {
      final bridge = _Bridge();
      final tmp = await _tmp();
      final svc = _svc(bridge);
      svc.sessionEligibilityGuard = (_) => true;

      final gate = Completer<void>();
      bridge.initGate = gate;
      final init = svc.ensureInitialized(
        userId: 'u-e',
        dbPath: '${tmp.path}/e.redb',
      );
      await _waitInitStarted(bridge);
      svc.bindActiveSessionUser('u-f');
      gate.complete();
      await init.timeout(const Duration(seconds: 2));

      expect(svc.engineOwnerUserId, isNull);
      expect(svc.isEngineReadyFor('u-e'), isFalse);
      expect(svc.isEngineReadyFor('u-f'), isFalse);
      expect(bridge.closedHandleIds, contains(BigInt.one));
      expect(svc.retiredHandleIdsForTest, isEmpty);
    },
  );

  test('c6_semua_pintu_guest_menghormati_prepare_session_false', () {
    // Penjaga struktural pintu navigasi: layar penuh tidak dapat
    // dipompa tanpa harness auth/PIN utuh, jadi yang dikunci di sini
    // adalah tidak ada pintu guest yang mengabaikan hasil false.
    String src(String path) => File(path).readAsStringSync();

    final splash = src('lib/features/auth/screens/splash_screen.dart');
    final pin = src('lib/features/auth/screens/pin_screen.dart');
    final gate = src(
      'lib/features/auth/screens/guest_pin_setup_gate_screen.dart',
    );
    final app = src('lib/app.dart');

    // Setiap pemanggilan prepareSession yang dapat decoy/guest wajib
    // menangkap hasilnya, bukan await telanjang.
    for (final (name, content) in [
      ('splash', splash),
      ('pin', pin),
      ('guest_gate', gate),
    ]) {
      final calls = 'MasterSessionBootstrap.prepareSession('
          .allMatches(content)
          .length;
      final captured = RegExp(
        r'TeardownConfirmed\s*=\s*await\s+MasterSessionBootstrap\.prepareSession\(',
      ).allMatches(content).length;
      expect(
        captured,
        calls,
        reason: '$name: hasil prepareSession tidak boleh diabaikan',
      );
    }
    // Pintu guest splash + pin + gate memblokir navigasi saat false.
    expect(splash, contains('guestTeardownConfirmed'));
    expect(pin, contains('sessionTeardownConfirmed'));
    expect(gate, contains('sessionTeardownConfirmed'));

    // Resume guest: teardown unawaited wajib catchError seperti
    // jalur konektivitas, bukan unhandled async error.
    final resumeGuest = app.substring(app.indexOf('AppLifecycleState.resumed'));
    final guestTeardown = resumeGuest.substring(
      resumeGuest.indexOf('isGuest && v2.isEngineReady'),
    );
    expect(
      guestTeardown.substring(0, 600),
      contains('catchError'),
      reason: 'teardown guest saat resume wajib catchError',
    );
  });

  test('c5_rust_close_handle_tak_terdaftar_adalah_tertutup', () {
    // Spesifikasi eksekutabelnya tes Rust
    // `test_close_unknown_or_already_closed_handle_is_confirmed_closed`
    // di protocol_v2_api.rs; penjaga ini memastikan cabang
    // tak-terdaftar tidak kembali mengembalikan false yang dibaca
    // Dart sebagai belum terkonfirmasi (karantina + retry selamanya).
    final rust = File('rust/src/api/protocol_v2_api.rs').readAsStringSync();
    final closeFn = rust.substring(
      rust.indexOf('pub fn v2_close_engine'),
      rust.indexOf('pub fn v2_local_identity'),
    );
    expect(closeFn, contains('Sudah tidak terdaftar = sudah tertutup'));
    expect(
      rust,
      contains(
        'fn test_close_unknown_or_already_closed_handle_is_confirmed_closed',
      ),
    );
  });
}
