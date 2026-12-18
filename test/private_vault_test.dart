import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/repositories/private_contact_repository.dart';
import 'package:mekaar_chat/features/chat/providers/private_vault_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PrivateContactRepository & Vault Tests', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
    });

    test('preloadCache membersihkan kunci passcode lama sekali jalan', () async {
      const storage = FlutterSecureStorage();
      await storage.write(
        key: 'mekaar_private_vault_passcode_hash',
        value: 'legacy_hash',
      );
      await storage.write(
        key: 'mekaar_private_vault_passcode_hash_2',
        value: 'legacy_hash_2',
      );
      await storage.write(
        key: 'mekaar_private_vault_salt',
        value: 'legacy_salt',
      );

      final repo = PrivateContactRepository(secureStorage: storage);
      await repo.preloadCache();

      expect(
        await storage.read(key: 'mekaar_private_vault_passcode_hash'),
        isNull,
      );
      expect(
        await storage.read(key: 'mekaar_private_vault_passcode_hash_2'),
        isNull,
      );
      expect(await storage.read(key: 'mekaar_private_vault_salt'), isNull);
    });

    test('Penyembunyian room (Cloaking) dan pembatalan penyembunyian', () async {
      final repo = PrivateContactRepository();
      const roomId = 'room_xyz_123';

      expect(await repo.isRoomHidden(roomId), isFalse);

      // Sembunyikan room
      final isHiddenFirst = await repo.toggleHideRoom(roomId);
      expect(isHiddenFirst, isTrue);
      expect(await repo.isRoomHidden(roomId), isTrue);

      final hiddenList = await repo.getHiddenRoomIds();
      expect(hiddenList.contains(roomId), isTrue);

      // Batalkan sembunyikan room
      final isHiddenSecond = await repo.toggleHideRoom(roomId);
      expect(isHiddenSecond, isFalse);
      expect(await repo.isRoomHidden(roomId), isFalse);
    });

    test('HiddenRoomIdsNotifier bereaksi terhadap perubahan toggle', () async {
      final repo = PrivateContactRepository();
      final notifier = HiddenRoomIdsNotifier(repo);

      await notifier.loadHiddenRooms();
      expect(notifier.state.isEmpty, isTrue);

      const roomId = 'room_secret_999';
      final isNowHidden = await notifier.toggleHide(roomId);
      expect(isNowHidden, isTrue);
      expect(notifier.state.contains(roomId), isTrue);
      expect(notifier.isHidden(roomId), isTrue);

      final isUnhidden = await notifier.toggleHide(roomId);
      expect(isUnhidden, isFalse);
      expect(notifier.state.contains(roomId), isFalse);
      expect(notifier.isHidden(roomId), isFalse);
    });
  });
}
