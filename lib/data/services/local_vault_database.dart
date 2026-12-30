import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:logger/logger.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';
import '../models/vault_item.dart';
import 'aegis_memory_guard_service.dart';
import 'aegis_shredder_service.dart';
import 'aegis_stream_cipher_service.dart';
import 'database_key_service.dart';
import 'supabase_service.dart';

/// Hasil migrasi/karantina berkas DB SQLCipher & `.aegis` legacy (B-5, B-6).
class VaultLegacyMigrationResult {
  final int migratedDbCount;
  final int migratedFilesCount;
  final List<String> skippedExistingDestinations;
  final List<String> failedPaths;

  const VaultLegacyMigrationResult({
    required this.migratedDbCount,
    required this.migratedFilesCount,
    required this.skippedExistingDestinations,
    required this.failedPaths,
  });

  bool get complete => failedPaths.isEmpty && skippedExistingDestinations.isEmpty;
}

/// Hasil penghapusan brankas per-UID agar kegagalan parsial terlaporkan (B-7).
class VaultWipeResult {
  final String userId;
  final int deletedDbFiles;
  final int deletedVaultFiles;
  final List<String> failedPaths;
  final bool secretsWipeFailed;

  const VaultWipeResult({
    required this.userId,
    required this.deletedDbFiles,
    required this.deletedVaultFiles,
    required this.failedPaths,
    required this.secretsWipeFailed,
  });

  bool get complete => failedPaths.isEmpty && !secretsWipeFailed;
}

/// Database SQLite lokal terenkripsi (SQLCipher AES-256) untuk Brankas Berkas 2-Jalur.
///
/// Fitur Keamanan:
/// 1. Terkunci matematis menggunakan KDF (Argon2id / PBKDF2 legacy) per jalur masuk:
///    - Master (`mekaar_vault.db`)
///    - Guest (`mekaar_vault_guest.db`)
/// 2. Database antar ruang terisolasi fisik dan kriptografis secara total.
/// 3. Migrasi otomatis dari SQLite plaintext legacy khusus ruang Master disertai shredding.
class LocalVaultDatabase {
  LocalVaultDatabase._();
  static final LocalVaultDatabase instance = LocalVaultDatabase._();

  static final Logger _logger = Logger();
  static const String _tableName = 'vault_items';
  static const int _dbVersion = 1;

  Database? _db;
  Completer<Database>? _dbInitCompleter;
  VaultSpace _activeSpace = VaultSpace.master;
  String? _activeUserId;

  @visibleForTesting
  String? Function()? sessionUserIdResolverForTest;

  @visibleForTesting
  String? databasesDirPathForTest;

  @visibleForTesting
  String? appDocsDirPathForTest;

  @visibleForTesting
  void setActiveUserIdForTest(String? uid) {
    _activeUserId = uid;
  }

  /// Menstandarkan segmen ID akun untuk penamaan berkas & direktori brankas.
  static String? sanitizeUserId(String? userId) {
    final clean = userId?.trim();
    if (clean == null || clean.isEmpty) return null;
    return clean.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  }

  /// Menghasilkan nama berkas SQLCipher brankas yang terscope per-UID (PM-09).
  static String scopedDbFileName(VaultSpace space, String? userId) {
    final safeUid = sanitizeUserId(userId);
    if (safeUid == null) return space.dbFileName;
    final base = space.dbFileName.replaceFirst('.db', '');
    return '${base}_$safeUid.db';
  }

  /// Menghasilkan path direktori berkas `.aegis` yang terscope per-UID & ruang PIN.
  static String scopedVaultFilesPath(
    String appDocsPath,
    VaultSpace space,
    String? userId,
  ) {
    final safeUid = sanitizeUserId(userId);
    if (safeUid == null) {
      return '$appDocsPath/vault_files/${space.folderName}';
    }
    return '$appDocsPath/vault_files/$safeUid/${space.folderName}';
  }

  /// Fase 4D: *auto-rekey* brankas SQLCipher dari Argon2id 19 MiB ke 64 MiB.
  /// Penanda migrasi hanya ditulis SETELAH `PRAGMA rekey` berhasil.
  Future<bool> upgradeVaultKdf19mTo64mIfNeeded({
    required Database db,
    required String pin,
    required VaultSpace space,
    String? userId,
  }) async {
    final alreadyMigrated = await DatabaseKeyService.instance
        .isVaultKdf64mMigrated(space: space, userId: userId);
    if (alreadyMigrated) return false;

    final newHexKey = await DatabaseKeyService.instance.deriveVaultKey64mHex(
      pin,
      space: space,
      userId: userId,
    );
    final escaped = newHexKey.replaceAll("'", "''");
    await db.rawQuery("PRAGMA rekey = '$escaped'");
    await DatabaseKeyService.instance.markVaultKdf64mMigrated(
      space: space,
      userId: userId,
    );
    return true;
  }

  /// Fase 4D: menyatukan berkas `.aegis` dari direktori brankas legacy non-UID
  /// ke direktori terpadu [scopedVaultFilesPath] secara idempoten tanpa menimpa.
  static Future<int> unifyLegacyVaultDirectories({
    required String appDocsPath,
    required String userId,
  }) async {
    final safeUid = sanitizeUserId(userId);
    if (safeUid == null) return 0;

    var movedCount = 0;
    for (final space in VaultSpace.values) {
      final legacyDir = Directory('$appDocsPath/vault_files/${space.folderName}');
      if (!await legacyDir.exists()) continue;

      final targetDir = Directory(
        scopedVaultFilesPath(appDocsPath, space, safeUid),
      );
      await targetDir.create(recursive: true);

      await for (final entity in legacyDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final fileName = entity.uri.pathSegments.last;
        final destFile = File('${targetDir.path}/$fileName');
        if (await destFile.exists()) continue;
        await entity.rename(destFile.path);
        movedCount++;
      }
    }
    return movedCount;
  }

  String? _resolveEffectiveUserId(String? explicitUserId) {
    final clean = explicitUserId?.trim();
    if (clean != null && clean.isNotEmpty) return clean;
    if (sessionUserIdResolverForTest != null) {
      return sessionUserIdResolverForTest!();
    }
    if (SupabaseService.isInitialized) {
      return SupabaseService().currentUserId;
    }
    return null;
  }

  /// Memeriksa apakah brankas sedang dalam status terbuka
  bool get isUnlocked => _db != null && _db!.isOpen;

  /// Ruang brankas yang sedang aktif saat ini.
  VaultSpace get activeSpace => _activeSpace;

  /// ID akun pemilik brankas yang sedang dibuka.
  String? get activeUserId => _activeUserId;

  /// Membuka brankas berkas menggunakan kunci enkripsi SQLCipher yang diturunkan dari PIN.
  Future<Database> openVault({
    required String key,
    VaultSpace? space,
    String? pin,
    String? userId,
  }) async {
    if (_db != null && _db!.isOpen) {
      await _db!.close();
      _db = null;
      _dbInitCompleter = null;
    }

    final resolvedSpace = DatabaseKeyService.resolveVaultSpace(space: space);
    final resolvedUserId = _resolveEffectiveUserId(userId);
    _activeSpace = resolvedSpace;
    _activeUserId = resolvedUserId;
    _dbInitCompleter = Completer<Database>();

    try {
      final dbPath = await getDatabasesPath();
      final fileName = scopedDbFileName(resolvedSpace, resolvedUserId);
      final path = '$dbPath/$fileName';

      // Migrasi SQLite plaintext legacy hanya saat konteks single-account lama (tanpa UID scope)
      if (resolvedSpace == VaultSpace.master && resolvedUserId == null) {
        await _checkAndMigrateLegacyPlaintextDb(path, key);
      }

      try {
        _db = await openDatabase(
          path,
          password: key,
          version: _dbVersion,
          onCreate: _onCreate,
        );
      } catch (openErr) {
        // Coba auto-migrasi dari legacy SQLCipher key jika db sudah ada tapi belum di-rekey ke Argon2id v2
        var legacyKey = DatabaseKeyService.instance.activeLegacyVaultKey;
        if (legacyKey == null && pin != null && pin.isNotEmpty) {
          try {
            legacyKey = await DatabaseKeyService.instance.deriveLegacyVaultKey(
              pin,
              space: resolvedSpace,
            );
          } catch (_) {}
        }
        if (legacyKey != null && await File(path).exists()) {
          _logger.w('Mencoba membuka brankas dengan legacy PBKDF2 key dan re-key ke Argon2id v2...');
          _db = await openDatabase(
            path,
            password: legacyKey,
            version: _dbVersion,
            onCreate: _onCreate,
          );
          // Rekey SQLCipher database ke key Argon2id v2 yang baru
          await _db!.execute("PRAGMA rekey = '$key';");
          _logger.i('✅ Rekey database brankas ke Argon2id v2 berhasil!');
        } else {
          rethrow;
        }
      }

      // Perbaiki path berkas .aegis lama bila database baru saja dimigrasikan ke UID
      if (resolvedUserId != null) {
        try {
          final appDocDir = await getApplicationDocumentsDirectory();
          await rewriteLegacyLocalPathsInDb(
            _db!,
            appDocsPath: appDocDir.path,
            space: resolvedSpace,
            userId: resolvedUserId,
          );
        } catch (e) {
          _logger.w('Gagal menyesuaikan local_path brankas pasca migrasi: $e');
        }
      }

      _dbInitCompleter!.complete(_db!);
      return _db!;
    } catch (e, stack) {
      _logger.e('Gagal menginisialisasi database brankas SQLCipher: $e', error: e, stackTrace: stack);
      // T-8 (#2): Hindari unhandled async error di zone bila tidak ada waiter lain.
      _dbInitCompleter?.future.ignore();
      _dbInitCompleter?.completeError(e, stack);
      _dbInitCompleter = null;
      rethrow;
    }
  }

  /// Melakukan re-keying database brankas dan berkas `.aegis` secara atomik
  /// ketika PIN pemilik jalur tersebut diubah.
  ///
  /// Seluruh berkas `.aegis` di-staging ke `.rekey` terlebih dahulu; jika salah satu
  /// gagal, semua file `.rekey` dibersihkan, kunci baru di-zeroize, dan DB/berkas
  /// asli tetap utuh tanpa menjadi yatim (`return false`).
  Future<bool> rekeyOpenVault({
    required VaultSpace space,
    required String newPin,
  }) async {
    if (_db == null || !_db!.isOpen || _activeSpace != space) {
      return false;
    }

    final oldSlotId = DatabaseKeyService.instance.activeVaultKeySlotId;
    final derived = await DatabaseKeyService.instance.deriveVaultKeyForRekey(
      newPin,
      space: space,
    );

    final stagedMoves = <({String rekeyPath, String originalPath})>[];

    Future<void> cleanupStagingAndNewSlot() async {
      for (final staged in stagedMoves) {
        try {
          await DatabaseKeyService.instance.shredFile(File(staged.rekeyPath));
        } catch (_) {}
      }
      if (derived.slotId != null && derived.slotId != oldSlotId) {
        try {
          await AegisMemoryGuardService.instance.zeroizeKey(derived.slotId!);
        } catch (_) {}
      }
    }

    try {
      final rows = await _db!.query(_tableName);
      final aegisItems = <VaultItem>[];
      for (final row in rows) {
        final item = VaultItem.fromMap(row);
        if (!item.localPath.endsWith('.aegis')) continue;
        if (await File(item.localPath).exists()) {
          aegisItems.add(item);
        }
      }

      if (aegisItems.isNotEmpty) {
        if (oldSlotId == null || derived.slotId == null) {
          await cleanupStagingAndNewSlot();
          return false;
        }
        if (oldSlotId != derived.slotId) {
          for (final item in aegisItems) {
            File? tempPlain;
            final rekeyPath = '${item.localPath}.rekey';
            try {
              tempPlain =
                  await AegisStreamCipherService.instance.decryptToTempFile(
                encryptedPath: item.localPath,
                keySlotId: oldSlotId,
                fileExtension: item.fileName.split('.').last,
              );
              await AegisStreamCipherService.instance.encryptFileStream(
                srcPath: tempPlain.path,
                dstPath: rekeyPath,
                keySlotId: derived.slotId!,
              );
              stagedMoves.add((rekeyPath: rekeyPath, originalPath: item.localPath));
            } catch (e) {
              _logger.w(
                'Rekey brankas dibatalkan karena gagal re-enkripsi ${item.fileName}: $e',
              );
              try {
                await DatabaseKeyService.instance.shredFile(File(rekeyPath));
              } catch (_) {}
              await cleanupStagingAndNewSlot();
              return false;
            } finally {
              if (tempPlain != null) {
                try {
                  await DatabaseKeyService.instance.shredFile(tempPlain);
                } catch (_) {}
              }
            }
          }
        }
      }

      // Semua berkas .rekey sudah siap — baru rekey SQLCipher DB dan swap berkas.
      await _db!.execute("PRAGMA rekey = '${derived.key}';");

      for (final staged in stagedMoves) {
        await File(staged.rekeyPath).rename(staged.originalPath);
      }

      DatabaseKeyService.instance.setActiveVaultKey(
        derived.key,
        space: space,
        slotId: derived.slotId,
      );

      if (oldSlotId != null &&
          derived.slotId != null &&
          oldSlotId != derived.slotId) {
        try {
          await AegisMemoryGuardService.instance.zeroizeKey(oldSlotId);
        } catch (_) {}
      }

      return true;
    } catch (e) {
      _logger.e('Rekey brankas gagal secara keseluruhan: $e');
      await cleanupStagingAndNewSlot();
      return false;
    }
  }

  /// Memeriksa apakah berkas database brankas untuk [space] sudah ada di disk.
  Future<bool> hasVaultDbOnDisk({
    required VaultSpace space,
    String? userId,
    String? databasesDirPath,
  }) async {
    final resolvedUserId = _resolveEffectiveUserId(userId);
    final dbPath = await _resolveDbDir(databasesDirPath);
    final fileName = scopedDbFileName(space, resolvedUserId);
    return File('$dbPath/$fileName').exists();
  }

  /// Merekey brankas berkas baik saat sudah terbuka maupun saat masih terkunci
  /// (membuka sementara memakai [oldPin], lalu memanggil [rekeyOpenVault]).
  Future<bool> rekeyVaultWithOldPin({
    required VaultSpace space,
    required String oldPin,
    required String newPin,
    String? userId,
    String? databasesDirPath,
  }) async {
    if (_db != null && _db!.isOpen && _activeSpace == space) {
      return rekeyOpenVault(space: space, newPin: newPin);
    }

    final exists = await hasVaultDbOnDisk(
      space: space,
      userId: userId,
      databasesDirPath: databasesDirPath,
    );
    if (!exists) return true;

    try {
      final oldKey = await DatabaseKeyService.instance.deriveVaultKey(
        oldPin,
        space: space,
        userId: userId,
      );
      DatabaseKeyService.instance.setActiveVaultKey(oldKey, space: space);
      await openVault(
        key: oldKey,
        space: space,
        pin: oldPin,
        userId: userId,
      );
      final rekeyed = await rekeyOpenVault(space: space, newPin: newPin);
      if (!rekeyed) {
        await close();
        await DatabaseKeyService.instance.lockVault();
      }
      return rekeyed;
    } catch (e) {
      _logger.e('Gagal membuka & merekey brankas terkunci ($space): $e');
      try {
        await close();
        await DatabaseKeyService.instance.lockVault();
      } catch (_) {}
      return false;
    }
  }

  Future<Database> get database async {
    if (_db != null && _db!.isOpen) return _db!;

    if (_dbInitCompleter != null) {
      return _dbInitCompleter!.future;
    }

    final activeKey = DatabaseKeyService.instance.activeVaultKey;
    if (activeKey == null) {
      throw StateError('Brankas berkas terkunci. Verifikasi PIN diperlukan untuk membuka database.');
    }

    return openVault(
      key: activeKey,
      space: DatabaseKeyService.instance.activeVaultSpace,
      userId: _activeUserId,
    );
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE $_tableName (
        id TEXT PRIMARY KEY,
        original_message_id TEXT,
        file_name TEXT NOT NULL,
        file_type TEXT NOT NULL,
        local_path TEXT NOT NULL,
        file_size INTEGER NOT NULL,
        mime_type TEXT,
        sender_name TEXT,
        sender_id TEXT,
        room_id TEXT,
        saved_at TEXT NOT NULL
      )
    ''');

    await db.execute(
      'CREATE INDEX idx_vault_file_type ON $_tableName(file_type)',
    );
    await db.execute(
      'CREATE INDEX idx_vault_saved_at ON $_tableName(saved_at DESC)',
    );
  }

  /// Memeriksa apakah file lokal masih berformat SQLite teks polos (legacy).
  /// Jika ya, migrasikan datanya ke database SQLCipher terenkripsi, lalu musnahkan file lama.
  Future<void> _checkAndMigrateLegacyPlaintextDb(String path, String key) async {
    final file = File(path);
    if (!await file.exists()) return;

    try {
      final raf = await file.open(mode: FileMode.read);
      final headerBytes = await raf.read(16);
      await raf.close();

      const sqliteMagic = [
        0x53, 0x51, 0x4c, 0x69, 0x74, 0x65, 0x20, 0x66,
        0x6f, 0x72, 0x6d, 0x61, 0x74, 0x20, 0x33, 0x00,
      ];

      bool isLegacyPlaintext = true;
      if (headerBytes.length >= 16) {
        for (int i = 0; i < 16; i++) {
          if (headerBytes[i] != sqliteMagic[i]) {
            isLegacyPlaintext = false;
            break;
          }
        }
      } else {
        isLegacyPlaintext = false;
      }

      if (!isLegacyPlaintext) return;

      _logger.w('⚠️ Terdeteksi database brankas lama (plaintext). Memulai auto-migrasi ke SQLCipher...');
      final legacyPath = '$path.legacy_plaintext';
      await file.rename(legacyPath);

      final legacyDb = await openDatabase(legacyPath);
      List<Map<String, dynamic>> rows = [];
      try {
        rows = await legacyDb.query(_tableName);
      } catch (_) {}
      await legacyDb.close();

      final encryptedDb = await openDatabase(
        path,
        password: key,
        version: _dbVersion,
        onCreate: _onCreate,
      );

      if (rows.isNotEmpty) {
        final batch = encryptedDb.batch();
        for (final row in rows) {
          batch.insert(_tableName, row, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      }
      await encryptedDb.close();

      await DatabaseKeyService.instance.shredFile(File(legacyPath));
      _logger.i('✅ Auto-migrasi brankas ke SQLCipher selesai. File plaintext lama telah dimusnahkan secara forensik.');
    } catch (e, st) {
      _logger.e('Gagal melakukan migrasi database brankas legacy: $e', error: e, stackTrace: st);
    }
  }

  /// Memasukkan item berkas baru ke brankas.
  Future<void> insertItem(VaultItem item) async {
    try {
      final db = await database;
      await db.insert(
        _tableName,
        item.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.e('Gagal menyimpan item ke brankas: $e');
      rethrow;
    }
  }

  /// Mengambil daftar item brankas dengan filter tipe dan query pencarian opsional.
  Future<List<VaultItem>> getItems({
    VaultFileType? filter,
    String? query,
  }) async {
    try {
      final db = await database;
      final whereClauses = <String>[];
      final whereArgs = <dynamic>[];

      if (filter != null) {
        whereClauses.add('file_type = ?');
        whereArgs.add(filter.name);
      }

      if (query != null && query.trim().isNotEmpty) {
        whereClauses.add('(file_name LIKE ? OR sender_name LIKE ?)');
        final escaped = '%${query.trim()}%';
        whereArgs.add(escaped);
        whereArgs.add(escaped);
      }

      final whereString =
          whereClauses.isNotEmpty ? whereClauses.join(' AND ') : null;

      final results = await db.query(
        _tableName,
        where: whereString,
        whereArgs: whereArgs.isNotEmpty ? whereArgs : null,
        orderBy: 'saved_at DESC',
      );

      return results.map((map) => VaultItem.fromMap(map)).toList();
    } catch (e) {
      _logger.e('Gagal memuat item brankas: $e');
      return [];
    }
  }

  /// Mengambil satu item berdasarkan ID.
  Future<VaultItem?> getItemById(String id) async {
    try {
      final db = await database;
      final results = await db.query(
        _tableName,
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      if (results.isEmpty) return null;
      return VaultItem.fromMap(results.first);
    } catch (e) {
      _logger.e('Gagal mengambil item brankas by ID: $e');
      return null;
    }
  }

  /// Menghapus catatan item dari database brankas.
  Future<int> deleteItem(String id) async {
    try {
      final db = await database;
      return await db.delete(
        _tableName,
        where: 'id = ?',
        whereArgs: [id],
      );
    } catch (e) {
      _logger.e('Gagal menghapus item dari brankas: $e');
      return 0;
    }
  }

  /// Menghitung jumlah berkas di brankas berdasarkan tipe.
  Future<int> countItems({VaultFileType? filter}) async {
    try {
      final db = await database;
      String? whereString;
      List<dynamic>? whereArgs;

      if (filter != null) {
        whereString = 'file_type = ?';
        whereArgs = [filter.name];
      }

      final result = await db.rawQuery(
        'SELECT COUNT(*) as count FROM $_tableName${whereString != null ? " WHERE $whereString" : ""}',
        whereArgs,
      );

      return Sqflite.firstIntValue(result) ?? 0;
    } catch (e) {
      _logger.e('Gagal menghitung item brankas: $e');
      return 0;
    }
  }

  /// Menutup koneksi database (untuk testing atau saat reset akun).
  Future<void> close() async {
    _activeSpace = VaultSpace.master;
    _activeUserId = null;
    if (_db != null && _db!.isOpen) {
      await _db!.close();
      _db = null;
      _dbInitCompleter = null;
    }
  }

  /// Menulis ulang kolom `vault_items.local_path` yang masih menunjuk ke direktori
  /// legacy unscoped (`vault_files/<space>/...`) ke direktori ter-scope UID
  /// (`vault_files/<uid>/<space>/...`) setelah migrasi pemilik terverifikasi (T-E3-4).
  static Future<int> rewriteLegacyLocalPathsInDb(
    Database db, {
    required String appDocsPath,
    required VaultSpace space,
    required String userId,
  }) async {
    final safeUid = sanitizeUserId(userId);
    if (safeUid == null) return 0;

    final legacyFolderMarker = '/vault_files/${space.folderName}/';
    final scopedBase = scopedVaultFilesPath(appDocsPath, space, userId);
    final rows = await db.query(
      _tableName,
      columns: ['id', 'local_path'],
    );

    var updated = 0;
    for (final row in rows) {
      final id = row['id'] as String?;
      final rawPath = row['local_path'] as String?;
      if (id == null || rawPath == null || rawPath.isEmpty) continue;
      final normalized = rawPath.replaceAll('\\', '/');
      final markerIdx = normalized.indexOf(legacyFolderMarker);
      if (markerIdx == -1) continue;
      final fileRel = normalized.substring(markerIdx + legacyFolderMarker.length);
      if (fileRel.isEmpty) continue;
      final nextPath = '$scopedBase/$fileRel';
      if (nextPath != rawPath) {
        await db.update(
          _tableName,
          {'local_path': nextPath},
          where: 'id = ?',
          whereArgs: [id],
        );
        updated++;
      }
    }
    return updated;
  }

  Future<String> _resolveDbDir([String? override]) async =>
      override ?? databasesDirPathForTest ?? await getDatabasesPath();

  Future<String> _resolveAppDocsDir([String? override]) async =>
      override ??
      appDocsDirPathForTest ??
      (await getApplicationDocumentsDirectory()).path;

  /// Mengumpulkan seluruh pemilik UID yang sudah memiliki DB/direktori brankas
  /// ter-scope pada sistem berkas lokal (B-6). Melempar jika direktori gagal dipindai.
  Future<Set<String>> listScopedVaultOwnerIds({
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final owners = <String>{};
    final dbPath = await _resolveDbDir(databasesDirPath);
    final dbDir = Directory(dbPath);
    if (await dbDir.exists()) {
      await for (final entity in dbDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : entity.path.split(Platform.pathSeparator).last;
        for (final prefix in const [
          'mekaar_vault_guest_',
          'mekaar_vault_decoy_',
          'mekaar_vault_',
        ]) {
          if (name.startsWith(prefix) && name.endsWith('.db')) {
            final candidate = name.substring(
              prefix.length,
              name.length - '.db'.length,
            );
            if (candidate.isNotEmpty &&
                candidate != 'guest' &&
                candidate != 'decoy') {
              owners.add(candidate);
            }
            break;
          }
        }
      }
    }

    final resolvedAppDocs = await _resolveAppDocsDir(appDocsDirPath);
    final vaultFilesRoot = Directory('$resolvedAppDocs/vault_files');
    if (await vaultFilesRoot.exists()) {
      await for (final entity in vaultFilesRoot.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final dirName = entity.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull ??
            entity.path.split(Platform.pathSeparator).last;
        if (dirName.isNotEmpty &&
            dirName != 'master' &&
            dirName != 'guest' &&
            dirName != 'duress' &&
            dirName != '.legacy_quarantine') {
          owners.add(dirName);
        }
      }
    }

    return owners;
  }

  /// Apakah ada berkas DB / folder `.aegis` yang berada di area karantina legacy (T-3).
  Future<bool> hasQuarantinedLegacyVault({
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final dbPath = await _resolveDbDir(databasesDirPath);
    for (final space in VaultSpace.values) {
      if (await File('$dbPath/legacy_vault_quarantine/${space.dbFileName}').exists()) {
        return true;
      }
    }

    final resolvedAppDocs = await _resolveAppDocsDir(appDocsDirPath);
    for (final space in VaultSpace.values) {
      final dir = Directory(
        '$resolvedAppDocs/vault_files/.legacy_quarantine/${space.folderName}',
      );
      if (await dir.exists() && !(await dir.list(followLinks: false).isEmpty)) {
        return true;
      }
    }
    return false;
  }

  /// Apakah ada berkas DB / folder `.aegis` legacy aktif ataupun di karantina (B-5).
  Future<bool> hasAnyUnscopedOrQuarantinedLegacyVault({
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final dbPath = await _resolveDbDir(databasesDirPath);
    for (final space in VaultSpace.values) {
      if (await File('$dbPath/${space.dbFileName}').exists()) return true;
      if (await File('$dbPath/legacy_vault_quarantine/${space.dbFileName}').exists()) {
        return true;
      }
    }

    final resolvedAppDocs = await _resolveAppDocsDir(appDocsDirPath);
    for (final space in VaultSpace.values) {
      for (final dir in [
        Directory('$resolvedAppDocs/vault_files/${space.folderName}'),
        Directory('$resolvedAppDocs/vault_files/.legacy_quarantine/${space.folderName}'),
      ]) {
        if (await dir.exists() && !(await dir.list(followLinks: false).isEmpty)) {
          return true;
        }
      }
    }
    return false;
  }

  Future<bool> _moveFileVerified(
    File src,
    File dst,
    List<String> skippedExistingDestinations,
    List<String> failedPaths,
  ) async {
    if (!await src.exists()) return false;
    if (await dst.exists()) {
      skippedExistingDestinations.add(dst.path);
      return false;
    }
    try {
      await dst.parent.create(recursive: true);
      final srcLen = await src.length();
      try {
        await src.rename(dst.path);
      } catch (_) {
        await src.copy(dst.path);
        final dstLen = await dst.length();
        if (dstLen != srcLen) {
          failedPaths.add(src.path);
          return false;
        }
        await src.delete();
      }
      if (!await dst.exists()) {
        failedPaths.add(dst.path);
        return false;
      }
      return true;
    } catch (e) {
      _logger.w('Gagal memindahkan berkas brankas ${src.path} -> ${dst.path}: $e');
      failedPaths.add(src.path);
      return false;
    }
  }

  /// Mengarantina utuh DB SQLCipher & `.aegis` legacy unscoped ke area karantina
  /// saat login pengguna lain (tidak menghapus dan tidak menimpa data ada) (B-5).
  Future<VaultLegacyMigrationResult> quarantineLegacyVault({
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    var movedDb = 0;
    var movedFiles = 0;
    final skippedExisting = <String>[];
    final failedPaths = <String>[];

    try {
      await close();
    } catch (_) {}

    try {
      final dbPath = await _resolveDbDir(databasesDirPath);
      final qDbDir = Directory('$dbPath/legacy_vault_quarantine');
      for (final space in VaultSpace.values) {
        final srcBase = '$dbPath/${space.dbFileName}';
        final dstBase = '${qDbDir.path}/${space.dbFileName}';
        var spaceMoved = false;
        for (final suffix in const ['', '-wal', '-shm', '-journal']) {
          final moved = await _moveFileVerified(
            File('$srcBase$suffix'),
            File('$dstBase$suffix'),
            skippedExisting,
            failedPaths,
          );
          if (moved && suffix.isEmpty) spaceMoved = true;
        }
        if (spaceMoved) movedDb++;
      }
    } on MissingPluginException {
      rethrow;
    } catch (e) {
      _logger.w('Gagal mengarantina DB brankas legacy: $e');
      failedPaths.add('quarantine_db');
    }

    try {
      final resolvedAppDocs = await _resolveAppDocsDir(appDocsDirPath);
      for (final space in VaultSpace.values) {
        final legacyDir = Directory('$resolvedAppDocs/vault_files/${space.folderName}');
        if (!await legacyDir.exists()) continue;
        final qDir = Directory(
          '$resolvedAppDocs/vault_files/.legacy_quarantine/${space.folderName}',
        );
        await qDir.create(recursive: true);

        await for (final entity in legacyDir.list(recursive: false, followLinks: false)) {
          if (entity is File) {
            final fileName = entity.uri.pathSegments.isNotEmpty
                ? entity.uri.pathSegments.last
                : entity.path.split(Platform.pathSeparator).last;
            final moved = await _moveFileVerified(
              entity,
              File('${qDir.path}/$fileName'),
              skippedExisting,
              failedPaths,
            );
            if (moved) movedFiles++;
          }
        }
        try {
          if (await legacyDir.list(followLinks: false).isEmpty) {
            await legacyDir.delete();
          }
        } catch (_) {}
      }
    } on MissingPluginException {
      rethrow;
    } catch (e) {
      _logger.w('Gagal mengarantina berkas .aegis legacy: $e');
      failedPaths.add('quarantine_files');
    }

    return VaultLegacyMigrationResult(
      migratedDbCount: movedDb,
      migratedFilesCount: movedFiles,
      skippedExistingDestinations: List<String>.unmodifiable(skippedExisting),
      failedPaths: List<String>.unmodifiable(failedPaths),
    );
  }

  /// Memigrasikan berkas DB SQLCipher legacy & karantina (`mekaar_vault*.db`)
  /// beserta `.aegis` unscoped ke ruang ter-scope milik [userId] HANYA setelah
  /// kepemilikan akun terverifikasi (T-E3-4, B-5, B-6).
  Future<VaultLegacyMigrationResult> migrateLegacyVaultForVerifiedOwner(
    String userId, {
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final safeUid = sanitizeUserId(userId);
    if (safeUid == null) {
      return const VaultLegacyMigrationResult(
        migratedDbCount: 0,
        migratedFilesCount: 0,
        skippedExistingDestinations: [],
        failedPaths: ['invalid_user_id'],
      );
    }

    var movedDb = 0;
    var movedFiles = 0;
    final skippedExisting = <String>[];
    final failedPaths = <String>[];

    try {
      await close();
    } catch (_) {}

    try {
      final dbPath = await _resolveDbDir(databasesDirPath);
      for (final space in VaultSpace.values) {
        final scopedDbPath = '$dbPath/${scopedDbFileName(space, userId)}';
        for (final sourceBase in <String>[
          '$dbPath/legacy_vault_quarantine/${space.dbFileName}',
          '$dbPath/${space.dbFileName}',
        ]) {
          var spaceMoved = false;
          for (final suffix in const ['', '-wal', '-shm', '-journal']) {
            final moved = await _moveFileVerified(
              File('$sourceBase$suffix'),
              File('$scopedDbPath$suffix'),
              skippedExisting,
              failedPaths,
            );
            if (moved && suffix.isEmpty) spaceMoved = true;
          }
          if (spaceMoved) movedDb++;
        }
      }
    } on MissingPluginException {
      rethrow;
    } catch (e) {
      _logger.w('Gagal migrasi DB brankas legacy untuk $safeUid: $e');
      failedPaths.add('migrate_db:$safeUid');
    }

    try {
      final resolvedAppDocs = await _resolveAppDocsDir(appDocsDirPath);
      for (final space in VaultSpace.values) {
        final scopedDir = Directory(
          scopedVaultFilesPath(resolvedAppDocs, space, userId),
        );
        for (final sourceDir in <Directory>[
          Directory('$resolvedAppDocs/vault_files/.legacy_quarantine/${space.folderName}'),
          Directory('$resolvedAppDocs/vault_files/${space.folderName}'),
        ]) {
          if (!await sourceDir.exists()) continue;
          if (!await scopedDir.exists()) {
            await scopedDir.create(recursive: true);
          }

          await for (final entity in sourceDir.list(
            recursive: false,
            followLinks: false,
          )) {
            if (entity is File) {
              final fileName =
                  entity.uri.pathSegments.isNotEmpty
                      ? entity.uri.pathSegments.last
                      : entity.path.split(Platform.pathSeparator).last;
              final moved = await _moveFileVerified(
                entity,
                File('${scopedDir.path}/$fileName'),
                skippedExisting,
                failedPaths,
              );
              if (moved) movedFiles++;
            }
          }

          try {
            if (await sourceDir.list(followLinks: false).isEmpty) {
              await sourceDir.delete();
            }
          } catch (_) {}
        }
      }
    } on MissingPluginException {
      rethrow;
    } catch (e) {
      _logger.w('Gagal migrasi berkas .aegis legacy untuk $safeUid: $e');
      failedPaths.add('migrate_files:$safeUid');
    }

    return VaultLegacyMigrationResult(
      migratedDbCount: movedDb,
      migratedFilesCount: movedFiles,
      skippedExistingDestinations: List<String>.unmodifiable(skippedExisting),
      failedPaths: List<String>.unmodifiable(failedPaths),
    );
  }

  /// Memusnahkan berkas DB SQLCipher, folder `vault_files/<uid>/<space>`, dan salt
  /// hanya untuk [space] tertentu tanpa menyentuh ruang sesi lainnya (Fase 3 reset per sesi).
  Future<VaultWipeResult> wipeSpace({
    required VaultSpace space,
    required String? userId,
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final effectiveUserId = userId?.trim();
    final safeUid = sanitizeUserId(effectiveUserId);
    if (effectiveUserId == null ||
        effectiveUserId.isEmpty ||
        safeUid == null) {
      throw StateError(
        'wipeSpace ditolak: userId eksplisit non-kosong wajib diberikan.',
      );
    }

    final failedPaths = <String>[];
    var deletedDbFiles = 0;
    var deletedVaultFiles = 0;
    var secretsWipeFailed = false;

    if (_activeSpace == space &&
        (_activeUserId == null || _activeUserId == effectiveUserId)) {
      try {
        await close();
      } catch (_) {}
    }

    try {
      final dbPath = databasesDirPath ?? await getDatabasesPath();
      final fileName = scopedDbFileName(space, effectiveUserId);
      final basePath = '$dbPath/$fileName';
      for (final suffix in const ['', '-wal', '-shm', '-journal']) {
        final file = File('$basePath$suffix');
        try {
          if (await file.exists()) {
            await AegisShredderService.instance.shredFile(file.path);
            if (await file.exists()) {
              await file.delete();
            }
            if (await file.exists()) {
              failedPaths.add(file.path);
            } else {
              deletedDbFiles++;
            }
          }
        } catch (_) {
          failedPaths.add(file.path);
        }
      }
    } catch (_) {
      failedPaths.add('databases:$safeUid:${space.folderName}');
    }

    try {
      final resolvedAppDocs =
          appDocsDirPath ?? (await getApplicationDocumentsDirectory()).path;
      final spaceDir = Directory(
        scopedVaultFilesPath(resolvedAppDocs, space, effectiveUserId),
      );
      if (await spaceDir.exists()) {
        await for (final entity in spaceDir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entity is File) {
            try {
              await AegisShredderService.instance.shredFile(entity.path);
              if (!await entity.exists()) {
                deletedVaultFiles++;
              }
            } catch (_) {
              failedPaths.add(entity.path);
            }
          }
        }
        try {
          await spaceDir.delete(recursive: true);
        } catch (_) {}
      }
    } catch (_) {
      failedPaths.add('vault_files:$safeUid:${space.folderName}');
    }

    try {
      await DatabaseKeyService.instance.wipeScopedSecretForSpace(
        space,
        effectiveUserId,
      );
    } catch (_) {
      secretsWipeFailed = true;
    }

    return VaultWipeResult(
      userId: effectiveUserId,
      deletedDbFiles: deletedDbFiles,
      deletedVaultFiles: deletedVaultFiles,
      failedPaths: List<String>.unmodifiable(failedPaths),
      secretsWipeFailed: secretsWipeFailed,
    );
  }

  /// Menghapus seluruh berkas database SQLCipher brankas (Master, Guest)
  /// beserta folder berkas brankas terenkripsi (`vault_files/<uid>/`) saat hapus akun.
  /// FAIL-CLOSED (T-E3-4, B-7): mewajibkan [userId] eksplisit non-kosong (trim)
  /// tanpa fallback sesi aktif/`_activeUserId` agar tidak pernah menyentuh akun lain.
  Future<VaultWipeResult> wipeAllSpaces({
    required String? userId,
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final effectiveUserId = userId?.trim();
    final safeUid = sanitizeUserId(effectiveUserId);
    if (effectiveUserId == null ||
        effectiveUserId.isEmpty ||
        safeUid == null) {
      throw StateError(
        'wipeAllSpaces ditolak: userId eksplisit non-kosong wajib diberikan (tanpa fallback sesi) untuk mencegah penghapusan data akun lain.',
      );
    }

    final failedPaths = <String>[];
    var deletedDbFiles = 0;
    var deletedVaultFiles = 0;
    var secretsWipeFailed = false;

    if (_activeUserId == null || _activeUserId == effectiveUserId) {
      try {
        await close();
      } catch (e) {
        _logger.w('Gagal menutup koneksi brankas saat wipe ($safeUid): $e');
      }
    }

    String? dbPath;
    try {
      dbPath = databasesDirPath ?? await getDatabasesPath();
    } on MissingPluginException catch (_) {
      dbPath = null;
    } catch (e) {
      _logger.w('Gagal mengakses direktori DB brankas saat wipe ($safeUid): $e');
      failedPaths.add('databases:$safeUid');
    }
    if (dbPath != null) {
      try {
        final dbFileNames = <String>{
          for (final space in VaultSpace.values)
            scopedDbFileName(space, effectiveUserId),
        };
        for (final fileName in dbFileNames) {
          final basePath = '$dbPath/$fileName';
          for (final suffix in const ['', '-wal', '-shm', '-journal']) {
            final file = File('$basePath$suffix');
            try {
              if (await file.exists()) {
                await AegisShredderService.instance.shredFile(file.path);
                if (await file.exists()) {
                  await file.delete();
                }
                if (await file.exists()) {
                  failedPaths.add(file.path);
                } else {
                  deletedDbFiles++;
                }
              }
            } catch (e) {
              _logger.w('Gagal menghapus berkas DB brankas ${file.path}: $e');
              failedPaths.add(file.path);
            }
          }
        }
      } catch (e) {
        _logger.w('Gagal mengakses direktori DB brankas saat wipe ($safeUid): $e');
        failedPaths.add('databases:$safeUid');
      }
    }

    String? resolvedAppDocs;
    try {
      resolvedAppDocs =
          appDocsDirPath ?? (await getApplicationDocumentsDirectory()).path;
    } on MissingPluginException catch (_) {
      resolvedAppDocs = null;
    } catch (e) {
      _logger.w('Gagal mengakses direktori berkas brankas ($safeUid): $e');
      failedPaths.add('vault_files:$safeUid');
    }
    if (resolvedAppDocs != null) {
      try {
        final vaultRoot = Directory('$resolvedAppDocs/vault_files/$safeUid');
        if (await vaultRoot.exists()) {
          await for (final entity in vaultRoot.list(
            recursive: true,
            followLinks: false,
          )) {
            if (entity is File) {
              try {
                await AegisShredderService.instance.shredFile(entity.path);
                if (!await entity.exists()) {
                  deletedVaultFiles++;
                }
              } catch (e) {
                _logger.w('Gagal shred berkas brankas ${entity.path}: $e');
                failedPaths.add(entity.path);
              }
            }
          }
          if (await vaultRoot.exists()) {
            try {
              await vaultRoot.delete(recursive: true);
            } catch (e) {
              _logger.w('Gagal menghapus direktori brankas ${vaultRoot.path}: $e');
              failedPaths.add(vaultRoot.path);
            }
          }
        }
      } catch (e) {
        _logger.w('Gagal mengakses direktori berkas brankas ($safeUid): $e');
        failedPaths.add('vault_files:$safeUid');
      }
    }

    try {
      await DatabaseKeyService.instance.wipeScopedSecretsForUser(
        effectiveUserId,
      );
    } catch (e) {
      _logger.w('Gagal menghapus secret kunci brankas ($safeUid): $e');
      secretsWipeFailed = true;
    }

    final result = VaultWipeResult(
      userId: effectiveUserId,
      deletedDbFiles: deletedDbFiles,
      deletedVaultFiles: deletedVaultFiles,
      failedPaths: List<String>.unmodifiable(failedPaths),
      secretsWipeFailed: secretsWipeFailed,
    );
    if (!result.complete) {
      _logger.w(
        'wipeAllSpaces ($safeUid) selesai parsial: failedPaths=${result.failedPaths}, secretsWipeFailed=${result.secretsWipeFailed}',
      );
    }
    return result;
  }

  /// Memusnahkan berkas DB brankas duress (`mekaar_vault_decoy*.db`) dan folder
  /// `vault_files/<uid>/duress` (beserta folder `vault_files/duress` unscoped) pada migrasi Fase 3.
  Future<void> destroyLegacyDuressVaultFiles({
    String? userId,
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final safeUid = sanitizeUserId(_resolveEffectiveUserId(userId));
    try {
      final dbPath = await _resolveDbDir(databasesDirPath);
      final baseNames = <String>[
        'mekaar_vault_decoy.db',
        if (safeUid != null) 'mekaar_vault_decoy_$safeUid.db',
      ];
      for (final base in baseNames) {
        for (final suffix in const ['', '-wal', '-shm']) {
          final file = File('$dbPath/$base$suffix');
          if (await file.exists()) {
            await file.delete();
          }
        }
      }
    } catch (e) {
      _logger.w('Gagal memusnahkan DB brankas duress legacy: $e');
    }

    try {
      final appDocs = await _resolveAppDocsDir(appDocsDirPath);
      final dirs = <String>[
        '$appDocs/vault_files/duress',
        if (safeUid != null) '$appDocs/vault_files/$safeUid/duress',
      ];
      for (final dirPath in dirs) {
        final dir = Directory(dirPath);
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    } catch (e) {
      _logger.w('Gagal memusnahkan folder brankas duress legacy: $e');
    }
  }

  @visibleForTesting
  Future<void> closeForTest() => close();
}
