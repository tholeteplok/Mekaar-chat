import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/features/chat/providers/e2ee_room_status_provider.dart';

void main() {
  group('Langkah 3 — Pre-v2 Security Hardening', () {
    test(
      'E2eeRoomStatusNotifier mengenali encryptionVersion >= 1 (termasuk v2) sebagai groupE2eeReady',
      () {
        final notifier = E2eeRoomStatusNotifier('room-test-v2');
        addTearDown(notifier.dispose);

        notifier.configureForRoom(isGroup: true, encryptionVersion: 0);
        expect(notifier.state, E2eeRoomStatus.groupServerEncrypted);

        notifier.configureForRoom(isGroup: true, encryptionVersion: 1);
        expect(notifier.state, E2eeRoomStatus.groupE2eeReady);

        notifier.configureForRoom(isGroup: true, encryptionVersion: 2);
        expect(notifier.state, E2eeRoomStatus.groupE2eeReady);
      },
    );

    test(
      'DatabaseKeyService.shredFile memusnahkan file utama dan companion SQLite (-wal, -shm, -journal)',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('mekaar_shred_');
        addTearDown(() async {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final baseFile = File('${tempDir.path}/sample.db');
        final walFile = File('${baseFile.path}-wal');
        final shmFile = File('${baseFile.path}-shm');
        final journalFile = File('${baseFile.path}-journal');

        for (final f in [baseFile, walFile, shmFile, journalFile]) {
          await f.writeAsBytes(List<int>.filled(128, 0x41));
          expect(await f.exists(), isTrue);
        }

        await DatabaseKeyService.instance.shredFile(baseFile);

        for (final f in [baseFile, walFile, shmFile, journalFile]) {
          expect(await f.exists(), isFalse, reason: '${f.path} harus terhapus');
        }
      },
    );

    test(
      'Struktural: split-brain backupWithPin dihentikan di jalur produksi & cek versi memakai >= 1',
      () {
        final authProviderSrc = File(
          'lib/features/auth/providers/auth_provider.dart',
        ).readAsStringSync();
        final pinScreenSrc = File(
          'lib/features/auth/screens/pin_screen.dart',
        ).readAsStringSync();
        final sessionResetSrc = File(
          'lib/features/auth/services/session_reset_service.dart',
        ).readAsStringSync();
        final chatRepoSrc = File(
          'lib/data/repositories/chat_repository.dart',
        ).readAsStringSync();
        final roomStatusSrc = File(
          'lib/features/chat/providers/e2ee_room_status_provider.dart',
        ).readAsStringSync();
        final msgListenerSrc = File(
          'lib/features/chat/providers/message_notification_listener.dart',
        ).readAsStringSync();

        expect(authProviderSrc, isNot(contains('e2ee.backupWithPin(')));
        expect(pinScreenSrc, isNot(contains('backupWithPin(')));
        expect(sessionResetSrc, isNot(contains('backupWithPinStrict(')));
        expect(chatRepoSrc, isNot(contains('encVersion == 1')));
        expect(chatRepoSrc, isNot(contains('encVersion != 1')));
        expect(roomStatusSrc, isNot(contains('encryptionVersion == 1')));
        expect(msgListenerSrc, contains('isGuestActive'));
        expect(msgListenerSrc, contains('VaultIsolationHelper.isRoomCloaked'));
      },
    );
  });
}
