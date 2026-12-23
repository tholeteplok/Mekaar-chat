import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/services/pin_verifier_service.dart';
import 'package:mekaar_chat/core/services/session_visibility_gate.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/auth/services/fase3_migration_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuthRepoForFase3 extends Fake implements AuthRepository {
  String? masterPin;
  String? guestPin;
  bool duressExisted;
  bool duressNoticePending = false;
  int attempts = 0;
  DateTime? lockedUntil;
  String savedUnlockMode = 'master';
  bool resetPinCalled = false;
  bool pinSetupInProgress = false;

  _FakeAuthRepoForFase3({
    this.masterPin,
    this.guestPin,
    this.duressExisted = false,
    String initialUnlockMode = 'master',
  }) : savedUnlockMode = initialUnlockMode;

  @override
  Future<bool> isPINSet() async => masterPin != null && masterPin!.isNotEmpty;

  @override
  Future<bool> isDecoyEnabled() async =>
      guestPin != null && guestPin!.isNotEmpty;

  @override
  Future<bool> validatePIN(String pin) async => pin == masterPin;

  @override
  Future<bool> validateDecoyPIN(String pin) async => pin == guestPin;

  @override
  Future<void> setPIN(String pin) async {
    masterPin = pin;
  }

  @override
  Future<void> setDecoyPIN(String pin) async {
    guestPin = pin;
  }

  @override
  Future<void> clearPinSetupInProgress() async {
    pinSetupInProgress = false;
  }

  @override
  Future<Map<String, dynamic>> getPinLockout() async => {
        'attempts': attempts,
        'lockedUntil': lockedUntil,
      };

  @override
  Future<void> savePinLockout(int newAttempts, DateTime? until) async {
    attempts = newAttempts;
    lockedUntil = until;
  }

  @override
  Future<void> clearPinLockout() async {
    attempts = 0;
    lockedUntil = null;
  }

  @override
  Future<DateTime> getServerTime() async => DateTime.now().toUtc();

  @override
  Future<void> saveUnlockMode(String mode) async {
    savedUnlockMode = mode == 'decoy' ? 'decoy' : 'master';
  }

  @override
  Future<String> getUnlockMode() async =>
      savedUnlockMode == 'decoy' ? 'decoy' : 'master';

  @override
  Future<bool> migrateAndDestroyDuressSlot({String? userId}) async {
    final had = duressExisted;
    if (savedUnlockMode == 'duress') {
      savedUnlockMode = 'master';
    }
    if (had) {
      duressExisted = false;
      duressNoticePending = true;
    }
    return had;
  }

  @override
  Future<bool> consumeDuressRemovedNotice({String? userId}) async {
    final v = duressNoticePending;
    duressNoticePending = false;
    return v;
  }

  @override
  Future<void> resetPIN({String? targetUserId}) async {
    resetPinCalled = true;
    masterPin = null;
    guestPin = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });

  group('Matriks Kebijakan PIN & Regresi Bernama Fase 3', () {
    test('Menolak seluruh pola PIN lemah dengan satu pesan generik', () {
      const weakPins = [
        '000000',
        '111111',
        '999999',
        '123456',
        '654321',
        '012345',
        '121212',
        '123123',
        '112233',
        '111222',
      ];
      for (final pin in weakPins) {
        expect(PinPolicyValidator.isWeakPin(pin), isTrue, reason: pin);
        expect(
          PinPolicyValidator.validateForRegistration(pin),
          PinPolicyValidator.genericRejectedMessage,
          reason: pin,
        );
      }
      expect(PinPolicyValidator.isWeakPin('258096'), isFalse);
      expect(PinPolicyValidator.validateForRegistration('258096'), isNull);
    });

    test('kolisi_pin_satu_pesan_generik_ber_lockout', () async {
      final repo = _FakeAuthRepoForFase3(
        masterPin: '258096',
        guestPin: '690852',
      );
      final verifier = LocalPinVerifierService(repo);

      // 1. Lemah, sama dengan PIN lama, dan kolisi sesi lain -> pesan identik
      final rWeak = await verifier.validateNewPinForActiveSession(
        newPin: '123456',
        isGuestSession: true,
      );
      final rSame = await verifier.validateNewPinForActiveSession(
        newPin: '690852',
        isGuestSession: true,
      );
      final rCollide = await verifier.validateNewPinForActiveSession(
        newPin: '258096',
        isGuestSession: true,
      );

      expect(rWeak.accepted, isFalse);
      expect(rSame.accepted, isFalse);
      expect(rCollide.accepted, isFalse);
      expect(rWeak.errorMessage, PinPolicyValidator.genericRejectedMessage);
      expect(rSame.errorMessage, PinPolicyValidator.genericRejectedMessage);
      expect(rCollide.errorMessage, PinPolicyValidator.genericRejectedMessage);

      // 2. Penolakan beruntun (total 5) memicu lockout bersama
      await verifier.validateNewPinForActiveSession(
        newPin: '258096',
        isGuestSession: true,
      );
      final rFifth = await verifier.validateNewPinForActiveSession(
        newPin: '258096',
        isGuestSession: true,
      );
      expect(rFifth.attempts, 5);
      expect(rFifth.lockedUntil, isNotNull);

      // 3. Upaya buka kunci memakai lockout bersama
      final authNotifier = AuthNotifier(repo);
      await authNotifier.initializationComplete;
      authNotifier.state = authNotifier.state.copyWith(
        pinAttempts: rFifth.attempts,
        pinLockedUntil: rFifth.lockedUntil,
      );
      expect(authNotifier.state.isPinLocked, isTrue);
      expect(await authNotifier.validatePIN('258096'), isFalse);
      authNotifier.dispose();
    });

    test('reset_guest_tidak_menyentuh_pin_master', () async {
      final tempDir = Directory.systemTemp.createTempSync('fase3_reset_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final repo = _FakeAuthRepoForFase3(
        masterPin: '258096',
        guestPin: '690852',
      );
      // Simulasi berkas vault guest & master di disk
      final dbDir = '${tempDir.path}/db';
      final docsDir = '${tempDir.path}/docs';
      Directory(dbDir).createSync(recursive: true);
      Directory('$docsDir/vault_files/uid_1/guest').createSync(recursive: true);
      Directory('$docsDir/vault_files/uid_1/master').createSync(recursive: true);
      File('$dbDir/mekaar_vault_guest_uid_1.db').writeAsStringSync('guest-db');
      File('$dbDir/mekaar_vault_uid_1.db').writeAsStringSync('master-db');
      File('$docsDir/vault_files/uid_1/guest/secret.aegis')
          .writeAsStringSync('g');
      File('$docsDir/vault_files/uid_1/master/secret.aegis')
          .writeAsStringSync('m');

      await LocalVaultDatabase.instance.wipeSpace(
        space: VaultSpace.guest,
        userId: 'uid_1',
        databasesDirPath: dbDir,
        appDocsDirPath: docsDir,
      );

      // Berkas vault guest musnah, berkas master utuh, PIN master utuh, resetPIN() tidak pernah dipanggil
      expect(File('$dbDir/mekaar_vault_guest_uid_1.db').existsSync(), isFalse);
      expect(
        Directory('$docsDir/vault_files/uid_1/guest').existsSync(),
        isFalse,
      );
      expect(File('$dbDir/mekaar_vault_uid_1.db').existsSync(), isTrue);
      expect(
        File('$docsDir/vault_files/uid_1/master/secret.aegis').existsSync(),
        isTrue,
      );
      expect(await repo.validatePIN('258096'), isTrue);
      expect(repo.resetPinCalled, isFalse);
    });

    test('auto_lock_tidak_bisa_dimatikan', () {
      expect(
        AutoLockTimeout.values.any((t) => t.keyName == 'off'),
        isFalse,
      );
      // Bawaan akun baru 1 menit
      final freshNotifier = AutoLockTimeoutNotifier();
      expect(freshNotifier.state, AutoLockTimeout.oneMinute);
      freshNotifier.dispose();
    });

    test('auto_lock_kustom_tidak_melebihi_30_menit', () async {
      SharedPreferences.setMockInitialValues({
        AutoLockTimeoutNotifier.prefKey: 'off',
        AutoLockTimeoutNotifier.customDurationSecondsKey: 86400,
      });
      final prefs = await SharedPreferences.getInstance();
      final notifier = AutoLockTimeoutNotifier(prefs);

      expect(notifier.state, AutoLockTimeout.custom);
      expect(notifier.enforcedDuration, const Duration(seconds: 1800));

      // Durasi 30 menit (1800s) diizinkan penuh
      await notifier.setCustomDuration(const Duration(minutes: 30));
      expect(notifier.enforcedDuration, const Duration(seconds: 1800));

      // Penulisan > 1800s di-clamp ke 1800s
      await notifier.setCustomDuration(const Duration(hours: 12));
      expect(notifier.enforcedDuration, const Duration(seconds: 1800));
      expect(prefs.getInt(AutoLockTimeoutNotifier.customDurationSecondsKey), 1800);
      notifier.dispose();
    });

    test('auto-lock menunda saat panggilan aktif lalu mengunci segera saat panggilan berakhir', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(autoLockControllerProvider);
      await ctrl.handleLifecycleEvent(
        AutoLockLifecycleEvent.callStarted,
        container: container,
      );
      ctrl.onAppPaused();
      await ctrl.handleLifecycleEvent(
        AutoLockLifecycleEvent.foregroundIdleExpired,
        container: container,
      );
      // Panggilan aktif tidak diputus, kunci ditunda
      expect(ctrl.isInActiveCall, isTrue);

      await ctrl.handleLifecycleEvent(
        AutoLockLifecycleEvent.callEnded,
        container: container,
      );
      expect(ctrl.isInActiveCall, isFalse);
      expect(ctrl.hasPendingLockAfterCall, isFalse);
    });

    test('sesi_duress_lama_tidak_mengunci_sesudah_pembaruan', () async {
      final repo = _FakeAuthRepoForFase3(
        masterPin: '258096',
        guestPin: '690852',
        duressExisted: true,
        initialUnlockMode: 'duress',
      );
      final prefs = await SharedPreferences.getInstance();
      final autoLockNotifier = AutoLockTimeoutNotifier(prefs);

      final outcome = await Fase3MigrationService.instance.runPostUnlockMigration(
        authRepo: repo,
        autoLockNotifier: autoLockNotifier,
        isGuestSession: false,
      );
      expect(outcome.duressRemovedNotice, isTrue);
      expect(await repo.getUnlockMode(), 'master');

      final notifier = AuthNotifier(repo);
      await notifier.initializationComplete;
      expect(notifier.state.unlockMode, AuthUnlockMode.master);

      // Kedua PIN master dan guest tetap sah dipakai masuk
      expect(await notifier.validatePIN('690852'), isTrue);
      expect(notifier.state.isGuestActive, isTrue);
      notifier.dispose();
      autoLockNotifier.dispose();
    });

    test('migrasi_hanya_master_penetapan_pin_kedua_sekali', () async {
      final repo = _FakeAuthRepoForFase3(
        masterPin: '111111', // PIN lemah lama tetap dipertahankan
        guestPin: null,
      );
      final prefs = await SharedPreferences.getInstance();
      final autoLockNotifier = AutoLockTimeoutNotifier(prefs);

      final outcome = await Fase3MigrationService.instance.runPostUnlockMigration(
        authRepo: repo,
        autoLockNotifier: autoLockNotifier,
        isGuestSession: false,
      );
      expect(outcome.group, LegacyMigrationGroup.masterOnly);
      expect(outcome.requiresSecondPinGate, isTrue);

      // Setelah PIN kedua ditetapkan, gerbang tidak muncul lagi
      await repo.setDecoyPIN('258096');
      final outcomeAfter =
          await Fase3MigrationService.instance.runPostUnlockMigration(
        authRepo: repo,
        autoLockNotifier: autoLockNotifier,
        isGuestSession: false,
      );
      expect(outcomeAfter.group, LegacyMigrationGroup.masterAndGuest);
      expect(outcomeAfter.requiresSecondPinGate, isFalse);
      autoLockNotifier.dispose();
    });

    test('panen_is_vaulted_kontak_vault_tetap_tersembunyi_di_guest', () async {
      final privateRepo = PrivateContactRepository();
      // Simulasikan sudah ada 1 kontak tersembunyi lokal sebelum panen
      await privateRepo.hideContact('u-local-vault');

      final harvested = await privateRepo.harvestCloudVaultFlags(
        userId: 'uid-harvest-1',
        cloudEntries: const [
          (contactUserId: 'u-cloud-vault', isVaulted: true, vaultSlot: 2),
          (contactUserId: 'u-public', isVaulted: false, vaultSlot: 1),
        ],
      );

      expect(harvested, contains('u-cloud-vault'));
      expect(await privateRepo.isVaultedHarvested('uid-harvest-1'), isTrue);

      final hidden = await privateRepo.getHiddenContactUserIds();
      final slots = await privateRepo.getContactVaultSlots();
      expect(hidden, containsAll(['u-local-vault', 'u-cloud-vault']));
      expect(hidden, isNot(contains('u-public')));
      expect(slots['u-cloud-vault'], 2);

      // Visibilitas Guest: kontak tersembunyi tetap tidak terlihat di Guest
      final gate = SessionVisibilityGate(
        isGuest: true,
        isDuress: false,
        vaultedUserIds: hidden,
        vaultedRoomIds: const {},
      );
      final contacts = [
        ContactItem(
          id: '1',
          contactUserId: 'u-cloud-vault',
          username: 'secret',
          createdAt: DateTime.parse('2026-12-15T00:00:00Z'),
        ),
        ContactItem(
          id: '2',
          contactUserId: 'u-public',
          username: 'public',
          createdAt: DateTime.parse('2026-12-15T00:00:00Z'),
        ),
      ];
      final guestVisible = gate.filterContacts(contacts);
      expect(guestVisible.map((c) => c.contactUserId).toList(), ['u-public']);
    });

    test('Cek greps Fase 3 & migrasi SQL 161 tersedia', () {
      expect(
        File('supabase/migrations/161_retire_user_contacts_is_vaulted.sql')
            .existsSync(),
        isTrue,
      );
      expect(
        File('supabase/probes/probe_161_retire_is_vaulted.sql').existsSync(),
        isTrue,
      );

      final authRepoSrc =
          File('lib/data/repositories/auth_repository.dart').readAsStringSync();
      expect(authRepoSrc.contains('setDuressPIN'), isFalse);
      expect(authRepoSrc.contains('last_unlock_was_duress'), isTrue); // hanya untuk cleanup delete
    });

    test('chip guardian kedaluwarsa tidak tampil (temuan 14 Des 2026)', () {
      final m164 = File(
        'supabase/migrations/164_guardian_chip_expires_at.sql',
      ).readAsStringSync();
      final m161 = File(
        'supabase/migrations/161_retire_user_contacts_is_vaulted.sql',
      ).readAsStringSync();
      final probe164 = File(
        'supabase/probes/probe_164_guardian_chip_expires_at.sql',
      ).readAsStringSync();

      // Kedua cabang EXISTS di 164 dan 161 wajib menyaring expires_at
      final expiresRegex = RegExp(r'g\.expires_at IS NULL OR g\.expires_at > now\(\)');
      expect(expiresRegex.allMatches(m164).length, greaterThanOrEqualTo(2));
      expect(expiresRegex.allMatches(m161).length, greaterThanOrEqualTo(2));

      // Definisi view 164 menjaga kolom & keamanan definisi 117
      for (final token in [
        'c.is_vaulted',
        'c.vault_slot',
        'security_invoker = true',
        'security_barrier = true',
        'REVOKE ALL ON public.user_contacts_view FROM anon, PUBLIC',
        'GRANT SELECT ON public.user_contacts_view TO authenticated',
      ]) {
        expect(m164.contains(token), isTrue, reason: '164 harus memuat $token');
      }

      // Probe 164 membungkus transaksi uji & mencakup seluruh 5 skenario
      expect(probe164.contains('BEGIN;'), isTrue);
      expect(probe164.contains('ROLLBACK;'), isTrue);
      for (final scenario in [
        'active_not_expired_is_guardian_true',
        'active_expired_is_guardian_false',
        'active_null_expires_is_guardian_true',
        'non_active_status_is_guardian_false',
        'anon_denied_select_user_contacts_view',
      ]) {
        expect(probe164.contains(scenario), isTrue);
      }
    });
  });
}
