import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mekaar_chat/core/storage/mekaar_secure_storage.dart';
import 'package:mekaar_chat/data/repositories/auth_repository.dart';
import 'package:mekaar_chat/data/services/database_key_service.dart';
import 'package:mekaar_chat/data/services/local_vault_database.dart';
import 'package:mekaar_chat/data/services/supabase_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _InMemoryVaultDb extends Fake implements Database {
  final List<Map<String, Object?>> rows;
  _InMemoryVaultDb(this.rows);

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) async {
    return rows.map((r) => Map<String, Object?>.from(r)).toList();
  }

  @override
  Future<int> update(
    String table,
    Map<String, Object?> values, {
    String? where,
    List<Object?>? whereArgs,
    ConflictAlgorithm? conflictAlgorithm,
  }) async {
    var count = 0;
    final targetId = (where == 'id = ?' && whereArgs != null && whereArgs.isNotEmpty)
        ? whereArgs.first
        : null;
    for (final r in rows) {
      if (targetId == null || r['id'] == targetId) {
        r.addAll(values);
        count++;
      }
    }
    return count;
  }
}

class _FakeFunctionsClient extends Fake implements FunctionsClient {
  @override
  Future<FunctionResponse> invoke(
    String functionName, {
    Map<String, String>? headers,
    Object? body,
    Iterable<MultipartFile>? files,
    Map<String, dynamic>? queryParameters,
    HttpMethod method = HttpMethod.post,
    String? region,
    Future<void>? abortSignal,
  }) async {
    if (functionName == 'login-with-username') {
      final username = (body is Map ? body['username'] as String? : null) ?? 'user_b';
      final token = username == 'user_a' ? 'refresh_token_uidA' : 'refresh_token_uidB';
      return FunctionResponse(
        status: 200,
        data: {
          'session': {
            'refresh_token': token,
          },
        },
      );
    }
    return FunctionResponse(status: 404, data: {'error': 'Unknown function'});
  }
}

class _FakeGoTrueClient extends Fake implements GoTrueClient {
  User? _currentUser;

  @override
  User? get currentUser => _currentUser;

  @override
  Future<AuthResponse> setSession(
    String refreshToken, {
    String? accessToken,
  }) async {
    final isA = refreshToken == 'refresh_token_uidA';
    _currentUser = User(
      id: isA ? 'uidA' : 'uidB',
      appMetadata: const {'provider': 'email'},
      userMetadata: {'username': isA ? 'user_a' : 'user_b'},
      aud: 'authenticated',
      createdAt: '2026-12-12T00:00:00Z',
    );
    return AuthResponse(user: _currentUser);
  }
}

class _FakeSupabaseClient extends Fake implements SupabaseClient {
  final _FakeFunctionsClient fakeFunctions = _FakeFunctionsClient();
  final _FakeGoTrueClient fakeAuth = _FakeGoTrueClient();

  @override
  FunctionsClient get functions => fakeFunctions;

  @override
  GoTrueClient get auth => fakeAuth;
}

class _FakeSupabaseService extends Fake implements SupabaseService {
  final String? _uid;
  final _FakeSupabaseClient? _client;
  _FakeSupabaseService(this._uid, [this._client]);

  @override
  String? get currentUserId => _client?.fakeAuth.currentUser?.id ?? _uid;

  @override
  User? get currentUser => _client?.fakeAuth.currentUser;

  @override
  SupabaseClient get client => _client!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Eksekusi Gelombang 5 (T-E3-3 & T-E3-4) — Isolasi PIN, Vault Legacy & Wipe Per-UID', () {
    test('T-E3-3: Login akun B pasca upgrade (last_local_auth_user_id kosong & ada bukti akun A) TIDAK mewarisi PIN atau vault pinless A', () async {
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'duress_pin_hash': 'saltD:hashD',
        'e2ee_identity_private_v1_uidA': 'privA',
        'vault_pinless_master_unlock_v1': '{"db_key":"legacy","aegis_key_b64":"legacy"}',
        'sqlcipher_vault_master_salt_v2': 'c2FsdEE=',
      });
      SharedPreferences.setMockInitialValues({
        'has_pin_set': true,
        'cached_profile_uidA': '{"id":"uidA"}',
        'mekaar_vault_pin_lock_enabled': false,
      });

      final repoB = AuthRepository(_FakeSupabaseService('uidB'));
      await repoB.clearStaleLocalStateIfUserChanged('uidB');

      // Akun B tidak boleh mewarisi PIN maupun status has_pin_set legacy
      expect(await repoB.isPINSet(), isFalse);
      expect(await repoB.validatePIN('123456'), isFalse);

      // Material unscoped dibersihkan dari perangkat agar tidak pernah terbaca B
      final storage = MekaarSecureStorage.instance;
      expect(await storage.read(key: 'pin_hash'), isNull);
      expect(await storage.read(key: 'pin_hash_uidB'), isNull);
      expect(await storage.read(key: 'vault_pinless_master_unlock_v1'), isNull);
      expect(await storage.read(key: 'vault_pinless_master_unlock_v1_uidB'), isNull);
    });

    test('T-E3-3: Login pemilik sah (uidA tunggal) pasca upgrade memigrasikan PIN, pinless, salt, & toggle ke namespace uidA', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_e3_owner_migr_');
      addTearDown(() async {
        LocalVaultDatabase.instance.databasesDirPathForTest = null;
        LocalVaultDatabase.instance.appDocsDirPathForTest = null;
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });
      LocalVaultDatabase.instance.databasesDirPathForTest =
          (Directory('${tmpRoot.path}/dbs')..createSync(recursive: true)).path;
      LocalVaultDatabase.instance.appDocsDirPathForTest =
          (Directory('${tmpRoot.path}/docs')..createSync(recursive: true)).path;

      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'e2ee_identity_private_v1_uidA': 'privA',
        'vault_pinless_master_unlock_v1': '{"db_key":"kA","aegis_key_b64":"aA"}',
        'sqlcipher_vault_master_salt_v2': 'c2FsdEE=',
      });
      SharedPreferences.setMockInitialValues({
        'has_pin_set': true,
        'cached_profile_uidA': '{"id":"uidA"}',
        'mekaar_vault_pin_lock_enabled': false,
      });

      final repoA = AuthRepository(_FakeSupabaseService('uidA'));
      await repoA.clearStaleLocalStateIfUserChanged('uidA');

      expect(await repoA.isPINSet(), isTrue);

      final storage = MekaarSecureStorage.instance;
      expect(await storage.read(key: 'pin_hash_uidA'), equals('saltA:hashA'));
      expect(await storage.read(key: 'pin_hash'), isNull);
      // Pinless legacy dihapus (delete-only), tidak dimigrasikan ke uidA
      expect(await storage.read(key: 'vault_pinless_master_unlock_v1_uidA'), isNull);
      expect(await storage.read(key: 'vault_pinless_master_unlock_v1'), isNull);
      expect(await storage.read(key: 'sqlcipher_vault_master_salt_v2_uidA'), equals('c2FsdEE='));
      expect(await storage.read(key: 'sqlcipher_vault_master_salt_v2'), isNull);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('mekaar_vault_pin_lock_enabled'), isNull);
      expect(prefs.getBool('mekaar_vault_pin_lock_enabled_uidA'), isNull);

      // Akun B yang masuk berikutnya tetap terisolasi penuh
      final repoB = AuthRepository(_FakeSupabaseService('uidB'));
      await repoB.clearStaleLocalStateIfUserChanged('uidB');
      expect(await repoB.isPINSet(), isFalse);
    });

    test('T-E3-4: Migrasi vault legacy memindahkan DB & .aegis + rewrite local_path SQLite, dan wipeAllSpaces fail-closed per UID', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_e3_vault_test_');
      addTearDown(() async {
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });

      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);

      // Siapkan berkas .aegis & SQLite legacy milik A
      final legacyMasterDir = Directory('${appDocsDir.path}/vault_files/master')
        ..createSync(recursive: true);
      final legacyAegisFile = File('${legacyMasterDir.path}/1001_rahasia.pdf.aegis')
        ..writeAsBytesSync([1, 2, 3, 4]);

      final legacyDbPath = '${dbDir.path}/mekaar_vault.db';
      File(legacyDbPath).writeAsBytesSync([10, 20, 30, 40]);

      // 1. Migrasi vault legacy ke uidA
      await LocalVaultDatabase.instance.migrateLegacyVaultForVerifiedOwner(
        'uidA',
        databasesDirPath: dbDir.path,
        appDocsDirPath: appDocsDir.path,
      );

      final scopedDbPathA = '${dbDir.path}/${LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uidA')}';
      expect(File(scopedDbPathA).existsSync(), isTrue);
      expect(File(legacyDbPath).existsSync(), isFalse);

      final migratedFileA = File(
        '${LocalVaultDatabase.scopedVaultFilesPath(appDocsDir.path, VaultSpace.master, 'uidA')}/1001_rahasia.pdf.aegis',
      );
      expect(migratedFileA.existsSync(), isTrue);

      // Rewrite local_path di SQLite pasca migrasi
      final fakeDb = _InMemoryVaultDb([
        {
          'id': 'item-1',
          'local_path': legacyAegisFile.path,
        },
        {
          'id': 'item-already-scoped',
          'local_path': '${LocalVaultDatabase.scopedVaultFilesPath(appDocsDir.path, VaultSpace.master, 'uidA')}/2000_ok.aegis',
        },
      ]);
      final rewritten = await LocalVaultDatabase.rewriteLegacyLocalPathsInDb(
        fakeDb,
        appDocsPath: appDocsDir.path,
        space: VaultSpace.master,
        userId: 'uidA',
      );
      expect(rewritten, equals(1));
      expect(fakeDb.rows[0]['local_path'], equals(migratedFileA.path));
      expect(
        fakeDb.rows[1]['local_path'],
        equals('${LocalVaultDatabase.scopedVaultFilesPath(appDocsDir.path, VaultSpace.master, 'uidA')}/2000_ok.aegis'),
      );

      // 2. Siapkan file & DB terpisah milik uidB pada perangkat yang sama
      final scopedDirB = Directory(
        LocalVaultDatabase.scopedVaultFilesPath(appDocsDir.path, VaultSpace.master, 'uidB'),
      )..createSync(recursive: true);
      final fileB = File('${scopedDirB.path}/2002_milik_b.jpg.aegis')
        ..writeAsBytesSync([9, 8, 7]);
      final scopedDbFileB = File(
        '${dbDir.path}/${LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uidB')}',
      )..writeAsBytesSync([5, 5, 5]);

      // 3. Fail-closed: wipeAllSpaces dengan userId kosong/null WAJIB menolak & tidak menyentuh uidA/uidB
      await expectLater(
        () => LocalVaultDatabase.instance.wipeAllSpaces(
          userId: '',
          databasesDirPath: dbDir.path,
          appDocsDirPath: appDocsDir.path,
        ),
        throwsStateError,
      );
      expect(migratedFileA.existsSync(), isTrue);
      expect(fileB.existsSync(), isTrue);
      expect(scopedDbFileB.existsSync(), isTrue);

      // 4. Wipe uidA hanya menghapus milik uidA; data & file uidB 100% utuh
      await LocalVaultDatabase.instance.wipeAllSpaces(
        userId: 'uidA',
        databasesDirPath: dbDir.path,
        appDocsDirPath: appDocsDir.path,
      );
      expect(File(scopedDbPathA).existsSync(), isFalse);
      expect(migratedFileA.existsSync(), isFalse);
      expect(fileB.existsSync(), isTrue);
      expect(scopedDbFileB.existsSync(), isTrue);
    });

    test('T-E3-3 regresi: login akun B pasca upgrade lewat alur login tidak mewarisi PIN legacy akun A', () async {
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'duress_pin_hash': 'saltD:hashD',
        'e2ee_identity_private_v1_uidA': 'privA',
        'vault_pinless_master_unlock_v1': '{"db_key":"legacy","aegis_key_b64":"legacy"}',
        'sqlcipher_vault_master_salt_v2': 'c2FsdEE=',
      });
      SharedPreferences.setMockInitialValues({
        'has_pin_set': true,
        'cached_profile_uidA': '{"id":"uidA"}',
        'mekaar_vault_pin_lock_enabled': false,
      });

      final fakeClient = _FakeSupabaseClient();
      final repoB = AuthRepository(_FakeSupabaseService(null, fakeClient));

      // Masuk melalui metode login publik produksi (bukan memanggil fungsi pembersih langsung)
      final signedInUser = await repoB.signInWithUsernameOrEmail(
        'user_b',
        'PassB123!',
      );
      expect(signedInUser?.id, equals('uidB'));

      // Pembersihan material legacy selesai sebelum penulisan kepemilikan baru
      final storage = MekaarSecureStorage.instance;
      expect(await storage.read(key: 'pin_hash'), isNull);
      expect(await storage.read(key: 'pin_hash_uidB'), isNull);
      expect(await storage.read(key: 'vault_pinless_master_unlock_v1'), isNull);
      expect(await storage.read(key: 'vault_pinless_master_unlock_v1_uidB'), isNull);

      expect(await repoB.isPINSet(), isFalse);
      expect(await repoB.validatePIN('123456'), isFalse);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool('has_pin_set'), isNull);
      expect(prefs.getString('last_local_auth_user_id'), equals('uidB'));
      expect(prefs.getBool('mekaar_vault_pin_lock_enabled'), isNull);
    });

    test("B-7 regresi: sesi aktif B + wipeAllSpaces('') dan (null) dan ('   ') menolak, berkas B utuh", () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_b7_wipe_test_');
      addTearDown(() async {
        LocalVaultDatabase.instance.sessionUserIdResolverForTest = null;
        LocalVaultDatabase.instance.setActiveUserIdForTest(null);
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });

      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);

      // Siapkan DB & berkas milik akun A dan akun B
      final dirA = Directory(LocalVaultDatabase.scopedVaultFilesPath(appDocsDir.path, VaultSpace.master, 'uidA'))
        ..createSync(recursive: true);
      final fileA = File('${dirA.path}/item_a.aegis')..writeAsBytesSync([1, 2, 3]);
      final dbA = File('${dbDir.path}/${LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uidA')}')
        ..writeAsBytesSync([4, 5, 6]);

      final dirB = Directory(LocalVaultDatabase.scopedVaultFilesPath(appDocsDir.path, VaultSpace.master, 'uidB'))
        ..createSync(recursive: true);
      final fileB = File('${dirB.path}/item_b.aegis')..writeAsBytesSync([7, 8, 9]);
      final dbB = File('${dbDir.path}/${LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uidB')}')
        ..writeAsBytesSync([10, 11, 12]);

      FlutterSecureStorage.setMockInitialValues({
        'vault_pinless_master_unlock_v1_uidA': '{"db_key":"kA","aegis_key_b64":"aA"}',
        'vault_pinless_master_unlock_v1_uidB': '{"db_key":"kB","aegis_key_b64":"aB"}',
      });

      // Simulasikan sesi aktif B (baik di Supabase resolver maupun _activeUserId brankas)
      LocalVaultDatabase.instance.sessionUserIdResolverForTest = () => 'uidB';
      LocalVaultDatabase.instance.setActiveUserIdForTest('uidB');

      // Contoh tandingan perilaku lama: jika memakai fallback (userId ?? _activeUserId) -> session resolver,
      // string kosong/null akan jatuh ke uidB; perilaku B-7 WAJIB menolak keras untuk '', null, dan '   '.
      for (final badUid in <String?>['', null, '   ', '\t\n']) {
        await expectLater(
          () => LocalVaultDatabase.instance.wipeAllSpaces(
            userId: badUid,
            databasesDirPath: dbDir.path,
            appDocsDirPath: appDocsDir.path,
          ),
          throwsStateError,
          reason: 'UID invalid ($badUid) saat sesi B aktif tidak boleh menyentuh brankas B',
        );
      }

      expect(fileB.existsSync(), isTrue);
      expect(dbB.existsSync(), isTrue);
      expect(fileA.existsSync(), isTrue);
      expect(dbA.existsSync(), isTrue);
      expect(
        await MekaarSecureStorage.instance.read(key: 'vault_pinless_master_unlock_v1_uidB'),
        isNotNull,
      );

      // DatabaseKeyService.clearLegacyPinlessVaultUnlock dengan '' eksplisit juga menolak
      await expectLater(
        () => DatabaseKeyService.instance.clearLegacyPinlessVaultUnlock(userId: ''),
        throwsStateError,
      );
      expect(
        await MekaarSecureStorage.instance.read(key: 'vault_pinless_master_unlock_v1_uidB'),
        isNotNull,
      );

      // Wipe dengan UID eksplisit valid ('  uidA  ') berhasil terisolasi dan berkas B tetap utuh
      final result = await LocalVaultDatabase.instance.wipeAllSpaces(
        userId: '  uidA  ',
        databasesDirPath: dbDir.path,
        appDocsDirPath: appDocsDir.path,
      );
      expect(result.complete, isTrue);
      expect(result.userId, equals('uidA'));
      expect(fileA.existsSync(), isFalse);
      expect(dbA.existsSync(), isFalse);
      expect(fileB.existsSync(), isTrue);
      expect(dbB.existsSync(), isTrue);
      expect(
        await MekaarSecureStorage.instance.read(key: 'vault_pinless_master_unlock_v1_uidB'),
        isNotNull,
      );
    });

    test('B-5 regresi: B login duluan pasca-upgrade, A kemudian memulihkan vault legacy utuh', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_b5_quarantine_');
      addTearDown(() async {
        LocalVaultDatabase.instance.databasesDirPathForTest = null;
        LocalVaultDatabase.instance.appDocsDirPathForTest = null;
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });

      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);
      LocalVaultDatabase.instance.databasesDirPathForTest = dbDir.path;
      LocalVaultDatabase.instance.appDocsDirPathForTest = appDocsDir.path;

      // Material legacy A tertanam lengkap (PIN, duress, salt, pinless, DB, .aegis)
      final legacyAegisDir = Directory('${appDocsDir.path}/vault_files/master')
        ..createSync(recursive: true);
      final legacyFile = File('${legacyAegisDir.path}/recovery_doc.aegis')
        ..writeAsBytesSync([11, 22, 33, 44]);
      final legacyDb = File('${dbDir.path}/mekaar_vault.db')
        ..writeAsBytesSync([99, 88, 77]);

      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'duress_pin_hash': 'saltD:hashD',
        'e2ee_identity_private_v1_uidA': 'privA',
        'vault_pinless_master_unlock_v1': '{"db_key":"kA","aegis_key_b64":"aA"}',
        'sqlcipher_vault_master_salt_v2': 'c2FsdEE=',
      });
      SharedPreferences.setMockInitialValues({
        'has_pin_set': true,
        'cached_profile_uidA': '{"id":"uidA"}',
        'mekaar_vault_pin_lock_enabled': false,
      });

      // 1. Akun B login duluan lewat alur login publik
      final repoB = AuthRepository(_FakeSupabaseService(null, _FakeSupabaseClient()));
      final userB = await repoB.signInWithUsernameOrEmail('user_b', 'PassB123!');
      expect(userB?.id, equals('uidB'));

      // B tidak pernah membaca material A; material legacy dikarantina utuh (bukan dihapus!)
      final storage = MekaarSecureStorage.instance;
      expect(await repoB.isPINSet(), isFalse);
      expect(await storage.read(key: 'pin_hash'), isNull);
      expect(await storage.read(key: 'pin_hash_uidB'), isNull);
      expect(await storage.read(key: 'legacy_quarantine__pin_hash'), equals('saltA:hashA'));
      expect(await storage.read(key: 'legacy_quarantine__duress_pin_hash'), equals('saltD:hashD'));
      // Pinless legacy dihapus (delete-only), tidak dikarantina
      expect(
        await storage.read(key: 'legacy_quarantine__vault_pinless_master_unlock_v1'),
        isNull,
      );
      expect(legacyDb.existsSync(), isFalse);
      expect(legacyFile.existsSync(), isFalse);
      expect(File('${dbDir.path}/legacy_vault_quarantine/mekaar_vault.db').existsSync(), isTrue);
      expect(File('${appDocsDir.path}/vault_files/.legacy_quarantine/master/recovery_doc.aegis').existsSync(), isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('last_local_auth_user_id'), equals('uidB'));
      expect(prefs.getString('legacy_vault_migration_status'), equals('quarantined'));

      // 2. Pemilik sah (A) login berikutnya lewat alur login publik -> memulihkan seluruh vault utuh
      final repoA = AuthRepository(_FakeSupabaseService(null, _FakeSupabaseClient()));
      final userA = await repoA.signInWithUsernameOrEmail('user_a', 'PassA123!');
      expect(userA?.id, equals('uidA'));

      expect(await repoA.isPINSet(), isTrue);
      expect(await storage.read(key: 'pin_hash_uidA'), equals('saltA:hashA'));
      expect(await storage.read(key: 'duress_pin_hash_uidA'), equals('saltD:hashD'));
      expect(await storage.read(key: 'sqlcipher_vault_master_salt_v2_uidA'), equals('c2FsdEE='));
      expect(
        await storage.read(key: 'vault_pinless_master_unlock_v1_uidA'),
        isNull,
      );
      expect(
        File('${dbDir.path}/${LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uidA')}').existsSync(),
        isTrue,
      );
      expect(
        File('${LocalVaultDatabase.scopedVaultFilesPath(appDocsDir.path, VaultSpace.master, 'uidA')}/recovery_doc.aegis').existsSync(),
        isTrue,
      );
      expect(await storage.read(key: 'legacy_quarantine__pin_hash'), isNull);
      expect(prefs.getString('legacy_vault_migration_status'), equals('migrated'));
      expect(prefs.getString('last_local_auth_user_id'), equals('uidA'));
    });

    test('B-6: cache-B-saja tanpa jejak A & error readAll() menghasilkan karantina (tidak bermigrasi ke pengklaim)', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_b6_quarantine_');
      addTearDown(() async {
        LocalVaultDatabase.instance.databasesDirPathForTest = null;
        LocalVaultDatabase.instance.appDocsDirPathForTest = null;
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });
      LocalVaultDatabase.instance.databasesDirPathForTest =
          (Directory('${tmpRoot.path}/dbs')..createSync(recursive: true)).path;
      LocalVaultDatabase.instance.appDocsDirPathForTest =
          (Directory('${tmpRoot.path}/docs')..createSync(recursive: true)).path;

      // 1. Cache profil uidB saja tanpa bukti kriptografis/E2EE -> unknown -> dikarantina
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'vault_pinless_master_unlock_v1': '{"db_key":"kA","aegis_key_b64":"aA"}',
      });
      SharedPreferences.setMockInitialValues({
        'cached_profile_uidB': '{"id":"uidB"}',
        'has_pin_set': true,
      });

      final repoB = AuthRepository(_FakeSupabaseService('uidB'));
      await repoB.clearStaleLocalStateIfUserChanged('uidB');

      final storage = MekaarSecureStorage.instance;
      expect(await repoB.isPINSet(), isFalse);
      expect(await storage.read(key: 'pin_hash_uidB'), isNull);
      expect(await storage.read(key: 'legacy_quarantine__pin_hash'), equals('saltA:hashA'));

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('legacy_vault_migration_status'), equals('quarantined'));

      // 2. Error saat readAll() meskipun E2EE uidA ada -> fail-closed unknown -> tidak migrasi, status tertahan karantina
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'e2ee_identity_private_v1_uidA': 'privA',
      });
      SharedPreferences.setMockInitialValues({'has_pin_set': true});

      final repoAWithError = AuthRepository(_FakeSupabaseService('uidA'))
        ..secureReadAllForTest = () async => throw Exception('Keystore locked');
      await repoAWithError.clearStaleLocalStateIfUserChanged('uidA');

      final prefs2 = await SharedPreferences.getInstance();
      expect(await storage.read(key: 'pin_hash_uidA'), isNull);
      expect(await storage.read(key: 'legacy_quarantine__pin_hash'), equals('saltA:hashA'));
      expect(prefs2.getString('legacy_vault_migration_status'), equals('quarantined'));

      // Login berikutnya saat Keystore pulih -> mengulang & memulihkan material uidA tuntas
      final repoARecovered = AuthRepository(_FakeSupabaseService('uidA'));
      await repoARecovered.clearStaleLocalStateIfUserChanged('uidA');
      expect(await storage.read(key: 'pin_hash_uidA'), equals('saltA:hashA'));
      expect(await storage.read(key: 'legacy_quarantine__pin_hash'), isNull);
      expect(prefs2.getString('legacy_vault_migration_status'), equals('migrated'));
    });

    test('B-6: konflik tujuan DB/berkas sudah ada melaporkan skippedExistingDestinations & tidak menandai migrated diam-diam', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_b6_collision_');
      addTearDown(() async {
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });

      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);

      // Siapkan DB tujuan uidA SUDAH ADA sekaligus legacy mekaar_vault.db masih ada
      final existingScopedDb = File(
        '${dbDir.path}/${LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uidA')}',
      )..writeAsBytesSync([1, 1, 1]);
      final remainingLegacyDb = File('${dbDir.path}/mekaar_vault.db')
        ..writeAsBytesSync([2, 2, 2]);

      final res = await LocalVaultDatabase.instance.migrateLegacyVaultForVerifiedOwner(
        'uidA',
        databasesDirPath: dbDir.path,
        appDocsDirPath: appDocsDir.path,
      );

      expect(res.complete, isFalse);
      expect(res.skippedExistingDestinations, contains(existingScopedDb.path));
      expect(remainingLegacyDb.existsSync(), isTrue);
      expect(existingScopedDb.existsSync(), isTrue);
    });

    test('Struktural B-5: setPIN tidak menyentuh legacy_vault_migration_status & penulis tunggal hanya clearStale/recover', () {
      final src = File('lib/data/repositories/auth_repository.dart').readAsStringSync();
      final setPinIdx = src.indexOf('Future<void> setPIN(String pin)');
      final hasLegacyIdx = src.indexOf('Future<bool> hasLegacyUnsaltedPinHash()');
      final setPinBody = src.substring(setPinIdx, hasLegacyIdx);
      expect(setPinBody, isNot(contains('_kLegacyMigrationStatusKey')));
      expect(setPinBody, isNot(contains('_writeLegacyMigrationStatus')));
      expect(
        RegExp(r'_writeLegacyMigrationStatus\s*\(').allMatches(src).length,
        lessThanOrEqualTo(5),
      );
    });

    test('T-3 regresi (a): B login duluan realistis (B meng-cache profil+material sendiri) lalu A login: karantina A utuh dan bisa dimigrasi A', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_t3_realistic_b_');
      addTearDown(() async {
        LocalVaultDatabase.instance.databasesDirPathForTest = null;
        LocalVaultDatabase.instance.appDocsDirPathForTest = null;
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });

      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);
      LocalVaultDatabase.instance.databasesDirPathForTest = dbDir.path;
      LocalVaultDatabase.instance.appDocsDirPathForTest = appDocsDir.path;

      File('${dbDir.path}/mekaar_vault.db').writeAsBytesSync([9, 8, 7]);
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'e2ee_identity_private_v1_uidA': 'privA',
        'sqlcipher_vault_master_salt_v2': 'c2FsdEE=',
      });
      SharedPreferences.setMockInitialValues({
        'has_pin_set': true,
        'cached_profile_uidA': '{"id":"uidA"}',
      });

      // 1. Akun B login duluan dan menggunakan perangkat secara realistis (cache profil + PIN + E2EE B)
      final repoB = AuthRepository(_FakeSupabaseService('uidB'));
      await repoB.clearStaleLocalStateIfUserChanged('uidB');
      await repoB.setPIN('654321');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('cached_profile_uidB', '{"id":"uidB"}');
      await MekaarSecureStorage.instance.write(
        key: 'e2ee_identity_private_v1_uidB',
        value: 'privB',
      );
      expect(prefs.getString('legacy_vault_migration_status'), equals('quarantined'));

      // 2. Akun A login sesudah aktivitas B -> provenance beku pra-karantina tetap utuh milik A -> migrasi berhasil!
      final repoA = AuthRepository(_FakeSupabaseService('uidA'));
      await repoA.clearStaleLocalStateIfUserChanged('uidA');

      expect(prefs.getString('legacy_vault_migration_status'), equals('migrated'));
      expect(await MekaarSecureStorage.instance.read(key: 'pin_hash_uidA'), equals('saltA:hashA'));
      expect(await MekaarSecureStorage.instance.read(key: 'sqlcipher_vault_master_salt_v2_uidA'), equals('c2FsdEE='));
      expect(await MekaarSecureStorage.instance.read(key: 'legacy_quarantine__pin_hash'), isNull);
      expect(
        File('${dbDir.path}/${LocalVaultDatabase.scopedDbFileName(VaultSpace.master, 'uidA')}').existsSync(),
        isTrue,
      );
    });

    test('T-3 regresi (b): B tidak bisa mengklaim karantina A (termasuk isExistingColdSession true & PIN B sendiri)', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_t3_b_no_claim_');
      addTearDown(() async {
        LocalVaultDatabase.instance.databasesDirPathForTest = null;
        LocalVaultDatabase.instance.appDocsDirPathForTest = null;
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });
      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);
      LocalVaultDatabase.instance.databasesDirPathForTest = dbDir.path;
      LocalVaultDatabase.instance.appDocsDirPathForTest = appDocsDir.path;

      // Legacy pure v1 (tanpa kunci E2EE ter-scope A), sudah dikarantina saat B pertama kali masuk
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'sqlcipher_vault_master_salt_v2': 'c2FsdEE=',
      });
      SharedPreferences.setMockInitialValues({'has_pin_set': true});

      final repoB = AuthRepository(_FakeSupabaseService('uidB'));
      await repoB.clearStaleLocalStateIfUserChanged('uidB');
      // Kontra-contoh cbc2067: memanggil lagi dg isExistingColdSession=true tidak boleh membuat B mengklaim karantina
      await repoB.clearStaleLocalStateIfUserChanged('uidB', isExistingColdSession: true);

      final storage = MekaarSecureStorage.instance;
      expect(await storage.read(key: 'pin_hash_uidB'), isNull);
      expect(await storage.read(key: 'sqlcipher_vault_master_salt_v2_uidB'), isNull);
      expect(await storage.read(key: 'legacy_quarantine__pin_hash'), equals('saltA:hashA'));
      expect(await repoB.validatePinForUser('000000', userId: 'uidB'), isFalse);
    });

    test('T-3 regresi (c)(d): tujuan secret beda nilai => konflik dinyatakan, sumber utuh, status tidak maju', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_t3_conflict_');
      addTearDown(() async {
        LocalVaultDatabase.instance.databasesDirPathForTest = null;
        LocalVaultDatabase.instance.appDocsDirPathForTest = null;
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });
      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);
      LocalVaultDatabase.instance.databasesDirPathForTest = dbDir.path;
      LocalVaultDatabase.instance.appDocsDirPathForTest = appDocsDir.path;

      FlutterSecureStorage.setMockInitialValues({
        'legacy_quarantine__pin_hash': 'saltLegacy:hashLegacy',
        'pin_hash_uidA': 'saltExisting:hashDifferent',
        'legacy_quarantine__sqlcipher_vault_master_salt_v2': 'bGVnYWN5',
        'sqlcipher_vault_master_salt_v2_uidA': 'ZXhpc3Rpbmc=',
        'e2ee_identity_private_v1_uidA': 'privA',
      });
      SharedPreferences.setMockInitialValues({
        'legacy_quarantine__has_pin_set': true,
      });

      // Uji langsung DatabaseKeyService: konflik nilai berbeda mempertahankan sumber dan gagal
      final keyRes = await DatabaseKeyService.instance.migrateLegacyVaultSecretsToUser('uidA');
      expect(keyRes.complete, isFalse);
      expect(keyRes.failedKeys.any((k) => k.contains('conflict')), isTrue);
      expect(
        await MekaarSecureStorage.instance.read(key: 'legacy_quarantine__sqlcipher_vault_master_salt_v2'),
        equals('bGVnYWN5'),
      );
      expect(
        await MekaarSecureStorage.instance.read(key: 'sqlcipher_vault_master_salt_v2_uidA'),
        equals('ZXhpc3Rpbmc='),
      );

      // Uji AuthRepository: sumber karantina pin_hash tidak boleh dihapus dan status tidak maju ke 'migrated'
      final repoA = AuthRepository(_FakeSupabaseService('uidA'));
      await repoA.clearStaleLocalStateIfUserChanged('uidA');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('legacy_vault_migration_status'), isNot('migrated'));
      expect(
        await MekaarSecureStorage.instance.read(key: 'legacy_quarantine__pin_hash'),
        equals('saltLegacy:hashLegacy'),
      );
      expect(
        await MekaarSecureStorage.instance.read(key: 'pin_hash_uidA'),
        equals('saltExisting:hashDifferent'),
      );
    });

    test('T-3 regresi (e): MissingPluginException pada pemindaian vault => unknown => karantina utuh, bukan lolos', () async {
      // Pastikan path test filesystem NULL sehingga getDatabasesPath() melempar MissingPluginException
      LocalVaultDatabase.instance.databasesDirPathForTest = null;
      LocalVaultDatabase.instance.appDocsDirPathForTest = null;

      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'e2ee_identity_private_v1_uidA': 'privA',
      });
      SharedPreferences.setMockInitialValues({'has_pin_set': true});

      final repoA = AuthRepository(_FakeSupabaseService('uidA'));
      await repoA.clearStaleLocalStateIfUserChanged('uidA');

      // Karena kanal filesystem tidak tersedia (MissingPluginException -> unknown),
      // material TIDAK boleh langsung lolos menjadi migrated; harus tetap terlindungi.
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('legacy_vault_migration_status'), isNot('migrated'));
      expect(await MekaarSecureStorage.instance.read(key: 'pin_hash_uidA'), isNull);
      expect(await MekaarSecureStorage.instance.read(key: 'legacy_quarantine__pin_hash'), equals('saltA:hashA'));
    });

    test('T-3 regresi lanjutan: karantina pra-ada tanpa provenance + konflik klaim kriptografis tetap gagal-tutup', () async {
      final tmpRoot = await Directory.systemTemp.createTemp('mekaar_t3_preexisting_');
      addTearDown(() async {
        LocalVaultDatabase.instance.databasesDirPathForTest = null;
        LocalVaultDatabase.instance.appDocsDirPathForTest = null;
        if (await tmpRoot.exists()) {
          await tmpRoot.delete(recursive: true);
        }
      });
      final dbDir = Directory('${tmpRoot.path}/dbs')..createSync(recursive: true);
      final appDocsDir = Directory('${tmpRoot.path}/docs')..createSync(recursive: true);
      LocalVaultDatabase.instance.databasesDirPathForTest = dbDir.path;
      LocalVaultDatabase.instance.appDocsDirPathForTest = appDocsDir.path;

      // 1. Karantina pra-T-3 (belum ada legacy_quarantine_provenance_v1) + akun B sudah punya kunci sendiri
      //    => tidak boleh mensintesis provenance milik B saat hasQuarantined == true.
      FlutterSecureStorage.setMockInitialValues({
        'legacy_quarantine__pin_hash': 'saltA:hashA',
        'pin_hash_uidB': 'saltB:hashB',
        'e2ee_identity_private_v1_uidB': 'privB',
      });
      SharedPreferences.setMockInitialValues({
        'legacy_quarantine__has_pin_set': true,
        'legacy_vault_migration_status': 'quarantined',
      });

      final repoB = AuthRepository(_FakeSupabaseService('uidB'));
      await repoB.clearStaleLocalStateIfUserChanged('uidB');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('legacy_quarantine_provenance_v1'), isNull);
      expect(prefs.getString('legacy_vault_migration_status'), equals('quarantined'));
      expect(
        await MekaarSecureStorage.instance.read(key: 'legacy_quarantine__pin_hash'),
        equals('saltA:hashA'),
      );

      // 2. Klaim kriptografis validatePIN atas karantina ditolak bila provenance berkonflik (milik uidA)
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': 'saltA:hashA',
        'e2ee_identity_private_v1_uidA': 'privA',
      });
      SharedPreferences.setMockInitialValues({'has_pin_set': true});
      final repoInitA = AuthRepository(_FakeSupabaseService('uidB'));
      await repoInitA.clearStaleLocalStateIfUserChanged('uidB');

      final repoBCheck = AuthRepository(_FakeSupabaseService('uidB'));
      // Buat PIN karantina memakai format salt:hash Argon2id nyata lewat setPIN A lalu karantina
      final repoSetupA = AuthRepository(_FakeSupabaseService('uidA'));
      FlutterSecureStorage.setMockInitialValues({
        'e2ee_identity_private_v1_uidA': 'privA',
      });
      SharedPreferences.setMockInitialValues({});
      await repoSetupA.setPIN('112233');
      final realHashA = (await MekaarSecureStorage.instance.read(key: 'pin_hash_uidA'))!;
      FlutterSecureStorage.setMockInitialValues({
        'pin_hash': realHashA,
        'e2ee_identity_private_v1_uidA': 'privA',
      });
      SharedPreferences.setMockInitialValues({'has_pin_set': true});
      await repoBCheck.clearStaleLocalStateIfUserChanged('uidB');

      // Sekarang karantina menyimpan realHashA dengan frozen provenance uidA ->
      // meskipun B memasukkan '112233', validatePinForUser(userId: 'uidB') WAJIB false & nol migrasi ke B.
      expect(await repoBCheck.validatePinForUser('112233', userId: 'uidB'), isFalse);
      expect(await MekaarSecureStorage.instance.read(key: 'pin_hash_uidB'), isNull);
      expect(await MekaarSecureStorage.instance.read(key: 'legacy_quarantine__pin_hash'), equals(realHashA));

      // 3. Bila pemulihan A gagal parsial (mis. destination DB/hash konflik -> recovered == false),
      //    validatePinForUser TIDAK boleh mengembalikan true ataupun menyetel has_pin_set true.
      FlutterSecureStorage.setMockInitialValues({
        'legacy_quarantine__pin_hash': realHashA,
        'pin_hash_uidA': 'saltOther:hashDifferent',
        'legacy_quarantine__sqlcipher_vault_master_salt_v2': 'c2FsdEE=',
        'sqlcipher_vault_master_salt_v2_uidA': 'b3RoZXI=',
        'e2ee_identity_private_v1_uidA': 'privA',
      });
      SharedPreferences.setMockInitialValues({
        'legacy_quarantine__has_pin_set': true,
        'legacy_vault_migration_status': 'quarantined',
        'legacy_quarantine_provenance_v1': jsonEncode({
          'scan_ok': true,
          'strong_owners': ['uidA'],
        }),
      });
      final repoA = AuthRepository(_FakeSupabaseService('uidA'));
      expect(await repoA.validatePinForUser('112233', userId: 'uidA'), isFalse);
      final prefsAfterFail = await SharedPreferences.getInstance();
      expect(prefsAfterFail.getString('legacy_vault_migration_status'), equals('quarantined'));
    });
  });
}
