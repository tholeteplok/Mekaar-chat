import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logger/logger.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/storage/mekaar_secure_storage.dart';
import 'group_sender_key_store.dart';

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
  final bool callAuthPinned;
  final int? maxVerifiedBundleEpoch;
  final int? maxVerifiedBundleSerial;

  const PeerKeyTrustRecord({
    required this.fingerprint,
    required this.isVerified,
    this.verifiedAtUtc,
    this.acknowledgedChangedFingerprint,
    this.ed25519Fingerprint,
    this.acknowledgedChangedEd25519Fingerprint,
    this.callAuthPinned = false,
    this.maxVerifiedBundleEpoch,
    this.maxVerifiedBundleSerial,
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
      callAuthPinned: json['callAuthPinned'] as bool? ?? false,
      maxVerifiedBundleEpoch: json['maxVerifiedBundleEpoch'] is int
          ? json['maxVerifiedBundleEpoch'] as int
          : null,
      maxVerifiedBundleSerial: json['maxVerifiedBundleSerial'] is int
          ? json['maxVerifiedBundleSerial'] as int
          : null,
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
        if (callAuthPinned) 'callAuthPinned': callAuthPinned,
        if (maxVerifiedBundleEpoch != null)
          'maxVerifiedBundleEpoch': maxVerifiedBundleEpoch,
        if (maxVerifiedBundleSerial != null)
          'maxVerifiedBundleSerial': maxVerifiedBundleSerial,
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
class _TrustLockOwnershipToken {
  bool active = true;
}

class E2eeKeyTrustService {
  static final Map<String, Future<void>> _trustLocks = {};
  static final Object _trustLockZoneKey = Object();

  /// W4b: Serialisasi semua operasi read-modify-write catatan trust per
  /// `(namespace, ownerUserId, peerUserId)` lintas instance.
  static Future<T> _runTrustSerialized<T>(
    String ownerUserId,
    String peerUserId,
    KeyTrustNamespace namespace,
    Future<T> Function() action,
  ) async {
    final key =
        'trust:${namespace.name}:${ownerUserId.trim()}:${peerUserId.trim()}';
    final zoneTokens =
        Zone.current[_trustLockZoneKey] as Map<String, _TrustLockOwnershipToken>?;
    final currentToken = zoneTokens?[key];
    if (currentToken != null && currentToken.active) {
      return await action();
    }
    final prev = _trustLocks[key] ?? Future<void>.value();
    final completer = Completer<void>();
    _trustLocks[key] = completer.future;
    final token = _TrustLockOwnershipToken();
    final nextTokens = <String, _TrustLockOwnershipToken>{
      ...?zoneTokens,
      key: token,
    };
    try {
      await prev;
      return await runZoned(action, zoneValues: {_trustLockZoneKey: nextTokens});
    } finally {
      token.active = false;
      if (!completer.isCompleted) {
        completer.complete();
      }
      if (identical(_trustLocks[key], completer.future)) {
        _trustLocks.remove(key);
      }
    }
  }
  E2eeKeyTrustService._() : _secureStorage = MekaarSecureStorage.instance;
  static final E2eeKeyTrustService instance = E2eeKeyTrustService._();

  E2eeKeyTrustService.forTesting({FlutterSecureStorage? secureStorage})
      : _secureStorage = secureStorage ?? MekaarSecureStorage.instance;

  final FlutterSecureStorage _secureStorage;

  static final Logger _logger = Logger();

  /// C14/R5: hook redistribusi segera sesudah identitas penerima berubah.
  /// Diwiring produksi (AppRealtimeListener) ke
  /// `GroupKeyDistributionService.invalidateAndRedistributeForMember`;
  /// di-await di [markVerified], kegagalan dicatat (bukan senyap) dan
  /// ledger `intent` memastikan kirim grup berikutnya mendistribusikan ulang.
  Future<void> Function({
    required String memberId,
    required String currentUserId,
  })? onRecipientIdentityChanged;

  /// Override store ledger untuk pengujian invalidasi C14.
  @visibleForTesting
  SenderKeyStore? senderKeyStoreOverrideForTest;

  String _storageKey(
    String ownerUserId,
    String peerUserId, {
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) =>
      namespace == KeyTrustNamespace.v2
          ? 'e2ee_key_trust_v2_${ownerUserId}_$peerUserId'
          : 'e2ee_key_trust_${ownerUserId}_$peerUserId';

  /// C22/R8: error tulis trust TIDAK ditelan — pemanggil (evaluasi TOFU,
  /// acknowledge, pin Ed25519) wajib melihat kegagalan sebagai transient
  /// (banner tetap tampil / SKDM ditunda), bukan sukses semu.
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
    } catch (e) {
      throw StateError('TRUST_STORAGE_ERROR: $e');
    }
  }

  /// D-H6: Menghapus seluruh catatan kepercayaan v1 & v2 (termasuk pin panggilan
  /// & lantai anti-rollback bundle) milik [ownerUserId] saat wipe akun.
  /// Melempar [StateError] bila penghapusan gagal agar wipe tetap fail-closed.
  Future<void> clearForOwner(String ownerUserId) async {
    final cleanOwner = ownerUserId.trim();
    if (cleanOwner.isEmpty) return;
    final prefixV1 = 'e2ee_key_trust_${cleanOwner}_';
    final prefixV2 = 'e2ee_key_trust_v2_${cleanOwner}_';
    Object? firstError;
    try {
      final all = await _secureStorage.readAll();
      for (final key in all.keys.toList()) {
        if (key.startsWith(prefixV1) || key.startsWith(prefixV2)) {
          try {
            await _secureStorage.delete(key: key);
          } catch (e) {
            firstError ??= e;
          }
        }
      }
    } catch (e) {
      firstError ??= e;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith(prefixV1) || key.startsWith(prefixV2)) {
          await prefs.remove(key);
        }
      }
    } catch (e) {
      firstError ??= e;
    }
    if (firstError != null) {
      throw StateError('TRUST_WIPE_FAILED: $firstError');
    }
  }

  /// Membaca catatan kepercayaan secara strict (fail-closed: error storage dilempar).
  Future<PeerKeyTrustRecord?> readRecordStrict({
    required String ownerUserId,
    required String peerUserId,
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
  }) async {
    final cleanOwner = ownerUserId.trim();
    final cleanPeer = peerUserId.trim();
    if (cleanOwner.isEmpty || cleanPeer.isEmpty) {
      throw StateError('TRUST_STORAGE_ERROR: ownerUserId atau peerUserId kosong');
    }
    final key = _storageKey(cleanOwner, cleanPeer, namespace: namespace);
    try {
      final raw = await _secureStorage.read(key: key);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('Catatan trust bukan objek JSON');
        }
        return PeerKeyTrustRecord.fromJson(decoded);
      }
    } catch (e) {
      throw StateError('TRUST_STORAGE_ERROR: $e');
    }

    // K-09: Migrasi lazy hanya untuk namespace v1 (jangan menarik catatan v1 ke v2).
    // W4c: Kegagalan migrasi wajib dilempar jujur (retryable), bukan null yang tertimpa TOFU.
    if (namespace != KeyTrustNamespace.v1) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      final legacyRaw = prefs.getString(key);
      if (legacyRaw == null || legacyRaw.isEmpty) return null;
      final decoded = jsonDecode(legacyRaw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Catatan trust legacy K-09 bukan objek JSON');
      }
      final rec = PeerKeyTrustRecord.fromJson(decoded);
      if (rec.fingerprint.isNotEmpty ||
          (rec.ed25519Fingerprint?.isNotEmpty ?? false)) {
        await _writeRecordStrict(
          cleanOwner,
          cleanPeer,
          rec,
          namespace: namespace,
        );
        await prefs.remove(key);
        return rec;
      }
      return null;
    } catch (e) {
      throw StateError('TRUST_STORAGE_ERROR: migrasi K-09 gagal: $e');
    }
  }

  Future<void> _writeRecordStrict(
    String ownerUserId,
    String peerUserId,
    PeerKeyTrustRecord record, {
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
  }) async {
    final key = _storageKey(ownerUserId, peerUserId, namespace: namespace);
    try {
      await _secureStorage.write(
        key: key,
        value: jsonEncode(record.toJson()),
      );
    } catch (e) {
      throw StateError('TRUST_STORAGE_ERROR: $e');
    }
  }

  /// Komit atomik strict untuk penerimaan identitas peer v2 beserta lantai
  /// anti-rollback bundle dalam satu penulisan storage. Melempar [StateError]
  /// bila baca atau tulis gagal (nol sukses parsial).
  Future<PeerKeyTrustRecord> acceptPeerIdentityAndFloorStrict({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    required bool markAsVerified,
    int? bundleEpoch,
    int? bundleSerial,
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final cleanOwner = ownerUserId.trim();
        final cleanPeer = peerUserId.trim();
        final normalizedFp = currentFingerprint.trim();
        final normalizedEdFp = currentEd25519Fingerprint?.trim();
        if (cleanOwner.isEmpty || cleanPeer.isEmpty || normalizedFp.isEmpty) {
          throw StateError(
            'TRUST_STORAGE_ERROR: parameter komit trust identitas kosong',
          );
        }

        final existing = await readRecordStrict(
          ownerUserId: cleanOwner,
          peerUserId: cleanPeer,
          namespace: namespace,
        );

        int? nextEpoch = existing?.maxVerifiedBundleEpoch;
        int? nextSerial = existing?.maxVerifiedBundleSerial;
        if (bundleEpoch != null &&
            bundleSerial != null &&
            bundleEpoch >= 1 &&
            bundleSerial >= 1) {
          final curEp = nextEpoch ?? 0;
          final curSer = nextSerial ?? 0;
          if (bundleEpoch > curEp ||
              (bundleEpoch == curEp && bundleSerial > curSer)) {
            nextEpoch = bundleEpoch;
            nextSerial = bundleSerial;
          }
        }

        final PeerKeyTrustRecord next;
        if (markAsVerified) {
          next = PeerKeyTrustRecord(
            fingerprint: normalizedFp,
            isVerified: true,
            verifiedAtUtc: DateTime.now().toUtc(),
            acknowledgedChangedFingerprint: null,
            ed25519Fingerprint:
                (normalizedEdFp != null && normalizedEdFp.isNotEmpty)
                    ? normalizedEdFp
                    : existing?.ed25519Fingerprint,
            acknowledgedChangedEd25519Fingerprint: null,
            callAuthPinned: existing?.callAuthPinned ?? false,
            maxVerifiedBundleEpoch: nextEpoch,
            maxVerifiedBundleSerial: nextSerial,
          );
        } else {
          next = PeerKeyTrustRecord(
            fingerprint: existing?.fingerprint ?? normalizedFp,
            isVerified: existing?.isVerified ?? false,
            verifiedAtUtc: existing?.verifiedAtUtc,
            acknowledgedChangedFingerprint: normalizedFp,
            ed25519Fingerprint: existing?.ed25519Fingerprint ??
                ((normalizedEdFp != null && normalizedEdFp.isNotEmpty)
                    ? normalizedEdFp
                    : null),
            acknowledgedChangedEd25519Fingerprint:
                (normalizedEdFp != null && normalizedEdFp.isNotEmpty)
                    ? normalizedEdFp
                    : existing?.acknowledgedChangedEd25519Fingerprint,
            callAuthPinned: existing?.callAuthPinned ?? false,
            maxVerifiedBundleEpoch: nextEpoch,
            maxVerifiedBundleSerial: nextSerial,
          );
        }

        await _writeRecordStrict(
          cleanOwner,
          cleanPeer,
          next,
          namespace: namespace,
        );
        return next;
      });

  /// Evaluasi strict untuk jalur panggilan terotentikasi v2:
  /// - Owner/peer/fingerprint kosong atau error storage => melempar [StateError].
  /// - Perubahan Ed25519 dari status terverifikasi => `changedFromVerified`.
  /// - Mempertahankan `callAuthPinned` & `(maxVerifiedBundleEpoch, maxVerifiedBundleSerial)`.
  Future<PeerKeyEvaluation> evaluatePeerFingerprintStrict({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    required String currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
    bool persist = false,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final cleanOwner = ownerUserId.trim();
        final cleanPeer = peerUserId.trim();
        final normalizedFp = currentFingerprint.trim();
        final normalizedEdFp = currentEd25519Fingerprint.trim();
        if (cleanOwner.isEmpty ||
            cleanPeer.isEmpty ||
            normalizedFp.isEmpty ||
            normalizedEdFp.isEmpty) {
          throw StateError(
            'TRUST_STORAGE_ERROR: parameter evaluasi trust panggilan kosong',
          );
        }

        final stored = await readRecordStrict(
          ownerUserId: cleanOwner,
          peerUserId: cleanPeer,
          namespace: namespace,
        );
        if (stored == null) {
          if (persist) {
            await _writeRecordStrict(
              cleanOwner,
              cleanPeer,
              PeerKeyTrustRecord(
                fingerprint: normalizedFp,
                isVerified: false,
                ed25519Fingerprint: normalizedEdFp,
              ),
              namespace: namespace,
            );
          }
          return PeerKeyEvaluation(
            status: PeerKeyTrustStatus.unverified,
            currentFingerprint: normalizedFp,
            shouldShowBanner: false,
            currentEd25519Fingerprint: normalizedEdFp,
          );
        }

        final storedEd = stored.ed25519Fingerprint;
        bool edChanged = false;
        bool edBanner = false;
        if (storedEd == null || storedEd.isEmpty) {
          if (persist) {
            await _writeRecordStrict(
              cleanOwner,
              cleanPeer,
              PeerKeyTrustRecord(
                fingerprint: stored.fingerprint,
                isVerified: stored.isVerified,
                verifiedAtUtc: stored.verifiedAtUtc,
                acknowledgedChangedFingerprint:
                    stored.acknowledgedChangedFingerprint,
                ed25519Fingerprint: normalizedEdFp,
                callAuthPinned: stored.callAuthPinned,
                maxVerifiedBundleEpoch: stored.maxVerifiedBundleEpoch,
                maxVerifiedBundleSerial: stored.maxVerifiedBundleSerial,
              ),
              namespace: namespace,
            );
          }
        } else if (storedEd != normalizedEdFp) {
          edChanged = true;
          edBanner =
              stored.acknowledgedChangedEd25519Fingerprint != normalizedEdFp;
        }

        final x25519Changed = stored.fingerprint != normalizedFp;
        if (!x25519Changed && !edChanged) {
          return PeerKeyEvaluation(
            status: stored.isVerified
                ? PeerKeyTrustStatus.verified
                : PeerKeyTrustStatus.unverified,
            currentFingerprint: normalizedFp,
            verifiedAtUtc: stored.verifiedAtUtc,
            shouldShowBanner: false,
            currentEd25519Fingerprint: normalizedEdFp,
            ed25519Verified: stored.isVerified,
          );
        }

        final status = stored.isVerified
            ? PeerKeyTrustStatus.changedFromVerified
            : PeerKeyTrustStatus.changedFromUnverified;
        final x25519Banner = x25519Changed &&
            stored.acknowledgedChangedFingerprint != normalizedFp;
        return PeerKeyEvaluation(
          status: status,
          currentFingerprint: normalizedFp,
          previousFingerprint: x25519Changed ? stored.fingerprint : null,
          verifiedAtUtc: stored.verifiedAtUtc,
          shouldShowBanner: x25519Banner || edBanner,
          currentEd25519Fingerprint: normalizedEdFp,
          previousEd25519Fingerprint: edChanged ? storedEd : null,
          hasEd25519Changed: edChanged,
          ed25519Verified: stored.isVerified && !edChanged,
        );
      });

  /// Menyimpan TOFU, lantai anti-rollback `(epoch, serial)`, dan pin wajib-v2
  /// (`callAuthPinned = true`) secara ATOMIK dalam **satu** penulisan storage.
  /// Bila penulisan gagal, tidak ada TOFU maupun lantai yang tertinggal tertulis.
  Future<void> commitVerifiedCallAuthTrustFloorAndPinStrict({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    required String currentEd25519Fingerprint,
    required int bundleEpoch,
    required int bundleSerial,
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final cleanOwner = ownerUserId.trim();
        final cleanPeer = peerUserId.trim();
        final normalizedFp = currentFingerprint.trim();
        final normalizedEdFp = currentEd25519Fingerprint.trim();
        if (cleanOwner.isEmpty ||
            cleanPeer.isEmpty ||
            normalizedFp.isEmpty ||
            normalizedEdFp.isEmpty) {
          throw StateError(
            'TRUST_STORAGE_ERROR: parameter commit trust panggilan kosong',
          );
        }
        if (bundleEpoch < 1 || bundleSerial < 1) {
          throw StateError('TRUST_STORAGE_ERROR: epoch/serial bundle tidak valid');
        }

        final stored = await readRecordStrict(
          ownerUserId: cleanOwner,
          peerUserId: cleanPeer,
          namespace: namespace,
        );

        if (stored == null) {
          await _writeRecordStrict(
            cleanOwner,
            cleanPeer,
            PeerKeyTrustRecord(
              fingerprint: normalizedFp,
              isVerified: false,
              ed25519Fingerprint: normalizedEdFp,
              callAuthPinned: true,
              maxVerifiedBundleEpoch: bundleEpoch,
              maxVerifiedBundleSerial: bundleSerial,
            ),
            namespace: namespace,
          );
          return;
        }

        final x25519Changed = stored.fingerprint != normalizedFp;
        final storedEd = stored.ed25519Fingerprint;
        final edChanged = storedEd != null &&
            storedEd.isNotEmpty &&
            storedEd != normalizedEdFp;
        if (stored.isVerified && (x25519Changed || edChanged)) {
          throw StateError(
            'TRUST_STORAGE_ERROR: identitas terverifikasi berubah saat commit pin',
          );
        }

        final curEpoch = stored.maxVerifiedBundleEpoch ?? 0;
        final curSerial = stored.maxVerifiedBundleSerial ?? 0;
        final isHigher = bundleEpoch > curEpoch ||
            (bundleEpoch == curEpoch && bundleSerial > curSerial);
        final nextEpoch = isHigher ? bundleEpoch : curEpoch;
        final nextSerial = isHigher ? bundleSerial : curSerial;

        await _writeRecordStrict(
          cleanOwner,
          cleanPeer,
          PeerKeyTrustRecord(
            fingerprint: stored.fingerprint,
            isVerified: stored.isVerified,
            verifiedAtUtc: stored.verifiedAtUtc,
            acknowledgedChangedFingerprint:
                stored.acknowledgedChangedFingerprint,
            ed25519Fingerprint: (storedEd == null || storedEd.isEmpty)
                ? normalizedEdFp
                : storedEd,
            acknowledgedChangedEd25519Fingerprint:
                stored.acknowledgedChangedEd25519Fingerprint,
            callAuthPinned: true,
            maxVerifiedBundleEpoch: nextEpoch > 0 ? nextEpoch : bundleEpoch,
            maxVerifiedBundleSerial: nextSerial > 0 ? nextSerial : bundleSerial,
          ),
          namespace: namespace,
        );
      });

  /// Memperbarui lantai anti-rollback `(maxVerifiedBundleEpoch, maxVerifiedBundleSerial)`
  /// secara monoton hanya sesudah verifikasi bundle & evaluasi trust lolos.
  Future<void> recordVerifiedBundleFloorStrict({
    required String ownerUserId,
    required String peerUserId,
    required int bundleEpoch,
    required int bundleSerial,
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        if (bundleEpoch < 1 || bundleSerial < 1) {
          throw StateError('TRUST_STORAGE_ERROR: epoch/serial bundle tidak valid');
        }
        final stored = await readRecordStrict(
          ownerUserId: ownerUserId,
          peerUserId: peerUserId,
          namespace: namespace,
        );
        if (stored == null) {
          throw StateError('TRUST_STORAGE_ERROR: catatan trust belum tersedia');
        }
        final curEpoch = stored.maxVerifiedBundleEpoch ?? 0;
        final curSerial = stored.maxVerifiedBundleSerial ?? 0;
        final isHigher = bundleEpoch > curEpoch ||
            (bundleEpoch == curEpoch && bundleSerial > curSerial);
        if (!isHigher) return;
        await _writeRecordStrict(
          ownerUserId,
          peerUserId,
          PeerKeyTrustRecord(
            fingerprint: stored.fingerprint,
            isVerified: stored.isVerified,
            verifiedAtUtc: stored.verifiedAtUtc,
            acknowledgedChangedFingerprint:
                stored.acknowledgedChangedFingerprint,
            ed25519Fingerprint: stored.ed25519Fingerprint,
            acknowledgedChangedEd25519Fingerprint:
                stored.acknowledgedChangedEd25519Fingerprint,
            callAuthPinned: stored.callAuthPinned,
            maxVerifiedBundleEpoch: bundleEpoch,
            maxVerifiedBundleSerial: bundleSerial,
          ),
          namespace: namespace,
        );
      });

  /// Menyematkan pin wajib-terotentikasi (`callAuthPinned = true`) hanya sesudah
  /// bundle DAN SDP peer sama-sama lolos verifikasi v2.
  Future<void> pinCallAuthStrict({
    required String ownerUserId,
    required String peerUserId,
    KeyTrustNamespace namespace = KeyTrustNamespace.v2,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final stored = await readRecordStrict(
          ownerUserId: ownerUserId,
          peerUserId: peerUserId,
          namespace: namespace,
        );
        if (stored == null) {
          throw StateError('TRUST_STORAGE_ERROR: catatan trust belum tersedia');
        }
        if (stored.callAuthPinned) return;
        await _writeRecordStrict(
          ownerUserId,
          peerUserId,
          PeerKeyTrustRecord(
            fingerprint: stored.fingerprint,
            isVerified: stored.isVerified,
            verifiedAtUtc: stored.verifiedAtUtc,
            acknowledgedChangedFingerprint:
                stored.acknowledgedChangedFingerprint,
            ed25519Fingerprint: stored.ed25519Fingerprint,
            acknowledgedChangedEd25519Fingerprint:
                stored.acknowledgedChangedEd25519Fingerprint,
            callAuthPinned: true,
            maxVerifiedBundleEpoch: stored.maxVerifiedBundleEpoch,
            maxVerifiedBundleSerial: stored.maxVerifiedBundleSerial,
          ),
          namespace: namespace,
        );
      });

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
    bool? persistIfEmpty,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        // W4a: Jangan mempin TOFU record kosong di namespace v2 sebelum gerbang verifikasi/SDP sah,
        // kecuali pemanggil sah (mis. ProtocolV2Service._evaluatePeerV2IdentityTrust) meneruskan
        // `persistIfEmpty: true`.
        final bool persist =
            persistIfEmpty ?? (namespace == KeyTrustNamespace.v1);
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

        final PeerKeyTrustRecord? stored = await readRecordStrict(
          ownerUserId: ownerUserId,
          peerUserId: peerUserId,
          namespace: namespace,
        );
        if (stored == null || stored.fingerprint.isEmpty) {
          final storedEdFp = stored?.ed25519Fingerprint;
          final edChanged = validEdFp != null &&
              storedEdFp != null &&
              storedEdFp.isNotEmpty &&
              storedEdFp != validEdFp;
          final effectiveEdFp =
              edChanged ? storedEdFp : (validEdFp ?? storedEdFp);
          if (persist) {
            await _writeRecord(
              ownerUserId,
              peerUserId,
              PeerKeyTrustRecord(
                fingerprint: normalizedFp,
                isVerified: false,
                ed25519Fingerprint: effectiveEdFp,
                acknowledgedChangedEd25519Fingerprint:
                    stored?.acknowledgedChangedEd25519Fingerprint,
                callAuthPinned: stored?.callAuthPinned ?? false,
                maxVerifiedBundleEpoch: stored?.maxVerifiedBundleEpoch,
                maxVerifiedBundleSerial: stored?.maxVerifiedBundleSerial,
              ),
              namespace: namespace,
            );
          }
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

        final storedEd = stored.ed25519Fingerprint;
        bool edChanged = false;
        bool edBanner = false;
        if (validEdFp != null) {
          if (storedEd == null || storedEd.isEmpty) {
            if (persist && namespace == KeyTrustNamespace.v1) {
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
                  acknowledgedChangedEd25519Fingerprint:
                      stored.acknowledgedChangedEd25519Fingerprint,
                  callAuthPinned: stored.callAuthPinned,
                  maxVerifiedBundleEpoch: stored.maxVerifiedBundleEpoch,
                  maxVerifiedBundleSerial: stored.maxVerifiedBundleSerial,
                ),
                namespace: namespace,
              );
            }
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
            ed25519Verified: stored.isVerified &&
                !edChanged &&
                (validEdFp ?? storedEd) != null,
          );
        }

        final status = stored.isVerified
            ? PeerKeyTrustStatus.changedFromVerified
            : PeerKeyTrustStatus.changedFromUnverified;
        final x25519Banner =
            stored.acknowledgedChangedFingerprint != normalizedFp;
        return PeerKeyEvaluation(
          status: status,
          currentFingerprint: normalizedFp,
          previousFingerprint: stored.fingerprint,
          verifiedAtUtc: stored.verifiedAtUtc,
          shouldShowBanner: x25519Banner || edBanner,
          currentEd25519Fingerprint: validEdFp ?? storedEd,
          previousEd25519Fingerprint: edChanged ? storedEd : null,
          hasEd25519Changed: edChanged,
          ed25519Verified: stored.isVerified &&
              !edChanged &&
              (validEdFp ?? storedEd) != null,
        );
      });

  /// Mengevaluasi kunci identitas Ed25519 grup secara mandiri (dipanggil saat memproses SKDM) (K-10).
  Future<PeerKeyEvaluation> evaluatePeerEd25519Fingerprint({
    required String ownerUserId,
    required String peerUserId,
    required String currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final normEd = currentEd25519Fingerprint.trim();
        if (ownerUserId.isEmpty || peerUserId.isEmpty || normEd.isEmpty) {
          return const PeerKeyEvaluation(
            status: PeerKeyTrustStatus.unverified,
            currentFingerprint: '',
            shouldShowBanner: false,
          );
        }

        final PeerKeyTrustRecord? stored = await readRecordStrict(
          ownerUserId: ownerUserId,
          peerUserId: peerUserId,
          namespace: namespace,
        );
        if (stored == null) {
          if (namespace == KeyTrustNamespace.v1) {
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
          }
          return PeerKeyEvaluation(
            status: PeerKeyTrustStatus.unverified,
            currentFingerprint: '',
            shouldShowBanner: false,
            currentEd25519Fingerprint: normEd,
          );
        }

        final storedEd = stored.ed25519Fingerprint;
        if (storedEd == null || storedEd.isEmpty) {
          if (namespace == KeyTrustNamespace.v1) {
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
                acknowledgedChangedEd25519Fingerprint:
                    stored.acknowledgedChangedEd25519Fingerprint,
                callAuthPinned: stored.callAuthPinned,
                maxVerifiedBundleEpoch: stored.maxVerifiedBundleEpoch,
                maxVerifiedBundleSerial: stored.maxVerifiedBundleSerial,
              ),
              namespace: namespace,
            );
          }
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
          shouldShowBanner:
              stored.acknowledgedChangedEd25519Fingerprint != normEd,
          currentEd25519Fingerprint: normEd,
          previousEd25519Fingerprint: storedEd,
          hasEd25519Changed: true,
          ed25519Verified: false,
        );
      });

  /// Menandai sidik jari saat ini sebagai Terverifikasi secara eksplisit oleh pengguna.
  /// Melempar `StateError('TRUST_STORAGE_ERROR: ...')` jika owner/peer/fingerprint kosong (C19 / R7).
  Future<PeerKeyEvaluation> markVerified({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final cleanOwner = ownerUserId.trim();
        final cleanPeer = peerUserId.trim();
        final normalizedFp = currentFingerprint.trim();
        final normEd = currentEd25519Fingerprint?.trim();
        final validEd = (normEd != null && normEd.isNotEmpty) ? normEd : null;
        if (cleanOwner.isEmpty || cleanPeer.isEmpty || normalizedFp.isEmpty) {
          throw StateError(
            'TRUST_STORAGE_ERROR: ownerUserId, peerUserId, atau fingerprint kosong.',
          );
        }
        final nowUtc = DateTime.now().toUtc();
        final existing = await readRecordStrict(
          ownerUserId: cleanOwner,
          peerUserId: cleanPeer,
          namespace: namespace,
        );
        final keyChanged = existing != null &&
            ((existing.fingerprint.isNotEmpty &&
                    existing.fingerprint != normalizedFp) ||
                (validEd != null &&
                    existing.ed25519Fingerprint != null &&
                    existing.ed25519Fingerprint!.isNotEmpty &&
                    existing.ed25519Fingerprint != validEd));
        final effectiveEd = validEd ?? existing?.ed25519Fingerprint;
        await _writeRecordStrict(
          cleanOwner,
          cleanPeer,
          PeerKeyTrustRecord(
            fingerprint: normalizedFp,
            isVerified: true,
            verifiedAtUtc: nowUtc,
            ed25519Fingerprint: effectiveEd,
            callAuthPinned: existing?.callAuthPinned ?? false,
            maxVerifiedBundleEpoch: existing?.maxVerifiedBundleEpoch,
            maxVerifiedBundleSerial: existing?.maxVerifiedBundleSerial,
          ),
          namespace: namespace,
        );
        // C14 / R5: Identitas penerima berubah -> invalidasi `sent` di-await
        // (durabel `intent`) lalu redistribusi segera di-await lewat hook.
        // Kegagalan dicatat, tidak senyap; verifikasi tidak digagalkan oleh
        // ledger karena `intent`/force-resend menjamin distribusi ulang.
        if (keyChanged) {
          try {
            await (senderKeyStoreOverrideForTest ??
                    SqlCipherSenderKeyStore.instance)
                .invalidateDistributionSentForMember(cleanPeer);
          } catch (e) {
            _logger.w(
              'Invalidasi ledger C14 untuk $cleanPeer gagal '
              '(${e.runtimeType}); redistribusi force-resend tetap dicoba.',
            );
          }
          final hook = onRecipientIdentityChanged;
          if (hook != null) {
            try {
              await hook(memberId: cleanPeer, currentUserId: cleanOwner);
            } catch (e) {
              _logger.w(
                'Redistribusi segera C14 ke $cleanPeer gagal '
                '(${e.runtimeType}); ledger intent mendistribusikan ulang '
                'pada kirim grup berikutnya.',
              );
            }
          }
        }
        return PeerKeyEvaluation(
          status: PeerKeyTrustStatus.verified,
          currentFingerprint: normalizedFp,
          verifiedAtUtc: nowUtc,
          shouldShowBanner: false,
          currentEd25519Fingerprint: validEd,
          ed25519Verified: validEd != null,
        );
      });

  /// Mencabut status terverifikasi untuk sidik jari lawan bicara saat ini.
  Future<PeerKeyEvaluation> revokeVerification({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final normalizedFp = currentFingerprint.trim();
        final normEd = currentEd25519Fingerprint?.trim();
        final validEd = (normEd != null && normEd.isNotEmpty) ? normEd : null;
        if (ownerUserId.isNotEmpty &&
            peerUserId.isNotEmpty &&
            normalizedFp.isNotEmpty) {
          final existing = await readRecordStrict(
            ownerUserId: ownerUserId,
            peerUserId: peerUserId,
            namespace: namespace,
          );
          final effectiveEd = validEd ?? existing?.ed25519Fingerprint;
          await _writeRecordStrict(
            ownerUserId,
            peerUserId,
            PeerKeyTrustRecord(
              fingerprint: normalizedFp,
              isVerified: false,
              ed25519Fingerprint: effectiveEd,
              callAuthPinned: existing?.callAuthPinned ?? false,
              maxVerifiedBundleEpoch: existing?.maxVerifiedBundleEpoch,
              maxVerifiedBundleSerial: existing?.maxVerifiedBundleSerial,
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
      });

  /// Menutup peringatan perubahan kunci untuk [currentFingerprint] / [currentEd25519Fingerprint] di ruang obrolan.
  Future<void> acknowledgeKeyChange({
    required String ownerUserId,
    required String peerUserId,
    required String currentFingerprint,
    String? currentEd25519Fingerprint,
    KeyTrustNamespace namespace = KeyTrustNamespace.v1,
  }) =>
      _runTrustSerialized(ownerUserId, peerUserId, namespace, () async {
        final normalizedFp = currentFingerprint.trim();
        final normEd = currentEd25519Fingerprint?.trim();
        final validEd = (normEd != null && normEd.isNotEmpty) ? normEd : null;
        if (ownerUserId.isEmpty ||
            peerUserId.isEmpty ||
            (normalizedFp.isEmpty && validEd == null)) {
          return;
        }
        final stored = await readRecordStrict(
          ownerUserId: ownerUserId,
          peerUserId: peerUserId,
          namespace: namespace,
        );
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
              callAuthPinned: stored.callAuthPinned,
              maxVerifiedBundleEpoch: stored.maxVerifiedBundleEpoch,
              maxVerifiedBundleSerial: stored.maxVerifiedBundleSerial,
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
              callAuthPinned: stored.callAuthPinned,
              maxVerifiedBundleEpoch: stored.maxVerifiedBundleEpoch,
              maxVerifiedBundleSerial: stored.maxVerifiedBundleSerial,
            ),
            namespace: namespace,
          );
        }
      });
}
