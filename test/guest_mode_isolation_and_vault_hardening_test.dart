import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:solar_icons/solar_icons.dart';

import 'package:mekaar_chat/data/models/guardian_model.dart';
import 'package:mekaar_chat/data/models/user_model.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/guardian_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:mekaar_chat/features/guardian/providers/guardian_provider.dart';
import 'package:mekaar_chat/features/settings/providers/privacy_provider.dart';
import 'package:mekaar_chat/features/settings/screens/profile_screen.dart';

class _MockAuthRepo extends Fake implements AuthRepository {
  String masterPin = '111111';
  String? guestPin = '222222';
  String? duressPin = '999999';
  String savedMode = 'master';
  bool signOutCalled = false;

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
  Future<void> saveUnlockMode(String mode) async {
    savedMode = mode;
  }

  @override
  Future<void> clearPinLockout() async {}

  @override
  Future<Map<String, dynamic>> getPinLockout() async =>
      const <String, dynamic>{'attempts': 0, 'lockout_until': null};

  @override
  Future<void> setDecoyPINStrict(String pin) async {
    guestPin = pin;
  }

  @override
  Future<void> setPINStrict(String pin) async {
    masterPin = pin;
  }

  @override
  Future<String?> readPinHashForSnapshot({required bool guest}) async =>
      guest ? guestPin : masterPin;

  @override
  Future<void> savePinLockout(int attempts, DateTime? lockedUntil) async {}

  @override
  Future<DateTime> getServerTime() async => DateTime.utc(2026, 11, 19);

  @override
  Future<void> signOut() async {
    signOutCalled = true;
  }
}

class _FakeAuthNotifier extends AuthNotifier {
  bool logoutCalled = false;

  _FakeAuthNotifier(super.repo, AuthState initialState) {
    state = initialState;
  }

  @override
  Future<void> logout() async {
    logoutCalled = true;
  }
}

class _FakeGuardianRepo extends Fake implements GuardianRepository {
  @override
  Future<List<Guardian>> getMyGuardians() async => const <Guardian>[];

  @override
  Future<List<Guardian>> getWhoAddedMe() async => const <Guardian>[];
}

class _FixedGuardiansNotifier extends GuardiansNotifier {
  _FixedGuardiansNotifier(List<Guardian> initial, Ref ref)
      : super(_FakeGuardianRepo(), ref) {
    state = initial;
  }

  @override
  Future<void> refreshGuardians() async {}
}

class _FixedWhoAddedMeNotifier extends WhoAddedMeNotifier {
  _FixedWhoAddedMeNotifier(List<Guardian> initial, Ref ref)
      : super(_FakeGuardianRepo(), ref) {
    state = initial;
  }

  @override
  Future<void> refresh() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    DatabaseKeyService.instance.lockVault();
  });

  group('T16 — Isolasi Brankas 2-Jalur (VaultSpace) & Mode-Bound PIN', () {
    test('VaultSpace memiliki nama DB dan direktori fisik yang terpisah total', () {
      expect(VaultSpace.master.dbFileName, 'mekaar_vault.db');
      expect(VaultSpace.guest.dbFileName, 'mekaar_vault_guest.db');

      expect(VaultSpace.master.folderName, 'master');
      expect(VaultSpace.guest.folderName, 'guest');
    });

    test('deriveVaultKey menghasilkan 2 kunci berbeda untuk Master dan Guest dengan PIN sama', () async {
      const samePin = '123456';
      final keyService = DatabaseKeyService.instance;

      final masterKey = await keyService.deriveVaultKey(
        samePin,
        space: VaultSpace.master,
      );
      final guestKey = await keyService.deriveVaultKey(
        samePin,
        space: VaultSpace.guest,
      );

      expect(masterKey.length, 64);
      expect(guestKey.length, 64);
      expect(masterKey, isNot(equals(guestKey)));

      final legacyMaster = await keyService.deriveVaultKey(
        samePin,
        space: VaultSpace.master,
        forceLegacy: true,
      );
      final legacyGuest = await keyService.deriveVaultKey(
        samePin,
        space: VaultSpace.guest,
        forceLegacy: true,
      );
      expect({legacyMaster, legacyGuest}.length, 2);
    });

    test('setActiveVaultKey melacak ruang aktif tanpa tertukar dan lockVault mereset ke master', () async {
      final keyService = DatabaseKeyService.instance;

      keyService.setActiveVaultKey('guest-key', space: VaultSpace.guest);
      expect(keyService.activeVaultSpace, VaultSpace.guest);
      expect(keyService.isVaultGuest, isTrue);

      await keyService.lockVault();
      expect(keyService.activeVaultKey, isNull);
      expect(keyService.activeVaultSpace, VaultSpace.master);
      expect(keyService.isVaultGuest, isFalse);
    });

    test('verifyActiveSessionPin hanya menerima PIN sesi aktif tanpa eskalasi unlockMode', () async {
      final repo = _MockAuthRepo();
      final container = ProviderContainer(
        overrides: [authRepositoryProvider.overrideWithValue(repo)],
      );
      addTearDown(container.dispose);

      final notifier = container.read(authProvider.notifier);

      // Masuk sebagai Tamu (Decoy)
      expect(await notifier.validatePIN('222222'), isTrue);
      expect(container.read(authProvider).unlockMode, AuthUnlockMode.decoy);

      // Master & Duress PIN wajib ditolak pada verifikasi terikat sesi
      expect(await notifier.verifyActiveSessionPin('111111'), isFalse);
      expect(await notifier.verifyActiveSessionPin('999999'), isFalse);
      expect(container.read(authProvider).unlockMode, AuthUnlockMode.decoy);

      // Guest PIN diterima dan sesi tetap di Mode Tamu
      expect(await notifier.verifyActiveSessionPin('222222'), isTrue);
      expect(container.read(authProvider).unlockMode, AuthUnlockMode.decoy);
    });

    test('Honeypot Guest updateActivePin menolak bentrok dengan Master secara netral', () async {
      final repo = _MockAuthRepo();
      final container = ProviderContainer(
        overrides: [authRepositoryProvider.overrideWithValue(repo)],
      );
      addTearDown(container.dispose);

      final notifier = container.read(authProvider.notifier);

      // Masuk Mode Tamu
      await notifier.validatePIN('222222');

      // Percobaan bentrok ke Master PIN
      expect(
        await notifier.updateActivePin(
          '111111',
          currentPin: '222222',
          hasVaultOnDiskOverride: false,
        ),
        isFalse,
      );
      final masterErr = container.read(authProvider).error ?? '';
      expect(masterErr.toLowerCase(), isNot(contains('master')));
      expect(masterErr.toLowerCase(), isNot(contains('utama')));
      expect(repo.guestPin, '222222');

      // PIN baru unik & kuat berhasil mengubah hanya Guest PIN
      expect(
        await notifier.updateActivePin(
          '739158',
          currentPin: '222222',
          hasVaultOnDiskOverride: false,
        ),
        isTrue,
      );
      expect(repo.guestPin, '739158');
      expect(repo.masterPin, '111111');
    });
  });

  group('T19 — Filter Guardian Non-Vault di Mode Tamu & Duress', () {
    final nowUtc = DateTime.now().toUtc();
    final futureUtc = nowUtc.add(const Duration(days: 30));

    final publicGuardian = Guardian(
      id: 'rel-public',
      ownerId: 'me',
      guardianId: 'user-public',
      name: 'Ibu',
      email: 'ibu@example.com',
      permissions: const {'gps': true, 'mic': false, 'video': false},
      storageOption: 'stream_only',
      status: 'active',
      expiresAt: futureUtc,
      createdAt: nowUtc,
      updatedAt: nowUtc,
    );

    final vaultedGuardian = Guardian(
      id: 'rel-secret',
      ownerId: 'me',
      guardianId: 'user-secret',
      name: 'Kontak Rahasia',
      email: 'rahasia@example.com',
      permissions: const {'gps': true, 'mic': true, 'video': true},
      storageOption: 'stream_only',
      status: 'active',
      expiresAt: futureUtc,
      createdAt: nowUtc,
      updatedAt: nowUtc,
    );

    final incomingPublicPending = Guardian(
      id: 'in-public',
      ownerId: 'user-public',
      guardianId: 'me',
      name: 'Ibu',
      email: 'ibu@example.com',
      permissions: const {'gps': true, 'mic': false, 'video': false},
      storageOption: 'stream_only',
      status: 'pending',
      expiresAt: futureUtc,
      createdAt: nowUtc,
      updatedAt: nowUtc,
    );

    final incomingSecretPending = Guardian(
      id: 'in-secret',
      ownerId: 'user-secret',
      guardianId: 'me',
      name: 'Kontak Rahasia',
      email: 'rahasia@example.com',
      permissions: const {'gps': true, 'mic': true, 'video': false},
      storageOption: 'stream_only',
      status: 'pending',
      expiresAt: futureUtc,
      createdAt: nowUtc,
      updatedAt: nowUtc,
    );

    ProviderContainer buildGuardianContainer(AuthUnlockMode mode) {
      final repo = _MockAuthRepo();
      return ProviderContainer(
        overrides: [
          authRepositoryProvider.overrideWithValue(repo),
          authProvider.overrideWith(
            (ref) => _FakeAuthNotifier(
              repo,
              AuthState(unlockMode: mode, isPinSet: true),
            ),
          ),
          cloakedContactUserIdsProvider.overrideWithValue({'user-secret'}),
          userContactsProvider.overrideWith(
            (ref) => _FakeEmptyContactsNotifier(),
          ),
          guardianProvider.overrideWith(
            (ref) => _FixedGuardiansNotifier(
              [publicGuardian, vaultedGuardian],
              ref,
            ),
          ),
          whoAddedMeProvider.overrideWith(
            (ref) => _FixedWhoAddedMeNotifier(
              [incomingPublicPending, incomingSecretPending],
              ref,
            ),
          ),
        ],
      );
    }

    test('Mode Master menampilkan semua Guardian; Tamu hanya non-vault; Duress kosong total', () {
      final masterContainer = buildGuardianContainer(AuthUnlockMode.master);
      addTearDown(masterContainer.dispose);
      expect(masterContainer.read(visibleMyGuardiansProvider), hasLength(2));
      expect(masterContainer.read(visibleWhoAddedMeProvider), hasLength(2));
      expect(masterContainer.read(pendingIncomingGuardianCountProvider), 2);

      final guestContainer = buildGuardianContainer(AuthUnlockMode.decoy);
      addTearDown(guestContainer.dispose);
      final guestMy = guestContainer.read(visibleMyGuardiansProvider);
      final guestWho = guestContainer.read(visibleWhoAddedMeProvider);
      expect(guestMy.map((g) => g.guardianId).toList(), ['user-public']);
      expect(guestWho.map((g) => g.ownerId).toList(), ['user-public']);
      expect(guestContainer.read(pendingIncomingGuardianCountProvider), 1);
    });
  });

  group('T20 — Ephemeral Settings Lapis 1 & Safe Silent Close Lapis 3', () {
    test('Toggle pengaturan di Mode Tamu hanya hidup di RAM, menegakkan nilai Master, dan pulih saat restore', () async {
      SharedPreferences.setMockInitialValues({
        AutoLockTimeoutNotifier.prefKey: '30s',
        'is_screenshot_blocked': true,
        StealthChatPreviewNotifier.key: true,
        'is_notification_masked': true,
      });

      final repo = _MockAuthRepo();
      final container = ProviderContainer(
        overrides: [
          authRepositoryProvider.overrideWithValue(repo),
          authProvider.overrideWith(
            (ref) => _FakeAuthNotifier(
              repo,
              AuthState(unlockMode: AuthUnlockMode.decoy, isPinSet: true),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      // Pastikan seluruh notifier telah memuat nilai awal dari SharedPreferences
      container.read(autoLockTimeoutProvider);
      container.read(screenshotBlockProvider);
      container.read(stealthChatPreviewProvider);
      container.read(notificationMaskingProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Tamu mengubah pengaturan di UI
      await container
          .read(autoLockTimeoutProvider.notifier)
          .setTimeout(AutoLockTimeout.custom);
      await container.read(screenshotBlockProvider.notifier).toggle(false);
      await container.read(stealthChatPreviewProvider.notifier).setEnabled(false);
      await container.read(notificationMaskingProvider.notifier).setEnabled(false);

      // Tampilan RAM berubah agar tamu tidak curiga
      expect(container.read(autoLockTimeoutProvider), AutoLockTimeout.custom);
      expect(container.read(screenshotBlockProvider), isFalse);
      expect(container.read(stealthChatPreviewProvider), isFalse);
      expect(container.read(notificationMaskingProvider), isFalse);

      // Tampilan == penegakan (Fase 2: tidak ada nilai tersembunyi di balik layar)
      expect(
        container.read(autoLockTimeoutProvider.notifier).enforcedTimeout,
        AutoLockTimeout.custom,
      );
      expect(
        container.read(notificationMaskingProvider.notifier).enforcedValue,
        isFalse,
      );

      // Fase 2 paritas permukaan: pengaturan di Guest dan Master tersimpan simetris di SharedPreferences
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(AutoLockTimeoutNotifier.prefKey), 'custom');
      expect(prefs.getBool('is_screenshot_blocked'), isFalse);
      expect(prefs.getBool(StealthChatPreviewNotifier.key), isFalse);
      expect(prefs.getBool('is_notification_masked'), isFalse);

      // Sesi Master baru membaca konfigurasi yang sama secara simetris
      final masterContainer = ProviderContainer(
        overrides: [
          authRepositoryProvider.overrideWithValue(repo),
          authProvider.overrideWith(
            (ref) => _FakeAuthNotifier(
              repo,
              AuthState(unlockMode: AuthUnlockMode.master, isPinSet: true),
            ),
          ),
        ],
      );
      addTearDown(masterContainer.dispose);
      await masterContainer.read(autoLockTimeoutProvider.notifier).initialized;
      masterContainer.read(screenshotBlockProvider);
      masterContainer.read(stealthChatPreviewProvider);
      masterContainer.read(notificationMaskingProvider);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(masterContainer.read(autoLockTimeoutProvider), AutoLockTimeout.custom);
      expect(masterContainer.read(screenshotBlockProvider), isFalse);
      expect(masterContainer.read(stealthChatPreviewProvider), isFalse);
      expect(masterContainer.read(notificationMaskingProvider), isFalse);
    });

    testWidgets('Logout di ProfileScreen pada Mode Tamu memakai alur logout setara Master (Fase 2)', (
      tester,
    ) async {
      final repo = _MockAuthRepo();
      late _FakeAuthNotifier fakeNotifier;
      final profile = Profile(
        id: 'user-owner',
        username: 'pemilik',
        email: 'owner@example.com',
        pinHash: 'hash',
        displayName: 'Pemilik Akun',
        createdAt: DateTime.utc(2026, 11, 19),
        updatedAt: DateTime.utc(2026, 11, 19),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authRepositoryProvider.overrideWithValue(repo),
            authProvider.overrideWith(
              (ref) => fakeNotifier = _FakeAuthNotifier(
                repo,
                AuthState(
                  profile: profile,
                  isPinSet: true,
                  unlockMode: AuthUnlockMode.decoy,
                ),
              ),
            ),
          ],
          child: MaterialApp(
            routes: {
              '/login': (_) => const Scaffold(body: SizedBox.shrink()),
            },
            home: const ProfileScreen(),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Ketuk ikon Logout di header Profil
      await tester.tap(find.byIcon(SolarIconsOutline.logout));
      await tester.pumpAndSettle();

      expect(find.text('Keluar Aplikasi?'), findsOneWidget);
      await tester.tap(find.text('Keluar'));
      await tester.pumpAndSettle();

      expect(fakeNotifier.logoutCalled, isTrue);
    });
  });
}

class _FakeEmptyContactsNotifier
    extends StateNotifier<AsyncValue<List<ContactItem>>>
    implements ContactsNotifier {
  _FakeEmptyContactsNotifier() : super(const AsyncValue.data(<ContactItem>[]));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
