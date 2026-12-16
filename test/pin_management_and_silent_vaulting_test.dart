import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:mekaar_chat/data/models/contact_model.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/repositories/contact_repository.dart';
import 'package:mekaar_chat/features/auth/providers/auth_provider.dart';
import 'package:mekaar_chat/features/settings/screens/pin_management_screen.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';

class _FakeAuthRepo extends Fake implements AuthRepository {
  @override
  Future<bool> isDecoyEnabled() async => false;
}

class _FakeAuthNotifier extends AuthNotifier {
  _FakeAuthNotifier({
    required AuthUnlockMode unlockMode,
    required bool isPinSet,
  }) : super(_FakeAuthRepo()) {
    state = AuthState(
      unlockMode: unlockMode,
      isPinSet: isPinSet,
    );
  }

  @override
  Future<bool> isDecoyEnabled() async => false;
}

class _TestHiddenContactUserIdsNotifier extends StateNotifier<Set<String>>
    implements HiddenContactUserIdsNotifier {
  _TestHiddenContactUserIdsNotifier(super.initial);

  @override
  Future<void> loadHiddenContacts() async {}

  @override
  Future<bool> toggleHide(String contactUserId) async => true;

  @override
  Future<void> hideContact(String contactUserId) async {}

  @override
  Future<void> removeContact(String contactUserId) async {}

  @override
  bool isHidden(String contactUserId) => state.contains(contactUserId);
}

class _TestHiddenRoomIdsNotifier extends StateNotifier<Set<String>>
    implements HiddenRoomIdsNotifier {
  _TestHiddenRoomIdsNotifier(super.initial);

  @override
  Future<void> loadHiddenRooms() async {}

  @override
  Future<bool> toggleHide(String roomId) async => true;

  @override
  bool isHidden(String roomId) => state.contains(roomId);
}

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
  });

  group('PinManagementScreen UI & Camouflage Tests', () {
    testWidgets('Mode Master menampilkan 1 kartu PIN seragam setara Mode Tamu (Fase 2)',
        (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith((ref) => _FakeAuthNotifier(
                  unlockMode: AuthUnlockMode.master,
                  isPinSet: true,
                )),
          ],
          child: const MaterialApp(
            home: PinManagementScreen(),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Verifikasi tampilan seragam Fase 2 (tanpa kartu PIN Darurat / PIN Tamu terpisah)
      expect(find.text('PIN Keamanan'), findsOneWidget);
      expect(find.text('Kelola kode akses keamanan'), findsOneWidget);
      expect(find.text('PIN Keamanan Aplikasi'), findsOneWidget);
      expect(find.text('Ganti PIN Aplikasi'), findsOneWidget);
      expect(find.text('PIN Darurat'), findsNothing);
      expect(find.text('PIN Tamu'), findsNothing);
    });

    testWidgets('Mode Tamu (Decoy) berkamuflase hanya menampilkan 1 kartu tunggal',
        (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authProvider.overrideWith((ref) => _FakeAuthNotifier(
                  unlockMode: AuthUnlockMode.decoy,
                  isPinSet: true,
                )),
          ],
          child: const MaterialApp(
            home: PinManagementScreen(),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Verifikasi kamuflase header
      expect(find.text('PIN Keamanan'), findsOneWidget);
      expect(find.text('Kelola kode akses keamanan'), findsOneWidget);

      // Verifikasi kartu tunggal
      expect(find.text('PIN Keamanan Aplikasi'), findsOneWidget);
      expect(find.text('Ganti PIN Aplikasi'), findsOneWidget);
      expect(find.text('Aktif'), findsOneWidget);

      // Zero-Knowledge: pastikan jejak Utama, Tamu, dan SOS tidak muncul sama sekali
      expect(find.text('PIN Utama (Master)'), findsNothing);
      expect(find.text('PIN Tamu'), findsNothing);
      expect(find.text('PIN Darurat (Silent SOS)'), findsNothing);
      expect(find.text('Kode Reset Cepat'), findsNothing);
    });
  });

  group('PrivateContactRepository Multi-Slot Activation without Passcode Tests', () {
    test('Slot 1 selalu aktif secara default', () async {
      final repo = PrivateContactRepository();
      final active = await repo.getActiveSlots();
      expect(active, contains(1));
    });

    test('Mengaktifkan slot 2 menambahkannya ke daftar slot aktif tanpa passcode',
        () async {
      final repo = PrivateContactRepository();
      await repo.activateSlot(2, name: 'Bisnis Rahasia');

      final active = await repo.getActiveSlots();
      expect(active, containsAll([1, 2]));

      final name = await repo.getSlotName(2);
      expect(name, 'Bisnis Rahasia');
    });

    test('Menghapus slot 2 mencabutnya dari daftar slot aktif', () async {
      final repo = PrivateContactRepository();
      await repo.activateSlot(2, name: 'Bisnis Rahasia');
      expect(await repo.getActiveSlots(), contains(2));

      await repo.deleteSlotPasscode(2);
      final activeAfterDelete = await repo.getActiveSlots();
      expect(activeAfterDelete, isNot(contains(2)));
    });
  });

  group('Silent Vaulting State Tests', () {
    test('HiddenContactUserIdsNotifier menyembunyikan kontak ke RAM & storage', () async {
      final containerRef = ProviderContainer();
      addTearDown(containerRef.dispose);

      final notifier = containerRef.read(hiddenContactUserIdsProvider.notifier);
      expect(containerRef.read(hiddenContactUserIdsProvider), isEmpty);

      // Toggle sembunyikan kontak (Silent Vaulting)
      await notifier.toggleHide('contact_123');
      expect(containerRef.read(hiddenContactUserIdsProvider), contains('contact_123'));

      // Memastikan kontak terdaftar di set
      expect(
        containerRef.read(hiddenContactUserIdsProvider).contains('contact_123'),
        isTrue,
      );
    });

    test('HiddenRoomIdsNotifier menyembunyikan obrolan ke RAM & storage', () async {
      final containerRef = ProviderContainer();
      addTearDown(containerRef.dispose);

      final notifier = containerRef.read(hiddenRoomIdsProvider.notifier);
      expect(containerRef.read(hiddenRoomIdsProvider), isEmpty);

      // Toggle sembunyikan obrolan (Silent Vaulting)
      await notifier.toggleHide('room_abc');
      expect(containerRef.read(hiddenRoomIdsProvider), contains('room_abc'));
    });
  });

  group('VaultIsolationHelper & Guest Mode Zero-Knowledge Tests', () {
    test('VaultIsolationHelper.isContactCloaked memprioritaskan hiddenContactUserIdsProvider', () {
      final container = ProviderContainer(
        overrides: [
          hiddenContactUserIdsProvider.overrideWith(
            (ref) => _TestHiddenContactUserIdsNotifier({'user_secret_99'}),
          ),
          privateVaultUnlockedProvider.overrideWith((ref) => false),
          userContactsProvider.overrideWith(
            (ref) => _FakeEmptyContactsNotifier(),
          ),
        ],
      );
      addTearDown(container.dispose);

      // Meskipun kontak item tidak ada atau isVaulted false, harus tetap terdeteksi cloaked
      final isCloaked = VaultIsolationHelper.isContactCloaked(
        container,
        'user_secret_99',
      );

      expect(isCloaked, isTrue);

      final isNonVaultCloaked = VaultIsolationHelper.isContactCloaked(
        container,
        'user_public_1',
      );
      expect(isNonVaultCloaked, isFalse);
    });

    test('VaultIsolationHelper.isRoomCloaked memprioritaskan hiddenRoomIdsProvider', () {
      final container = ProviderContainer(
        overrides: [
          hiddenRoomIdsProvider.overrideWith(
            (ref) => _TestHiddenRoomIdsNotifier({'room_secret_xyz'}),
          ),
          privateVaultUnlockedProvider.overrideWith((ref) => false),
          userContactsProvider.overrideWith(
            (ref) => _FakeEmptyContactsNotifier(),
          ),
        ],
      );
      addTearDown(container.dispose);

      final isCloaked = VaultIsolationHelper.isRoomCloaked(
        container,
        roomId: 'room_secret_xyz',
      );

      expect(isCloaked, isTrue);

      final isNonVaultCloaked = VaultIsolationHelper.isRoomCloaked(
        container,
        roomId: 'room_public_abc',
      );
      expect(isNonVaultCloaked, isFalse);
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
