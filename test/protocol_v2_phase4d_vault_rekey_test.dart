import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('Penanda migrasi KDF 64 MiB terisolasi per (space, userId)', () async {
    final service = DatabaseKeyService.instance;
    expect(
      await service.isVaultKdf64mMigrated(
        space: VaultSpace.master,
        userId: 'u-1',
      ),
      isFalse,
    );

    await service.markVaultKdf64mMigrated(
      space: VaultSpace.master,
      userId: 'u-1',
    );
    expect(
      await service.isVaultKdf64mMigrated(
        space: VaultSpace.master,
        userId: 'u-1',
      ),
      isTrue,
    );
    expect(
      await service.isVaultKdf64mMigrated(
        space: VaultSpace.guest,
        userId: 'u-1',
      ),
      isFalse,
    );
    expect(
      await service.isVaultKdf64mMigrated(
        space: VaultSpace.master,
        userId: 'u-2',
      ),
      isFalse,
    );
  });

  test('unifyLegacyVaultDirectories memindahkan berkas legacy secara idempoten',
      () async {
    final tmp = await Directory.systemTemp.createTemp('mekaar_vault_unify_');
    addTearDown(() async {
      if (await tmp.exists()) {
        await tmp.delete(recursive: true);
      }
    });

    final legacyMaster = Directory('${tmp.path}/vault_files/master')
      ..createSync(recursive: true);
    final legacyFile = File('${legacyMaster.path}/doc1.aegis')
      ..writeAsBytesSync([1, 2, 3]);
    final dupLegacy = File('${legacyMaster.path}/doc2.aegis')
      ..writeAsBytesSync([9, 9]);

    final targetMaster = Directory(
      LocalVaultDatabase.scopedVaultFilesPath(
        tmp.path,
        VaultSpace.master,
        'uid-abc',
      ),
    )..createSync(recursive: true);
    final existingDest = File('${targetMaster.path}/doc2.aegis')
      ..writeAsBytesSync([7, 7, 7]);

    final moved1 = await LocalVaultDatabase.unifyLegacyVaultDirectories(
      appDocsPath: tmp.path,
      userId: 'uid-abc',
    );
    expect(moved1, 1);
    expect(await legacyFile.exists(), isFalse);
    expect(
      await File('${targetMaster.path}/doc1.aegis').readAsBytes(),
      [1, 2, 3],
    );
    // Tidak boleh menimpa berkas yang sudah ada di tujuan.
    expect(await existingDest.readAsBytes(), [7, 7, 7]);
    expect(await dupLegacy.exists(), isTrue);

    // Pemanggilan ulang bersifat idempoten.
    final moved2 = await LocalVaultDatabase.unifyLegacyVaultDirectories(
      appDocsPath: tmp.path,
      userId: 'uid-abc',
    );
    expect(moved2, 0);
  });
}
