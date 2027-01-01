import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/data/models/sos_session_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/deep_link_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/password_change_alert_listener.dart';
import 'package:mekaar_chat/features/auth/screens/new_password_screen.dart';
import 'package:mekaar_chat/features/auth/screens/splash_screen.dart';
import 'package:mekaar_chat/features/sos/utils/sos_teardown_coordinator.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeSupabaseService extends Fake implements SupabaseService {
  final String? _uid;

  _FakeSupabaseService({String? uid}) : _uid = uid;

  @override
  String? get currentUserId => _uid;
}

class _MatrixAuthRepository extends Fake implements AuthRepository {
  bool deleteCalled = false;
  final String masterPin = '111111';
  final String duressPin = '222222';
  final String decoyPin = '333333';

  _MatrixAuthRepository();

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
  Future<bool> validatePIN(String pin) async => pin == masterPin;

  @override
  Future<bool> validateDecoyPIN(String pin) async => pin == decoyPin;

  @override
  Future<void> clearPinLockout() async {}

  @override
  Future<DateTime> getServerTime() async => DateTime.utc(2026, 12, 11, 1, 0, 0);

  @override
  Future<void> savePinLockout(int attempts, DateTime? lockedUntil) async {}

  @override
  Future<void> deleteAccount({required String password}) async {
    deleteCalled = true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Gelombang 5 Paket P2 — Recovery OTP Server & Klien (T-P2-1, T-P2-2, T-P2-10c)', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      SosTeardownCoordinator.instance.cancelNativeOverrideForTest = ({
        generation,
        cancelEpoch,
      }) async {};
    });
    tearDown(() {
      SosTeardownCoordinator.instance.resetForTest();
    });
    test('T-P2-1: Edge Function request-password-reset mendukung action verify di server tanpa membocorkan email/token', () {
      final efSrc = File(
        'supabase/functions/request-password-reset/index.ts',
      ).readAsStringSync();

      expect(RegExp(r'^#(?!\!)', multiLine: true).hasMatch(efSrc), isFalse);
      expect(efSrc, contains('action?: "request" | "verify"'));
      expect(efSrc, contains('const VERIFY_RATE_LIMIT_MAX = 10;'));
      expect(efSrc, contains('verifyClient.auth.verifyOtp('));
      expect(efSrc, contains('type: "recovery"'));
      expect(efSrc, contains('adminClient.auth.admin.updateUserById('));
      expect(efSrc, contains('adminClient.auth.admin.signOut('));
      expect(efSrc, contains('verifyClient.auth.signOut()'));
      expect(efSrc, contains('PASSWORD_CHANGED:\${crypto.randomUUID()}'));
      expect(efSrc, contains('status: 429'));
      // kegagalan OTP / username tidak ada memakai helper generik 401 + jitter
      expect(efSrc, contains('genericVerifyFailure'));
      expect(efSrc, contains('401'));
      expect(efSrc, isNot(contains('access_token:')));
      expect(efSrc, isNot(contains('refresh_token:')));
      expect(efSrc, isNot(contains('email: targetEmail')));
    });

    test('T-P2-2 & T-P2-10c: lib/ bebas resolve_login_email|resolveEmailFromUsername|verifyOTP & error mentah', () {
      final bannedPattern = RegExp(
        r'resolve_login_email|resolveEmailFromUsername|verifyOTP',
      );
      final dartFiles = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'));

      for (final file in dartFiles) {
        final content = file.readAsStringSync();
        expect(
          bannedPattern.hasMatch(content),
          isFalse,
          reason: '${file.path} masih mengandung simbol recovery terlarang',
        );
      }

      final forgotSrc = File(
        'lib/features/auth/screens/forgot_password_screen.dart',
      ).readAsStringSync();
      expect(forgotSrc, isNot(contains('_otpEmailController')));
      expect(forgotSrc, isNot(contains('_resolvedEmail')));
      expect(forgotSrc, isNot(contains('Masukkan alamat email akun')));
      expect(forgotSrc, isNot(contains(r'Gagal mengirim email reset: $e')));
      expect(
        forgotSrc,
        contains(
          'Jika akun terdaftar, link/kode pemulihan telah dikirim ke email Anda.',
        ),
      );
    });

    testWidgets(
      'T-P2-2 Widget NewPasswordScreen (sukses): signOut tepat 1x sebelum navigasi ke login',
      (tester) async {
        var signOutCount = 0;
        var navCount = 0;
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: NewPasswordScreen(
                key: const ValueKey('new_pwd_success'),
                onUpdatePassword: (_) async {},
                onSignOut: () async => signOutCount++,
                onNavigateToLogin: () => navCount++,
              ),
            ),
          ),
        );

        await tester.enterText(find.byType(TextFormField).at(0), 'RahasiaBaru123');
        await tester.enterText(find.byType(TextFormField).at(1), 'RahasiaBaru123');
        await tester.ensureVisible(find.text('Simpan Password Baru'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Simpan Password Baru'));
        await tester.pumpAndSettle();

        expect(signOutCount, equals(1));
        expect(navCount, equals(1));
      },
    );

    testWidgets(
      'T-P2-2 Widget NewPasswordScreen (gagal & Batalkan): gagal tidak signOut/navigasi, Batalkan nonaktif saat loading lalu signOut 1x & navigasi saat idle',
      (tester) async {
        var signOutCount = 0;
        var navCount = 0;
        final slowGate = Completer<void>();
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: NewPasswordScreen(
                key: const ValueKey('new_pwd_cancel'),
                onUpdatePassword: (_) => slowGate.future,
                onSignOut: () async => signOutCount++,
                onNavigateToLogin: () => navCount++,
              ),
            ),
          ),
        );

        await tester.enterText(find.byType(TextFormField).at(0), 'RahasiaBaru123');
        await tester.enterText(find.byType(TextFormField).at(1), 'RahasiaBaru123');
        await tester.ensureVisible(find.text('Simpan Password Baru'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Simpan Password Baru'));
        await tester.pump();

        // Saat loading berlangsung, tombol Batalkan harus nonaktif (onPressed == null)
        await tester.ensureVisible(find.widgetWithText(TextButton, 'Batalkan'));
        final cancelDuringLoad = tester.widget<TextButton>(
          find.widgetWithText(TextButton, 'Batalkan'),
        );
        expect(cancelDuringLoad.onPressed, isNull);

        // Selesaikan pembaruan dengan error agar kembali idle -> sesi tetap dipertahankan
        slowGate.completeError(Exception('update gagal'));
        await tester.pumpAndSettle();
        expect(signOutCount, equals(0));
        expect(navCount, equals(0));

        // Biarkan snackbar error menutup agar tidak menutupi tombol Batalkan
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();

        // Sekarang tombol Batalkan aktif dan saat ditekan men-signOut 1x & navigasi 1x
        await tester.ensureVisible(find.widgetWithText(TextButton, 'Batalkan'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(TextButton, 'Batalkan'));
        await tester.pumpAndSettle();
        expect(signOutCount, equals(1));
        expect(navCount, equals(1));
      },
    );
  });

  group('Gelombang 5 Paket P2 — Peristiwa Keamanan & Suspensi Fail-Closed (T-P2-3, T-P2-8)', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      SosTeardownCoordinator.instance.cancelNativeOverrideForTest = ({
        generation,
        cancelEpoch,
      }) async {};
    });
    tearDown(() {
      SosTeardownCoordinator.instance.resetForTest();
    });
    test(
      'alert keamanan tidak berulang pada update profil biasa sesudah ganti kata sandi',
      () async {
        var alertCount = 0;
        final listener = PasswordChangeAlertListener.forTest(
          triggerSecurityAlertOverride: () async => alertCount++,
        );

        // 1. Ganti kata sandi pertama (marker unik m1) -> memicu alert ke-1
        await listener.processProfileUpdate(
          oldRecord: {'last_security_event': null},
          newRecord: {'last_security_event': 'PASSWORD_CHANGED:m1', 'updated_at': '2026-12-11T01:00:00Z'},
        );
        expect(alertCount, equals(1));

        // 2. UPDATE profil biasa >5 detik sesudah ganti kata sandi (#1) dengan marker masih m1 -> tidak memicu
        await listener.processProfileUpdate(
          oldRecord: {'last_security_event': 'PASSWORD_CHANGED:m1'},
          newRecord: {'last_security_event': 'PASSWORD_CHANGED:m1', 'bio': 'baru 1', 'updated_at': '2026-12-11T01:00:10Z'},
        );
        // Meskipun oldRecord tidak memuat kolom (REPLICA IDENTITY DEFAULT), marker sama tetap diblokir
        await listener.processProfileUpdate(
          oldRecord: {'id': 'u1'},
          newRecord: {'last_security_event': 'PASSWORD_CHANGED:m1', 'bio': 'baru 2', 'updated_at': '2026-12-11T01:05:00Z'},
        );
        expect(alertCount, equals(1));

        // 3. Ganti kata sandi kedua (marker unik m2) -> memicu alert ke-2
        await listener.processProfileUpdate(
          oldRecord: {'last_security_event': 'PASSWORD_CHANGED:m1'},
          newRecord: {'last_security_event': 'PASSWORD_CHANGED:m2', 'updated_at': '2026-12-11T01:06:00Z'},
        );
        expect(alertCount, equals(2));

        listener.dispose();
      },
    );

    test('T-P2-8: Error cek SOS ber-retry terbatas lalu fail-closed & memanggil local signOut', () async {
      var sosCalls = 0;
      var localSignOutCalls = 0;
      var navigatedCount = 0;

      final listener = PasswordChangeAlertListener.forTest(
        getActiveSosOverride: () async {
          sosCalls++;
          throw Exception('network timeout');
        },
        localSignOutOverride: () async => localSignOutCalls++,
        navigateSuspendedOverride: (_, _) => navigatedCount++,
      );

      await listener.processProfileUpdate(
        oldRecord: {},
        newRecord: {'is_suspended': true, 'suspension_reason': 'Pelanggaran'},
      );

      expect(sosCalls, equals(3));
      expect(localSignOutCalls, equals(1));
      expect(navigatedCount, equals(1));

      listener.dispose();
    });

    test('T-P2-8 Interleaving: suspend tiba saat SOS aktif -> ditunda, begitu SOS selesai langsung ditegakkan + signOut', () async {
      var sosActive = true;
      var localSignOutCalls = 0;
      var navigatedCount = 0;

      final listener = PasswordChangeAlertListener.forTest(
        getActiveSosOverride: () async => sosActive
            ? SOSSession(
                id: 'sos-1',
                userId: 'u1',
                startedAt: DateTime.utc(2026, 12, 11, 1, 0, 0),
                createdAt: DateTime.utc(2026, 12, 11, 1, 0, 0),
                status: 'active',
              )
            : null,
        localSignOutOverride: () async => localSignOutCalls++,
        navigateSuspendedOverride: (_, _) => navigatedCount++,
        sosRecheckInterval: const Duration(milliseconds: 20),
      );

      await listener.processProfileUpdate(
        oldRecord: {},
        newRecord: {'is_suspended': true, 'suspension_reason': 'Audit'},
      );

      // Selama SOS aktif, tidak di-signOut & tidak dinavigasi
      expect(localSignOutCalls, equals(0));
      expect(navigatedCount, equals(0));

      // SOS berakhir -> timer recheck berkala langsung mengeksekusi suspensi
      sosActive = false;
      await Future.delayed(const Duration(milliseconds: 90));

      expect(localSignOutCalls, equals(1));
      expect(navigatedCount, equals(1));

      listener.dispose();
    });
  });

  group('Gelombang 5 Paket P2 — Legacy PIN Allowlist & Isolasi Vault Per-UID (T-P2-4, T-P2-5)', () {
    test(
      'login pertama sesudah upgrade oleh akun berbeda tidak mewarisi PIN legacy',
      () async {
        // Matriks pemilik legacy: {sama, beda, belum tercatat}
        // Kasus 1: belum tercatat (last_local_auth_user_id null/kosong)
        FlutterSecureStorage.setMockInitialValues({'pin_hash': 'salt123:deadbeef'});
        SharedPreferences.setMockInitialValues({'has_pin_set': true});

        final repoUserBaru = AuthRepository(_FakeSupabaseService(uid: 'user_baru'));
        expect(await repoUserBaru.isPINSet(), isFalse);
        expect(await repoUserBaru.validatePIN('123456'), isFalse);

        // Kasus 2: pemilik berbeda (last_local_auth_user_id == 'user_lama')
        FlutterSecureStorage.setMockInitialValues({'pin_hash': 'salt123:deadbeef'});
        SharedPreferences.setMockInitialValues({
          'has_pin_set': true,
          'last_local_auth_user_id': 'user_lama',
        });
        expect(await repoUserBaru.isPINSet(), isFalse);

        // Kasus 3: pemilik sama (last_local_auth_user_id == 'user_lama') -> tetap diterima
        final repoUserLama = AuthRepository(_FakeSupabaseService(uid: 'user_lama'));
        expect(await repoUserLama.isPINSet(), isTrue);
      },
    );

    test('T-P2-5: Scope per-UID memisahkan berkas DB dan direktori .aegis untuk akun A & akun B', () {
      final dbA = LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uid-alpha');
      final dbB = LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uid-beta');
      expect(dbA, equals('mekaar_vault_uid-alpha.db'));
      expect(dbB, equals('mekaar_vault_uid-beta.db'));
      expect(dbA, isNot(equals(dbB)));

      // Pastikan akun A kembali -> nama file DB & direktori A tetap sama/utuh
      final dbAReturn = LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uid-alpha');
      expect(dbAReturn, equals(dbA));

      final dirA = LocalVaultDatabase.scopedVaultFilesPath('/app_docs', VaultSpace.master, 'uid-alpha');
      final dirB = LocalVaultDatabase.scopedVaultFilesPath('/app_docs', VaultSpace.master, 'uid-beta');
      expect(dirA, equals('/app_docs/vault_files/uid-alpha/master'));
      expect(dirB, equals('/app_docs/vault_files/uid-beta/master'));
      expect(dirA, isNot(equals(dirB)));
    });
  });

  group('Gelombang 5 Paket P2 — Deep Link Mode Gate, Config Auth & Splash 2FA (T-P2-6, T-P2-7, T-P2-9)', () {
    test('T-P2-6: Matriks gerbang mode recovery {master, tamu, duress, vault terkunci, panggilan} x {cold, warm} + dedup URI persis', () {
      // Master siap -> navigateNow
      expect(
        DeepLinkService.evaluateRecoveryNavigation(
          isDuress: false,
          isGuestOrDecoy: false,
          isVaultLocked: false,
          isCallActive: false,
          isNavigatorReady: true,
          alreadyOnNewPassword: false,
        ),
        equals(RecoveryGateDecision.navigateNow),
      );
      // Guest/Decoy (Fase 4: tidak dibuang diam-diam, sama dengan Master) & Duress -> rejectSilent
      expect(
        DeepLinkService.evaluateRecoveryNavigation(
          isDuress: false,
          isGuestOrDecoy: true,
          isVaultLocked: false,
          isCallActive: false,
          isNavigatorReady: true,
          alreadyOnNewPassword: false,
        ),
        equals(RecoveryGateDecision.navigateNow),
      );
      expect(
        DeepLinkService.evaluateRecoveryNavigation(
          isDuress: true,
          isGuestOrDecoy: false,
          isVaultLocked: false,
          isCallActive: false,
          isNavigatorReady: true,
          alreadyOnNewPassword: false,
        ),
        equals(RecoveryGateDecision.rejectSilent),
      );
      // Vault terkunci & Panggilan aktif -> queuePending
      expect(
        DeepLinkService.evaluateRecoveryNavigation(
          isDuress: false,
          isGuestOrDecoy: false,
          isVaultLocked: true,
          isCallActive: false,
          isNavigatorReady: true,
          alreadyOnNewPassword: false,
        ),
        equals(RecoveryGateDecision.queuePending),
      );
      expect(
        DeepLinkService.evaluateRecoveryNavigation(
          isDuress: false,
          isGuestOrDecoy: false,
          isVaultLocked: false,
          isCallActive: true,
          isNavigatorReady: true,
          alreadyOnNewPassword: false,
        ),
        equals(RecoveryGateDecision.queuePending),
      );

      // Dedup memakai URI persis: dua tautan berbeda < 3 detik keduanya lolos, tautan identik didedup
      final t0 = DateTime.utc(2026, 12, 11, 2, 0, 0);
      expect(
        DeepLinkService.isDuplicateUriForTest('mekaarchat://reset-password?code=tokenA', t0),
        isFalse,
      );
      expect(
        DeepLinkService.isDuplicateUriForTest('mekaarchat://reset-password?code=tokenA', t0.add(const Duration(seconds: 1))),
        isTrue,
      );
      expect(
        DeepLinkService.isDuplicateUriForTest('mekaarchat://reset-password?code=tokenB', t0.add(const Duration(seconds: 2))),
        isFalse,
      );
    });

    test('T-P2-7: Template email recovery & dokumentasi konfigurasi hosted tersedia di repo', () {
      final tmpl = File('supabase/templates/recovery.html').readAsStringSync();
      expect(tmpl, contains('{{ .ConfirmationURL }}'));
      expect(tmpl, contains('{{ .Token }}'));

      final configToml = File('supabase/config.toml').readAsStringSync();
      expect(configToml, contains('[auth.email.template.recovery]'));
      expect(configToml, contains('./supabase/templates/recovery.html'));
      expect(configToml, contains('SUPABASE_AUTH_CONFIG.md'));

      final doc = File('docs/SUPABASE_AUTH_CONFIG.md').readAsStringSync();
      expect(doc, contains('mekaarchat://reset-password'));
      expect(doc, contains('127.0.0.1:3000'));
    });

    test('T-P2-9: Splash tidak melewati 2FA saat fallback cache menyetel twoFaEnabled=true tanpa twoFaSecret', () {
      expect(
        SplashScreen.shouldBlockForMissing2faSecret(
          twoFaEnabled: true,
          twoFaSecret: null,
          is2faVerified: false,
        ),
        isTrue,
      );
      expect(
        SplashScreen.shouldBlockForMissing2faSecret(
          twoFaEnabled: true,
          twoFaSecret: '',
          is2faVerified: false,
        ),
        isTrue,
      );
      expect(
        SplashScreen.shouldBlockForMissing2faSecret(
          twoFaEnabled: false,
          twoFaSecret: null,
          is2faVerified: false,
        ),
        isFalse,
      );
    });
  });

  group('Gelombang 5 Paket P2 — Sisa Kecil (T-P2-10a & T-P2-10b)', () {
    test('T-P2-10a: Klien tidak memanggil RPC purge_expired_messages', () {
      final chatRepoSrc = File('lib/data/repositories/chat_repository.dart').readAsStringSync();
      expect(chatRepoSrc, isNot(contains('purge_expired_messages')));
    });

    test('T-P2-10b: Matriks mode sesi x PIN x jalur hapus akun HA-02 ketat & error PIN non-master identik PIN salah', () async {
      final modes = [
        AuthUnlockMode.master,
        AuthUnlockMode.decoy,
      ];
      final pins = ['111111', '222222', '333333', '999999'];

      for (final mode in modes) {
        final repo = _MatrixAuthRepository();
        final notifier = AuthNotifier(repo);
        await notifier.initializationComplete;
        notifier.state = AuthState(
          isLoading: false,
          isPinSet: true,
          unlockMode: mode,
        );

        // Jalur 1: deleteAccount() langsung -> hanya master yang diizinkan
        if (mode == AuthUnlockMode.master) {
          await notifier.deleteAccount(password: 'Secret123!');
          expect(repo.deleteCalled, isTrue);
        } else {
          await expectLater(
            notifier.deleteAccount(password: 'Secret123!'),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                'Hapus akun hanya dari sesi master',
              ),
            ),
          );
          expect(repo.deleteCalled, isFalse);
        }

        // Jalur 2: Gerbang verifikasi PIN aktif -> pada sesi master hanya masterPin yang lolos;
        // decoyPin & PIN salah sama-sama gagal dengan hasil identik (false)
        repo.deleteCalled = false;
        for (final pin in pins) {
          final verified = await notifier.verifyActiveSessionPin(pin);
          if (mode == AuthUnlockMode.master) {
            expect(verified, equals(pin == '111111'));
          } else {
            expect(verified, equals(pin == '333333'));
          }
        }

        notifier.dispose();
      }
    });
  });
}
