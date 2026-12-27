import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:mekaar_chat/core/constants/strings.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/screens/account_suspended_screen.dart';

class _FakeSupabaseService extends Fake implements SupabaseService {
  final String? _uid;
  _FakeSupabaseService([this._uid = 'uid-b2-suspended']);

  @override
  String? get currentUserId => _uid;

  @override
  User? get currentUser => null;
}

class _GateAuthNotifier extends AuthNotifier {
  final AuthRepository _repo;

  _GateAuthNotifier(this._repo, AuthState initial) : super(_repo) {
    state = initial;
  }

  @override
  Future<SuspendedPinGateDecision> evaluateSuspendedDeletePinGate({
    String? userId,
    bool? serverHasPin,
    bool serverHasPinIsFresh = false,
  }) {
    return _repo.evaluateSuspendedDeletePinGate(
      userId: userId,
      serverHasPin: serverHasPin,
      serverHasPinIsFresh: serverHasPinIsFresh,
    );
  }

  @override
  Future<bool> verifyActiveSessionPin(String pin, {String? userId}) async {
    // Membaca hash langsung dari secure storage tanpa menyentuh SharedPreferences cache
    const storage = FlutterSecureStorage();
    final key = userId != null && userId.isNotEmpty
        ? 'pin_hash_$userId'
        : 'pin_hash_uid-b2-suspended';
    final stored = await storage.read(key: key);
    return stored != null && stored == 'salt:$pin';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const uid = 'uid-b2-suspended';

  group('B-2: Gerbang PIN Fail-Closed Hapus Akun Tersuspensi', () {
    test(
      'cache has_pin false basi tidak melewati PIN master hapus tersuspensi + contoh tandingan perilaku lama',
      () async {
        // Fixture: cache has_pin_set bernilai false (basi), namun pin_hash ada di secure storage.
        SharedPreferences.setMockInitialValues({
          'has_pin_set_$uid': false,
          'has_pin_set': false,
        });
        FlutterSecureStorage.setMockInitialValues({
          'pin_hash_$uid': 'salt:valid_hash_master',
        });

        final authRepo = AuthRepository(_FakeSupabaseService());

        // Contoh tandingan perilaku lama: non-fail-closed masih tertipu cache false.
        expect(
          await authRepo.isPinSetForUser(userId: uid, failClosed: false),
          isFalse,
        );

        // Varian fail-closed dan gerbang B-2 wajib mewajibkan PIN Master.
        expect(
          await authRepo.isPinSetForUser(userId: uid, failClosed: true),
          isTrue,
        );
        expect(
          await authRepo.evaluateSuspendedDeletePinGate(
            userId: uid,
            serverHasPin: false,
          ),
          SuspendedPinGateDecision.requireMasterPin,
        );
      },
    );

    test(
      'Matriks lengkap {cache true/false/hilang} x {hash ada/tidak} x {hasPin server true/false/null} x {segar/basi} sesuai B-2 & T-7',
      () async {
        final authRepo = AuthRepository(_FakeSupabaseService());

        for (final cacheState in ['true', 'false', 'missing']) {
          for (final hashPresent in [true, false]) {
            for (final serverHasPin in [true, false, null]) {
              for (final isFresh in [false, true]) {
                final prefsMap = <String, Object>{};
                if (cacheState == 'true') {
                  prefsMap['has_pin_set_$uid'] = true;
                  prefsMap['has_pin_set'] = true;
                } else if (cacheState == 'false') {
                  prefsMap['has_pin_set_$uid'] = false;
                  prefsMap['has_pin_set'] = false;
                }
                SharedPreferences.setMockInitialValues(prefsMap);
                FlutterSecureStorage.setMockInitialValues(
                  hashPresent ? {'pin_hash_$uid': 'salt:hash_ok'} : {},
                );

                final decision = await authRepo.evaluateSuspendedDeletePinGate(
                  userId: uid,
                  serverHasPin: serverHasPin,
                  serverHasPinIsFresh: isFresh,
                );

                if (hashPresent) {
                  expect(
                    decision,
                    SuspendedPinGateDecision.requireMasterPin,
                    reason:
                        '(a) cache=$cacheState hash=true server=$serverHasPin fresh=$isFresh',
                  );
                } else if (serverHasPin == true) {
                  expect(
                    decision,
                    SuspendedPinGateDecision.blockMissingLocalPin,
                    reason:
                        '(b) cache=$cacheState hash=false server=true fresh=$isFresh',
                  );
                } else if (serverHasPin == false && isFresh) {
                  expect(
                    decision,
                    SuspendedPinGateDecision.allowPasswordOrGoogleOnly,
                    reason:
                        '(c) cache=$cacheState hash=false server=false fresh=true',
                  );
                } else {
                  expect(
                    decision,
                    SuspendedPinGateDecision.blockVerificationError,
                    reason:
                        'fail-closed T-7 cache=$cacheState hash=false server=$serverHasPin fresh=$isFresh',
                  );
                }
              }
            }
          }
        }
      },
    );

    testWidgets(
      'Widget (a) + Interleaving "cache dibersihkan di tengah sheet PIN": cache false basi tetap membuka sheet PIN & memverifikasi secure storage',
      (tester) async {
        const sqlCipherChannel = MethodChannel('com.davidmartos96.sqflite_sqlcipher');
        const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
        final tempDir = Directory.systemTemp.createTempSync('mekaar_b2_test_');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(sqlCipherChannel, (call) async {
          switch (call.method) {
            case 'getDatabasesPath':
              return tempDir.path;
            case 'openDatabase':
              return 1;
            case 'query':
              return <Map<String, Object?>>[];
            case 'execute':
            case 'closeDatabase':
              return null;
            default:
              return null;
          }
        });
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, (call) async {
          return tempDir.path;
        });
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(sqlCipherChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathProviderChannel, null);
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        tester.view.physicalSize = const Size(900, 1600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        SharedPreferences.setMockInitialValues({
          'has_pin_set_$uid': false,
          'has_pin_set': false,
        });
        FlutterSecureStorage.setMockInitialValues({
          'pin_hash_$uid': 'salt:135790',
        });
        final authRepo = AuthRepository(_FakeSupabaseService());
        final prefs = await SharedPreferences.getInstance();

        final notifier = _GateAuthNotifier(
          authRepo,
          AuthState(
            isLoading: false,
            unlockMode: AuthUnlockMode.master,
            profile: Profile(
              id: uid,
              username: 'b2user',
              email: 'b2@mekaar.test',
              pinHash: '',
              hasPin: true,
              isSuspended: true,
              createdAt: DateTime.utc(2026, 1, 1),
              updatedAt: DateTime.utc(2026, 1, 1),
            ),
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => notifier),
            ],
            child: const MaterialApp(
              home: AccountSuspendedScreen(
                userId: uid,
                email: 'b2@mekaar.test',
                serverHasPin: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text(MekaarCopy.deleteAccountTitle));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lanjutkan'));
        await tester.pumpAndSettle();

        // Sheet PIN Master wajib terbuka, tidak lompat ke prompt kata sandi
        expect(find.text(MekaarCopy.deleteAccountPinTitle), findsOneWidget);
        expect(find.text(MekaarCopy.deleteAccountPasswordTitle), findsNothing);

        // Interleaving: bersihkan seluruh cache SharedPreferences di tengah sheet PIN
        await prefs.clear();
        await tester.pump();

        // PIN salah tetap ditolak
        for (final digit in ['0', '0', '0', '0', '0', '0']) {
          await tester.tap(find.text(digit).last);
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump();
        expect(find.text(MekaarCopy.deleteAccountPinTitle), findsOneWidget);
        expect(find.text('PIN salah. Silakan coba lagi.'), findsOneWidget);
        expect(find.text(MekaarCopy.deleteAccountPasswordTitle), findsNothing);

        // PIN benar melewati sheet dan lanjut ke konfirmasi kata sandi
        for (final digit in ['1', '3', '5', '7', '9', '0']) {
          await tester.tap(find.text(digit).last);
          await tester.pump();
        }
        for (var attempt = 0; attempt < 30; attempt++) {
          if (find
              .text(MekaarCopy.deleteAccountPasswordTitle)
              .evaluate()
              .isNotEmpty) {
            break;
          }
          await tester.runAsync(
            () => Future.delayed(const Duration(milliseconds: 300)),
          );
          await tester.pump(const Duration(milliseconds: 250));
        }
        expect(find.text(MekaarCopy.deleteAccountPasswordTitle), findsOneWidget);
      },
    );

    testWidgets(
      'Widget (b): perangkat baru (hash nihil, serverHasPin true) diblokir jujur tanpa turun ke kata sandi',
      (tester) async {
        tester.view.physicalSize = const Size(900, 1600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        SharedPreferences.setMockInitialValues({'has_pin_set_$uid': false});
        FlutterSecureStorage.setMockInitialValues({});
        final authRepo = AuthRepository(_FakeSupabaseService());
        final notifier = _GateAuthNotifier(
          authRepo,
          AuthState(isLoading: false, unlockMode: AuthUnlockMode.master),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => notifier),
            ],
            child: const MaterialApp(
              home: AccountSuspendedScreen(
                userId: uid,
                email: 'b2@mekaar.test',
                serverHasPin: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text(MekaarCopy.deleteAccountTitle));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lanjutkan'));
        await tester.pumpAndSettle();

        expect(find.text('PIN Master Diperlukan'), findsOneWidget);
        expect(find.textContaining('perangkat ber-PIN Master terdaftar'), findsOneWidget);
        expect(find.text(MekaarCopy.deleteAccountPasswordTitle), findsNothing);
      },
    );

    testWidgets(
      'Widget (c): tanpa PIN di server maupun lokal (serverHasPin false, hash nihil) sah lanjut ke kata sandi',
      (tester) async {
        tester.view.physicalSize = const Size(900, 1600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        SharedPreferences.setMockInitialValues({'has_pin_set_$uid': false});
        FlutterSecureStorage.setMockInitialValues({});
        final authRepo = AuthRepository(_FakeSupabaseService());
        final notifier = _GateAuthNotifier(
          authRepo,
          AuthState(isLoading: false, unlockMode: AuthUnlockMode.master),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => notifier),
            ],
            child: const MaterialApp(
              home: AccountSuspendedScreen(
                userId: uid,
                email: 'b2@mekaar.test',
                serverHasPin: false,
                serverHasPinIsFresh: true,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text(MekaarCopy.deleteAccountTitle));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lanjutkan'));
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.text(MekaarCopy.deleteAccountPinTitle), findsNothing);
        expect(find.text(MekaarCopy.deleteAccountPasswordTitle), findsOneWidget);
      },
    );

    testWidgets(
      'Widget (c-basi): serverHasPin=false basi tanpa bacaan segar (serverHasPinIsFresh=false) gagal-tutup memblokir',
      (tester) async {
        tester.view.physicalSize = const Size(900, 1600);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        SharedPreferences.setMockInitialValues({'has_pin_set_$uid': false});
        FlutterSecureStorage.setMockInitialValues({});
        final authRepo = AuthRepository(_FakeSupabaseService());
        final notifier = _GateAuthNotifier(
          authRepo,
          AuthState(isLoading: false, unlockMode: AuthUnlockMode.master),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => notifier),
            ],
            child: const MaterialApp(
              home: AccountSuspendedScreen(
                userId: uid,
                email: 'b2@mekaar.test',
                serverHasPin: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text(MekaarCopy.deleteAccountTitle));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lanjutkan'));
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          find.textContaining('Gagal memverifikasi PIN Master'),
          findsOneWidget,
        );
        expect(find.text(MekaarCopy.deleteAccountPasswordTitle), findsNothing);
      },
    );

    testWidgets(
      'cache hasPin=false basi + hash lokal ada ⇒ sheet PIN tetap wajib',
      (tester) async {
        const sqlCipherChannel = MethodChannel('com.davidmartos96.sqflite_sqlcipher');
        const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
        final tempDir = Directory.systemTemp.createTempSync('mekaar_t7_cache_');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(sqlCipherChannel, (call) async => null);
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathProviderChannel, (call) async => tempDir.path);
        addTearDown(() {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(sqlCipherChannel, null);
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(pathProviderChannel, null);
          if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
        });

        SharedPreferences.setMockInitialValues({'has_pin_set_$uid': false});
        FlutterSecureStorage.setMockInitialValues({
          'pin_hash_$uid': 'salt:123456',
        });
        final authRepo = AuthRepository(_FakeSupabaseService());
        final notifier = _GateAuthNotifier(
          authRepo,
          AuthState(isLoading: false, unlockMode: AuthUnlockMode.master),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((_) => notifier),
            ],
            child: const MaterialApp(
              home: AccountSuspendedScreen(
                userId: uid,
                email: 'b2@mekaar.test',
                serverHasPin: false,
                serverHasPinIsFresh: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text(MekaarCopy.deleteAccountTitle));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Lanjutkan'));
        await tester.pumpAndSettle();

        expect(find.text(MekaarCopy.deleteAccountPinTitle), findsOneWidget);
        expect(find.text(MekaarCopy.deleteAccountPasswordTitle), findsNothing);
      },
    );

    test(
      'resetPIN sesi B atas material A ditolak & nol penghapusan (termasuk wipe unscoped)',
      () async {
        SharedPreferences.setMockInitialValues({
          'last_local_auth_user_id': 'uid-a',
          'has_pin_set': true,
          'has_pin_set_uid-a': true,
        });
        FlutterSecureStorage.setMockInitialValues({
          'pin_hash': 'salt:pin_a_unscoped',
          'duress_pin_hash': 'salt:duress_a_unscoped',
          'pin_hash_uid-a': 'salt:pin_a_scoped',
        });

        final repoB = AuthRepository(_FakeSupabaseService('uid-b'));

        await expectLater(
          repoB.resetPIN(),
          throwsA(isA<StateError>()),
        );
        await expectLater(
          repoB.resetPIN(targetUserId: 'uid-a'),
          throwsA(isA<StateError>()),
        );

        const storage = FlutterSecureStorage();
        expect(await storage.read(key: 'pin_hash'), 'salt:pin_a_unscoped');
        expect(
          await storage.read(key: 'duress_pin_hash'),
          'salt:duress_a_unscoped',
        );
        expect(await storage.read(key: 'pin_hash_uid-a'), 'salt:pin_a_scoped');

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('last_local_auth_user_id'), 'uid-a');
        expect(prefs.getBool('has_pin_set'), isTrue);

        // signOut sesi B juga tidak boleh menyentuh materi unscoped / scoped milik A.
        await repoB.signOut();
        expect(await storage.read(key: 'pin_hash'), 'salt:pin_a_unscoped');
        expect(await storage.read(key: 'pin_hash_uid-a'), 'salt:pin_a_scoped');
        expect(prefs.getBool('has_pin_set'), isTrue);

        // T-7(b): Meski last_local_auth_user_id sudah terisi uid-b akibat migrasi tertahan
        // (`quarantined`/`pending`), resetPIN & signOut sesi B tetap gagal-tutup & nol penghapusan atas A.
        SharedPreferences.setMockInitialValues({
          'last_local_auth_user_id': 'uid-b',
          'legacy_vault_migration_status': 'quarantined',
          'has_pin_set': true,
          'legacy_quarantine__has_pin_set': true,
        });
        FlutterSecureStorage.setMockInitialValues({
          'pin_hash': 'salt:pin_a_unscoped',
          'legacy_quarantine__pin_hash': 'salt:pin_a_quarantined',
        });
        await expectLater(repoB.resetPIN(), throwsA(isA<StateError>()));
        await repoB.signOut();
        expect(await storage.read(key: 'pin_hash'), 'salt:pin_a_unscoped');
        expect(
          await storage.read(key: 'legacy_quarantine__pin_hash'),
          'salt:pin_a_quarantined',
        );
        final prefsQuar = await SharedPreferences.getInstance();
        expect(prefsQuar.getBool('has_pin_set'), isTrue);

        // Struktur splash & alert listener mengirim flag serverHasPinIsFresh
        final splashSrc = File('lib/features/auth/screens/splash_screen.dart')
            .readAsStringSync();
        expect(splashSrc, contains('allowCacheFallback: false'));
        expect(splashSrc, contains("'serverHasPinIsFresh': freshProfile != null"));

        final listenerSrc = File(
          'lib/features/auth/providers/password_change_alert_listener.dart',
        ).readAsStringSync();
        expect(listenerSrc, contains('allowCacheFallback: false'));
        expect(listenerSrc, contains("'serverHasPinIsFresh': serverHasPinIsFresh"));
      },
    );

    test(
      'Struktural: account_suspended_screen memakai evaluateSuspendedDeletePinGate dan tidak bercabang pada isPinSetForUser',
      () {
        final src = File(
          'lib/features/auth/screens/account_suspended_screen.dart',
        ).readAsStringSync();
        expect(src, contains('evaluateSuspendedDeletePinGate'));
        expect(src, isNot(contains('isPinSetForUser')));
      },
    );
  });
}
