import 'dart:convert';
import 'dart:typed_data';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show kReleaseMode, visibleForTesting;
import 'package:logger/logger.dart';
import '../../src/rust/api/memory_guard.dart' as rust_memory;
import 'aegis_shredder_service.dart';

/// Layanan isolasi memori kunci rahasia (Aegis Memory Guard).
///
/// Menyimpan kunci kriptografi 256-bit di dalam slot memori terisolasi di Rust
/// yang dilindungi oleh trait `ZeroizeOnDrop`, sehingga memori fisik dibersihkan seketika
/// dari RAM saat sesi berakhir, tanpa risiko residu heap Dart GC.
class AegisMemoryGuardService {
  AegisMemoryGuardService._();
  static final AegisMemoryGuardService instance = AegisMemoryGuardService._();

  static final Logger _logger = Logger();
  static final Map<BigInt, Uint8List> _fallbackKeyRegistry = {};
  static BigInt _nextFallbackId = BigInt.one;

  @visibleForTesting
  bool? forceReleaseModeForTest;

  /// Menyimpan kunci 32-byte ke dalam slot memori terisolasi.
  /// Gunakan [failClosedInRelease] = `true` hanya untuk jalur init native Rust
  /// seperti Protokol v2 agar fallback Pure-Dart SOS tetap berfungsi.
  Future<BigInt> storeKey(
    List<int> rawKey, {
    bool failClosedInRelease = false,
  }) async {
    if (rawKey.length != 32) {
      throw ArgumentError('Panjang kunci wajib 32 byte (256-bit)');
    }

    await AegisShredderService.ensureInitialized();

    try {
      return await rust_memory.storeSecureKey(rawKey: rawKey);
    } catch (e) {
      if (failClosedInRelease && (forceReleaseModeForTest ?? kReleaseMode)) {
        rethrow;
      }
      _logger.d('MemoryGuard native tidak aktif, menggunakan Pure-Dart Fallback: $e');
      final slotId = _nextFallbackId;
      _nextFallbackId = _nextFallbackId + BigInt.one;
      _fallbackKeyRegistry[slotId] = Uint8List.fromList(rawKey);
      return slotId;
    }
  }

  /// Menurunkan kunci vault 256-bit dari PIN dan salt menggunakan Argon2id di Rust.
  /// Memiliki fallback PBKDF2-HMAC-SHA256 untuk lingkungan test Dart non-native.
  Future<BigInt> deriveVaultKey({
    required String passcode,
    required List<int> salt,
  }) async {
    if (passcode.isEmpty) {
      throw ArgumentError('Passcode tidak boleh kosong');
    }
    if (salt.length < 8) {
      throw ArgumentError('Salt minimal wajib 8 byte');
    }

    await AegisShredderService.ensureInitialized();

    try {
      return await rust_memory.deriveVaultKey(
        passcode: passcode,
        salt: salt,
      );
    } catch (e) {
      if (forceReleaseModeForTest ?? kReleaseMode) {
        rethrow;
      }
      _logger.d('Argon2id native tidak aktif, menggunakan Pure-Dart KDF Fallback: $e');
      final pbkdf2 = Pbkdf2(
        macAlgorithm: Hmac(Sha256()),
        iterations: 100000,
        bits: 256,
      );
      final secretKey = await pbkdf2.deriveKey(
        secretKey: SecretKey(utf8.encode(passcode)),
        nonce: salt,
      );
      final rawKey = await secretKey.extractBytes();
      final slotId = _nextFallbackId;
      _nextFallbackId = _nextFallbackId + BigInt.one;
      _fallbackKeyRegistry[slotId] = Uint8List.fromList(rawKey);
      return slotId;
    }
  }

  /// Transisi aman Pra-Fase 4: menurunkan kunci Argon2id 19 MiB (t=2, p=1, 32 B)
  /// di Rust untuk membuka `mekaar_vault.db` SQLCipher lama tanpa derivasi ganda Dart.
  /// Fallback pure-Dart hanya aktif untuk pengujian headless non-native (non-release).
  Future<String> deriveLegacyVaultKeyHex19m({
    required String passcode,
    required List<int> salt,
  }) async {
    if (passcode.isEmpty) {
      throw ArgumentError('Passcode tidak boleh kosong');
    }
    if (salt.length < 8) {
      throw ArgumentError('Salt minimal wajib 8 byte');
    }

    await AegisShredderService.ensureInitialized();

    try {
      return await rust_memory.deriveLegacyVaultKeyHex19M(
        passcode: passcode,
        salt: salt,
      );
    } catch (e) {
      if (forceReleaseModeForTest ?? kReleaseMode) {
        rethrow;
      }
      _logger.d(
        'Argon2id 19 MiB native tidak aktif, menggunakan Pure-Dart Fallback untuk test: $e',
      );
      final argon2 = Argon2id(
        memory: 19456,
        iterations: 2,
        parallelism: 1,
        hashLength: 32,
      );
      final secretKey = await argon2.deriveKey(
        secretKey: SecretKey(utf8.encode(passcode)),
        nonce: salt,
      );
      final keyBytes = await secretKey.extractBytes();
      return keyBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    }
  }

  /// Target Fase 4D: menurunkan kunci Argon2id 64 MiB (t=3, p=4, 32 B) di Rust
  /// untuk *auto-rekey* brankas SQLCipher `19 MiB -> 64 MiB`.
  /// Fallback pure-Dart hanya aktif untuk pengujian headless non-native (non-release).
  Future<String> deriveVaultKeyHex64m({
    required String passcode,
    required List<int> salt,
  }) async {
    if (passcode.isEmpty) {
      throw ArgumentError('Passcode tidak boleh kosong');
    }
    if (salt.length < 8) {
      throw ArgumentError('Salt minimal wajib 8 byte');
    }

    await AegisShredderService.ensureInitialized();

    try {
      return await rust_memory.deriveVaultKeyHex64M(
        passcode: passcode,
        salt: salt,
      );
    } catch (e) {
      if (forceReleaseModeForTest ?? kReleaseMode) {
        rethrow;
      }
      _logger.d(
        'Argon2id 64 MiB native tidak aktif, menggunakan Pure-Dart Fallback untuk test: $e',
      );
      final argon2 = Argon2id(
        memory: 65536,
        iterations: 3,
        parallelism: 4,
        hashLength: 32,
      );
      final secretKey = await argon2.deriveKey(
        secretKey: SecretKey(utf8.encode(passcode)),
        nonce: salt,
      );
      final keyBytes = await secretKey.extractBytes();
      return keyBytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    }
  }

  /// Memeriksa apakah suatu slot kunci masih aktif di memori
  Future<bool> hasKey(BigInt slotId) async {
    await AegisShredderService.ensureInitialized();
    try {
      return await rust_memory.hasSecureKey(slotId: slotId);
    } catch (_) {
      return _fallbackKeyRegistry.containsKey(slotId);
    }
  }

  /// Memusnahkan kunci di slot tertentu dari memori RAM seketika (Zeroize)
  Future<bool> zeroizeKey(BigInt slotId) async {
    await AegisShredderService.ensureInitialized();
    try {
      return await rust_memory.zeroizeKey(slotId: slotId);
    } catch (_) {
      final key = _fallbackKeyRegistry.remove(slotId);
      if (key != null) {
        key.fillRange(0, key.length, 0); // Deterministic zero-fill
        return true;
      }
      return false;
    }
  }

  /// Hook serialisasi lifecycle bersama `ProtocolV2Service` agar `zeroizeAllKeys`
  /// tidak pernah menyela di antara `storeKey` dan `v2InitEngine` (C6).
  static Future<T> Function<T>(Future<T> Function() action)?
      lifecycleSerializer;

  /// Hook pra-zeroize untuk membersihkan `_handleId` Dart sebelum Rust
  /// memanggil `close_all_engines()`.
  static Future<void> Function()? onBeforeZeroizeAllKeys;

  /// Menghancurkan seluruh kunci rahasia di memori RAM (Panic Lockdown / Logout)
  Future<int> zeroizeAllKeys() async {
    final serializer = lifecycleSerializer;
    if (serializer != null) {
      return serializer<int>(zeroizeAllKeysUnlocked);
    }
    return zeroizeAllKeysUnlocked();
  }

  /// Zeroize tanpa antrean serialisasi lifecycle. Hanya untuk pemanggil
  /// yang sudah memegang antrean itu (teardown atomik Protokol v2),
  /// agar tidak deadlock menunggu dirinya sendiri.
  Future<int> zeroizeAllKeysUnlocked() async {
    Future<int> run() async {
      await AegisShredderService.ensureInitialized();
      if (onBeforeZeroizeAllKeys != null) {
        try {
          await onBeforeZeroizeAllKeys!();
        } catch (_) {}
      }
      try {
        return await rust_memory.zeroizeAllKeys();
      } catch (_) {
        final count = _fallbackKeyRegistry.length;
        for (final key in _fallbackKeyRegistry.values) {
          key.fillRange(0, key.length, 0);
        }
        _fallbackKeyRegistry.clear();
        return count;
      }
    }

    return run();
  }

  /// Mengambil referensi kunci untuk fallback stream cipher jika di lingkungan non-native
  Uint8List? getFallbackKey(BigInt slotId) {
    return _fallbackKeyRegistry[slotId];
  }
}
