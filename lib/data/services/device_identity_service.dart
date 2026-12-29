import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import '../../core/storage/mekaar_secure_storage.dart';

/// Mengelola identitas unik perangkat (device_id) per instalasi.
///
/// Menggunakan dual-storage persistence:
/// 1. [SharedPreferences] sebagai media penyimpanan utama (kebal terhadap Android KeyStore reset/update)
/// 2. [FlutterSecureStorage] sebagai backup sekunder
class DeviceIdentityService {
  static const _storageKey = 'mekaar_persistent_device_id';
  static const _legacyStorageKey = 'mekaar_device_id';
  static const _ownerUidStorageKey = 'mekaar_device_id_owner_uid';
  static const _secureStorage = MekaarSecureStorage.instance;
  static String? _cachedDeviceId;
  static String? _cachedDeviceLabel;
  static String? _cachedOwnerUid;

  /// Mendapatkan device_id permanen untuk sesi saat ini.
  /// Membaca dari SharedPreferences atau FlutterSecureStorage, atau men-generate UUID baru sekali saja.
  static Future<String> getDeviceId({String? forUserId}) async {
    final cleanUid = forUserId?.trim();
    if (cleanUid != null && cleanUid.isNotEmpty) {
      final owner = await getOwnerUserId();
      if (owner != null && owner.isNotEmpty && owner != cleanUid) {
        return rotateDeviceId(newOwnerUserId: cleanUid);
      }
      if (owner == null || owner.isEmpty) {
        await _persistOwnerUid(cleanUid);
      }
    }
    if (_cachedDeviceId != null) return _cachedDeviceId!;

    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      final storedFromPrefs = prefs.getString(_storageKey) ??
          prefs.getString(_legacyStorageKey);
      if (storedFromPrefs != null && storedFromPrefs.isNotEmpty) {
        _cachedDeviceId = storedFromPrefs;
        await prefs.setString(_storageKey, storedFromPrefs);
        try {
          await _secureStorage.write(key: _storageKey, value: storedFromPrefs);
        } catch (_) {}
        return storedFromPrefs;
      }
    } catch (_) {}

    // Fallback: coba baca dari FlutterSecureStorage
    try {
      final storedFromSecure = (await _secureStorage.read(key: _storageKey)) ??
          (await _secureStorage.read(key: _legacyStorageKey));
      if (storedFromSecure != null && storedFromSecure.isNotEmpty) {
        _cachedDeviceId = storedFromSecure;
        if (prefs != null) {
          await prefs.setString(_storageKey, storedFromSecure);
        }
        return storedFromSecure;
      }
    } catch (_) {}

    // Generate UUID baru dan simpan ke kedua media penyimpanan
    final newId = const Uuid().v4();
    if (prefs != null) {
      try {
        await prefs.setString(_storageKey, newId);
      } catch (_) {}
    }
    try {
      await _secureStorage.write(key: _storageKey, value: newId);
    } catch (_) {}
    if (cleanUid != null && cleanUid.isNotEmpty) {
      await _persistOwnerUid(cleanUid);
    }

    _cachedDeviceId = newId;
    return newId;
  }

  /// Membaca UID pemilik terakhir `device_id` (D-C5).
  static Future<String?> getOwnerUserId() async {
    if (_cachedOwnerUid != null) return _cachedOwnerUid;
    try {
      final prefs = await SharedPreferences.getInstance();
      final uid = prefs.getString(_ownerUidStorageKey);
      if (uid != null && uid.isNotEmpty) {
        _cachedOwnerUid = uid;
        return uid;
      }
    } catch (_) {}
    try {
      final uid = await _secureStorage.read(key: _ownerUidStorageKey);
      if (uid != null && uid.isNotEmpty) {
        _cachedOwnerUid = uid;
        return uid;
      }
    } catch (_) {}
    return null;
  }

  static Future<void> _persistOwnerUid(String? userId) async {
    final clean = userId?.trim();
    _cachedOwnerUid = (clean != null && clean.isNotEmpty) ? clean : null;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_cachedOwnerUid == null) {
        await prefs.remove(_ownerUidStorageKey);
      } else {
        await prefs.setString(_ownerUidStorageKey, _cachedOwnerUid!);
      }
    } catch (_) {}
    try {
      if (_cachedOwnerUid == null) {
        await _secureStorage.delete(key: _ownerUidStorageKey);
      } else {
        await _secureStorage.write(
          key: _ownerUidStorageKey,
          value: _cachedOwnerUid!,
        );
      }
    } catch (_) {}
  }

  /// D-C5: Mengganti `device_id` dengan UUID baru saat logout/hapus akun/ganti akun
  /// agar akun berikutnya tidak mewarisi identitas perangkat akun sebelumnya.
  static Future<String> rotateDeviceId({String? newOwnerUserId}) async {
    final newId = const Uuid().v4();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_storageKey, newId);
      await prefs.remove(_legacyStorageKey);
    } catch (_) {}
    try {
      await _secureStorage.write(key: _storageKey, value: newId);
      await _secureStorage.delete(key: _legacyStorageKey);
    } catch (_) {}
    await _persistOwnerUid(newOwnerUserId);
    _cachedDeviceId = newId;
    return newId;
  }

  /// Mendapatkan label perangkat yang ramah manusia.
  /// Contoh: "Samsung Galaxy S24", "iPhone 15 Pro".
  static Future<String> getDeviceLabel() async {
    if (_cachedDeviceLabel != null) return _cachedDeviceLabel!;

    try {
      final info = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final android = await info.androidInfo;
        final brand = android.brand;
        final model = android.model;
        if (model.toLowerCase().startsWith(brand.toLowerCase())) {
          _cachedDeviceLabel = model;
        } else {
          _cachedDeviceLabel = '$brand $model';
        }
      } else if (Platform.isIOS) {
        final ios = await info.iosInfo;
        _cachedDeviceLabel = ios.utsname.machine;
      } else {
        _cachedDeviceLabel = 'Perangkat tidak dikenal';
      }
    } catch (_) {
      _cachedDeviceLabel = 'Perangkat tidak dikenal';
    }

    return _cachedDeviceLabel!;
  }

  /// Mendapatkan string platform.
  static String getPlatform() {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    return 'unknown';
  }

  /// Reset cache (untuk testing).
  @visibleForTesting
  static void resetCache() {
    _cachedDeviceId = null;
    _cachedDeviceLabel = null;
    _cachedOwnerUid = null;
  }
}
