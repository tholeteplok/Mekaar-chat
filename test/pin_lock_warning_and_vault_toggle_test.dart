import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mekaar_chat/core/constants/themes.dart';
import 'package:mekaar_chat/core/storage/mekaar_secure_storage.dart';
import 'package:mekaar_chat/data/models/vault_item.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/auth/providers/auto_lock_provider.dart';
import 'package:mekaar_chat/features/chat/providers/vault_provider.dart';
import 'package:mekaar_chat/features/chat/screens/vault_screen.dart';
import 'package:mekaar_chat/features/settings/screens/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAuthNotifier extends StateNotifier<AuthState>
    implements AuthNotifier {
  _FakeAuthNotifier({AuthUnlockMode unlockMode = AuthUnlockMode.master})
      : super(
          AuthState(
            isPinSet: true,
            unlockMode: unlockMode,
          ),
        );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockVaultNotifier extends StateNotifier<AsyncValue<List<VaultItem>>>
    implements VaultNotifier {
  _MockVaultNotifier(List<VaultItem> items) : super(AsyncValue.data(items));

  @override
  Future<void> loadItems({String? query}) async {}

  @override
  Future<bool> deleteItem(String id) async => true;

  @override
  Future<void> refresh() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    GoogleFonts.config.allowRuntimeFetching = false;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('Brankas Selalu Meminta PIN & Pembersihan Pinless Legacy', () {
    testWidgets('brankas_selalu_minta_pin_master', (tester) async {
      SharedPreferences.setMockInitialValues({
        DatabaseKeyService.legacyVaultPinLockPrefKey: false,
        '${DatabaseKeyService.legacyVaultPinLockPrefKey}_uid1': false,
      });
      FlutterSecureStorage.setMockInitialValues({
        DatabaseKeyService.legacyPinlessVaultStorageKey:
            '{"db_key":"k1","aegis_key_b64":"a1"}',
        '${DatabaseKeyService.legacyPinlessVaultStorageKey}_uid1':
            '{"db_key":"k1","aegis_key_b64":"a1"}',
      });
      await DatabaseKeyService.instance.lockVault();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(unlockMode: AuthUnlockMode.master),
            ),
            vaultItemsProvider.overrideWith((ref) => _MockVaultNotifier(const [])),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const VaultScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('vault_pin_lock_switch')), findsNothing);
      expect(find.text('Kunci PIN Brankas'), findsNothing);
      expect(DatabaseKeyService.instance.activeVaultKey, isNull);
    });

    testWidgets('brankas_selalu_minta_pin_guest', (tester) async {
      await DatabaseKeyService.instance.lockVault();

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith(
              (ref) => _FakeAuthNotifier(unlockMode: AuthUnlockMode.decoy),
            ),
            vaultItemsProvider.overrideWith((ref) => _MockVaultNotifier(const [])),
          ],
          child: MaterialApp(
            theme: MekaarTheme.lightTheme(),
            home: const VaultScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('vault_pin_lock_switch')), findsNothing);
      expect(find.text('Kunci PIN Brankas'), findsNothing);
      expect(DatabaseKeyService.instance.activeVaultKey, isNull);
    });

    test('pinless_lama_dibersihkan_tanpa_membuka', () async {
      const testUserId = 'uid_cleanup_1';
      SharedPreferences.setMockInitialValues({
        DatabaseKeyService.legacyVaultPinLockPrefKey: false,
        '${DatabaseKeyService.legacyVaultPinLockPrefKey}_$testUserId': false,
      });
      FlutterSecureStorage.setMockInitialValues({
        DatabaseKeyService.legacyPinlessVaultStorageKey:
            '{"db_key":"k_legacy","aegis_key_b64":"a_legacy"}',
        '${DatabaseKeyService.legacyPinlessVaultStorageKey}_$testUserId':
            '{"db_key":"k_uid","aegis_key_b64":"a_uid"}',
        'legacy_quarantine__${DatabaseKeyService.legacyPinlessVaultStorageKey}':
            '{"db_key":"k_q","aegis_key_b64":"a_q"}',
      });
      await DatabaseKeyService.instance.lockVault();

      await DatabaseKeyService.instance.cleanupLegacyPinlessVaultStateForUser(
        testUserId,
      );

      // Tetap terkunci — tidak pernah membuka brankas atau meminta PIN
      expect(DatabaseKeyService.instance.activeVaultKey, isNull);
      expect(DatabaseKeyService.instance.activeVaultKeySlotId, isNull);

      final storage = MekaarSecureStorage.instance;
      expect(
        await storage.read(key: DatabaseKeyService.legacyPinlessVaultStorageKey),
        isNull,
      );
      expect(
        await storage.read(
          key: '${DatabaseKeyService.legacyPinlessVaultStorageKey}_$testUserId',
        ),
        isNull,
      );
      expect(
        await storage.read(
          key:
              'legacy_quarantine__${DatabaseKeyService.legacyPinlessVaultStorageKey}',
        ),
        isNull,
      );

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(DatabaseKeyService.legacyVaultPinLockPrefKey), isNull);
      expect(
        prefs.getBool(
          '${DatabaseKeyService.legacyVaultPinLockPrefKey}_$testUserId',
        ),
        isNull,
      );

      // Panggilan ulang bersifat idempoten
      await DatabaseKeyService.instance.cleanupLegacyPinlessVaultStateForUser(
        testUserId,
      );
      expect(DatabaseKeyService.instance.activeVaultKey, isNull);
    });

    test('pembersihan_gagal_tetap_terkunci', () async {
      const testUserId = 'uid_cleanup_fail';
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      SharedPreferences.setMockInitialValues({
        DatabaseKeyService.legacyVaultPinLockPrefKey: false,
      });
      FlutterSecureStorage.setMockInitialValues({
        '${DatabaseKeyService.legacyPinlessVaultStorageKey}_$testUserId':
            '{"db_key":"k_fail","aegis_key_b64":"a_fail"}',
      });
      await DatabaseKeyService.instance.lockVault();

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'delete') {
          throw PlatformException(
            code: 'KEYSTORE_LOCKED',
            message: 'Simulated keystore error',
          );
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      await DatabaseKeyService.instance.cleanupLegacyPinlessVaultStateForUser(
        testUserId,
      );

      // Fail-closed: brankas tetap terkunci dan marker selesai tidak ditandai bila gagal
      expect(DatabaseKeyService.instance.activeVaultKey, isNull);

      // Pulihkan handler normal -> pembersihan ulang berhasil saat kesempatan berikutnya
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
      await DatabaseKeyService.instance.cleanupLegacyPinlessVaultStateForUser(
        testUserId,
      );
      expect(DatabaseKeyService.instance.activeVaultKey, isNull);
      expect(
        await MekaarSecureStorage.instance.read(
          key: '${DatabaseKeyService.legacyPinlessVaultStorageKey}_$testUserId',
        ),
        isNull,
      );
    });

    testWidgets(
      'Interleaving: ganti Master ke Guest tetap menjaga brankas terkunci tanpa saklar',
      (tester) async {
        await DatabaseKeyService.instance.lockVault();
        final notifier = _FakeAuthNotifier(unlockMode: AuthUnlockMode.master);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((ref) => notifier),
              vaultItemsProvider.overrideWith((ref) => _MockVaultNotifier(const [])),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: const VaultScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('vault_pin_lock_switch')), findsNothing);
        expect(DatabaseKeyService.instance.activeVaultKey, isNull);

        notifier.state = AuthState(
          isPinSet: true,
          unlockMode: AuthUnlockMode.decoy,
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('vault_pin_lock_switch')), findsNothing);
        expect(DatabaseKeyService.instance.activeVaultKey, isNull);
      },
    );
  });

  group('Kunci Otomatis Wajib Aktif (Tanpa Opsi Nonaktif)', () {
    testWidgets(
      'auto_lock_sheet_nyata_tanpa_opsi_nonaktif',
      (tester) async {
        late ProviderContainer container;
        final prefs = await SharedPreferences.getInstance();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              authProvider.overrideWith((ref) => _FakeAuthNotifier()),
              autoLockTimeoutProvider.overrideWith(
                (ref) => AutoLockTimeoutNotifier(prefs),
              ),
            ],
            child: MaterialApp(
              theme: MekaarTheme.lightTheme(),
              home: Consumer(
                builder: (context, ref, _) {
                  container = ProviderScope.containerOf(context);
                  return Scaffold(
                    body: Center(
                      child: ElevatedButton(
                        onPressed: () =>
                            SettingsScreen.showAutoLockBottomSheet(
                          context,
                          ref,
                        ),
                        child: const Text('Kunci Otomatis'),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Keadaan awal bawaan: 1 Menit
        expect(
          container.read(autoLockTimeoutProvider),
          AutoLockTimeout.oneMinute,
        );

        // Buka bottom sheet nyata Kunci Otomatis
        await tester.tap(find.text('Kunci Otomatis'));
        await tester.pumpAndSettle();

        expect(find.text('Saat Layar Terkunci'), findsOneWidget);
        expect(find.text('30 Detik'), findsOneWidget);
        expect(find.text('1 Menit'), findsOneWidget);
        expect(find.text('Kustom'), findsOneWidget);
        expect(find.text('Nonaktif (Tanpa Kunci)'), findsNothing);
        expect(find.text('Nonaktifkan PIN Layar Masuk?'), findsNothing);

        // Ketuk 30 Detik -> langsung tersimpan tanpa dialog peringatan/PIN
        await tester.tap(find.text('30 Detik'));
        await tester.pumpAndSettle();

        expect(find.text('Nonaktifkan PIN Layar Masuk?'), findsNothing);
        expect(find.text('Verifikasi PIN Utama'), findsNothing);
        expect(
          container.read(autoLockTimeoutProvider),
          AutoLockTimeout.thirtySeconds,
        );
        expect(
          prefs.getString(AutoLockTimeoutNotifier.prefKey),
          AutoLockTimeout.thirtySeconds.keyName,
        );
      },
    );
  });

}
