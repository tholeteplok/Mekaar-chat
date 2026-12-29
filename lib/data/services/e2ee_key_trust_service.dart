import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/storage/mekaar_secure_storage.dart';

/// Namespace isolasi catatan kepercayaan kunci agar koeksistensi Protokol v1
/// dan Protokol v2 tidak saling menimpa maupun memicu false-positive freeze.
enum KeyTrustNamespace { v1, v2 }

/// Status kepercayaan lokal atas sidik jari kunci E2EE lawan bicara (TOFU + verifikasi manual).
enum PeerKeyTrustStatus {
  unverified,
  verified,
  changedFromUnverified,
  changedFromVerified,
}

class PeerKeyTrustRecord {
  final String fingerprint;
  final bool isVerified;
  final DateTime? verifiedAtUtc;
  final String? acknowledgedChangedFingerprint;
  final String? ed25519Fingerprint;
  final String? acknowledgedChangedEd25519Fingerprint;

  const PeerKeyTrustRecord({
    required this.fingerprint,
    required this.isVerified,
    this.verifiedAtUtc,
    this.acknowledgedChangedFingerprint,
    this.ed25519Fingerprint,
    this.acknowledgedChangedEd25519Fingerprint,
  });

  factory PeerKeyTrustRecord.fromJson(Map<String, dynamic> json) {
    return PeerKeyTrustRecord(
      fingerprint: json['fingerprint'] as String? ?? '',
      isVerified: json['isVerified'] as bool? ?? false,
      verifiedAtUtc: json['verifiedAtUtc'] != null
          ? DateTime.tryParse(json['verifiedAtUtc'] as String)?.toUtc()
          : null,
      acknowledgedChangedFingerprint:
          json['acknowledgedChangedFingerprint'] as String?,
      ed25519Fingerprint: json['ed25519Fingerprint'] as String?,
      acknowledgedChangedEd25519Fingerprint:
          json['acknowledgedChangedEd25519Fingerprint'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
        'fingerprint': fingerprint,
        'isVerified': isVerified,
        'verifiedAtUtc': verifiedAtUtc?.toUtc().toIso8601String(),
        'acknowledgedChangedFingerprint': acknowledgedChangedFingerprint,
        if (ed25519Fingerprint != null) 'ed25519Fingerprint': ed25519Fingerprint,
        if (acknowledgedChangedEd25519Fingerprint != null)
          'acknowledgedChangedEd25519Fingerprint':
              acknowledgedChangedEd25519Fingerprint,
      };
}

class PeerKeyEvaluation {
  final PeerKeyTrustStatus status;
  final String currentFingerprint;
  final String? previousFingerprint;
  final DateTime? verifiedAtUtc;
  final bool shouldShowBanner;
  final String? currentEd25519Fingerprint;
  final String? previousEd25519Fingerprint;
  final bool hasEd25519Changed;
  final bool ed25519Verified;

  const PeerKeyEvaluation({
    required this.status,
    required this.currentFingerprint,
    this.previousFingerprint,
    this.verifiedAtUtc,
    required this.shouldShowBanner,
    this.currentEd25519Fingerprint,
    this.previousEd25519Fingerprint,
    this.hasEd25519Changed = false,
    this.ed25519Verified = false,
  });

  bool get isVerified => status == PeerKeyTrustStatus.verified;

  bool get hasKeyChanged =>
      status == PeerKeyTrustStatus.changedFromVerified ||
      status == PeerKeyTrustStatus.changedFromUnverified ||
      hasEd25519Changed;
}

/// Menyimpan dan mengevaluasi verifikasi sidik jari E2EE serta perubahan kunci lawan bicara
/// secara lokal di hardware-backed [FlutterSecureStorage] (K-09), mencakup kunci identitas
/// X25519 1:1 dan kunci identitas Ed25519 grup (K-10).
class E2eeKeyTrustService {
  E2eeKeyTrustService._() : _secureStorage = MekaarSecureStorage.instance;
  static final E2eeKeyTrustService instance = E2eeKeyTrustService._();

  E2eeKeyTrustService.forTesting({FlutterSecureStorage? secureStorage})
      : _secureStorage = secureStorage ?? MekaarSecureStorage.instance;

  final FlutterSecureStorage _secureStorage;

  String _storageKey(
    String ownerUserId,
    String peerUserId, {
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) =>
      namespace == KeyTrustNamespace.v2
          ? 'e2ee_key_trust_v2_${ownerUserId}_$peerUserId'
          : 'e2ee_key_trust_${ownerUserId}_$peerUserId';

  Future<PeerKeyTrustRecord?> _readRecord(
    String ownerUserId,
    String peerUserId, {
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final key = _storageKey(ownerUserId, peerUserId, namespace: namespace);
    try {
      final secureRaw = await _secureStorage.read(key: key);
      if (secureRaw != null && secureRaw.isNotEmpty) {
        final decoded = jsonDecode(secureRaw);
        if (decoded is Map<String, dynamic>) {
          final rec = PeerKeyTrustRecord.fromJson(decoded);
          if (rec.fingerprint.isNotEmpty ||
              (rec.ed25519Fingerprint?.isNotEmpty ?? false)) {
            return rec;
          }
        }
      }
    } catch (_) {}

    // K-09: Lazy migration hanya untuk namespace v1 (jangan menarik catatan v1 ke v2).
    if (namespace != KeyTrustNamespace.v1) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacyRaw = prefs.getString(key);
      if (legacyRaw == null || legacyRaw.isEmpty) return null;
      final decoded = jsonDecode(legacyRaw);
      if (decoded is Map<String, dynamic>) {
        final rec = PeerKeyTrustRecord.fromJson(decoded);
        if (rec.fingerprint.isNotEmpty ||
            (rec.ed25519Fingerprint?.isNotEmpty ?? false)) {
          await _writeRecord(ownerUserId, peerUserId, rec, namespace: namespace);
          await prefs.remove(key);
          return rec;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _writeRecord(
    String ownerUserId,
    String peerUserId,
    PeerKeyTrustRecord record, {
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final key = _storageKey(ownerUserId, peerUserId, namespace: namespace);
    try {
      await _secureStorage.write(
        key: key,
        value: jsonEncode(record.toJson()),
      );
    } catch (_) {}
  }

  /// D-H6: Menghapus seluruh catatan kepercayaan v1 & v2 milik [ownerUserId] saat wipe akun.
  Future<void> clearForOwner(String ownerUserId) async {
    final cleanOwner = ownerUserId.trim();
    if (cleanOwner.isEmpty) return;
    final prefixV1 = 'e2ee_key_trust_${cleanOwner}_';
    final prefixV2 = 'e2ee_key_trust_v2_${cleanOwner}_';
    try {
      final all = await _secureStorage.readAll();
      for (final key in all.keys) {
        if (key.startsWith(prefixV1) || key.startsWith(prefixV2)) {
          try {
            await _secureStorage.delete(key: key);
          } catch (_) {}
        }
      }
    } catch (_) {}
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith(prefixV1) || key.startsWith(prefixV2)) {
          await prefs.remove(key);
        }
      }
    } catch (_) {}
  }

  /// Mengevaluasi sidik jari kunci publik lawan bicara saat ini (X25519 + opsional Ed25519).
  /// - Pertama kali terlihat: langsung disematkan lokal (TOFU) sebagai `unverified`.
  /// - Sama dengan catatan tersimpan: `verified` atau `unverified`.
  /// - Berubah dari catatan tersimpan: mengaktifkan `shouldShowBanner` hingga diakui pengguna.
  Future<PeerKeyEvaluation> evaluatePeerFingerprint({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final normalizedFp = currentFingerprint.trim();
    final normalizedEdFp = currentEd25519Fingerprint?.trim();
    final validEdFp =
        (normalizedEdFp != null && normalizedEdFp.isNotEmpty)
            ? normalizedEdFp
            : null;

    if (ownerUserId.isEmpty || peerUserId.isEmpty || normalizedFp.isEmpty) {
      return PeerKeyEvaluation(
        status: PeerKeyTrustStatus.unverified,
        currentFingerprint: normalizedFp,
        shouldShowBanner: false,
        currentEd25519Fingerprint: validEdFp,
      );
    }

    final stored =
        await _readRecord(ownerUserId, peerUserId, namespace: namespace);
    if (stored == null || stored.fingerprint.isEmpty) {
      final storedEdFp = stored?.ed25519Fingerprint;
      final edChanged = validEdFp != null &&
          storedEdFp != null &&
          storedEdFp.isNotEmpty &&
          storedEdFp != validEdFp;
      final effectiveEdFp = edChanged ? storedEdFp : (validEdFp ?? storedEdFp);
      await _writeRecord(
        ownerUserId,
        peerUserId,
        PeerKeyTrustRecord(
          fingerprint: normalizedFp,
          isVerified: false,
          ed25519Fingerprint: effectiveEdFp,
          acknowledgedChangedEd25519Fingerprint:
              stored?.acknowledgedChangedEd25519Fingerprint,
        ),
        namespace: namespace,
      );
      return PeerKeyEvaluation(
        status: PeerKeyTrustStatus.unverified,
        currentFingerprint: normalizedFp,
        shouldShowBanner: edChanged &&
            stored?.acknowledgedChangedEd25519Fingerprint != validEdFp,
        currentEd25519Fingerprint: validEdFp ?? storedEdFp,
        previousEd25519Fingerprint: edChanged ? storedEdFp : null,
        hasEd25519Changed: edChanged,
      );
    }

    // Evaluasi status Ed25519 tanpa memicu false positive X25519
    final storedEd = stored.ed25519Fingerprint;
    bool edChanged = false;
    bool edBanner = false;
    if (validEdFp != null) {
      if (storedEd == null || storedEd.isEmpty) {
        // Pin TOFU Ed25519 pertama kali tanpa mengubah status verifikasi X25519
        await _writeRecord(
          ownerUserId,
          peerUserId,
          PeerKeyTrustRecord(
            fingerprint: stored.fingerprint,
            isVerified: stored.isVerified,
            verifiedAtUtc: stored.verifiedAtUtc,
            acknowledgedChangedFingerprint:
                stored.acknowledgedChangedFingerprint,
            ed25519Fingerprint: validEdFp,
          ),
          namespace: namespace,
        );
      } else if (storedEd != validEdFp) {
        edChanged = true;
        edBanner = stored.acknowledgedChangedEd25519Fingerprint != validEdFp;
      }
    }

    if (stored.fingerprint == normalizedFp) {
      return PeerKeyEvaluation(
        status: stored.isVerified
            ? PeerKeyTrustStatus.verified
            : PeerKeyTrustStatus.unverified,
        currentFingerprint: normalizedFp,
        verifiedAtUtc: stored.verifiedAtUtc,
        shouldShowBanner: edBanner,
        currentEd25519Fingerprint: validEdFp ?? storedEd,
        previousEd25519Fingerprint: edChanged ? storedEd : null,
        hasEd25519Changed: edChanged,
        ed25519Verified: stored.isVerified && !edChanged && (validEdFp ?? storedEd) != null,
      );
    }

    final status = stored.isVerified
        ? PeerKeyTrustStatus.changedFromVerified
        : PeerKeyTrustStatus.changedFromUnverified;
    final x25519Banner = stored.acknowledgedChangedFingerprint != normalizedFp;
    return PeerKeyEvaluation(
      status: status,
      currentFingerprint: normalizedFp,
      previousFingerprint: stored.fingerprint,
      verifiedAtUtc: stored.verifiedAtUtc,
      shouldShowBanner: x25519Banner || edBanner,
      currentEd25519Fingerprint: validEdFp ?? storedEd,
      previousEd25519Fingerprint: edChanged ? storedEd : null,
      hasEd25519Changed: edChanged,
      ed25519Verified: stored.isVerified && !edChanged && (validEdFp ?? storedEd) != null,
    );
  }

  /// Mengevaluasi kunci identitas Ed25519 grup secara mandiri (dipanggil saat memproses SKDM) (K-10).
  Future<PeerKeyEvaluation> evaluatePeerEd25519Fingerprint({
    required String ownerUserId,
    required String peerUserId,
    required String currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final normEd = currentEd25519Fingerprint.trim();
    if (ownerUserId.isEmpty || peerUserId.isEmpty || normEd.isEmpty) {
      return const PeerKeyEvaluation(
        status: PeerKeyTrustStatus.unverified,
        currentFingerprint: '',
        shouldShowBanner: false,
      );
    }

    final stored =
        await _readRecord(ownerUserId, peerUserId, namespace: namespace);
    if (stored == null) {
      await _writeRecord(
        ownerUserId,
        peerUserId,
        PeerKeyTrustRecord(
          fingerprint: '',
          isVerified: false,
          ed25519Fingerprint: normEd,
        ),
        namespace: namespace,
      );
      return PeerKeyEvaluation(
        status: PeerKeyTrustStatus.unverified,
        currentFingerprint: '',
        shouldShowBanner: false,
        currentEd25519Fingerprint: normEd,
      );
    }

    final storedEd = stored.ed25519Fingerprint;
    if (storedEd == null || storedEd.isEmpty) {
      await _writeRecord(
        ownerUserId,
        peerUserId,
        PeerKeyTrustRecord(
          fingerprint: stored.fingerprint,
          isVerified: stored.isVerified,
          verifiedAtUtc: stored.verifiedAtUtc,
          acknowledgedChangedFingerprint:
              stored.acknowledgedChangedFingerprint,
          ed25519Fingerprint: normEd,
        ),
        namespace: namespace,
      );
      return PeerKeyEvaluation(
        status: stored.isVerified
            ? PeerKeyTrustStatus.verified
            : PeerKeyTrustStatus.unverified,
        currentFingerprint: stored.fingerprint,
        verifiedAtUtc: stored.verifiedAtUtc,
        shouldShowBanner: false,
        currentEd25519Fingerprint: normEd,
        ed25519Verified: stored.isVerified,
      );
    }

    if (storedEd == normEd) {
      return PeerKeyEvaluation(
        status: stored.isVerified
            ? PeerKeyTrustStatus.verified
            : PeerKeyTrustStatus.unverified,
        currentFingerprint: stored.fingerprint,
        verifiedAtUtc: stored.verifiedAtUtc,
        shouldShowBanner: false,
        currentEd25519Fingerprint: normEd,
        ed25519Verified: stored.isVerified,
      );
    }

    return PeerKeyEvaluation(
      status: stored.isVerified
          ? PeerKeyTrustStatus.verified
          : PeerKeyTrustStatus.unverified,
      currentFingerprint: stored.fingerprint,
      verifiedAtUtc: stored.verifiedAtUtc,
      shouldShowBanner: stored.acknowledgedChangedEd25519Fingerprint != normEd,
      currentEd25519Fingerprint: normEd,
      previousEd25519Fingerprint: storedEd,
      hasEd25519Changed: true,
      ed25519Verified: false,
    );
  }

  /// Menandai sidik jari saat ini sebagai Terverifikasi secara eksplisit oleh pengguna.
  Future<PeerKeyEvaluation> markVerified({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final normalizedFp = currentFingerprint.trim();
    final normEd = currentEd25519Fingerprint?.trim();
    final validEd = (normEd != null && normEd.isNotEmpty) ? normEd : null;
    final nowUtc = DateTime.now().toUtc();
    if (ownerUserId.isNotEmpty &&
        peerUserId.isNotEmpty &&
        normalizedFp.isNotEmpty) {
      final existing =
          await _readRecord(ownerUserId, peerUserId, namespace: namespace);
      final effectiveEd = validEd ?? existing?.ed25519Fingerprint;
      await _writeRecord(
        ownerUserId,
        peerUserId,
        PeerKeyTrustRecord(
          fingerprint: normalizedFp,
          isVerified: true,
          verifiedAtUtc: nowUtc,
          ed25519Fingerprint: effectiveEd,
        ),
        namespace: namespace,
      );
    }
    return PeerKeyEvaluation(
      status: PeerKeyTrustStatus.verified,
      currentFingerprint: normalizedFp,
      verifiedAtUtc: nowUtc,
      shouldShowBanner: false,
      currentEd25519Fingerprint: validEd,
      ed25519Verified: validEd != null,
    );
  }

  /// Mencabut status terverifikasi untuk sidik jari lawan bicara saat ini.
  Future<PeerKeyEvaluation> revokeVerification({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final normalizedFp = currentFingerprint.trim();
    final normEd = currentEd25519Fingerprint?.trim();
    final validEd = (normEd != null && normEd.isNotEmpty) ? normEd : null;
    if (ownerUserId.isNotEmpty &&
        peerUserId.isNotEmpty &&
        normalizedFp.isNotEmpty) {
      final existing =
          await _readRecord(ownerUserId, peerUserId, namespace: namespace);
      final effectiveEd = validEd ?? existing?.ed25519Fingerprint;
      await _writeRecord(
        ownerUserId,
        peerUserId,
        PeerKeyTrustRecord(
          fingerprint: normalizedFp,
          isVerified: false,
          ed25519Fingerprint: effectiveEd,
        ),
        namespace: namespace,
      );
    }
    return PeerKeyEvaluation(
      status: PeerKeyTrustStatus.unverified,
      currentFingerprint: normalizedFp,
      shouldShowBanner: false,
      currentEd25519Fingerprint: validEd,
      ed25519Verified: false,
    );
  }

  /// Menutup peringatan perubahan kunci untuk [currentFingerprint] / [currentEd25519Fingerprint] di ruang obrolan.
  /// Jika sebelumnya berstatus `verified`, perubahan tetap ditandai di Info Kontak
  /// hingga pengguna memverifikasi ulang; jika `unverified`, catatan TOFU diperbarui.
  Future<void> acknowledgeKeyChange({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) async {
    final normalizedFp = currentFingerprint.trim();
    final normEd = currentEd25519Fingerprint?.trim();
    final validEd = (normEd != null && normEd.isNotEmpty) ? normEd : null;
    if (ownerUserId.isEmpty ||
        peerUserId.isEmpty ||
        (normalizedFp.isEmpty && validEd == null)) {
      return;
    }
    final stored =
        await _readRecord(ownerUserId, peerUserId, namespace: namespace);
    if (stored == null) return;

    if (stored.isVerified) {
      await _writeRecord(
        ownerUserId,
        peerUserId,
        PeerKeyTrustRecord(
          fingerprint: stored.fingerprint,
          isVerified: true,
          verifiedAtUtc: stored.verifiedAtUtc,
          acknowledgedChangedFingerprint: normalizedFp.isNotEmpty
              ? normalizedFp
              : stored.acknowledgedChangedFingerprint,
          ed25519Fingerprint: stored.ed25519Fingerprint,
          acknowledgedChangedEd25519Fingerprint: validEd ??
              stored.acknowledgedChangedEd25519Fingerprint,
        ),
        namespace: namespace,
      );
    } else {
      await _writeRecord(
        ownerUserId,
        peerUserId,
        PeerKeyTrustRecord(
          fingerprint:
              normalizedFp.isNotEmpty ? normalizedFp : stored.fingerprint,
          isVerified: false,
          ed25519Fingerprint: validEd ?? stored.ed25519Fingerprint,
        ),
        namespace: namespace,
      );
    }
  }
}
