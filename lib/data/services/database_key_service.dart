import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../../core/storage/mekaar_secure_storage.dart';
import 'package:flutter/services.dart';
import 'package:logger/logger.dart';
import 'aegis_memory_guard_service.dart';
import 'supabase_service.dart';

/// Isolasi 2 jalur ruang Brankas Berkas berbasis mode PIN yang sedang aktif.
enum VaultSpace {
  master,
  guest;

  String get dbFileName => switch (this) {
        VaultSpace.master => 'mekaar_vault.db',
        VaultSpace.guest => 'mekaar_vault_guest.db',
      };

  String get folderName => switch (this) {
        VaultSpace.master => 'master',
        VaultSpace.guest => 'guest',
      };
}

/// Hasil operasi migrasi/karantina kunci brankas legacy (B-5, B-6).
class VaultKeyMigrationResult {
  final int migratedOrQuarantinedCount;
  final List<String> failedKeys;

  const VaultKeyMigrationResult({
    required this.migratedOrQuarantinedCount,
    required this.failedKeys,
  });

  bool get complete => failedKeys.isEmpty;
}

/// Layanan terpusat untuk mengelola dan menurunkan kunci enkripsi database lokal (SQLCipher).
///
/// Menyediakan:
/// 1. Kunci acak 256-bit berbasis Hardware Keystore (`FlutterSecureStorage`) untuk database pesan.
/// 2. Kunci turunan KDF (Argon2id / legacy PBKDF2) dari PIN pengguna untuk brankas berkas 3 jalur.
/// 3. Pemusnahan forensik file (*secure shredding*) untuk file database dan WAL lama.
class DatabaseKeyService {
  DatabaseKeyService._();
  static final DatabaseKeyService instance = DatabaseKeyService._();

  static final Logger _logger = Logger();
  final FlutterSecureStorage _secureStorage = MekaarSecureStorage.instance;

  static const String _messageDbKeyStorageKey = 'sqlcipher_message_db_key_v1';
  static const String _decoyMessageDbKeyStorageKey = 'sqlcipher_decoy_message_db_key_v1';
  static const String _masterVaultSaltStorageKey = 'sqlcipher_vault_master_salt_v2';
  static const String _guestVaultSaltStorageKey = 'sqlcipher_vault_guest_salt_v2';
  static const String _decoyVaultSaltStorageKey = 'sqlcipher_vault_decoy_salt_v2';
  static const String _legacyDuressVaultSaltStorageKey = 'sqlcipher_vault_duress_salt_v2';
  static const String _pinlessMasterVaultPinKey = 'vault_pinless_master_unlock_v1';
  static const int _pbkdf2Iterations = 100000;

  /// Kunci runtime in-memory untuk brankas berkas yang dibuka saat ini
  String? _activeVaultKey;
  String? _activeLegacyVaultKey;
  VaultSpace _activeVaultSpace = VaultSpace.master;
  BigInt? _activeVaultKeySlotId;

  /// Slot ID kunci aktif di memori Aegis Memory Guard (Rust heap terisolasi).
  BigInt? get activeVaultKeySlotId => _activeVaultKeySlotId;

  static VaultSpace resolveVaultSpace({VaultSpace? space}) =>
      space ?? VaultSpace.master;

  String? _resolveEffectiveUserId(String? explicitUserId) {
    final clean = explicitUserId?.trim();
    if (clean != null && clean.isNotEmpty) return clean;
    if (SupabaseService.isInitialized) {
      return SupabaseService().currentUserId;
    }
    return null;
  }

  static String? _sanitizeUid(String? userId) {
    final clean = userId?.trim();
    if (clean == null || clean.isEmpty) return null;
    return clean.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
  }

  String _saltStorageKeyFor(VaultSpace space, {String? userId}) {
    final base = switch (space) {
      VaultSpace.master => _masterVaultSaltStorageKey,
      VaultSpace.guest => _guestVaultSaltStorageKey,
    };
    final safeUid = _sanitizeUid(_resolveEffectiveUserId(userId));
    return safeUid == null ? base : '${base}_$safeUid';
  }

  String _pinlessStorageKeyFor({String? userId}) {
    final safeUid = _sanitizeUid(_resolveEffectiveUserId(userId));
    return safeUid == null
        ? _pinlessMasterVaultPinKey
        : '${_pinlessMasterVaultPinKey}_$safeUid';
  }

  /// Mendapatkan salt acak 32-byte unik per perangkat & per-UID dari Hardware Keystore.
  /// Mencegah serangan pre-computed rainbow table lintas perangkat & isolasi antar akun.
  Future<List<int>> getOrCreateVaultSalt({
    VaultSpace? space,
    String? userId,
  }) async {
    final resolvedSpace = resolveVaultSpace(space: space);
    final storageKey = _saltStorageKeyFor(resolvedSpace, userId: userId);
    try {
      final existingB64 = await _secureStorage.read(key: storageKey);
      if (existingB64 != null && existingB64.isNotEmpty) {
        return base64Decode(existingB64);
      }
      final random = Random.secure();
      final salt = List<int>.generate(32, (_) => random.nextInt(256));
      await _secureStorage.write(key: storageKey, value: base64Encode(salt));
      return salt;
    } catch (e, st) {
      if (e is MissingPluginException) {
        _logger.w(
          'Platform secure storage tidak tersedia (MissingPluginException), memicu fallback: $e',
        );
      } else {
        _logger.e(
          'Gagal memuat atau membuat salt acak untuk brankas: $e',
          error: e,
          stackTrace: st,
        );
      }
      rethrow;
    }
  }

  /// Mendapatkan atau membuat kunci enkripsi acak 256-bit untuk database pesan lokal.
  /// Kunci disimpan di Hardware Keystore / Secure Storage.
  Future<String> getMessageDatabaseKey() async {
    try {
      final existingKey = await _secureStorage.read(key: _messageDbKeyStorageKey);
      if (existingKey != null && existingKey.isNotEmpty) {
        return existingKey;
      }

      // Generate 32 bytes (256 bits) secure random key
      final random = Random.secure();
      final bytes = List<int>.generate(32, (_) => random.nextInt(256));
      final newKey = base64UrlEncode(bytes);

      await _secureStorage.write(
        key: _messageDbKeyStorageKey,
        value: newKey,
      );
      return newKey;
    } catch (e) {
      _logger.e('Gagal memuat atau membuat kunci database pesan: $e');
      rethrow;
    }
  }

  /// Memusnahkan kunci DB pesan decoy serta salt brankas duress legacy agar tidak yatim.
  Future<void> destroyLegacyDuressArtifacts({String? userId}) async {
    final safeUid = _sanitizeUid(_resolveEffectiveUserId(userId));
    final keysToDelete = <String>[
      _decoyMessageDbKeyStorageKey,
      _decoyVaultSaltStorageKey,
      _legacyDuressVaultSaltStorageKey,
      'legacy_quarantine__$_decoyVaultSaltStorageKey',
      'legacy_quarantine__$_legacyDuressVaultSaltStorageKey',
      if (safeUid != null) ...[
        '${_decoyVaultSaltStorageKey}_$safeUid',
        '${_legacyDuressVaultSaltStorageKey}_$safeUid',
      ],
    ];
    for (final key in keysToDelete) {
      try {
        await _secureStorage.delete(key: key);
      } catch (e) {
        _logger.w('Gagal menghapus key duress legacy $key: $e');
      }
    }
  }

  /// Menurunkan kunci enkripsi 256-bit dari PIN pengguna menggunakan Argon2id
  /// dengan random salt unik per ruang brankas (v2).
  /// Mendukung fallback ke legacy PBKDF2 (v1) untuk auto-migrasi database lama.
  Future<String> deriveVaultKey(
    String pin, {
    VaultSpace? space,
    bool forceLegacy = false,
    bool updateActiveSlot = true,
    String? userId,
  }) async {
    final resolvedSpace = resolveVaultSpace(space: space);
    if (forceLegacy) {
      return deriveLegacyVaultKey(pin, space: resolvedSpace);
    }

    final derived = await _deriveArgon2KeyAndSlot(
      pin,
      space: resolvedSpace,
      assignActiveSlot: updateActiveSlot,
      userId: userId,
    );
    return derived.key;
  }

  /// Menurunkan pasangan kunci Argon2id + slot AegisMemoryGuard baru tanpa
  /// menimpa `_activeVaultKeySlotId` (digunakan saat rekey atomik brankas).
  Future<({String key, BigInt? slotId})> deriveVaultKeyForRekey(
    String pin, {
    required VaultSpace space,
    String? userId,
  }) =>
      _deriveArgon2KeyAndSlot(
        pin,
        space: space,
        assignActiveSlot: false,
        userId: userId,
      );

  Future<({String key, BigInt? slotId})> _deriveArgon2KeyAndSlot(
    String pin, {
    required VaultSpace space,
    required bool assignActiveSlot,
    String? userId,
  }) async {
    final salt = await getOrCreateVaultSalt(space: space, userId: userId);
    BigInt? slotId;
    try {
      slotId = await AegisMemoryGuardService.instance.deriveVaultKey(
        passcode: pin,
        salt: salt,
      );
      if (assignActiveSlot) {
        _activeVaultKeySlotId = slotId;
      }
    } catch (e) {
      _logger.w('Gagal mengisolasi kunci di AegisMemoryGuard: $e');
    }
    final hexKey = await Isolate.run(
      () => _deriveArgon2idHexSync(pin, salt),
    );
    return (key: hexKey, slotId: slotId);
  }

  static Future<String> _deriveArgon2idHexSync(
    String pin,
    List<int> salt,
  ) async {
    final argon2 = Argon2id(
      memory: 19456, // 19 MB (OWASP recommended minimum parameter untuk mobile Dart VM tanpa SIMD native)
      iterations: 2,
      parallelism: 1,
      hashLength: 32,
    );

    final secretKey = await argon2.deriveKey(
      secretKey: SecretKey(utf8.encode(pin)),
      nonce: salt,
    );

    final keyBytes = await secretKey.extractBytes();
    return keyBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Menurunkan kunci legacy PBKDF2 (100.000 iterasi) secara on-demand khusus untuk migrasi database lama.
  Future<String> deriveLegacyVaultKey(
    String pin, {
    VaultSpace? space,
  }) async {
    final resolvedSpace = resolveVaultSpace(space: space);
    final hexKey = await _deriveLegacyVaultKey(pin, space: resolvedSpace);
    _activeLegacyVaultKey = hexKey;
    return hexKey;
  }

  Future<String> _deriveLegacyVaultKey(
    String pin, {
    required VaultSpace space,
  }) async {
    final saltPrefix = switch (space) {
      VaultSpace.master => 'mekaar_vault_master_salt_',
      VaultSpace.guest => 'mekaar_vault_guest_salt_',
    };
    final salt = utf8.encode('${saltPrefix}v1_secure');
    const iterations = _pbkdf2Iterations;

    return Isolate.run(() => _derivePbkdf2HexSync(pin, salt, iterations));
  }

  static Future<String> _derivePbkdf2HexSync(
    String pin,
    List<int> salt,
    int iterations,
  ) async {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac(Sha256()),
      iterations: iterations,
      bits: 256,
    );

    final secretKey = await pbkdf2.deriveKey(
      secretKey: SecretKey(utf8.encode(pin)),
      nonce: salt,
    );

    final keyBytes = await secretKey.extractBytes();
    return keyBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Mengatur kunci aktif brankas di memori aplikasi setelah verifikasi PIN berhasil.
  void setActiveVaultKey(
    String key, {
    VaultSpace? space,
    BigInt? slotId,
  }) {
    _activeVaultKey = key;
    _activeVaultSpace = resolveVaultSpace(space: space);
    if (slotId != null) {
      _activeVaultKeySlotId = slotId;
    }
  }

  /// Mendapatkan kunci aktif brankas saat ini.
  String? get activeVaultKey => _activeVaultKey;

  /// Kunci legacy yang diturunkan sementara untuk re-keying database lama
  String? get activeLegacyVaultKey => _activeLegacyVaultKey;

  /// Ruang brankas yang sedang aktif saat ini.
  VaultSpace get activeVaultSpace => _activeVaultSpace;

  /// Mengetahui apakah brankas yang sedang aktif adalah Ruang Tamu (Guest).
  bool get isVaultGuest => _activeVaultSpace == VaultSpace.guest;

  static Future<String> _deriveAegisKeyB64Sync(
    String pin,
    List<int> salt,
  ) async {
    final argon2 = Argon2id(
      memory: 65536,
      iterations: 3,
      parallelism: 4,
      hashLength: 32,
    );

    final secretKey = await argon2.deriveKey(
      secretKey: SecretKey(utf8.encode(pin)),
      nonce: salt,
    );

    try {
      final bytes = await secretKey.extractBytes();
      return base64Encode(bytes);
    } finally {
      secretKey.destroy();
    }
  }

  /// Menyimpan KUNCI TURUNAN Brankas Master (bukan PIN Master) di Hardware Keystore
  /// terisolasi per-UID agar Brankas Berkas dapat dibuka tanpa prompt PIN saat
  /// kunci PIN Brankas dinonaktifkan.
  Future<void> storePinlessMasterVaultUnlock(
    String masterPin, {
    String? userId,
  }) async {
    final salt = await getOrCreateVaultSalt(
      space: VaultSpace.master,
      userId: userId,
    );
    final dbKey = await Isolate.run(
      () => _deriveArgon2idHexSync(masterPin, salt),
    );
    final aegisKeyB64 = await Isolate.run(
      () => _deriveAegisKeyB64Sync(masterPin, salt),
    );

    final payload = jsonEncode({
      'db_key': dbKey,
      'aegis_key_b64': aegisKeyB64,
    });
    await _secureStorage.write(
      key: _pinlessStorageKeyFor(userId: userId),
      value: payload,
    );
  }

  /// Membaca payload mentah kunci pinless brankas master ter-scope untuk snapshot.
  /// Kegagalan baca diteruskan.
  Future<String?> readPinlessMasterVaultUnlockSnapshot({String? userId}) {
    return _secureStorage.read(
      key: _pinlessStorageKeyFor(userId: userId),
    );
  }

  /// Memulihkan payload pinless brankas master secara ketat (tulis/hapus + baca ulang).
  Future<void> restorePinlessMasterVaultUnlockStrict({
    String? userId,
    required String? payload,
  }) async {
    final key = _pinlessStorageKeyFor(userId: userId);
    if (payload == null) {
      await _secureStorage.delete(key: key);
      final readBack = await _secureStorage.read(key: key);
      if (readBack != null && readBack.isNotEmpty) {
        throw StateError('Verifikasi penghapusan snapshot pinless gagal.');
      }
    } else {
      await _secureStorage.write(key: key, value: payload);
      final readBack = await _secureStorage.read(key: key);
      if (readBack != payload) {
        throw StateError('Verifikasi pemulihan snapshot pinless gagal.');
      }
    }
  }

  /// Varian ketat [storePinlessMasterVaultUnlock]: menyimpan lalu membaca ulang
  /// dan memastikan JSON memuat `db_key` serta `aegis_key_b64` non-kosong.
  Future<void> storePinlessMasterVaultUnlockStrict(
    String masterPin, {
    String? userId,
  }) async {
    await storePinlessMasterVaultUnlock(masterPin, userId: userId);
    final raw = await readPinlessMasterVaultUnlockSnapshot(userId: userId);
    if (raw == null || raw.isEmpty) {
      throw StateError('Snapshot pinless kosong setelah penyimpanan.');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw StateError('Format JSON pinless tidak valid.');
    }
    final dbKey = decoded['db_key'];
    final aegisKey = decoded['aegis_key_b64'];
    if (dbKey is! String ||
        dbKey.isEmpty ||
        aegisKey is! String ||
        aegisKey.isEmpty) {
      throw StateError('Kunci pinless tidak lengkap setelah penyimpanan.');
    }
  }

  /// Memeriksa apakah material buka-otomatis Brankas Master tersedia di Keystore.
  Future<bool> hasPinlessMasterVaultUnlock({String? userId}) async {
    try {
      final val = await _secureStorage.read(
        key: _pinlessStorageKeyFor(userId: userId),
      );
      return val != null && val.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  /// Menghapus material buka-otomatis Brankas Master dari Hardware Keystore.
  /// Fail-closed bila [userId] eksplisit diberikan sebagai string kosong/spasi.
  Future<void> clearPinlessMasterVaultUnlock({String? userId}) async {
    if (userId != null && userId.trim().isEmpty) {
      throw StateError(
        'clearPinlessMasterVaultUnlock ditolak: userId eksplisit tidak boleh kosong.',
      );
    }
    final resolvedUid = _sanitizeUid(_resolveEffectiveUserId(userId));
    if (resolvedUid == null) {
      _logger.w('clearPinlessMasterVaultUnlock dilewati: tidak ada userId aktif.');
      return;
    }
    await _secureStorage.delete(key: '${_pinlessMasterVaultPinKey}_$resolvedUid');
  }

  /// Mengekstrak seluruh UID pemilik lain dari kunci secret brankas ter-scope (B-6).
  static Set<String> extractOtherScopedSecretOwners(
    Iterable<String> keys,
    String currentUserId,
  ) {
    final safeCurrent = _sanitizeUid(currentUserId);
    final others = <String>{};
    const prefixes = <String>[
      _pinlessMasterVaultPinKey,
      _masterVaultSaltStorageKey,
      _guestVaultSaltStorageKey,
      _decoyVaultSaltStorageKey,
    ];
    for (final key in keys) {
      for (final prefix in prefixes) {
        final fullPrefix = '${prefix}_';
        if (key.startsWith(fullPrefix)) {
          final uid = key.substring(fullPrefix.length);
          if (uid.isNotEmpty && uid != currentUserId && uid != safeCurrent) {
            others.add(uid);
          }
        }
      }
    }
    return others;
  }

  /// Apakah masih terdapat salt atau pinless secret legacy (unscoped / karantina).
  Future<bool> hasAnyUnscopedOrQuarantinedVaultSecrets() async {
    for (final base in const [
      _pinlessMasterVaultPinKey,
      _masterVaultSaltStorageKey,
      _guestVaultSaltStorageKey,
      _decoyVaultSaltStorageKey,
    ]) {
      for (final candidate in [base, 'legacy_quarantine__$base']) {
        final v = await _secureStorage.read(key: candidate);
        if (v != null && v.isNotEmpty) return true;
      }
    }
    return false;
  }

  /// Memigrasikan salt brankas & material pinless legacy (unscoped atau karantina)
  /// ke namespace [userId] HANYA setelah kepemilikan [userId] terbukti (B-5, B-6).
  /// Memverifikasi pasca-kondisi setiap kunci sebelum menghapus sumbernya.
  Future<VaultKeyMigrationResult> migrateLegacyVaultSecretsToUser(
    String userId,
  ) async {
    final safeUid = _sanitizeUid(userId);
    if (safeUid == null) {
      return const VaultKeyMigrationResult(
        migratedOrQuarantinedCount: 0,
        failedKeys: ['invalid_user_id'],
      );
    }

    var count = 0;
    final failed = <String>[];

    const bases = <String>[
      _masterVaultSaltStorageKey,
      _guestVaultSaltStorageKey,
      _decoyVaultSaltStorageKey,
      _pinlessMasterVaultPinKey,
    ];

    for (final base in bases) {
      final scopedKey = '${base}_$safeUid';
      for (final srcKey in <String>['legacy_quarantine__$base', base]) {
        try {
          final srcVal = await _secureStorage.read(key: srcKey);
          if (srcVal == null || srcVal.isEmpty) continue;
          final existingScoped = await _secureStorage.read(key: scopedKey);
          if (existingScoped != null && existingScoped.isNotEmpty) {
            // T-3: Jika tujuan sudah terisi dengan nilai berbeda, nyatakan konflik
            // dan PERTAHANKAN sumber utuh tanpa menghapusnya.
            if (existingScoped != srcVal) {
              failed.add('$srcKey->conflict:$scopedKey');
              continue;
            }
          } else {
            await _secureStorage.write(key: scopedKey, value: srcVal);
          }
          // Verifikasi pasca-kondisi pembacaan nilai persis sebelum menghapus sumber
          final verify = await _secureStorage.read(key: scopedKey);
          if (verify != srcVal) {
            failed.add(srcKey);
            continue;
          }
          await _secureStorage.delete(key: srcKey);
          count++;
        } catch (_) {
          failed.add(srcKey);
        }
      }
    }

    return VaultKeyMigrationResult(
      migratedOrQuarantinedCount: count,
      failedKeys: List<String>.unmodifiable(failed),
    );
  }

  /// Mengarantina utuh secret brankas unscoped ke namespace `legacy_quarantine__*`
  /// agar akun baru tidak dapat membacanya namun pemilik sah tetap dapat memulihkan (B-5, T-3).
  Future<VaultKeyMigrationResult> quarantineUnscopedLegacyVaultSecrets() async {
    var count = 0;
    final failed = <String>[];

    for (final base in const [
      _pinlessMasterVaultPinKey,
      _masterVaultSaltStorageKey,
      _guestVaultSaltStorageKey,
      _decoyVaultSaltStorageKey,
    ]) {
      final quarantineKey = 'legacy_quarantine__$base';
      try {
        final legacyVal = await _secureStorage.read(key: base);
        if (legacyVal == null || legacyVal.isEmpty) continue;
        final existingQuarantine = await _secureStorage.read(key: quarantineKey);
        if (existingQuarantine != null && existingQuarantine.isNotEmpty) {
          if (existingQuarantine != legacyVal) {
            failed.add('$base->conflict:$quarantineKey');
            continue;
          }
        } else {
          await _secureStorage.write(key: quarantineKey, value: legacyVal);
        }
        final verify = await _secureStorage.read(key: quarantineKey);
        if (verify != legacyVal) {
          failed.add(base);
          continue;
        }
        await _secureStorage.delete(key: base);
        count++;
      } catch (_) {
        failed.add(base);
      }
    }

    return VaultKeyMigrationResult(
      migratedOrQuarantinedCount: count,
      failedKeys: List<String>.unmodifiable(failed),
    );
  }

  /// Alias karantina aman untuk memindahkan secret legacy unscoped tanpa menghapus nilainya.
  Future<VaultKeyMigrationResult> clearUnscopedLegacyVaultSecrets() =>
      quarantineUnscopedLegacyVaultSecrets();

  /// Menghapus seluruh salt & pinless secret milik [userId] saat penghapusan akun (T-E3-4, B-7).
  Future<void> wipeScopedSecretsForUser(String userId) async {
    final safeUid = _sanitizeUid(userId);
    if (safeUid == null) {
      throw StateError(
        'wipeScopedSecretsForUser ditolak: userId eksplisit non-kosong wajib diberikan.',
      );
    }
    Object? firstError;
    for (final base in const [
      _pinlessMasterVaultPinKey,
      _masterVaultSaltStorageKey,
      _guestVaultSaltStorageKey,
      _decoyVaultSaltStorageKey,
    ]) {
      try {
        await _secureStorage.delete(key: '${base}_$safeUid');
      } catch (e) {
        firstError ??= e;
        _logger.w('Gagal menghapus secret ${base}_$safeUid: $e');
      }
    }
    if (firstError != null) {
      throw StateError('Gagal menghapus sebagian secret brankas untuk $safeUid: $firstError');
    }
  }

  /// Menghapus salt & pinless secret milik [space] saja tanpa menyentuh ruang lain.
  Future<void> wipeScopedSecretForSpace(VaultSpace space, String userId) async {
    final safeUid = _sanitizeUid(userId);
    if (safeUid == null) {
      throw StateError('userId eksplisit non-kosong wajib diberikan.');
    }
    final saltKey = _saltStorageKeyFor(space, userId: userId);
    await _secureStorage.delete(key: saltKey);
    if (space == VaultSpace.master) {
      await _secureStorage.delete(key: _pinlessStorageKeyFor(userId: userId));
    }
    if (_activeVaultSpace == space) {
      _activeVaultKey = null;
      _activeLegacyVaultKey = null;
      _activeVaultKeySlotId = null;
    }
  }

  /// Memulihkan kunci SQLCipher & slot memori Aegis Brankas Master langsung dari
  /// kunci turunan di Keystore tanpa perjalanan-balik lewat PIN.
  Future<String?> unlockMasterVaultFromKeystore({String? userId}) async {
    final storageKey = _pinlessStorageKeyFor(userId: userId);
    try {
      var raw = await _secureStorage.read(key: storageKey);
      if (raw == null || raw.isEmpty) return null;

      // Self-healing: jika masih ada format PIN mentah legacy dari versi awal,
      // turunkan menjadi kunci turunan dan timpa Keystore seketika.
      if (!raw.trim().startsWith('{')) {
        await storePinlessMasterVaultUnlock(raw, userId: userId);
        raw = await _secureStorage.read(key: storageKey);
        if (raw == null || !raw.trim().startsWith('{')) return null;
      }

      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final dbKey = decoded['db_key'] as String?;
      final aegisKeyB64 = decoded['aegis_key_b64'] as String?;
      if (dbKey == null ||
          dbKey.isEmpty ||
          aegisKeyB64 == null ||
          aegisKeyB64.isEmpty) {
        return null;
      }

      final aegisBytes = base64Decode(aegisKeyB64);
      BigInt? slotId;
      try {
        slotId = await AegisMemoryGuardService.instance.storeKey(aegisBytes);
      } finally {
        aegisBytes.fillRange(0, aegisBytes.length, 0);
      }

      setActiveVaultKey(
        dbKey,
        space: VaultSpace.master,
        slotId: slotId,
      );
      return dbKey;
    } catch (e) {
      _logger.w('Gagal membuka Brankas Master dari Keystore: $e');
      return null;
    }
  }

  /// Mengunci kembali brankas dan membersihkan kunci dari memori.
  Future<void> lockVault() async {
    _activeVaultKey = null;
    _activeLegacyVaultKey = null;
    _activeVaultSpace = VaultSpace.master;
    final slotId = _activeVaultKeySlotId;
    _activeVaultKeySlotId = null;
    if (slotId != null) {
      try {
        await AegisMemoryGuardService.instance.zeroizeKey(slotId);
      } catch (_) {}
    }
  }

  /// Melakukan pemusnahan forensik aman (*secure shredding*) pada sebuah file.
  /// Menimpa isi file dengan byte acak dan nol sebelum memanggil `delete()`,
  /// serta memusnahkan file jurnal/WAL yang bersangkutan jika ada.
  Future<void> shredFile(File file) async {
    try {
      if (await file.exists()) {
        final length = await file.length();
        if (length > 0) {
          final random = Random.secure();
          // Pass 1: overwrite dengan byte acak
          final randomBytes = List<int>.generate(min(length, 65536), (_) => random.nextInt(256));
          final raf = await file.open(mode: FileMode.write);
          int written = 0;
          while (written < length) {
            final toWrite = min(randomBytes.length, length - written);
            await raf.writeFrom(randomBytes, 0, toWrite);
            written += toWrite;
          }
          await raf.flush();

          // Pass 2: overwrite dengan zero byte (0x00)
          await raf.setPosition(0);
          final zeroBytes = List<int>.filled(min(length, 65536), 0);
          written = 0;
          while (written < length) {
            final toWrite = min(zeroBytes.length, length - written);
            await raf.writeFrom(zeroBytes, 0, toWrite);
            written += toWrite;
          }
          await raf.flush();
          await raf.close();
        }
        await file.delete();
      }

      // Hapus dan shred juga companion files SQLite jika ada (-wal, -shm, -journal)
      for (final suffix in ['-wal', '-shm', '-journal']) {
        final companion = File('${file.path}$suffix');
        if (await companion.exists()) {
          try {
            final companionLen = await companion.length();
            if (companionLen > 0) {
              final raf = await companion.open(mode: FileMode.write);
              await raf.writeFrom(List<int>.filled(companionLen, 0));
              await raf.flush();
              await raf.close();
            }
            await companion.delete();
          } catch (_) {}
        }
      }
    } catch (e) {
      _logger.w('Gagal melakukan shredding file ${file.path}: $e');
      if (await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
    }
  }
}
