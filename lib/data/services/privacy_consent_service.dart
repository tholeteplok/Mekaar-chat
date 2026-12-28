import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/constants/public_urls.dart';
import '../../core/storage/mekaar_secure_storage.dart';

/// Catatan lokal persetujuan Syarat Layanan & Kebijakan Privasi beserta versinya.
@immutable
class PrivacyConsentRecord {
  final String timestamp;
  final String termsVersion;
  final String privacyVersion;

  const PrivacyConsentRecord({
    required this.timestamp,
    required this.termsVersion,
    required this.privacyVersion,
  });

  Map<String, dynamic> toJson() => {
        'timestamp': timestamp,
        'termsVersion': termsVersion,
        'privacyVersion': privacyVersion,
      };

  static PrivacyConsentRecord? tryFromJsonString(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final timestamp = decoded['timestamp'];
      final termsVersion = decoded['termsVersion'];
      final privacyVersion = decoded['privacyVersion'];
      if (timestamp is! String ||
          timestamp.isEmpty ||
          termsVersion is! String ||
          termsVersion.isEmpty ||
          privacyVersion is! String ||
          privacyVersion.isEmpty) {
        return null;
      }
      return PrivacyConsentRecord(
        timestamp: timestamp,
        termsVersion: termsVersion,
        privacyVersion: privacyVersion,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PrivacyConsentRecord &&
          runtimeType == other.runtimeType &&
          timestamp == other.timestamp &&
          termsVersion == other.termsVersion &&
          privacyVersion == other.privacyVersion;

  @override
  int get hashCode => Object.hash(timestamp, termsVersion, privacyVersion);
}

/// Dilempar ketika catatan persetujuan gagal disimpan di kedua penyimpanan lokal.
class PrivacyConsentStorageException implements Exception {
  final String message;

  const PrivacyConsentStorageException(this.message);

  @override
  String toString() => message;
}

/// Layanan pencatatan dan verifikasi persetujuan komunikasi privasi (Informed Consent)
/// MEKAAR 2.0 secara lokal pada perangkat.
///
/// Menyimpan satu catatan JSON berisi stempel waktu (ISO-8601 UTC), [termsVersion],
/// dan [privacyVersion] di [keyConsentRecord] pada [MekaarSecureStorage] dan
/// [SharedPreferences]. Catatan lama [keyConsentTimestamp] saja tidak dianggap
/// menyetujui versi saat ini dan tidak di-backfill diam-diam.
class PrivacyConsentService {
  PrivacyConsentService._({
    Future<void> Function(String key, String value)? secureWrite,
    Future<String?> Function(String key)? secureRead,
    Future<void> Function(String key)? secureDelete,
    Future<SharedPreferences> Function()? prefsProvider,
  })  : _secureWrite = secureWrite ?? _defaultSecureWrite,
        _secureRead = secureRead ?? _defaultSecureRead,
        _secureDelete = secureDelete ?? _defaultSecureDelete,
        _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  @visibleForTesting
  factory PrivacyConsentService.forTest({
    Future<void> Function(String key, String value)? secureWrite,
    Future<String?> Function(String key)? secureRead,
    Future<void> Function(String key)? secureDelete,
    Future<SharedPreferences> Function()? prefsProvider,
  }) {
    return PrivacyConsentService._(
      secureWrite: secureWrite,
      secureRead: secureRead,
      secureDelete: secureDelete,
      prefsProvider: prefsProvider,
    );
  }

  static final PrivacyConsentService _defaultInstance =
      PrivacyConsentService._();

  @visibleForTesting
  static PrivacyConsentService? testInstanceOverride;

  static PrivacyConsentService get instance =>
      testInstanceOverride ?? _defaultInstance;

  static const String keyConsentRecord = 'privacy_consent_record';
  static const String keyConsentTimestamp = 'privacy_consent_timestamp';

  final Future<void> Function(String key, String value) _secureWrite;
  final Future<String?> Function(String key) _secureRead;
  final Future<void> Function(String key) _secureDelete;
  final Future<SharedPreferences> Function() _prefsProvider;

  static Future<void> _defaultSecureWrite(String key, String value) =>
      MekaarSecureStorage.instance.write(key: key, value: value);

  static Future<String?> _defaultSecureRead(String key) =>
      MekaarSecureStorage.instance.read(key: key);

  static Future<void> _defaultSecureDelete(String key) =>
      MekaarSecureStorage.instance.delete(key: key);

  static bool _isCurrentVersion(PrivacyConsentRecord record) =>
      record.termsVersion == MekaarPublicUrls.currentTermsVersion &&
      record.privacyVersion == MekaarPublicUrls.currentPrivacyVersion;

  /// Mencatat persetujuan lokal bersama versi Syarat & Privasi saat ini.
  /// Melempar [PrivacyConsentStorageException] jika kedua penyimpanan gagal.
  Future<void> recordConsent({DateTime? timestamp}) async {
    final effectiveTime =
        (timestamp ?? DateTime.now().toUtc()).toUtc().toIso8601String();
    final record = PrivacyConsentRecord(
      timestamp: effectiveTime,
      termsVersion: MekaarPublicUrls.currentTermsVersion,
      privacyVersion: MekaarPublicUrls.currentPrivacyVersion,
    );
    final encoded = jsonEncode(record.toJson());

    var secureOk = false;
    var prefsOk = false;

    try {
      await _secureWrite(keyConsentRecord, encoded);
      secureOk = true;
    } catch (_) {}

    try {
      final prefs = await _prefsProvider();
      prefsOk = await prefs.setString(keyConsentRecord, encoded);
    } catch (_) {}

    if (!secureOk && !prefsOk) {
      throw const PrivacyConsentStorageException(
        'Gagal menyimpan catatan persetujuan di penyimpanan lokal.',
      );
    }
  }

  /// Membaca catatan consent ber-versi dari SharedPreferences lalu SecureStorage.
  /// Jika SharedPreferences memuat catatan ber-versi tidak cocok, tetap memeriksa
  /// SecureStorage agar catatan versi saat ini tidak tertutup oleh catatan basi.
  /// Tidak pernah melakukan backfill dari kunci timestamp lama.
  Future<PrivacyConsentRecord?> getConsentRecord() async {
    PrivacyConsentRecord? fallbackRecord;

    try {
      final prefs = await _prefsProvider();
      final raw = prefs.getString(keyConsentRecord);
      final parsed = PrivacyConsentRecord.tryFromJsonString(raw);
      if (parsed != null) {
        if (_isCurrentVersion(parsed)) return parsed;
        fallbackRecord = parsed;
      }
    } catch (_) {}

    try {
      final raw = await _secureRead(keyConsentRecord);
      final parsed = PrivacyConsentRecord.tryFromJsonString(raw);
      if (parsed != null) {
        if (_isCurrentVersion(parsed)) return parsed;
        fallbackRecord ??= parsed;
      }
    } catch (_) {}

    return fallbackRecord;
  }

  /// Mengambil stempel waktu ISO-8601 dari catatan ber-versi bila ada,
  /// atau jatuh ke kunci lama [keyConsentTimestamp] bila catatan baru belum ada.
  Future<String?> getConsentTimestamp() async {
    final record = await getConsentRecord();
    if (record != null) return record.timestamp;

    try {
      final prefs = await _prefsProvider();
      final cached = prefs.getString(keyConsentTimestamp);
      if (cached != null && cached.isNotEmpty) {
        return cached;
      }
    } catch (_) {}

    try {
      final legacy = await _secureRead(keyConsentTimestamp);
      if (legacy != null && legacy.isNotEmpty) {
        return legacy;
      }
    } catch (_) {}

    return null;
  }

  /// Benar bila salah satu penyimpanan memuat catatan ber-versi yang kedua
  /// versinya sama persis dengan konstanta versi saat ini (fail-closed).
  Future<bool> hasConsented() async {
    final record = await getConsentRecord();
    if (record == null) return false;
    return _isCurrentVersion(record);
  }

  /// Menghapus catatan baru dan kunci lama di kedua penyimpanan.
  Future<void> clearConsent() async {
    try {
      await _secureDelete(keyConsentRecord);
    } catch (_) {}
    try {
      await _secureDelete(keyConsentTimestamp);
    } catch (_) {}

    try {
      final prefs = await _prefsProvider();
      await prefs.remove(keyConsentRecord);
      await prefs.remove(keyConsentTimestamp);
    } catch (_) {}
  }
}
