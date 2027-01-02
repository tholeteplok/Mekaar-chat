import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:logger/logger.dart';
import 'package:path_provider/path_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/services/opt_in_diagnostics_service.dart';
import '../../core/storage/mekaar_secure_storage.dart';
import '../../core/utils/call_e2ee_helper.dart';
import '../../src/rust/api/protocol_v2_api.dart' as rust_v2;
import 'aegis_memory_guard_service.dart';
import 'aegis_shredder_service.dart';
import 'device_identity_service.dart';
import 'e2ee_key_trust_service.dart';
import 'e2ee_service.dart';
import 'group_sender_key_store.dart';
import 'protocol_v2_decryption_coordinator.dart';
import 'supabase_service.dart';
import '../../features/auth/services/new_device_clean_slate_service.dart';

/// Feature flag compile-time untuk Protokol v2 (default `false` sampai Fase 5).
const bool kEnableProtocolV2 = bool.fromEnvironment(
  'ENABLE_PROTOCOL_V2',
  defaultValue: false,
);

/// Kode sebab terstruktur penolakan kirim Protokol v2 (R2).
enum ProtocolV2SendBlockReason {
  flagDisabled,
  engineNotReady,
  bootstrapFailed,
  encryptFailed,
  peerNotFound,
  timeout,
  groupV2Unsupported,
}

/// Exception eksplisit untuk mencegah *downgrade* diam-diam (D-8 A).
class ProtocolV2DowngradeBlockedException implements Exception {
  final String message;
  final String roomId;
  final String? peerUserId;
  final ProtocolV2SendBlockReason reason;

  const ProtocolV2DowngradeBlockedException({
    required this.message,
    required this.roomId,
    this.peerUserId,
    this.reason = ProtocolV2SendBlockReason.engineNotReady,
  });

  @override
  String toString() =>
      'ProtocolV2DowngradeBlockedException($roomId,${reason.name}): $message';
}

/// Exception khusus ketika sesi 1:1 Protokol v2 untuk peer belum tersedia di Rust store (W-3).
/// Hanya error ini yang boleh memicu tepat satu kali `ensurePeerSession`.
class ProtocolV2SessionMissingException implements Exception {
  final String peerUserId;
  final String message;

  const ProtocolV2SessionMissingException({
    required this.peerUserId,
    required this.message,
  });

  @override
  String toString() =>
      'ProtocolV2SessionMissingException($peerUserId): $message';
}

/// Exception khusus ketika identitas lawan terverifikasi berubah (F-8 kebijakan 1B).
/// Pengiriman dibekukan sampai pengguna meninjau dan menyetujui perubahan kunci.
class ProtocolV2IdentityFreezeException implements Exception {
  final String peerUserId;
  final String message;

  const ProtocolV2IdentityFreezeException({
    required this.peerUserId,
    required this.message,
  });

  @override
  String toString() =>
      'ProtocolV2IdentityFreezeException($peerUserId): $message';
}

/// Exception khusus ketika target `approved_only` belum menerima undangan sehingga
/// klaim bundle v2 ditolak server (F-4) — bukan error bundle generik.
class ProtocolV2PendingApprovalException implements Exception {
  final String peerUserId;
  final String message;

  const ProtocolV2PendingApprovalException({
    required this.peerUserId,
    this.message =
        'Menunggu persetujuan penerima sebelum percakapan terenkripsi dapat dimulai.',
  });

  @override
  String toString() =>
      'ProtocolV2PendingApprovalException($peerUserId): $message';
}

/// Kode whitelist tertutup sebab kegagalan bootstrap Protokol v2 (R1 / Adendum 6).
enum ProtocolV2BootstrapFailureCode {
  keystoreMissing('KEYSTORE_MISSING', 'Kunci perangkat (Keystore) hilang'),
  keystoreCorrupt('KEYSTORE_CORRUPT', 'Kunci perangkat (Keystore) rusak'),
  keystoreError('KEYSTORE_ERROR', 'Kunci perangkat (Keystore)'),
  rustInit('RUST_INIT', 'Komponen kripto native (FFI)'),
  redbLocked('REDB_LOCKED', 'Penyimpanan lokal terkunci (redb)'),
  redbError('REDB_ERROR', 'Penyimpanan lokal (redb)'),
  publishRpc('PUBLISH_RPC', 'Sinkronisasi server (RPC)'),
  timeout('TIMEOUT', 'Batas waktu inisialisasi habis'),
  network('NETWORK', 'Koneksi jaringan'),
  sessionNotEligible('SESSION_NOT_ELIGIBLE', 'Sesi belum siap'),
  unknown('UNKNOWN', 'Inisialisasi lokal');

  final String code;
  final String label;
  const ProtocolV2BootstrapFailureCode(this.code, this.label);

  bool get isNetworkRelated =>
      this == ProtocolV2BootstrapFailureCode.publishRpc ||
      this == ProtocolV2BootstrapFailureCode.network;
}

/// Sebab kegagalan bootstrap bertipe di titik sumber (R1): kode whitelist
/// tertutup dibawa exception ini, bukan ditebak dari substring teks error
/// di permukaan UI/banner.
class ProtocolV2BootstrapException implements Exception {
  final ProtocolV2BootstrapFailureCode code;
  final String message;
  const ProtocolV2BootstrapException(this.code, [this.message = '']);
  @override
  String toString() =>
      'ProtocolV2BootstrapException(${code.code})${message.isEmpty ? '' : ': $message'}';
}

/// Penutupan engine native belum terkonfirmasi (C5): bool close Rust
/// `false` HANYA berarti handle masih terdaftar (evict dibatalkan
/// sesudah batas tunggu clone in-flight); handle yang sudah tidak
/// terdaftar mengembalikan `true` (sudah tertutup, idempoten).
/// Handle `false` wajib dikarantina Dart dan penutupannya dicoba
/// lagi; ia tidak boleh dipakai sesudah teardown.
class ProtocolV2CloseUnconfirmedException implements Exception {
  final BigInt handleId;
  const ProtocolV2CloseUnconfirmedException(this.handleId);
  @override
  String toString() =>
      'ProtocolV2CloseUnconfirmedException(handle $handleId masih terdaftar)';
}

/// Penanda teardown sesi yang membedakan sebab engine ditutup (R1):
/// logout/lock/guest-switch memblokir bootstrap sampai sesi master sah
/// berikutnya, sedangkan SOS hanya menandai engine wajib dibuka ulang
/// oleh bootstrap-dulu berikutnya dalam sesi yang sama.
enum ProtocolV2TeardownReason {
  pause,
  autoLock,
  logout,
  guestSwitch,
  sos,
  close,
}

enum ProtocolV2BootstrapPhase { idle, running, ready, failed }

class ProtocolV2BootstrapState {
  final ProtocolV2BootstrapPhase phase;
  final String? errorMessage;
  final ProtocolV2BootstrapFailureCode? failureCode;

  const ProtocolV2BootstrapState._(
    this.phase, [
    this.errorMessage,
    this.failureCode,
  ]);
  const ProtocolV2BootstrapState.idle() : this._(ProtocolV2BootstrapPhase.idle);
  const ProtocolV2BootstrapState.running()
      : this._(ProtocolV2BootstrapPhase.running);
  const ProtocolV2BootstrapState.ready()
      : this._(ProtocolV2BootstrapPhase.ready);
  const ProtocolV2BootstrapState.failed(
    String msg, {
    ProtocolV2BootstrapFailureCode? code,
  }) : this._(ProtocolV2BootstrapPhase.failed, msg, code);

  bool get hasFailed => phase == ProtocolV2BootstrapPhase.failed;
  bool get isRunning => phase == ProtocolV2BootstrapPhase.running;
  bool get isReady => phase == ProtocolV2BootstrapPhase.ready;
  String get safeReasonLabel =>
      failureCode?.label ??
      ProtocolV2BootstrapFailureCode.unknown.label;
}

/// Namespace antrean `v2_staging` Rust (`dm:...` atau `grp:...`).
enum V2StagedNamespace {
  dm('dm'),
  group('grp');

  final String wirePrefix;
  const V2StagedNamespace(this.wirePrefix);
}

/// Hasil gerbang konfirmasi eksplisit penimpaan sesi 1:1 (Pilihan (a)).
enum SessionOverwriteConsentOutcome {
  overwritten,
  declinedByUser,
  timedOut,
}

/// Hasil terstruktur penerimaan/verifikasi identitas peer Protokol v2 (§6, §7).
enum VerifiedPeerAcceptStatus {
  preservedHealthySession,
  resetChangedSession,
  fingerprintMismatchRefrozen,
  bundleVerificationFailedRefrozen,
  sessionResetFailedRefrozen,
  trustStorageFailedRefrozen,
}

class VerifiedPeerAcceptResult {
  final VerifiedPeerAcceptStatus status;
  final bool sessionWasReset;
  final String? verifiedX25519Fingerprint;
  final String? verifiedEd25519Fingerprint;
  final String? errorMessage;

  const VerifiedPeerAcceptResult({
    required this.status,
    required this.sessionWasReset,
    this.verifiedX25519Fingerprint,
    this.verifiedEd25519Fingerprint,
    this.errorMessage,
  });

  bool get isSuccess =>
      status == VerifiedPeerAcceptStatus.preservedHealthySession ||
      status == VerifiedPeerAcceptStatus.resetChangedSession;
}

/// Entri antrean `v2_staging` sadar-namespace hasil penguraian kunci penuh Rust.
///
/// Format kanonis Rust (`rust/src/protocol_v2/store.rs`):
/// - DM: `dm:<enc(accountId)>:<enc(peerUserId)>:<enc(roomId)>:<messageId>`
/// - Grup: `grp:<enc(accountId)>:<enc(groupId)>:<enc(senderId)>:<messageId>`
class PendingStagedEntry {
  final V2StagedNamespace namespace;
  final String accountId;
  final String scopePrimaryId;
  final String scopeSecondaryId;
  final String messageId;
  final String rawKey;

  const PendingStagedEntry._({
    required this.namespace,
    required this.accountId,
    required this.scopePrimaryId,
    required this.scopeSecondaryId,
    required this.messageId,
    required this.rawKey,
  });

  String get peerUserId {
    if (namespace != V2StagedNamespace.dm) {
      throw StateError('peerUserId hanya tersedia pada namespace dm.');
    }
    return scopePrimaryId;
  }

  String get roomId {
    if (namespace != V2StagedNamespace.dm) {
      throw StateError('roomId hanya tersedia pada namespace dm.');
    }
    return scopeSecondaryId;
  }

  String get groupId {
    if (namespace != V2StagedNamespace.group) {
      throw StateError('groupId hanya tersedia pada namespace group.');
    }
    return scopePrimaryId;
  }

  String get senderId {
    if (namespace != V2StagedNamespace.group) {
      throw StateError('senderId hanya tersedia pada namespace group.');
    }
    return scopeSecondaryId;
  }

  static final RegExp _decodeToken = RegExp(r'%3A|%25');

  static String encodeSegment(String value) =>
      value.replaceAll('%', '%25').replaceAll(':', '%3A');

  static String decodeSegment(String value) => value.replaceAllMapped(
        _decodeToken,
        (match) => match.group(0) == '%3A' ? ':' : '%',
      );

  static String buildDmKey({
    required String accountId,
    required String peerUserId,
    required String roomId,
    required String messageId,
  }) =>
      'dm:${encodeSegment(accountId)}:${encodeSegment(peerUserId)}:${encodeSegment(roomId)}:$messageId';

  static String buildGroupKey({
    required String accountId,
    required String groupId,
    required String senderId,
    required String messageId,
  }) =>
      'grp:${encodeSegment(accountId)}:${encodeSegment(groupId)}:${encodeSegment(senderId)}:$messageId';

  factory PendingStagedEntry.parse(String rawKey) {
    final c1 = rawKey.indexOf(':');
    final c2 = c1 >= 0 ? rawKey.indexOf(':', c1 + 1) : -1;
    final c3 = c2 >= 0 ? rawKey.indexOf(':', c2 + 1) : -1;
    final c4 = c3 >= 0 ? rawKey.indexOf(':', c3 + 1) : -1;
    if (c1 <= 0 || c2 <= c1 + 1 || c3 <= c2 + 1 || c4 <= c3 + 1) {
      throw FormatException(
        'STAGED_NAMESPACE_REQUIRED: kunci staging tidak memiliki namespace lengkap ($rawKey)',
      );
    }
    final prefix = rawKey.substring(0, c1);
    final V2StagedNamespace ns;
    if (prefix == V2StagedNamespace.dm.wirePrefix) {
      ns = V2StagedNamespace.dm;
    } else if (prefix == V2StagedNamespace.group.wirePrefix) {
      ns = V2StagedNamespace.group;
    } else {
      throw FormatException(
        'STAGED_NAMESPACE_REQUIRED: prefix namespace staging tidak dikenal ($prefix)',
      );
    }
    final accountId = decodeSegment(rawKey.substring(c1 + 1, c2));
    final primaryId = decodeSegment(rawKey.substring(c2 + 1, c3));
    final secondaryId = decodeSegment(rawKey.substring(c3 + 1, c4));
    final messageId = rawKey.substring(c4 + 1);
    if (accountId.trim().isEmpty ||
        primaryId.trim().isEmpty ||
        secondaryId.trim().isEmpty ||
        messageId.trim().isEmpty) {
      throw FormatException(
        'STAGED_NAMESPACE_REQUIRED: segmen kunci staging tidak boleh kosong ($rawKey)',
      );
    }
    return PendingStagedEntry._(
      namespace: ns,
      accountId: accountId,
      scopePrimaryId: primaryId,
      scopeSecondaryId: secondaryId,
      messageId: messageId,
      rawKey: rawKey,
    );
  }

  String toAckPayload() => switch (namespace) {
        V2StagedNamespace.dm => ProtocolV2Service.buildDirectAckPayload(
            peerUserId: scopePrimaryId,
            roomId: scopeSecondaryId,
            messageId: messageId,
          ),
        V2StagedNamespace.group => ProtocolV2Service.buildGroupAckPayload(
            groupId: scopePrimaryId,
            senderId: scopeSecondaryId,
            messageId: messageId,
          ),
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is PendingStagedEntry && other.rawKey == rawKey);

  @override
  int get hashCode => rawKey.hashCode;

  @override
  String toString() => rawKey;
}

/// Kontrak bridge native Rust agar logika orkestrasi Dart dapat diuji deterministik.
/// Bundle identitas panggilan terverifikasi oleh Rust (`StrictSignedIdentityBundle`).
class V2VerifiedCallBundle {
  final String userId;
  final String deviceId;
  final int deviceEpoch;
  final int bundleSerial;
  final List<int> x25519;
  final List<int> ed25519;

  const V2VerifiedCallBundle({
    required this.userId,
    required this.deviceId,
    required this.deviceEpoch,
    required this.bundleSerial,
    required this.x25519,
    required this.ed25519,
  });
}

/// Masukan kanonis envelope SDP panggilan v2 (`mekaar-v2-call-sdp-v2`).
class CallSdpV2CanonicalInput {
  final String senderId;
  final String receiverId;
  final String roomId;
  final String callId;
  final String callType;
  final int role;
  final int sdpSeq;
  final int bundleEpoch;
  final int bundleSerial;
  final List<int> sdpSha256;
  final List<List<int>> fingerprints;
  final List<int> identityEd25519;

  const CallSdpV2CanonicalInput({
    required this.senderId,
    required this.receiverId,
    required this.roomId,
    required this.callId,
    required this.callType,
    required this.role,
    required this.sdpSeq,
    required this.bundleEpoch,
    required this.bundleSerial,
    required this.sdpSha256,
    required this.fingerprints,
    required this.identityEd25519,
  });
}

/// Hasil fetch bundle panggilan segar yang membedakan ketiadaan vs rusak vs gagal jaringan.
enum PeerBundleLookupStatus {
  found,
  notFound,
  malformed,
  networkError,
}

class PeerBundleLookupResult {
  final PeerBundleLookupStatus status;
  final Map<String, dynamic>? row;
  final String? error;

  const PeerBundleLookupResult({
    required this.status,
    this.row,
    this.error,
  });
}

/// Hasil verifikasi bundle peer lengkap untuk keputusan mode panggilan Gelombang 4.
class CallPeerBundleVerificationResult {
  final PeerBundleLookupStatus bundleStatus;
  final V2VerifiedCallBundle? verifiedBundle;
  final PeerKeyEvaluation? trustEvaluation;
  final bool isCallAuthPinned;
  final bool trustStorageFailed;
  final bool isFrozen;
  final String? error;

  const CallPeerBundleVerificationResult({
    required this.bundleStatus,
    this.verifiedBundle,
    this.trustEvaluation,
    this.isCallAuthPinned = false,
    this.trustStorageFailed = false,
    this.isFrozen = false,
    this.error,
  });
}

/// Identitas lokal panggilan v2 dari engine aktif yang dicocokkan ke bundle lokal.
class LocalCallAuthIdentity {
  final String userId;
  final String deviceId;
  final List<int> x25519;
  final List<int> ed25519;
  final int bundleEpoch;
  final int bundleSerial;

  const LocalCallAuthIdentity({
    required this.userId,
    this.deviceId = '',
    required this.x25519,
    required this.ed25519,
    required this.bundleEpoch,
    required this.bundleSerial,
  });
}

abstract class ProtocolV2NativeBridge {
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  });
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  });
  Future<String> exportSignedBundleJson({
    required BigInt handleId,
    required String deviceId,
    required int deviceEpoch,
  });
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  });
  Future<void> markPrekeysPublished({required BigInt handleId});
  Future<bool> needsFallbackRotation({required BigInt handleId});
  Future<String> rotateFallbackKeyJson({
    required BigInt handleId,
    required String deviceId,
  });
  Future<bool> resetPeerSession({
    required BigInt handleId,
    required String peerUserId,
  });
  Future<String> computeSafetyNumber({
    required BigInt handleId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
  });
  /// Menginisialisasi sesi outbound dari bundle peer bertanda tangan.
  /// Mengembalikan `true` jika identitas lawan berubah dibanding sesi lama (F-8).
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  });
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  });
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  });
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  });
  Future<List<String>> listPendingStaged({required BigInt handleId});
  Future<List<int>> sealSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> plaintext,
  });
  Future<List<int>> openSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> blob,
  });
  Future<({List<int> x25519, List<int> ed25519})> getLocalIdentity(
    BigInt handleId,
  );
  Future<V2VerifiedCallBundle> verifySignedIdentityBundle({
    required String bundleJson,
    required String expectedUserId,
    required int minExpectedEpoch,
    required int minExpectedSerial,
  });
  Future<List<int>> signCallSdpV2({
    required BigInt handleId,
    required CallSdpV2CanonicalInput payload,
  });
  Future<bool> verifyCallSdpV2({
    required CallSdpV2CanonicalInput payload,
    required List<int> signature,
  });
}

class FrbProtocolV2Bridge implements ProtocolV2NativeBridge {
  final Map<BigInt, BigInt> _slotsByHandle = {};

  BigInt? slotIdForHandle(BigInt handleId) => _slotsByHandle[handleId];

  @override
  Future<({List<int> x25519, List<int> ed25519})> getLocalIdentity(
    BigInt handleId,
  ) async {
    final dto = await rust_v2.v2LocalIdentity(handleId: handleId);
    return (x25519: dto.x25519.toList(), ed25519: dto.ed25519.toList());
  }

  @override
  Future<BigInt> initEngine({
    required String userId,
    required String dbPath,
    required List<int> masterKey,
  }) async {
    await AegisShredderService.ensureInitialized();
    final slotId = await AegisMemoryGuardService.instance.storeKey(
      masterKey,
      failClosedInRelease: true,
    );
    try {
      final handleId = await rust_v2.v2InitEngine(
        userId: userId,
        dbPath: dbPath,
        masterKeySlotId: slotId,
      );
      _slotsByHandle[handleId] = slotId;
      return handleId;
    } catch (_) {
      await AegisMemoryGuardService.instance.zeroizeKey(slotId);
      rethrow;
    }
  }

  @override
  Future<void> closeEngine({
    required BigInt handleId,
    required BigInt? masterKeySlotId,
  }) async {
    // Bool native dihormati (C5): false = handle masih terdaftar di
    // Rust (evict dibatalkan sesudah batas tunggu clone), bukan sudah
    // tertutup. Kegagalan itu dilempar bertipe agar pemanggil
    // mengarantina handle + mencoba lagi, bukan menganggap teardown
    // selesai di atas engine yang masih hidup.
    final closed = await rust_v2.v2CloseEngine(handleId: handleId);
    final slot = masterKeySlotId ?? _slotsByHandle.remove(handleId);
    _slotsByHandle.remove(handleId);
    if (slot != null) {
      // Slot master key tetap di-zeroize walau handle belum keluar:
      // engine yang masih terbuka tidak membaca slot ini lagi, dan
      // percobaan tutup ulang tidak membutuhkannya.
      await AegisMemoryGuardService.instance.zeroizeKey(slot);
    }
    if (!closed) {
      throw ProtocolV2CloseUnconfirmedException(handleId);
    }
  }

  @override
  Future<String> exportSignedBundleJson({
    required BigInt handleId,
    required String deviceId,
    required int deviceEpoch,
  }) =>
      rust_v2.v2ExportSignedBundleJson(
        handleId: handleId,
        deviceId: deviceId,
        deviceEpoch: BigInt.from(deviceEpoch),
      );

  @override
  Future<String> refillPrekeysJson({
    required BigInt handleId,
    required String deviceId,
    required int targetCount,
  }) =>
      rust_v2.v2RefillPrekeysJson(
        handleId: handleId,
        deviceId: deviceId,
        targetCount: targetCount,
      );

  @override
  Future<void> markPrekeysPublished({required BigInt handleId}) =>
      rust_v2.v2MarkPrekeysPublished(handleId: handleId);

  @override
  Future<bool> needsFallbackRotation({required BigInt handleId}) =>
      rust_v2.v2NeedsFallbackRotation(handleId: handleId);

  @override
  Future<String> rotateFallbackKeyJson({
    required BigInt handleId,
    required String deviceId,
  }) =>
      rust_v2.v2RotateFallbackKeyJson(
        handleId: handleId,
        deviceId: deviceId,
      );

  @override
  Future<bool> resetPeerSession({
    required BigInt handleId,
    required String peerUserId,
  }) =>
      rust_v2.v2ResetPeerSession(
        handleId: handleId,
        peerUserId: peerUserId,
      );

  @override
  Future<String> computeSafetyNumber({
    required BigInt handleId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
  }) =>
      rust_v2.v2ComputeSafetyNumber(
        handleId: handleId,
        peerX25519: peerX25519,
        peerEd25519: peerEd25519,
      );

  @override
  Future<bool> initOutboundSession({
    required BigInt handleId,
    required String peerBundleJson,
    bool allowIdentityChange = false,
  }) =>
      rust_v2.v2InitOutboundSession(
        handleId: handleId,
        peerBundleJson: peerBundleJson,
        allowIdentityChange: allowIdentityChange,
      );

  @override
  Future<String> encryptMessageJson({
    required BigInt handleId,
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) =>
      rust_v2.v2EncryptMessageJson(
        handleId: handleId,
        peerUserId: peerUserId,
        roomId: roomId,
        plaintext: plaintext,
      );

  @override
  Future<List<int>> decryptEnvelopeJson({
    required BigInt handleId,
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
  }) =>
      rust_v2.v2DecryptEnvelopeJson(
        handleId: handleId,
        messageId: messageId,
        peerUserId: peerUserId,
        peerX25519: peerX25519,
        peerEd25519: peerEd25519,
        envelopeJson: envelopeJson,
      );

  @override
  Future<bool> ackMessagePersisted({
    required BigInt handleId,
    required String messageId,
  }) =>
      rust_v2.v2AckMessagePersisted(
        handleId: handleId,
        messageId: messageId,
      );

  @override
  Future<List<String>> listPendingStaged({required BigInt handleId}) =>
      rust_v2.v2ListPendingStaged(handleId: handleId);

  @override
  Future<List<int>> sealSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> plaintext,
  }) =>
      rust_v2.v2SealSelfMessage(
        handleId: handleId,
        roomId: roomId,
        plaintext: plaintext,
      );

  @override
  Future<List<int>> openSelfMessage({
    required BigInt handleId,
    required String roomId,
    required List<int> blob,
  }) =>
      rust_v2.v2OpenSelfMessage(
        handleId: handleId,
        roomId: roomId,
        blob: blob,
      );

  @override
  Future<V2VerifiedCallBundle> verifySignedIdentityBundle({
    required String bundleJson,
    required String expectedUserId,
    required int minExpectedEpoch,
    required int minExpectedSerial,
  }) async {
    final dto = await rust_v2.v2VerifySignedIdentityBundle(
      bundleJson: bundleJson,
      expectedUserId: expectedUserId,
      minExpectedEpoch: BigInt.from(minExpectedEpoch),
      minExpectedSerial: BigInt.from(minExpectedSerial),
    );
    return V2VerifiedCallBundle(
      userId: dto.userId,
      deviceId: dto.deviceId,
      deviceEpoch: dto.deviceEpoch.toInt(),
      bundleSerial: dto.bundleSerial.toInt(),
      x25519: dto.x25519.toList(),
      ed25519: dto.ed25519.toList(),
    );
  }

  rust_v2.V2CallSdpPayloadDto _toCallSdpDto(CallSdpV2CanonicalInput p) =>
      rust_v2.V2CallSdpPayloadDto(
        senderId: p.senderId,
        receiverId: p.receiverId,
        roomId: p.roomId,
        callId: p.callId,
        callType: p.callType,
        role: p.role,
        sdpSeq: BigInt.from(p.sdpSeq),
        bundleEpoch: BigInt.from(p.bundleEpoch),
        bundleSerial: BigInt.from(p.bundleSerial),
        sdpSha256: Uint8List.fromList(p.sdpSha256),
        fingerprints: p.fingerprints
            .map((fp) => Uint8List.fromList(fp))
            .toList(growable: false),
        identityEd25519: Uint8List.fromList(p.identityEd25519),
      );

  @override
  Future<List<int>> signCallSdpV2({
    required BigInt handleId,
    required CallSdpV2CanonicalInput payload,
  }) =>
      rust_v2.v2SignCallSdpV2(
        handleId: handleId,
        payload: _toCallSdpDto(payload),
      );

  @override
  Future<bool> verifyCallSdpV2({
    required CallSdpV2CanonicalInput payload,
    required List<int> signature,
  }) =>
      rust_v2.v2VerifyCallSdpV2(
        payload: _toCallSdpDto(payload),
        signature: signature,
      );
}

/// Kontrak transport RPC Supabase untuk Protokol v2.
abstract class ProtocolV2RemoteTransport {
  Future<Map<String, dynamic>> getMyPrekeyCounts();
  /// Mengembalikan `device_epoch` aktif perangkat ini dari server (F-3).
  Future<int> fetchActiveDeviceEpoch(String deviceId);
  Future<void> publishPrekeyBundle({
    required String deviceId,
    required int deviceEpoch,
    required int bundleSerial,
    required String identityX25519,
    required String identityEd25519,
    required String pqPk,
    required String bundleSignature,
    required List<Map<String, String>> olmOtks,
    required List<Map<String, String>> pqOpks,
    Map<String, String>? olmFallback,
  });
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId);
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  );
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  );
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  );
  Future<bool> hasPeerBundle(String targetProfileId);
  Future<bool> upgradeRoomEncryptionV2(String roomId);
}

class SupabaseProtocolV2Transport implements ProtocolV2RemoteTransport {
  SupabaseClient get _client => SupabaseService().client;

  @override
  Future<Map<String, dynamic>> getMyPrekeyCounts() async {
    final res = await _client.rpc('get_my_v2_prekey_counts');
    if (res is Map) {
      return Map<String, dynamic>.from(res);
    }
    return const {};
  }

  @override
  Future<int> fetchActiveDeviceEpoch(String deviceId) async {
    try {
      final res = await _client.rpc('register_device_v2', params: {
        'p_device_id': deviceId,
        'p_fcm_token': null,
        'p_device_label': null,
        'p_platform': DeviceIdentityService.getPlatform(),
        'p_app_version': null,
      });
      if (res is Map && res['device_epoch'] is num) {
        return (res['device_epoch'] as num).toInt();
      }
    } catch (_) {}
    final uid = _client.auth.currentUser?.id;
    if (uid != null) {
      final row = await _client
          .from('profiles')
          .select('active_device_epoch')
          .eq('id', uid)
          .maybeSingle();
      if (row != null && row['active_device_epoch'] is num) {
        return (row['active_device_epoch'] as num).toInt();
      }
    }
    return 1;
  }

  @override
  Future<void> publishPrekeyBundle({
    required String deviceId,
    required int deviceEpoch,
    required int bundleSerial,
    required String identityX25519,
    required String identityEd25519,
    required String pqPk,
    required String bundleSignature,
    required List<Map<String, String>> olmOtks,
    required List<Map<String, String>> pqOpks,
    Map<String, String>? olmFallback,
  }) async {
    await _client.rpc('publish_v2_prekey_bundle', params: {
      'p_device_id': deviceId,
      'p_device_epoch': deviceEpoch,
      'p_bundle_serial': bundleSerial,
      'p_identity_x25519': identityX25519,
      'p_identity_ed25519': identityEd25519,
      'p_pq_pk': pqPk,
      'p_bundle_signature': bundleSignature,
      'p_olm_otks': olmOtks,
      'p_pq_opks': pqOpks,
      'p_olm_fallback': olmFallback,
    });
  }

  @visibleForTesting
  static Map<String, dynamic> parseClaimRpcResult(dynamic res) {
    if (res is! Map) {
      throw StateError('Format respons claim_v2_prekey_bundle tidak valid');
    }
    final map = Map<String, dynamic>.from(res);
    if (map['ok'] == false) {
      throw PostgrestException(
        message: map['error']?.toString() ?? 'Klaim bundle Protokol v2 ditolak.',
        code: map['error_code']?.toString(),
      );
    }
    return map;
  }

  @override
  Future<Map<String, dynamic>> claimPrekeyBundle(String targetProfileId) async {
    final res = await _client.rpc('claim_v2_prekey_bundle', params: {
      'p_target_profile_id': targetProfileId,
    });
    return parseClaimRpcResult(res);
  }

  @override
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String targetProfileId,
  ) async {
    final res = await _client
        .from('v2_identity_bundles')
        .select('identity_x25519, identity_ed25519')
        .eq('profile_id', targetProfileId)
        .maybeSingle();
    if (res == null) return null;
    final x = res['identity_x25519'] as String?;
    final ed = res['identity_ed25519'] as String?;
    if (x == null || ed == null || x.isEmpty || ed.isEmpty) return null;
    return (x25519: base64Decode(x), ed25519: base64Decode(ed));
  }

  @override
  Future<Map<String, dynamic>?> fetchPeerSignedIdentityBundle(
    String targetProfileId,
  ) async {
    final res = await _client
        .from('v2_identity_bundles')
        .select(
          'profile_id, device_id, device_epoch, bundle_version, bundle_serial, identity_x25519, identity_ed25519, pq_pk, bundle_signature',
        )
        .eq('profile_id', targetProfileId)
        .maybeSingle();
    if (res == null) return null;
    return Map<String, dynamic>.from(res);
  }

  @override
  Future<PeerBundleLookupResult> fetchFreshPeerSignedIdentityBundleStrict(
    String targetProfileId,
  ) async {
    try {
      final res = await _client
          .from('v2_identity_bundles')
          .select(
            'profile_id, device_id, device_epoch, bundle_version, bundle_serial, identity_x25519, identity_ed25519, pq_pk, bundle_signature',
          )
          .eq('profile_id', targetProfileId)
          .maybeSingle();
      if (res == null) {
        return const PeerBundleLookupResult(
          status: PeerBundleLookupStatus.notFound,
        );
      }
      return PeerBundleLookupResult(
        status: PeerBundleLookupStatus.found,
        row: Map<String, dynamic>.from(res),
      );
    } catch (e) {
      return PeerBundleLookupResult(
        status: PeerBundleLookupStatus.networkError,
        error: e.toString(),
      );
    }
  }

  @override
  Future<bool> hasPeerBundle(String targetProfileId) async {
    final res = await _client
        .from('v2_identity_bundles')
        .select('profile_id, device_epoch')
        .eq('profile_id', targetProfileId)
        .maybeSingle();
    return res != null && ((res['device_epoch'] as num?)?.toInt() ?? 0) >= 1;
  }

  @override
  Future<bool> upgradeRoomEncryptionV2(String roomId) async {
    try {
      final room = await _client
          .from('chat_rooms')
          .select('room_type')
          .eq('id', roomId)
          .maybeSingle();
      if (room != null && room['room_type'] == 'group') {
        return false;
      }
    } catch (_) {
      // Lanjutkan ke RPC agar pagar server tetap menjadi penentu akhir.
    }
    final res = await _client.rpc('upgrade_room_encryption_v2', params: {
      'p_room_id': roomId,
    });
    if (res is Map) {
      return res['success'] == true;
    }
    return false;
  }
}

/// Pemilik tunggal state bootstrap `running` (desain ulang R1–R3).
///
/// Satu job = satu generasi + satu user + satu future penyelesaian.
/// State `running` hanya boleh dipasang saat job ini diklaim, dan job
/// yang sama wajib menyelesaikannya (ready/failed/idle) sebelum
/// future-nya selesai. Job yang generasinya sudah digantikan
/// (teardown/timeout/job baru) adalah job basi: pemanggil baru tidak
/// boleh bergabung kepadanya, dan penyelesaiannya tidak boleh
/// menyentuh state milik generasi yang lebih baru.
class _BootstrapJob {
  _BootstrapJob({required this.generation, required this.userId});

  final int generation;
  final String userId;
  final Completer<void> _completer = Completer<void>();

  Future<void> get future => _completer.future;
  bool get isCompleted => _completer.isCompleted;

  void complete() {
    if (!_completer.isCompleted) _completer.complete();
  }
}

/// Service tipis Dart untuk Protokol v2 (*Thick Rust, Thin Dart*).
///
/// Batas kepercayaan jujur (keputusan pemilik 5A + 9A, 22 Des 2026):
/// - **PQ HNDL (5A):** ML-KEM-768 aktif sejak epoch 1 (kunci statis untuk pesan
///   pertama); *Forward Secrecy* PQ dimulai pada epoch >= 2 lewat rekey ephemeral.
/// - **Master key `redb` (9A):** disimpan di Android Keystore/Keychain via
///   `flutter_secure_storage`, dikirim ke Rust lewat `AegisMemoryGuardService`,
///   dan buffer `Uint8List` Dart di-zeroize segera sesudah FFI (melindungi
///   *at-rest / disk forensics*, bukan kompromi runtime memori proses Dart).
class ProtocolV2Service {
  ProtocolV2Service({
    ProtocolV2NativeBridge? bridge,
    ProtocolV2RemoteTransport? transport,
    FlutterSecureStorage? secureStorage,
    E2eeKeyTrustService? keyTrustService,
  })  : _bridge = bridge ?? FrbProtocolV2Bridge(),
        _transport = transport ?? SupabaseProtocolV2Transport(),
        _secureStorage = secureStorage ?? MekaarSecureStorage.instance,
        _keyTrustService = keyTrustService ?? E2eeKeyTrustService.instance;

  static final ProtocolV2Service instance = ProtocolV2Service._createDefault();

  factory ProtocolV2Service._createDefault() {
    final svc = ProtocolV2Service();
    AegisMemoryGuardService.lifecycleSerializer = svc.runSerializedWithLifecycle;
    AegisMemoryGuardService.onBeforeZeroizeAllKeys = svc.onExternalZeroizeAllKeys;
    return svc;
  }
  static final Logger _logger = Logger();
  static const String _storeKeyPrefix = 'protocol_v2_store_key_';
  static const String selfMessagePrefix = 'v2self:';

  final ProtocolV2NativeBridge _bridge;
  final ProtocolV2RemoteTransport _transport;
  final FlutterSecureStorage _secureStorage;
  final E2eeKeyTrustService _keyTrustService;

  BigInt? _handleId;

  /// Pemilik engine yang sedang terpasang di [_handleId]. Engine
  /// terikat ke user ini; ia tidak pernah sah dipakai user lain (C4/C7).
  String? _activeUserId;

  /// User sesi aktif yang terikat ke service ini (login/bootstrap).
  /// `ready` hanya sah bila pemilik engine == user ini; engine milik
  /// user lama sesudah ganti akun tidak pernah tampil siap.
  String? _sessionUserId;
  String? _lastDeviceId;
  int? _lastDeviceEpoch;
  Future<void>? _inFlightInit;

  /// Job bootstrap terakhir yang diklaim (hidup atau basi). Hanya job
  /// yang generasinya masih sama dengan [_bootstrapGeneration] yang
  /// boleh digabung pemanggil single-flight berikutnya.
  _BootstrapJob? _bootstrapJob;
  Future<void>? _inFlightClose;

  /// Handle yang sudah dipensiunkan Dart tetapi penutupan nativenya
  /// belum terkonfirmasi (bool close false / timeout, C5). Handle di
  /// sini tidak pernah boleh dipakai lagi dari Dart dan penutupannya
  /// dicoba lagi di latar sampai terkonfirmasi atau batas percobaan.
  final Set<BigInt> _retiredHandleIds = <BigInt>{};

  /// Penutupan native yang sedang berjalan per handle, agar karantina
  /// sinkron, teardown, dan retry latar tidak menutup handle yang sama
  /// dua kali secara bersamaan.
  final Map<BigInt, Future<bool>> _closeInFlightByHandle = {};

  /// Handle yang loop retry latarnya sudah aktif (satu per handle).
  final Set<BigInt> _retiredRetryActive = <BigInt>{};

  /// Batas entri drain staged per putaran bootstrap/drain (C2): sisa
  /// tetap di staging Rust untuk putaran berikutnya, tidak di-ack.
  static const int maxStagedDrainEntriesPerRound = 100;

  /// Override jeda dasar retry penutupan handle terkarantina (tes).
  @visibleForTesting
  Duration? retiredCloseRetryBaseDelayOverride;

  /// Override pemeriksaan clean-slate bootstrap (tes fase menggantung).
  @visibleForTesting
  Future<bool> Function(String userId)? cleanSlateCheckOverrideForTest;
  Future<void> _lifecycleTail = Future<void>.value();
  Future<bool>? _inFlightPublishSync;
  bool _needsNetworkPublishSync = false;
  int _bootstrapGeneration = 0;
  ProtocolV2TeardownReason? _teardownMarker;
  Future<void>? _inFlightTeardown;

  /// Sebab teardown terakhir yang belum digantikan bootstrap sah (R1).
  ProtocolV2TeardownReason? get teardownMarker => _teardownMarker;

  /// Teardown atomik yang sedang antre/berjalan, bila ada.
  Future<void>? get inFlightTeardown => _inFlightTeardown;

  /// Handle terkarantina yang penutupan nativenya belum terkonfirmasi.
  @visibleForTesting
  Set<BigInt> get retiredHandleIdsForTest =>
      Set<BigInt>.unmodifiable(_retiredHandleIds);

  /// Apakah state `running` saat ini dimiliki job yang masih hidup.
  @visibleForTesting
  bool get hasLiveBootstrapJobForTest => _liveBootstrapJob != null;

  _BootstrapJob? get _liveBootstrapJob {
    final job = _bootstrapJob;
    if (job == null || job.isCompleted) return null;
    return job.generation == _bootstrapGeneration ? job : null;
  }

  /// Mengklaim kepemilikan bootstrap secara sinkron: generasi baru +
  /// job pemilik + state `running` dipasang sebagai satu langkah,
  /// sebelum await apa pun. Mengembalikan job baru dan job sebelumnya
  /// (hidup/basi) yang wajib ditunggu job baru sebelum membuka engine,
  /// agar dua bootstrap tidak pernah balapan membuka handle.
  ({_BootstrapJob job, _BootstrapJob? previous}) _claimBootstrapJob(
    String userId,
  ) {
    final previous = _bootstrapJob;
    final job = _BootstrapJob(
      generation: ++_bootstrapGeneration,
      userId: userId,
    );
    _bootstrapJob = job;
    bootstrapStateNotifier.value = const ProtocolV2BootstrapState.running();
    return (job: job, previous: previous);
  }

  /// Menyelesaikan job pemilik: state `running` yang masih milik
  /// generasi job ini wajib berakhir ready/failed sebelum future job
  /// selesai, sehingga pembaca state sesudah await (snackbar Coba
  /// Lagi) tidak pernah membaca sebab dari `running` macet (C1/C8).
  void _finishBootstrapJob(_BootstrapJob job) {
    if (identical(_bootstrapJob, job)) {
      _bootstrapJob = null;
    }
    if (job.generation == _bootstrapGeneration &&
        bootstrapStateNotifier.value.isRunning) {
      if (_handleId != null && _activeUserId == job.userId) {
        _needsNetworkPublishSync = true;
        bootstrapStateNotifier.value = const ProtocolV2BootstrapState.ready();
      } else if (_handleId != null) {
        // Handle terbuka milik user lain BUKAN ready untuk job ini
        // (C4): karantina sinkron agar tidak dapat dipakai kirim,
        // lalu akhiri jujur sebagai gagal sesi-belum-siap.
        _quarantineEngineSync();
        bootstrapStateNotifier.value = const ProtocolV2BootstrapState.failed(
          'Sesi belum siap',
          code: ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
      } else {
        bootstrapStateNotifier.value = const ProtocolV2BootstrapState.failed(
          'Inisialisasi lokal',
          code: ProtocolV2BootstrapFailureCode.unknown,
        );
      }
    }
    job.complete();
  }

  /// Mengakhiri state milik generasi [gen] pada jalur keluar awal
  /// (sesi tidak lagi layak / clean-slate / generasi bergeser).
  /// Penolakan sesi tidak pernah menyetel `failed` bila engine masih
  /// terbuka (C4): engine terbuka berarti enkripsi siap, bukan gagal.
  void _settleBootstrapExit(
    int gen,
    String userId, {
    ProtocolV2BootstrapFailureCode? rejectionCode,
  }) {
    if (gen != _bootstrapGeneration) return;
    if (_handleId != null && _activeUserId == userId) {
      _needsNetworkPublishSync = true;
      bootstrapStateNotifier.value = const ProtocolV2BootstrapState.ready();
      return;
    }
    if (_handleId != null) {
      // Engine user lain tidak mengalahkan penolakan sesi user ini
      // (C4): karantina sinkron, jangan klaim ready.
      _quarantineEngineSync();
    }
    if (rejectionCode != null) {
      bootstrapStateNotifier.value = ProtocolV2BootstrapState.failed(
        rejectionCode.label,
        code: rejectionCode,
      );
    } else if (bootstrapStateNotifier.value.isRunning) {
      bootstrapStateNotifier.value = const ProtocolV2BootstrapState.idle();
    }
  }

  @visibleForTesting
  Future<void> Function(File file)? deleteFileOverride;

  @visibleForTesting
  String? Function()? currentUserIdResolverForTest;

  /// Guard kelayakan sesi aktif untuk bootstrap/retry (R1 fakta terkunci):
  /// mengembalikan `true` hanya bila user aktif == userId, tidak terkunci,
  /// tidak decoy/duress, dan belum logout.
  bool Function(String userId)? sessionEligibilityGuard;

  /// C14/R5: hook redistribusi segera sesudah sesi peer di-reset karena
  /// identitas berubah; diwiring produksi ke
  /// `GroupKeyDistributionService.invalidateAndRedistributeForMember`.
  Future<void> Function({
    required String memberId,
    required String currentUserId,
  })? onRecipientIdentityChanged;

  /// Override store ledger untuk pengujian invalidasi C14.
  @visibleForTesting
  SenderKeyStore? senderKeyStoreOverrideForTest;

  /// Override durasi timeout per fase bootstrap untuk pengujian deterministik.
  @visibleForTesting
  Duration? localPhaseTimeoutOverride;

  @visibleForTesting
  Duration? networkPhaseTimeoutOverride;

  Duration get _localPhaseTimeout =>
      localPhaseTimeoutOverride ?? const Duration(seconds: 12);
  Duration get _networkPhaseTimeout =>
      networkPhaseTimeoutOverride ?? const Duration(seconds: 15);

  /// Mengklasifikasikan error bootstrap ke kode whitelist tertutup.
  /// Hanya sebab bertipe di sumber (exception bertipe, timeout, error
  /// jaringan/server bertipe) yang dikenali; teks bebas tidak ditebak
  /// lewat substring sehingga kegagalan lokal tidak menyamar koneksi.
  static ProtocolV2BootstrapFailureCode classifyBootstrapFailure(
    Object? rawError,
  ) {
    if (rawError is ProtocolV2BootstrapException) return rawError.code;
    if (rawError is TimeoutException) {
      return ProtocolV2BootstrapFailureCode.timeout;
    }
    if (rawError is SocketException) {
      return ProtocolV2BootstrapFailureCode.network;
    }
    if (rawError is PostgrestException) {
      return ProtocolV2BootstrapFailureCode.publishRpc;
    }
    return ProtocolV2BootstrapFailureCode.unknown;
  }

  /// Label aman untuk kode sebab; tanpa kode bertipe jawabannya jujur
  /// "inisialisasi lokal", bukan menyuruh memeriksa koneksi.
  static String classifyBootstrapFailureCode(String? rawError) {
    return ProtocolV2BootstrapFailureCode.unknown.label;
  }

  /// Memetakan error mentah dari batas FFI Rust ke sebab bertipe tepat
  /// di titik sumbernya (satu-satunya tempat kode string Rust dibaca).
  static ProtocolV2BootstrapException bootstrapExceptionFromNative(
    Object error,
  ) {
    if (error is ProtocolV2BootstrapException) return error;
    final upper = error.toString().toUpperCase();
    final code = switch (upper) {
      _ when upper.contains('KEYSTORE_MASTER_KEY_MISSING') =>
        ProtocolV2BootstrapFailureCode.keystoreMissing,
      _ when upper.contains('KEYSTORE_MASTER_KEY_CORRUPT') =>
        ProtocolV2BootstrapFailureCode.keystoreCorrupt,
      _ when upper.contains('REDB_HANDLE_AUTH_MISMATCH') ||
            upper.contains('ALREADY OPEN') ||
            upper.contains('LOCK_HANDLE_TIMEOUT') ||
            upper.contains('CANNOT ACQUIRE LOCK') =>
        ProtocolV2BootstrapFailureCode.redbLocked,
      _ when upper.contains('REDB') || upper.contains('AEAD') =>
        ProtocolV2BootstrapFailureCode.redbError,
      _ when upper.contains('KEYSTORE') || upper.contains('BADPADDING') =>
        ProtocolV2BootstrapFailureCode.keystoreError,
      _ => ProtocolV2BootstrapFailureCode.rustInit,
    };
    return ProtocolV2BootstrapException(code);
  }

  /// Menjalankan aksi di bawah antrean serialisasi lifecycle Protokol v2 (C6).
  Future<T> runSerializedWithLifecycle<T>(Future<T> Function() action) =>
      _runLifecycleSerialized<T>(action);

  /// Dipanggil sebelum `rust_memory.zeroizeAllKeys()` agar `_handleId` Dart
  /// tidak pernah menggantung setelah `close_all_engines()` di Rust (C6).
  Future<void> onExternalZeroizeAllKeys() async {
    _teardownMarker ??= ProtocolV2TeardownReason.close;
    _bootstrapGeneration++;
    _globalFreezeGeneration++;
    _handleId = null;
    _activeUserId = null;
    _sessionUserId = null;
    _lastBootstrapArgs = null;
    _needsNetworkPublishSync = false;
    _peerIdentityCache.clear();
    _lastEvaluatedTrustOwnerByPeer.clear();
    _peerSignedBundleCache.clear();
    _activeSessionIdentityByPeer.clear();
    frozenVerifiedPeersNotifier.value = const <String>{};
    fallbackPrekeyPeersNotifier.value = const <String>{};
    pendingApprovalPeersNotifier.value = const <String>{};
    bootstrapStateNotifier.value = const ProtocolV2BootstrapState.idle();
  }

  bool _isSessionEligible(String userId) {
    if (userId.trim().isEmpty) return false;
    final guard = sessionEligibilityGuard;
    if (guard == null) {
      // Fail-closed pada instance produksi: tanpa guard sesi yang
      // terpasang (guest/decoy/locked belum diketahui) engine tidak
      // boleh dibuka. Instance uji terisolasi tetap dapat berjalan
      // tanpa guard, atau memasang guard eksplisit untuk menolak.
      return !identical(this, ProtocolV2Service.instance);
    }
    return guard(userId);
  }

  /// Koreksi status sesudah timeout: engine yang ternyata terbuka untuk
  /// user aktif mengalahkan state failed lama (R3). `running` tanpa
  /// job pemilik hidup juga dikoreksi di sini (C1): state itu tidak
  /// akan pernah selesai sendiri, jadi jangan tampilkan selamanya.
  void reconcileBootstrapStateWithEngine() {
    final state = bootstrapStateNotifier.value;
    // Ready hanya bila pemilik engine == user sesi aktif (C4). Engine
    // user lain dikarantina, bukan dikoreksi menjadi ready.
    if (_handleId != null &&
        _sessionUserId != null &&
        _activeUserId != _sessionUserId) {
      _quarantineEngineSync();
      if (state.hasFailed || state.isReady) {
        bootstrapStateNotifier.value = const ProtocolV2BootstrapState.idle();
      }
      return;
    }
    if (isEngineReady && state.hasFailed) {
      _needsNetworkPublishSync = true;
      bootstrapStateNotifier.value = const ProtocolV2BootstrapState.ready();
      return;
    }
    if (state.isRunning && _liveBootstrapJob == null) {
      bootstrapStateNotifier.value = isEngineReady
          ? const ProtocolV2BootstrapState.ready()
          : const ProtocolV2BootstrapState.idle();
    }
  }

  /// Menandakan engine lokal terbuka tetapi sinkronisasi prekey/bundle ke server
  /// tertunda (mis. saat bootstrap offline) dan wajib dicoba lagi saat online.
  bool get needsNetworkPublishSync => _needsNetworkPublishSync;

  Future<T> _runLifecycleSerialized<T>(Future<T> Function() action) {
    final previous = _lifecycleTail;
    final completer = Completer<T>();
    _lifecycleTail = () async {
      try {
        await previous;
      } catch (_) {}
      try {
        final result = await action();
        completer.complete(result);
      } catch (e, st) {
        completer.completeError(e, st);
      }
    }();
    return completer.future;
  }

  ({
    String userId,
    String dbPath,
    String deviceId,
    int deviceEpoch,
    Future<void> Function(PendingStagedEntry entry)? onPendingStaged,
  })? _lastBootstrapArgs;
  final Map<String, ({List<int> x25519, List<int> ed25519})>
      _peerIdentityCache = {};
  final Map<String, String> _lastEvaluatedTrustOwnerByPeer = {};
  final Map<String, String> _peerSignedBundleCache = {};
  final Map<String, ({List<int> x25519, List<int> ed25519})>
      _activeSessionIdentityByPeer = {};

  /// Status bootstrap reaktif untuk banner kegagalan & tombol "Coba Lagi".
  final ValueNotifier<ProtocolV2BootstrapState> bootstrapStateNotifier =
      ValueNotifier(const ProtocolV2BootstrapState.idle());

  /// Himpunan `peerUserId` terverifikasi yang sedang dibekukan pengirimannya (F-8 1B).
  final ValueNotifier<Set<String>> frozenVerifiedPeersNotifier =
      ValueNotifier(const <String>{});

  /// Himpunan `peerUserId` yang sesi outbound terakhirnya memakai kunci cadangan (2A).
  final ValueNotifier<Set<String>> fallbackPrekeyPeersNotifier =
      ValueNotifier(const <String>{});

  /// Himpunan `peerUserId` (`approved_only`) yang menolak klaim bundle v2 karena
  /// undangan belum diterima (F-4).
  final ValueNotifier<Set<String>> pendingApprovalPeersNotifier =
      ValueNotifier(const <String>{});

  bool isPeerFrozen(String peerUserId) =>
      frozenVerifiedPeersNotifier.value.contains(peerUserId);

  bool didPeerUseFallbackPrekey(String peerUserId) =>
      fallbackPrekeyPeersNotifier.value.contains(peerUserId);

  bool isPeerPendingApproval(String peerUserId) =>
      pendingApprovalPeersNotifier.value.contains(peerUserId);

  void clearPeerPendingApproval(String peerUserId) =>
      _setPeerPendingApproval(peerUserId, false);

  static bool isPendingApprovalBundleError(Object error) {
    if (error is ProtocolV2PendingApprovalException) return true;
    if (error is PostgrestException && error.code == '42501') {
      final msg = error.message.toLowerCase();
      if (msg.contains('rate limit')) return false;
      return msg.contains('tanpa relasi aktif') ||
          msg.contains('tidak diizinkan mengklaim bundle') ||
          msg.contains('persetujuan penerima') ||
          msg.contains('tanpa relasi sah');
    }
    return false;
  }

  int _globalFreezeGeneration = 0;
  final Map<String, int> _peerFreezeGeneration = {};

  void _setPeerFrozen(String peerUserId, bool frozen) {
    _peerFreezeGeneration[peerUserId] =
        (_peerFreezeGeneration[peerUserId] ?? 0) + 1;
    final current = frozenVerifiedPeersNotifier.value;
    if (frozen && !current.contains(peerUserId)) {
      frozenVerifiedPeersNotifier.value = {...current, peerUserId};
    } else if (!frozen && current.contains(peerUserId)) {
      final next = Set<String>.from(current)..remove(peerUserId);
      frozenVerifiedPeersNotifier.value = next;
    }
  }

  void _setPeerFallbackUsed(String peerUserId, bool usedFallback) {
    final current = fallbackPrekeyPeersNotifier.value;
    if (usedFallback && !current.contains(peerUserId)) {
      fallbackPrekeyPeersNotifier.value = {...current, peerUserId};
    } else if (!usedFallback && current.contains(peerUserId)) {
      final next = Set<String>.from(current)..remove(peerUserId);
      fallbackPrekeyPeersNotifier.value = next;
    }
  }

  void _setPeerPendingApproval(String peerUserId, bool pending) {
    final current = pendingApprovalPeersNotifier.value;
    if (pending && !current.contains(peerUserId)) {
      pendingApprovalPeersNotifier.value = {...current, peerUserId};
    } else if (!pending && current.contains(peerUserId)) {
      final next = Set<String>.from(current)..remove(peerUserId);
      pendingApprovalPeersNotifier.value = next;
    }
  }

  /// Deteksi cepat apakah string `content` merupakan amplop JSON Protokol v2.
  static bool isV2WireEnvelope(String content) {
    final trimmed = content.trim();
    if (!trimmed.startsWith('{') ||
        !trimmed.contains('"header"') ||
        !trimmed.contains('"ciphertext"')) {
      return false;
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map && decoded['header'] is Map) {
        return decoded['header']['v'] == 2;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Mengonversi respons RPC Supabase `claim_v2_prekey_bundle` (Base64)
  /// menjadi JSON `SignedPrekeyBundle` yang diterima core Rust.
  @visibleForTesting
  static Map<String, dynamic> normalizeClaimedBundleForRust(
    Map<String, dynamic> claimed,
  ) {
    if (claimed['identity'] is Map) {
      return claimed;
    }
    final olmObj = claimed['olm_otk'];
    final olmKeyId = olmObj is Map ? olmObj['key_id'] as String? : null;
    final olmPubB64 = olmObj is Map ? olmObj['public_key'] as String? : null;
    final olmSigB64 = olmObj is Map ? olmObj['signature'] as String? : null;
    if (olmPubB64 == null || olmPubB64.isEmpty) {
      throw StateError('One-time key Olm pada bundle peer kosong.');
    }
    if (olmKeyId == null || olmKeyId.isEmpty) {
      throw StateError('key_id one-time key Olm pada bundle peer kosong.');
    }
    if (olmSigB64 == null || olmSigB64.isEmpty) {
      throw StateError('Tanda tangan one-time key Olm pada bundle peer kosong.');
    }
    final isFallback = (claimed['used_fallback'] == true) ||
        (olmObj is Map && olmObj['is_fallback'] == true);
    return {
      'user_id': claimed['profile_id'],
      'device_id': claimed['device_id'] ?? '',
      'device_epoch': (claimed['device_epoch'] as num?)?.toInt() ?? 1,
      'bundle_version': (claimed['bundle_version'] as num?)?.toInt() ?? 2,
      'serial': (claimed['bundle_serial'] as num?)?.toInt() ?? 1,
      'identity': {
        'x25519': base64Decode(claimed['identity_x25519'] as String),
        'ed25519': base64Decode(claimed['identity_ed25519'] as String),
      },
      'olm_otk_key_id': olmKeyId,
      'olm_otk': base64Decode(olmPubB64),
      'olm_otk_signature': base64Decode(olmSigB64),
      'olm_otk_is_fallback': isFallback,
      'pq_pk': base64Decode(claimed['pq_pk'] as String),
      'signature': base64Decode(claimed['bundle_signature'] as String),
    };
  }

  /// Mengonversi baris `public.v2_identity_bundles` (Base64) menjadi JSON
  /// `SignedIdentityBundle` untuk verifikasi identitas kontak pertama di Rust
  /// tanpa mengklaim/menghabiskan one-time prekey.
  @visibleForTesting
  static Map<String, dynamic> normalizeIdentityBundleForRust(
    Map<String, dynamic> row,
  ) {
    if (row['identity'] is Map) {
      return row;
    }
    return {
      'user_id': row['profile_id'],
      'device_id': row['device_id'] ?? '',
      'device_epoch': (row['device_epoch'] as num?)?.toInt() ?? 1,
      'bundle_version': (row['bundle_version'] as num?)?.toInt() ?? 2,
      'serial': (row['bundle_serial'] as num?)?.toInt() ?? 1,
      'identity': {
        'x25519': base64Decode(row['identity_x25519'] as String),
        'ed25519': base64Decode(row['identity_ed25519'] as String),
      },
      'pq_pk': base64Decode(row['pq_pk'] as String),
      'signature': base64Decode(row['bundle_signature'] as String),
    };
  }

  /// Membentuk payload ack staging 1:1 ter-namespace untuk `v2_ack_message_persisted`.
  static String buildDirectAckPayload({
    required String peerUserId,
    required String roomId,
    required String messageId,
  }) {
    if (peerUserId.trim().isEmpty ||
        roomId.trim().isEmpty ||
        messageId.trim().isEmpty) {
      throw ArgumentError(
        'ACK_NAMESPACE_REQUIRED: peerUserId, roomId, dan messageId DM wajib diisi.',
      );
    }
    return jsonEncode({
      'namespace': 'dm',
      'peer_user_id': peerUserId,
      'room_id': roomId,
      'message_id': messageId,
    });
  }

  /// Membentuk payload ack staging grup ter-namespace untuk `v2_ack_message_persisted`.
  static String buildGroupAckPayload({
    required String groupId,
    required String senderId,
    required String messageId,
  }) {
    if (groupId.trim().isEmpty ||
        senderId.trim().isEmpty ||
        messageId.trim().isEmpty) {
      throw ArgumentError(
        'ACK_NAMESPACE_REQUIRED: groupId, senderId, dan messageId grup wajib diisi.',
      );
    }
    return jsonEncode({
      'namespace': 'group',
      'group_id': groupId,
      'sender_id': senderId,
      'message_id': messageId,
    });
  }

  @visibleForTesting
  bool? protocolV2EnabledOverride;

  /// Status aktif feature flag Protokol v2.
  bool get isEnabled => protocolV2EnabledOverride ?? kEnableProtocolV2;

  /// Pemilik engine yang sedang terpasang, bila ada.
  String? get engineOwnerUserId => _handleId == null ? null : _activeUserId;

  /// User sesi aktif yang terikat ke service ini, bila ada.
  String? get sessionUserId => _sessionUserId;

  /// Engine siap HANYA untuk pemiliknya (C4/C7): keberadaan handle
  /// milik user lain tidak pernah berarti siap untuk user ini.
  bool isEngineReadyFor(String? userId) {
    final uid = userId?.trim();
    final h = _handleId;
    return uid != null &&
        uid.isNotEmpty &&
        h != null &&
        _activeUserId == uid &&
        !_retiredHandleIds.contains(h);
  }

  /// Status siap engine untuk user sesi aktif yang terikat. Tanpa
  /// ikatan sesi, tidak ada engine yang boleh diklaim siap.
  bool get isEngineReady => isEngineReadyFor(_sessionUserId);

  /// Mengikat user sesi aktif (login/ganti akun/bootstrap). Bila
  /// engine yang terpasang milik user berbeda, ia dikarantina
  /// SINKRON di sini — sebelum kirim pertama user baru — sehingga
  /// tidak ada jendela enkripsi dengan engine akun sebelumnya,
  /// walau penutupan nativenya masih menggantung di latar (C7).
  void bindActiveSessionUser(String? userId) {
    final uid = (userId == null || userId.trim().isEmpty)
        ? null
        : userId.trim();
    final previousSessionUserId = _sessionUserId;
    _sessionUserId = uid;
    // Ganti akun (termasuk ke null/logout) menggugurkan generasi
    // bukan hanya bila engine user lama sudah terpasang, tetapi
    // juga bila init/bootstrap user lama masih in-flight dan
    // handle-nya belum terpasang (C4): tanpa kenaikan generasi,
    // job lama menyelesaikan state `running`-nya menjadi
    // ready/failed di atas sesi baru. State ready/failed basi
    // milik akun sebelumnya juga tidak menempel ke sesi baru.
    // Bind ulang user yang sama tetap mengarantina engine/job
    // user lain yang menyusup, tetapi tidak membatalkan job
    // user itu sendiri.
    final liveJob = _bootstrapJob;
    final jobForOtherUser =
        liveJob != null && !liveJob.isCompleted && liveJob.userId != uid;
    final engineForOtherUser = _handleId != null && _activeUserId != uid;
    final initForPreviousUser = uid != previousSessionUserId &&
        _inFlightInit != null &&
        previousSessionUserId != null;
    final staleStateForPreviousUser = uid != previousSessionUserId &&
        previousSessionUserId != null &&
        _activeUserId != uid &&
        (bootstrapStateNotifier.value.isReady ||
            bootstrapStateNotifier.value.hasFailed ||
            bootstrapStateNotifier.value.isRunning);
    if (jobForOtherUser ||
        engineForOtherUser ||
        initForPreviousUser ||
        staleStateForPreviousUser) {
      _bootstrapGeneration++;
      _lastBootstrapArgs = null;
      _needsNetworkPublishSync = false;
      bootstrapStateNotifier.value = const ProtocolV2BootstrapState.idle();
      if (engineForOtherUser) {
        _quarantineEngineSync();
      }
    }
  }

  /// Alias semantik ganti akun untuk pemanggil auth.
  void onActiveUserChanged(String? userId) => bindActiveSessionUser(userId);

  /// Handle mentah (jalur grup v2) hanya boleh dipakai bila ia bukan
  /// handle terkarantina dan, bila engine sesi terpasang, ia adalah
  /// handle engine milik user sesi aktif itu (C7).
  bool isHandleUsableForSession(BigInt handleId) {
    if (_retiredHandleIds.contains(handleId)) return false;
    if (_handleId != null) {
      return _handleId == handleId &&
          _sessionUserId != null &&
          _activeUserId == _sessionUserId;
    }
    return _sessionUserId == null;
  }

  /// Melepas engine terpasang secara sinkron: handle masuk karantina
  /// (tidak dapat dipakai lagi dari Dart), cache sesi dibersihkan,
  /// dan penutupan native dicoba di latar dengan retry tak permanen.
  /// Mengembalikan handle yang dilepas, bila ada.
  BigInt? _detachEngineSync() {
    _globalFreezeGeneration++;
    final h = _handleId;
    _handleId = null;
    _activeUserId = null;
    _needsNetworkPublishSync = false;
    _peerIdentityCache.clear();
    _lastEvaluatedTrustOwnerByPeer.clear();
    _peerSignedBundleCache.clear();
    _activeSessionIdentityByPeer.clear();
    frozenVerifiedPeersNotifier.value = const <String>{};
    fallbackPrekeyPeersNotifier.value = const <String>{};
    pendingApprovalPeersNotifier.value = const <String>{};
    if (h != null) _retiredHandleIds.add(h);
    return h;
  }

  void _quarantineEngineSync() {
    final h = _detachEngineSync();
    if (h != null) {
      unawaited(_closeHandleConfirmed(h));
    }
  }

  /// Menunggu bootstrap/close Protokol v2 yang sedang berjalan (maks [timeout])
  /// agar dekripsi preview inbox pasca-resume (Opsi B) tidak langsung jatuh ke
  /// fallback generik saat engine masih dibuka ulang.
  Future<bool> waitForInFlightBootstrap({
    Duration timeout = const Duration(milliseconds: 1500),
    String? userId,
  }) async {
    if (!isEnabled) return false;
    final uid = userId ?? _sessionUserId;
    if (isEngineReadyFor(uid)) return true;
    final deadline = DateTime.now().add(timeout);
    final closing = _inFlightClose;
    if (closing != null) {
      final rem = deadline.difference(DateTime.now());
      if (rem > Duration.zero) {
        try {
          await closing.timeout(rem, onTimeout: () {});
        } catch (_) {}
      }
    }
    final booting = _liveBootstrapJob?.future;
    if (booting != null) {
      final rem = deadline.difference(DateTime.now());
      if (rem > Duration.zero) {
        try {
          await booting.timeout(rem, onTimeout: () {});
        } catch (_) {}
      }
    }
    return isEngineReadyFor(uid);
  }

  BigInt get _requireHandle {
    final h = _handleId;
    if (h == null || _retiredHandleIds.contains(h)) {
      throw StateError('Handle engine v2 ${h ?? '-'} tidak ditemukan');
    }
    // Engine terikat pemiliknya: operasi apa pun atas handle milik
    // user lain dari sesi aktif ditolak, bukan dijalankan (C7).
    if (_sessionUserId == null || _activeUserId != _sessionUserId) {
      throw StateError(
        'Handle engine v2 $h milik user lain; ditolak untuk sesi aktif',
      );
    }
    return h;
  }

  String _masterKeyStorageKey(String userId) {
    final safeUid = userId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    return '$_storeKeyPrefix$safeUid';
  }

  Future<Uint8List> _loadOrCreateMasterKey(
    String userId, {
    required String dbPath,
  }) async {
    final storageKey = _masterKeyStorageKey(userId);
    final String? existing;
    try {
      existing = await _secureStorage.read(key: storageKey);
    } catch (_) {
      throw const ProtocolV2BootstrapException(
        ProtocolV2BootstrapFailureCode.keystoreError,
      );
    }
    if (existing != null && existing.isNotEmpty) {
      try {
        final decoded = base64Decode(existing);
        if (decoded.length == 32) return decoded;
      } catch (_) {}
      // D-M3: Dilarang menimpa diam-diam jika .redb sudah ada atau kunci korup.
      throw const ProtocolV2BootstrapException(
        ProtocolV2BootstrapFailureCode.keystoreCorrupt,
      );
    }
    if (File(dbPath).existsSync()) {
      throw const ProtocolV2BootstrapException(
        ProtocolV2BootstrapFailureCode.keystoreMissing,
      );
    }
    final random = Random.secure();
    final key = Uint8List.fromList(
      List<int>.generate(32, (_) => random.nextInt(256)),
    );
    try {
      await _secureStorage.write(key: storageKey, value: base64Encode(key));
    } catch (_) {
      key.fillRange(0, key.length, 0);
      throw const ProtocolV2BootstrapException(
        ProtocolV2BootstrapFailureCode.keystoreError,
      );
    }
    return key;
  }

  /// D-H6: Menghapus file `.redb` (beserta sidecar `-wal`/`-shm`/`-journal`),
  /// master key Keystore, dan state trust v2 milik akun secara *fail-closed*.
  Future<void> wipeLocalAccountData(String userId) async {
    final cleanUid = userId.trim();
    if (cleanUid.isEmpty) return;
    final wipeFailures = <String>[];
    try {
      await closeSession();
    } catch (e) {
      // Penutupan belum terkonfirmasi tidak ditelan dan tidak
      // menghentikan pemusnahan subsistem lain; ia dicatat sebagai
      // kegagalan wipe di akhir (handle tetap terkarantina+retry).
      wipeFailures.add('v2_close_unconfirmed: $e');
    }
    final safeUid = cleanUid.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
    final failures = <String>[...wipeFailures];
    Directory? supportDir;
    try {
      supportDir = await getApplicationSupportDirectory();
    } on MissingPluginException catch (_) {
      supportDir = null;
    } catch (e) {
      failures.add('dir: $e');
      _logger.w('Gagal mengakses direktori .redb Protokol v2 saat wipe akun: $e');
    }
    if (supportDir != null) {
      final basePath = '${supportDir.path}/protocol_v2_$safeUid.redb';
      for (final suffix in const ['', '-wal', '-shm', '-journal']) {
        final target = File('$basePath$suffix');
        if (!target.existsSync()) continue;
        try {
          if (deleteFileOverride != null) {
            await deleteFileOverride!(target);
          } else {
            await target.delete();
          }
          if (target.existsSync()) {
            failures.add('file:${target.path} masih ada');
          }
        } catch (e) {
          failures.add('file:${target.path}: $e');
          _logger.w('Gagal menghapus ${target.path} saat wipe akun: $e');
        }
      }
    }
    try {
      await _secureStorage.delete(key: _masterKeyStorageKey(cleanUid));
    } catch (e) {
      failures.add('master_key: $e');
      _logger.w('Gagal menghapus master key Protokol v2 saat wipe akun: $e');
    }
    try {
      await _keyTrustService.clearForOwner(cleanUid);
    } catch (e) {
      failures.add('key_trust: $e');
      _logger.w('Gagal menghapus key trust Protokol v2 saat wipe akun: $e');
    }
    _peerIdentityCache.clear();
    _lastEvaluatedTrustOwnerByPeer.clear();
    _peerSignedBundleCache.clear();
    _activeSessionIdentityByPeer.clear();
    _lastDeviceId = null;
    _lastDeviceEpoch = null;
    _lastBootstrapArgs = null;
    _needsNetworkPublishSync = false;
    if (failures.isNotEmpty) {
      throw StateError('WIPE_V2_INCOMPLETE: ${failures.join('; ')}');
    }
  }

  void _setBootstrapState(int generation, ProtocolV2BootstrapState next) {
    if (generation == _bootstrapGeneration) {
      bootstrapStateNotifier.value = next;
    }
  }

  /// Mendeteksi error akibat handle engine Rust yang sudah tertutup/hilang dari registry.
  @visibleForTesting
  static bool isMissingHandleError(Object error) {
    final msg = error.toString();
    return msg.contains('Handle engine v2') ||
        msg.contains('tidak ditemukan') ||
        msg.contains('sudah di-zeroize');
  }

  /// Menutup satu handle native dengan konfirmasi + batas waktu Dart
  /// (C5). Batas waktu ini juga membatasi penantian `lock_handle`
  /// Rust yang dari Dart tidak dapat dibatalkan: teardown tidak
  /// menggantung selamanya, handle dikarantina di [_retiredHandleIds]
  /// (tidak dapat dipakai lagi dari Dart) dan penutupannya dicoba
  /// lagi di latar. Mengembalikan true hanya bila native
  /// mengonfirmasi handle keluar dari registry.
  Future<bool> _closeHandleConfirmed(BigInt h) {
    _retiredHandleIds.add(h);
    final inFlight = _closeInFlightByHandle[h];
    if (inFlight != null) return inFlight;
    late final Future<bool> job;
    job = () async {
      final slotId = _bridge is FrbProtocolV2Bridge
          ? _bridge.slotIdForHandle(h)
          : null;
      var confirmed = false;
      try {
        await _bridge
            .closeEngine(handleId: h, masterKeySlotId: slotId)
            .timeout(_localPhaseTimeout);
        confirmed = true;
      } catch (e) {
        _logger.w('Penutupan handle ProtocolV2Service belum terkonfirmasi: $e');
      } finally {
        if (identical(_closeInFlightByHandle[h], job)) {
          _closeInFlightByHandle.remove(h);
        }
      }
      if (confirmed) {
        _retiredHandleIds.remove(h);
        return true;
      }
      _logger.w(
        'Handle ProtocolV2Service $h dikarantina: penutupan native '
        'belum terkonfirmasi, dicoba lagi di latar.',
      );
      unawaited(_retryRetiredHandleClose(h));
      return false;
    }();
    _closeInFlightByHandle[h] = job;
    return job;
  }

  /// Percobaan ulang penutupan handle terkarantina di latar (C5).
  /// Karantina TIDAK permanen: retry berlanjut dengan backoff
  /// berbatas (250 ms naik sampai maks 30 dtk) sampai native
  /// mengonfirmasi handle keluar, berapa pun percobaan yang gagal
  /// sebelumnya. Handle tetap tidak dapat dipakai selama menunggu.
  Future<void> _retryRetiredHandleClose(BigInt h) async {
    if (!_retiredRetryActive.add(h)) return;
    try {
      var delay =
          retiredCloseRetryBaseDelayOverride ??
          const Duration(milliseconds: 250);
      const maxDelay = Duration(seconds: 30);
      while (_retiredHandleIds.contains(h)) {
        await Future<void>.delayed(delay);
        if (!_retiredHandleIds.contains(h)) return;
        // _closeHandleConfirmed menjadwalkan retry sendiri bila
        // gagal; loop ini adalah pemilik retry-nya, jadi panggil
        // bridge langsung agar tidak ada dua loop untuk handle sama.
        var confirmed = false;
        try {
          await _bridge
              .closeEngine(handleId: h, masterKeySlotId: null)
              .timeout(_localPhaseTimeout);
          confirmed = true;
        } catch (_) {}
        if (confirmed) {
          _retiredHandleIds.remove(h);
          return;
        }
        final doubled = delay * 2;
        delay = doubled > maxDelay ? maxDelay : doubled;
      }
    } finally {
      _retiredRetryActive.remove(h);
    }
  }

  /// Menutup engine terpasang; mengembalikan true hanya bila native
  /// mengonfirmasi, false bila handle terkarantina belum terkonfirmasi.
  Future<bool> _closeEngineOnly({bool resetBootstrapState = false}) async {
    final h = _detachEngineSync();
    if (resetBootstrapState) {
      bootstrapStateNotifier.value = const ProtocolV2BootstrapState.idle();
    }
    if (h == null) return true;
    return _closeHandleConfirmed(h);
  }

  /// Evaluasi gerbang clean-slate perangkat baru (C28 / R10):
  /// - Instance produksi (`ProtocolV2Service.instance`) selalu fail-closed penuh
  ///   termasuk status belum dievaluasi.
  /// - Instance uji terisolasi tetap menghormati armed / pending eksplisit.
  Future<bool> _shouldSkipForCleanSlate(String userId) async {
    // Fase clean-slate bootstrap berbatas waktu (C2): pemeriksaan
    // yang menggantung berakhir sebagai kegagalan timeout jujur,
    // bukan menyandera state `running`/antrean lifecycle selamanya
    // dan bukan membuka engine tanpa keputusan clean-slate.
    try {
      final override = cleanSlateCheckOverrideForTest;
      if (override != null) {
        return await override(userId).timeout(_localPhaseTimeout);
      }
      final slate = NewDeviceCleanSlateService.instance;
      if (identical(this, ProtocolV2Service.instance)) {
        return await slate
            .shouldSkipBackgroundIdentityInit(userId)
            .timeout(_localPhaseTimeout);
      }
      if (slate.isOnboardingArmed(userId)) return true;
      return await slate
          .hasPendingCleanSlate(userId)
          .timeout(_localPhaseTimeout);
    } on TimeoutException {
      throw const ProtocolV2BootstrapException(
        ProtocolV2BootstrapFailureCode.timeout,
      );
    }
  }

  Future<void> ensureInitialized({
    required String userId,
    required String dbPath,
    int? expectedGeneration,
  }) {
    // Pemanggil basi user lama sesudah ganti akun tidak boleh
    // mengikat sesi kembali ke usernya (C4): sesi terikat user
    // lain + user ini tidak lagi layak = tolak tanpa bind.
    if (_sessionUserId != null &&
        _sessionUserId != userId.trim() &&
        !_isSessionEligible(userId)) {
      return Future<void>.error(
        const ProtocolV2BootstrapException(
          ProtocolV2BootstrapFailureCode.sessionNotEligible,
        ),
      );
    }
    // Ikatan sesi dipasang sinkron: engine user lain dikarantina
    // sebelum job lifecycle ini antre, bukan sesudahnya (C7).
    bindActiveSessionUser(userId);
    final job = _runLifecycleSerialized<void>(() async {
      if (expectedGeneration != null &&
          expectedGeneration != _bootstrapGeneration) {
        return;
      }
      // Sesi berganti selagi job ini antre: jangan buka engine
      // user lama di bawah sesi baru (C4).
      if (_sessionUserId != userId.trim()) return;
      if (!_isSessionEligible(userId)) {
        throw const ProtocolV2BootstrapException(
          ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
      }
      if (await _shouldSkipForCleanSlate(userId)) {
        throw const ProtocolV2BootstrapException(
          ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
      }
      if (expectedGeneration != null &&
          expectedGeneration != _bootstrapGeneration) {
        return;
      }
      if (_handleId != null && _activeUserId == userId) {
        _teardownMarker = null;
        reconcileBootstrapStateWithEngine();
        return;
      }
      if (_handleId != null) {
        await _closeEngineOnly();
      }
      final masterKey = await _loadOrCreateMasterKey(userId, dbPath: dbPath);
      BigInt? newHandle;
      try {
        if ((expectedGeneration != null &&
                expectedGeneration != _bootstrapGeneration) ||
            _sessionUserId != userId.trim()) {
          return;
        }
        try {
          newHandle = await _bridge.initEngine(
            userId: userId,
            dbPath: dbPath,
            masterKey: masterKey,
          );
        } catch (e) {
          throw bootstrapExceptionFromNative(e);
        }
        if ((expectedGeneration != null &&
                expectedGeneration != _bootstrapGeneration) ||
            _sessionUserId != userId.trim()) {
          // Init selesai sesudah ganti akun/logout: handle user
          // lama ditutup, tidak pernah terpasang di sesi baru (C4).
          await _closeHandleConfirmed(newHandle);
          return;
        }
        _retiredHandleIds.remove(newHandle);
        _handleId = newHandle;
        _activeUserId = userId;
        _teardownMarker = null;
        // Engine terbuka sesudah timeout/failed lama: status terkoreksi.
        reconcileBootstrapStateWithEngine();
      } finally {
        // F-9A: zeroize salinan buffer master key di heap Dart segera setelah FFI.
        masterKey.fillRange(0, masterKey.length, 0);
      }
    });
    _inFlightInit = job;
    return job.whenComplete(() {
      if (identical(_inFlightInit, job)) {
        _inFlightInit = null;
      }
    });
  }

  Future<void> closeSession() =>
      teardownAtomically(reason: ProtocolV2TeardownReason.close);

  /// Teardown atomik satu antrean lifecycle (R1): penanda sesi dan
  /// invalidasi generasi dipasang sinkron sebelum await pertama,
  /// lalu tutup engine + zeroize berjalan sebagai satu job sehingga
  /// bootstrap tidak dapat antre di antara close dan zeroize.
  /// Bootstrap yang antre sesudahnya wajib lolos guard sesi lagi;
  /// bootstrap yang sudah berjalan kehilangan generasinya.
  Future<void> teardownAtomically({
    required ProtocolV2TeardownReason reason,
    bool zeroizeKeys = true,
  }) {
    _teardownMarker = reason;
    final teardownGen = ++_bootstrapGeneration;
    _lastBootstrapArgs = null;
    _lastDeviceId = null;
    _lastDeviceEpoch = null;
    _needsNetworkPublishSync = false;
    bootstrapStateNotifier.value = const ProtocolV2BootstrapState.idle();
    if (reason == ProtocolV2TeardownReason.logout ||
        reason == ProtocolV2TeardownReason.close) {
      _sessionUserId = null;
    }
    // Engine dilepas SINKRON: walau antrean lifecycle masih disandera
    // job lain, handle lama tidak dapat dipakai kirim/dekripsi lagi
    // sejak teardown dipanggil (C6/C7).
    final detached = _detachEngineSync();
    late final Future<void> job;
    job = _runLifecycleSerialized<void>(() async {
      BigInt? unconfirmed;
      try {
        if (detached != null && !await _closeHandleConfirmed(detached)) {
          unconfirmed = detached;
        }
        // Engine yang terpasang sesudah detach sinkron (job lifecycle
        // yang antre sebelum teardown) ikut ditutup di sini.
        if (_handleId != null) {
          final current = _handleId;
          final closed = await _closeEngineOnly(
            resetBootstrapState: teardownGen == _bootstrapGeneration,
          );
          if (!closed) unconfirmed ??= current;
        }
      } finally {
        try {
          if (zeroizeKeys && identical(this, ProtocolV2Service.instance)) {
            // Sudah memegang antrean lifecycle: zeroize tanpa antre ulang.
            // Tetap jalan walau penutupan belum terkonfirmasi.
            await AegisMemoryGuardService.instance.zeroizeAllKeysUnlocked();
          }
        } finally {
          if (identical(_inFlightClose, job)) _inFlightClose = null;
          if (identical(_inFlightTeardown, job)) _inFlightTeardown = null;
        }
      }
      // Timeout/belum terkonfirmasi BUKAN sukses diam-diam: pemanggil
      // menerima sebab bertipe, handle tetap terkarantina dengan
      // retry latar tak permanen (C5/C6).
      if (unconfirmed != null) {
        throw ProtocolV2CloseUnconfirmedException(unconfirmed);
      }
    });
    _inFlightClose = job;
    _inFlightTeardown = job;
    return job;
  }

  /// Helper timeout fase lokal: timeout membatalkan job di belakangnya
  /// dengan menginvalidasi generasi, sehingga engine yang akhirnya
  /// terbuka dari job basi ditutup lagi, bukan tampil di atas failed.
  Future<void> _ensureInitializedBounded({
    required String userId,
    required String dbPath,
    required int generation,
  }) async {
    try {
      await ensureInitialized(
        userId: userId,
        dbPath: dbPath,
        expectedGeneration: generation,
      ).timeout(_localPhaseTimeout);
    } on TimeoutException {
      if (generation == _bootstrapGeneration) {
        final failedGen = ++_bootstrapGeneration;
        _setBootstrapState(
          failedGen,
          const ProtocolV2BootstrapState.failed(
            'Batas waktu inisialisasi habis',
            code: ProtocolV2BootstrapFailureCode.timeout,
          ),
        );
      }
      throw const ProtocolV2BootstrapException(
        ProtocolV2BootstrapFailureCode.timeout,
      );
    }
  }

  /// Mengecek jumlah prekey di server; melakukan refill otomatis bila `< minThreshold`,
  /// bundle belum ada, fallback hilang/kedaluwarsa, atau device/epoch/identitas
  /// di server tidak cocok dengan perangkat lokal (D-C2).
  /// Menggunakan *single-flight* bersama [syncPendingPublishWhenOnline] agar tidak
  /// terjadi duplikasi RPC publish saat konektivitas pulih.
  Future<bool> publishAndRefillPrekeys({
    required String deviceId,
    required int deviceEpoch,
    int minThreshold = 20,
    int targetCount = 50,
  }) {
    final existing = _inFlightPublishSync;
    if (existing != null) return existing;
    late final Future<bool> job;
    job = () async {
      final gen = _bootstrapGeneration;
      try {
        final published = await _publishAndRefillPrekeysUnchecked(
          deviceId: deviceId,
          deviceEpoch: deviceEpoch,
          minThreshold: minThreshold,
          targetCount: targetCount,
        );
        if (gen == _bootstrapGeneration) {
          _needsNetworkPublishSync = false;
        }
        return published;
      } catch (e) {
        if (gen == _bootstrapGeneration && isEngineReady) {
          _needsNetworkPublishSync = true;
        }
        rethrow;
      } finally {
        if (identical(_inFlightPublishSync, job)) {
          _inFlightPublishSync = null;
        }
      }
    }();
    _inFlightPublishSync = job;
    return job;
  }

  /// Mencoba ulang sinkronisasi prekey/bundle ke server setelah bootstrap offline,
  /// bersifat *single-flight* (pemanggil konkuren berbagi Future yang sama tanpa duplikat).
  Future<bool> syncPendingPublishWhenOnline(String userId) {
    if (_activeUserId == userId) bindActiveSessionUser(userId);
    if (!isEnabled ||
        !isEngineReadyFor(userId) ||
        _activeUserId != userId ||
        !_needsNetworkPublishSync ||
        !_isSessionEligible(userId)) {
      return Future.value(false);
    }
    final existing = _inFlightPublishSync;
    if (existing != null) return existing;
    late final Future<bool> job;
    job = () async {
      final gen = _bootstrapGeneration;
      try {
        final deviceId = _lastDeviceId ??
            await DeviceIdentityService.getDeviceId(forUserId: userId);
        _lastDeviceId = deviceId;
        if (gen != _bootstrapGeneration ||
            !isEngineReady ||
            _activeUserId != userId) {
          return false;
        }
        final deviceEpoch = await _transport.fetchActiveDeviceEpoch(deviceId);
        _lastDeviceEpoch = deviceEpoch;
        if (gen != _bootstrapGeneration ||
            !isEngineReady ||
            _activeUserId != userId) {
          return false;
        }
        final published = await _publishAndRefillPrekeysUnchecked(
          deviceId: deviceId,
          deviceEpoch: deviceEpoch,
        );
        if (gen == _bootstrapGeneration) {
          _needsNetworkPublishSync = false;
        }
        return published;
      } catch (e) {
        if (gen == _bootstrapGeneration && isEngineReady) {
          _needsNetworkPublishSync = true;
        }
        rethrow;
      } finally {
        if (identical(_inFlightPublishSync, job)) {
          _inFlightPublishSync = null;
        }
      }
    }();
    _inFlightPublishSync = job;
    return job;
  }

  Future<bool> _publishAndRefillPrekeysUnchecked({
    required String deviceId,
    required int deviceEpoch,
    int minThreshold = 20,
    int targetCount = 50,
  }) async {
    final h = _requireHandle;
    _lastDeviceId = deviceId;
    _lastDeviceEpoch = deviceEpoch;
    final counts = await _transport.getMyPrekeyCounts();
    final olmCount = (counts['olm_otk_count'] as int?) ?? 0;
    final hasBundle = counts['bundle_serial'] != null;
    final serverDeviceId = counts['device_id'] as String?;
    final serverDeviceEpoch = (counts['device_epoch'] as num?)?.toInt();
    final hasOlmFallback = counts['has_olm_fallback'] as bool? ?? true;
    final deviceMismatch =
        serverDeviceId != null && serverDeviceId != deviceId;
    final epochMismatch =
        serverDeviceEpoch != null && serverDeviceEpoch != deviceEpoch;
    var identityMismatch = false;
    final activeUid = _activeUserId;
    if (hasBundle && activeUid != null && activeUid.isNotEmpty) {
      try {
        final serverId = await _transport.fetchPeerIdentity(activeUid);
        if (serverId != null && _bridge is FrbProtocolV2Bridge) {
          final localId = await _bridge.getLocalIdentity(h);
          identityMismatch = !listEquals(serverId.x25519, localId.x25519) ||
              !listEquals(serverId.ed25519, localId.ed25519);
        }
      } catch (_) {}
    }

    final needsFbRotation = await _bridge.needsFallbackRotation(handleId: h);
    final poolEmpty = hasBundle && olmCount == 0;

    if (hasBundle &&
        olmCount >= minThreshold &&
        hasOlmFallback &&
        !deviceMismatch &&
        !epochMismatch &&
        !identityMismatch &&
        !needsFbRotation) {
      return false;
    }

    if (needsFbRotation || poolEmpty || !hasOlmFallback) {
      await _bridge.rotateFallbackKeyJson(handleId: h, deviceId: deviceId);
    }

    final batchJson = await _bridge.refillPrekeysJson(
      handleId: h,
      deviceId: deviceId,
      targetCount: targetCount,
    );
    final batch = jsonDecode(batchJson) as Map<String, dynamic>;
    final rawOtks = (batch['olm_one_time_keys'] as List<dynamic>?) ?? const [];
    final olmOtks = <Map<String, String>>[];
    for (final entry in rawOtks) {
      if (entry is! Map) continue;
      final keyId = entry['key_id'] as String?;
      final pubBytes = (entry['public_key'] as List<dynamic>?)?.cast<int>();
      final sigBytes = (entry['signature'] as List<dynamic>?)?.cast<int>();
      if (keyId == null ||
          keyId.isEmpty ||
          pubBytes == null ||
          sigBytes == null) {
        continue;
      }
      olmOtks.add({
        'key_id': keyId,
        'public_key': base64Encode(pubBytes),
        'signature': base64Encode(sigBytes),
      });
    }

    Map<String, String>? olmFallback;
    final rawFb = batch['olm_fallback_key'];
    if (rawFb is Map) {
      final fbKeyId = rawFb['key_id'] as String?;
      final fbPubBytes = (rawFb['public_key'] as List<dynamic>?)?.cast<int>();
      final fbSigBytes = (rawFb['signature'] as List<dynamic>?)?.cast<int>();
      if (fbKeyId != null &&
          fbKeyId.isNotEmpty &&
          fbPubBytes != null &&
          fbSigBytes != null) {
        olmFallback = {
          'key_id': fbKeyId,
          'public_key': base64Encode(fbPubBytes),
          'signature': base64Encode(fbSigBytes),
        };
      }
    }

    final bundleJson = await _bridge.exportSignedBundleJson(
      handleId: h,
      deviceId: deviceId,
      deviceEpoch: deviceEpoch,
    );
    final bundle = jsonDecode(bundleJson) as Map<String, dynamic>;
    final identity = bundle['identity'] as Map<String, dynamic>;
    final serial = (bundle['serial'] as int?) ?? 1;

    await _transport.publishPrekeyBundle(
      deviceId: deviceId,
      deviceEpoch: deviceEpoch,
      bundleSerial: serial,
      identityX25519: base64Encode((identity['x25519'] as List).cast<int>()),
      identityEd25519: base64Encode((identity['ed25519'] as List).cast<int>()),
      pqPk: base64Encode((bundle['pq_pk'] as List).cast<int>()),
      bundleSignature: base64Encode((bundle['signature'] as List).cast<int>()),
      olmOtks: olmOtks,
      pqOpks: const [],
      olmFallback: olmFallback,
    );

    // F-2: tandai OTK sebagai terbit HANYA sesudah RPC server sukses.
    await _bridge.markPrekeysPublished(handleId: h);
    return true;
  }

  /// Memicu rotasi *last-resort fallback key* & refill di latar belakang bila
  /// fallback sebelumnya telah dipakai atau kedaluwarsa (>= 7 hari).
  Future<bool> rotateFallbackPrekeyIfNeeded({
    String? deviceId,
    int? deviceEpoch,
  }) async {
    final h = _handleId;
    if (h == null) return false;
    try {
      final needed = await _bridge.needsFallbackRotation(handleId: h);
      if (!needed) return false;
      final devId = deviceId ??
          _lastDeviceId ??
          await DeviceIdentityService.getDeviceId(forUserId: _activeUserId);
      final epoch = deviceEpoch ??
          _lastDeviceEpoch ??
          await _transport.fetchActiveDeviceEpoch(devId);
      return await publishAndRefillPrekeys(
        deviceId: devId,
        deviceEpoch: epoch,
      );
    } catch (e) {
      _logger.w('Gagal merotasi fallback key Protokol v2: $e');
      return false;
    }
  }

  /// Mengevaluasi & mencatat sidik jari kunci identitas v2 lawan di
  /// [E2eeKeyTrustService] (F-8).
  Future<PeerKeyEvaluation?> _evaluatePeerV2IdentityTrust(
    String peerUserId, {
    required List<int> x25519,
    required List<int> ed25519,
  }) async {
    final ownerId = _activeUserId;
    if (ownerId == null || ownerId.isEmpty) return null;
    try {
      final xFp = E2eeService.getPublicKeyFingerprint(base64Encode(x25519));
      final edFp = E2eeService.getPublicKeyFingerprint(base64Encode(ed25519));
      if (xFp.isNotEmpty) {
        final eval = await _keyTrustService.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: peerUserId,
          currentFingerprint: xFp,
          currentEd25519Fingerprint: edFp.isNotEmpty ? edFp : null,
          namespace: KeyTrustNamespace.v2,
          persistIfEmpty: true,
        );
        _lastEvaluatedTrustOwnerByPeer[peerUserId] = ownerId;
        if (eval.hasKeyChanged) {
          _logger.w(
            'Peringatan F-8: identitas Protokol v2 peer $peerUserId berubah.',
          );
        }
        return eval;
      }
    } catch (e) {
      if (e.toString().contains('TRUST_STORAGE_ERROR')) {
        rethrow;
      }
    }
    return null;
  }

  /// Satu-satunya jalur penghapusan sesi peer di `ProtocolV2Service`.
  /// Pada bridge FRB nyata, menyertakan `preserve_if_identity` dan lantai
  /// anti-rollback bundle agar sesi sehat dengan identitas sama tidak pernah
  /// ter-reset (termasuk sesudah restart aplikasi saat RAM Dart kosong).
  Future<bool> _resetPeerSessionSinglePath({
    required String peerUserId,
    ({List<int> x25519, List<int> ed25519})? preserveIfIdentity,
    int? minBundleEpoch,
    int? minBundleSerial,
  }) async {
    final h = _handleId;
    if (h == null) return false;
    final payload = _bridge is FrbProtocolV2Bridge
        ? jsonEncode({
            'peer_user_id': peerUserId,
            if (preserveIfIdentity != null)
              'preserve_if_identity': {
                'x25519': preserveIfIdentity.x25519,
                'ed25519': preserveIfIdentity.ed25519,
              },
            if (minBundleEpoch != null && minBundleEpoch >= 1)
              'min_bundle_epoch': minBundleEpoch,
            if (minBundleSerial != null && minBundleSerial >= 1)
              'min_bundle_serial': minBundleSerial,
          })
        : peerUserId;
    final wasReset = await _bridge.resetPeerSession(
      handleId: h,
      peerUserId: payload,
    );
    if (wasReset) {
      _activeSessionIdentityByPeer.remove(peerUserId);
      // C14/R5: invalidasi + redistribusi segera di-await, kegagalan dicatat
      // (bukan unawaited senyap); ledger `intent` menjamin distribusi ulang.
      try {
        await (senderKeyStoreOverrideForTest ??
                SqlCipherSenderKeyStore.instance)
            .invalidateDistributionSentForMember(peerUserId);
      } catch (e) {
        _logger.w(
          'Invalidasi ledger C14 untuk $peerUserId gagal '
          '(${e.runtimeType}); redistribusi force-resend tetap dicoba.',
        );
      }
      final hook = onRecipientIdentityChanged;
      final ownerId = _activeUserId;
      if (hook != null && ownerId != null && ownerId.isNotEmpty) {
        try {
          await hook(memberId: peerUserId, currentUserId: ownerId);
        } catch (e) {
          _logger.w(
            'Redistribusi segera C14 ke $peerUserId gagal '
            '(${e.runtimeType}); ledger intent mendistribusikan ulang '
            'pada kirim grup berikutnya.',
          );
        }
      }
    }
    return wasReset;
  }

  /// Menghapus sesi yatim khusus untuk kontak TOFU (`unverified` / belum
  /// pernah diverifikasi dan tidak sedang dibekukan) ketika sebuah `PreKey`
  /// masuk membawa identitas baru yang telah terverifikasi bundle servernya.
  Future<bool> resetUnverifiedPeerSessionOnIdentityChange({
    required String peerUserId,
    required List<int> newX25519,
    required List<int> newEd25519,
    int? minBundleEpoch,
    int? minBundleSerial,
  }) async {
    if (isPeerFrozen(peerUserId)) return false;
    final ownerId = _activeUserId;
    if (ownerId == null || ownerId.isEmpty) {
      _setPeerFrozen(peerUserId, true);
      return false;
    }
    try {
      final stored = await _keyTrustService.readRecordStrict(
        ownerUserId: ownerId,
        peerUserId: peerUserId,
        namespace: KeyTrustNamespace.v2,
      );
      if (stored != null && stored.isVerified) {
        _setPeerFrozen(peerUserId, true);
        return false;
      }
    } catch (_) {
      return false;
    }
    final wasReset = await _resetPeerSessionSinglePath(
      peerUserId: peerUserId,
      preserveIfIdentity: (x25519: newX25519, ed25519: newEd25519),
      minBundleEpoch: minBundleEpoch,
      minBundleSerial: minBundleSerial,
    );
    if (wasReset) {
      _peerIdentityCache[peerUserId] = (x25519: newX25519, ed25519: newEd25519);
    }
    return wasReset;
  }

  /// Menyetujui perubahan identitas pada kontak terverifikasi (F-8 kebijakan 1B):
  /// - Berjalan di bawah kunci serial per-peer yang sama dengan dekripsi & kirim.
  /// - Identitas sesi sama dengan yang diverifikasi => hanya trust store diperbarui,
  ///   **tanpa** reset sesi sehat.
  /// - Identitas berubah => hanya menghapus sesi lama lewat satu jalur reset;
  ///   **tidak pernah** memanggil inisialisasi outbound di sini (PreKey masuk
  ///   membangun sesi inbound, jalur kirim membangun sesi outbound saat dibutuhkan).
  /// - Memverifikasi bundle bertanda tangan & lantai anti-rollback; error tidak
  ///   ditelan dan mismatch memasang kembali freeze lalu mengembalikan outcome ke UI.
  Future<VerifiedPeerAcceptResult> acceptVerifiedPeerIdentityChange(
    String peerUserId, {
    String? expectedX25519Fingerprint,
    String? expectedEd25519Fingerprint,
    bool markAsVerified = false,
    ProtocolV2DecryptionCoordinator? coordinator,
  }) {
    final activeCoordinator =
        coordinator ?? ProtocolV2DecryptionCoordinator.instance;
    return activeCoordinator.runPeerSerialized(
      peerUserId: peerUserId,
      action: () async {
        final ownerId = _activeUserId;
        if (ownerId == null || ownerId.isEmpty) {
          _setPeerFrozen(peerUserId, true);
          return const VerifiedPeerAcceptResult(
            status: VerifiedPeerAcceptStatus.trustStorageFailedRefrozen,
            sessionWasReset: false,
            errorMessage:
                'Sesi pengguna aktif tidak tersedia untuk menyimpan kepercayaan kunci.',
          );
        }
        int? floorEpoch;
        int? floorSerial;
        try {
          final existingTrust = await _keyTrustService.readRecordStrict(
            ownerUserId: ownerId,
            peerUserId: peerUserId,
            namespace: KeyTrustNamespace.v2,
          );
          floorEpoch = existingTrust?.maxVerifiedBundleEpoch;
          floorSerial = existingTrust?.maxVerifiedBundleSerial;
        } catch (e) {
          _setPeerFrozen(peerUserId, true);
          return VerifiedPeerAcceptResult(
            status: VerifiedPeerAcceptStatus.trustStorageFailedRefrozen,
            sessionWasReset: false,
            errorMessage: 'Penyimpanan kepercayaan kunci gagal dibaca: $e',
          );
        }

        _peerIdentityCache.remove(peerUserId);
        _peerSignedBundleCache.remove(peerUserId);

        List<int> freshX;
        List<int> freshEd;
        String? freshBundleJson;
        int? verifiedEpoch;
        int? verifiedSerial;

        try {
          final lookup =
              await _transport.fetchFreshPeerSignedIdentityBundleStrict(
            peerUserId,
          );
          Map<String, dynamic>? rawRow;
          if (lookup.status == PeerBundleLookupStatus.found &&
              lookup.row != null) {
            rawRow = lookup.row;
          } else if (lookup.status == PeerBundleLookupStatus.networkError ||
              lookup.status == PeerBundleLookupStatus.malformed) {
            _setPeerFrozen(peerUserId, true);
            return VerifiedPeerAcceptResult(
              status: VerifiedPeerAcceptStatus.bundleVerificationFailedRefrozen,
              sessionWasReset: false,
              errorMessage: lookup.error ??
                  'Bundle identitas lawan tidak valid atau gagal diambil.',
            );
          } else {
            // Fallback notFound WAJIB tetap berupa bundle bertanda tangan
            // yang diverifikasi penuh & melewati lantai anti-rollback.
            rawRow = await _transport.fetchPeerSignedIdentityBundle(peerUserId);
            if (rawRow == null) {
              _setPeerFrozen(peerUserId, true);
              return const VerifiedPeerAcceptResult(
                status:
                    VerifiedPeerAcceptStatus.bundleVerificationFailedRefrozen,
                sessionWasReset: false,
                errorMessage: 'Bundle identitas bertanda tangan lawan belum tersedia di server.',
              );
            }
          }
          final strictMap = normalizeCallIdentityBundleStrict(rawRow!);
          final strictJson = jsonEncode(strictMap);
          final verifiedBundle = await _bridge.verifySignedIdentityBundle(
            bundleJson: strictJson,
            expectedUserId: peerUserId,
            minExpectedEpoch: floorEpoch ?? 1,
            minExpectedSerial: floorSerial ?? 1,
          );
          freshX = verifiedBundle.x25519;
          freshEd = verifiedBundle.ed25519;
          freshBundleJson = strictJson;
          verifiedEpoch = verifiedBundle.deviceEpoch;
          verifiedSerial = verifiedBundle.bundleSerial;
        } catch (e) {
          _setPeerFrozen(peerUserId, true);
          return VerifiedPeerAcceptResult(
            status: VerifiedPeerAcceptStatus.bundleVerificationFailedRefrozen,
            sessionWasReset: false,
            errorMessage: 'Verifikasi bundle identitas lawan gagal: $e',
          );
        }

        final freshXFp = E2eeService.getPublicKeyFingerprint(
          base64Encode(freshX),
        );
        final freshEdFp = E2eeService.getPublicKeyFingerprint(
          base64Encode(freshEd),
        );
        final expectedX = expectedX25519Fingerprint?.trim() ?? '';
        final expectedEd = expectedEd25519Fingerprint?.trim() ?? '';
        if ((expectedX.isNotEmpty && freshXFp != expectedX) ||
            (expectedEd.isNotEmpty && freshEdFp != expectedEd)) {
          _setPeerFrozen(peerUserId, true);
          return VerifiedPeerAcceptResult(
            status: VerifiedPeerAcceptStatus.fingerprintMismatchRefrozen,
            sessionWasReset: false,
            verifiedX25519Fingerprint: freshXFp,
            verifiedEd25519Fingerprint: freshEdFp,
            errorMessage:
                'Sidik jari lawan berubah lagi saat verifikasi. Pengiriman tetap dibekukan.',
          );
        }

        int? nextFloorEpoch = floorEpoch;
        int? nextFloorSerial = floorSerial;
        final curEp = floorEpoch ?? 0;
        final curSer = floorSerial ?? 0;
        if (verifiedEpoch > curEp ||
            (verifiedEpoch == curEp && verifiedSerial > curSer)) {
          nextFloorEpoch = verifiedEpoch;
          nextFloorSerial = verifiedSerial;
        }

        // Reset sesi SEBELUM komit trust agar kegagalan reset tidak pernah
        // meninggalkan trust dalam keadaan diterima (nol sukses parsial).
        var sessionWasReset = false;
        if (_handleId != null) {
          final knownSess = _activeSessionIdentityByPeer[peerUserId];
          final knownSameIdentity = knownSess != null &&
              listEquals(knownSess.x25519, freshX) &&
              listEquals(knownSess.ed25519, freshEd);
          if (!knownSameIdentity) {
            try {
              sessionWasReset = await _resetPeerSessionSinglePath(
                peerUserId: peerUserId,
                preserveIfIdentity: (x25519: freshX, ed25519: freshEd),
                minBundleEpoch: nextFloorEpoch,
                minBundleSerial: nextFloorSerial,
              );
            } catch (e) {
              _setPeerFrozen(peerUserId, true);
              return VerifiedPeerAcceptResult(
                status: VerifiedPeerAcceptStatus.sessionResetFailedRefrozen,
                sessionWasReset: false,
                errorMessage:
                    'Gagal mengatur ulang sesi enkripsi; perubahan kunci belum diterima: $e',
              );
            }
          }
        }

        if (freshXFp.isEmpty) {
          _setPeerFrozen(peerUserId, true);
          return const VerifiedPeerAcceptResult(
            status: VerifiedPeerAcceptStatus.trustStorageFailedRefrozen,
            sessionWasReset: false,
            errorMessage: 'Sidik jari kunci lawan tidak valid.',
          );
        }
        try {
          await _keyTrustService.acceptPeerIdentityAndFloorStrict(
            ownerUserId: ownerId,
            peerUserId: peerUserId,
            currentFingerprint: freshXFp,
            currentEd25519Fingerprint:
                freshEdFp.isNotEmpty ? freshEdFp : null,
            markAsVerified: markAsVerified,
            bundleEpoch: verifiedEpoch,
            bundleSerial: verifiedSerial,
            namespace: KeyTrustNamespace.v2,
          );
        } catch (e) {
          _setPeerFrozen(peerUserId, true);
          return VerifiedPeerAcceptResult(
            status: VerifiedPeerAcceptStatus.trustStorageFailedRefrozen,
            sessionWasReset: sessionWasReset,
            errorMessage: 'Gagal memperbarui catatan kepercayaan kunci: $e',
          );
        }

        _peerIdentityCache[peerUserId] = (x25519: freshX, ed25519: freshEd);
        if (freshBundleJson.isNotEmpty) {
          _peerSignedBundleCache[peerUserId] = freshBundleJson;
        }
        _setPeerFrozen(peerUserId, false);
        return VerifiedPeerAcceptResult(
          status: sessionWasReset
              ? VerifiedPeerAcceptStatus.resetChangedSession
              : VerifiedPeerAcceptStatus.preservedHealthySession,
          sessionWasReset: sessionWasReset,
          verifiedX25519Fingerprint: freshXFp,
          verifiedEd25519Fingerprint: freshEdFp,
        );
      },
    );
  }

  /// Sinkronisasi status pembekuan F-8 dari UI bila evaluasi lokal mendeteksi
  /// perubahan kunci pada kontak terverifikasi.
  void syncPeerIdentityFreezeState(String peerUserId, PeerKeyEvaluation eval) {
    final shouldFreeze =
        eval.status == PeerKeyTrustStatus.changedFromVerified &&
            eval.shouldShowBanner;
    _setPeerFrozen(peerUserId, shouldFreeze);
  }

  /// Versi serial per-peer untuk sinkronisasi freeze dari UI agar tidak
  /// berbalapan dengan `acceptVerifiedPeerIdentityChange` atau dekripsi aktif.
  Future<void> syncPeerIdentityFreezeStateSerialized(
    String peerUserId,
    PeerKeyEvaluation eval, {
    int? expectedGeneration,
    ProtocolV2DecryptionCoordinator? coordinator,
  }) {
    final activeCoordinator =
        coordinator ?? ProtocolV2DecryptionCoordinator.instance;
    return activeCoordinator.runPeerSerialized(
      peerUserId: peerUserId,
      action: () async {
        if (expectedGeneration != null &&
            currentPeerFreezeGeneration(peerUserId) != expectedGeneration) {
          return;
        }
        syncPeerIdentityFreezeState(peerUserId, eval);
      },
    );
  }

  int currentPeerFreezeGeneration(String peerUserId) =>
      _globalFreezeGeneration * 1000000 + (_peerFreezeGeneration[peerUserId] ?? 0);

  Future<bool> ensurePeerSession({
    required String peerUserId,
    bool forceAcceptVerifiedChange = false,
    bool allowSessionOverwrite = false,
  }) async {
    final h = _requireHandle;
    final ownerId = _activeUserId;
    if (ownerId == null || ownerId.isEmpty) {
      _setPeerFrozen(peerUserId, true);
      throw StateError('TRUST_OWNER_UNAVAILABLE');
    }
    // Fail-closed: error baca trust store tidak boleh ditelan.
    final storedRecord = await _keyTrustService.readRecordStrict(
      ownerUserId: ownerId,
      peerUserId: peerUserId,
      namespace: KeyTrustNamespace.v2,
    );
    final Map<String, dynamic> claimed;
    try {
      claimed = await _transport.claimPrekeyBundle(peerUserId);
    } catch (e) {
      if (isPendingApprovalBundleError(e)) {
        _setPeerPendingApproval(peerUserId, true);
        throw ProtocolV2PendingApprovalException(peerUserId: peerUserId);
      }
      rethrow;
    }
    _setPeerPendingApproval(peerUserId, false);
    final normalized = normalizeClaimedBundleForRust(claimed);
    final identity = normalized['identity'] as Map<String, dynamic>;
    final xBytes = (identity['x25519'] as List).cast<int>();
    final edBytes = (identity['ed25519'] as List).cast<int>();
    final claimedXFp = E2eeService.getPublicKeyFingerprint(base64Encode(xBytes));
    final claimedEdFp = E2eeService.getPublicKeyFingerprint(base64Encode(edBytes));

    // Cocokkan identitas bundle klaim terhadap fingerprint yang diakui/diverifikasi.
    if (storedRecord != null && storedRecord.isVerified) {
      final allowedXFp = forceAcceptVerifiedChange
          ? storedRecord.acknowledgedChangedFingerprint
          : (storedRecord.acknowledgedChangedFingerprint ??
                storedRecord.fingerprint);
      final allowedEdFp = forceAcceptVerifiedChange
          ? storedRecord.acknowledgedChangedEd25519Fingerprint
          : (storedRecord.acknowledgedChangedEd25519Fingerprint ??
                storedRecord.ed25519Fingerprint);
      final xMismatch =
          allowedXFp != null && allowedXFp.isNotEmpty && claimedXFp != allowedXFp;
      final edMismatch = allowedEdFp != null &&
          allowedEdFp.isNotEmpty &&
          claimedEdFp != allowedEdFp;
      if (xMismatch || edMismatch) {
        _setPeerFrozen(peerUserId, true);
        throw ProtocolV2IdentityFreezeException(
          peerUserId: peerUserId,
          message:
              'Identitas bundle yang diklaim tidak cocok dengan sidik jari yang diakui/diverifikasi.',
        );
      }
    }

    // Terapkan lantai anti-rollback bundle sebelum membangun sesi outbound.
    final bEpoch = (normalized['device_epoch'] as num?)?.toInt() ?? 1;
    final bSerial = (normalized['serial'] as num?)?.toInt() ?? 1;
    final minEpoch = storedRecord?.maxVerifiedBundleEpoch;
    final minSerial = storedRecord?.maxVerifiedBundleSerial;
    if (minEpoch != null && minSerial != null) {
      if (bEpoch < minEpoch || (bEpoch == minEpoch && bSerial < minSerial)) {
        throw StateError(
          'BUNDLE_ROLLBACK_REJECTED: (epoch=$bEpoch, serial=$bSerial) < ($minEpoch, $minSerial)',
        );
      }
    }

    final eval = await _evaluatePeerV2IdentityTrust(
      peerUserId,
      x25519: xBytes,
      ed25519: edBytes,
    );
    // Kebijakan 1B: bekukan penuh HANYA untuk kontak terverifikasi yang berubah kuncinya.
    if (!forceAcceptVerifiedChange &&
        eval != null &&
        eval.status == PeerKeyTrustStatus.changedFromVerified &&
        eval.shouldShowBanner) {
      _setPeerFrozen(peerUserId, true);
      throw ProtocolV2IdentityFreezeException(
        peerUserId: peerUserId,
        message:
            'Kunci keamanan terverifikasi berubah; pengiriman dibekukan sampai ditinjau.',
      );
    }
    // Pisahkan konsen ganti identitas dari konsen timpa sesi aktif:
    // allowIdentityChange hanya bernilai true pada persetujuan eksplisit atau
    // kontak TOFU unverified yang kuncinya berubah.
    final allowIdentityChange = forceAcceptVerifiedChange ||
        (eval != null &&
            eval.status == PeerKeyTrustStatus.changedFromUnverified);
    final wrappedBundleJson = jsonEncode({
      'expected_peer_user_id': peerUserId,
      'allow_session_overwrite': allowSessionOverwrite,
      if (minEpoch != null && minEpoch >= 1) 'min_bundle_epoch': minEpoch,
      if (minSerial != null && minSerial >= 1) 'min_bundle_serial': minSerial,
      'bundle': normalized,
    });
    final identityChanged = await _bridge.initOutboundSession(
      handleId: h,
      peerBundleJson: wrappedBundleJson,
      allowIdentityChange: allowIdentityChange,
    );
    _peerIdentityCache[peerUserId] = (x25519: xBytes, ed25519: edBytes);
    _peerSignedBundleCache[peerUserId] = jsonEncode(normalized);
    _activeSessionIdentityByPeer[peerUserId] = (
      x25519: List<int>.unmodifiable(xBytes),
      ed25519: List<int>.unmodifiable(edBytes),
    );
    if (ownerId.isNotEmpty && bEpoch >= 1 && bSerial >= 1) {
      try {
        await _keyTrustService.recordVerifiedBundleFloorStrict(
          ownerUserId: ownerId,
          peerUserId: peerUserId,
          bundleEpoch: bEpoch,
          bundleSerial: bSerial,
          namespace: KeyTrustNamespace.v2,
        );
      } catch (_) {}
    }
    _setPeerFrozen(peerUserId, false);
    _setPeerFallbackUsed(peerUserId, normalized['olm_otk_is_fallback'] == true);
    return identityChanged;
  }

  /// Gerbang tunggal penimpaan sesi 1:1 aktif dengan konfirmasi eksplisit pengguna
  /// yang terpisah total dari konsen ganti identitas (Pilihan (a)).
  ///
  /// - Dialog konfirmasi dijalankan di luar kunci serial agar bebas deadlock.
  /// - Bila konfirmasi ditolak atau melempar error: sesi lama tetap utuh.
  /// - Bila konfirmasi tiba sesudah [consentTimeout]: diabaikan (`timedOut`),
  ///   sesi lama tetap utuh.
  /// - Tidak pernah menyetujui perubahan identitas perangkat (`forceAcceptVerifiedChange: false`).
  Future<SessionOverwriteConsentOutcome>
      overwritePeerSessionWithExplicitConsent({
    required String peerUserId,
    required Future<bool> Function() requestExplicitUserConsent,
    Duration consentTimeout = const Duration(seconds: 30),
    ProtocolV2DecryptionCoordinator? coordinator,
  }) async {
    var timedOut = false;
    final consentFuture = requestExplicitUserConsent();
    bool confirmed;
    try {
      confirmed = await consentFuture.timeout(consentTimeout, onTimeout: () {
        timedOut = true;
        return false;
      });
    } catch (_) {
      return SessionOverwriteConsentOutcome.declinedByUser;
    }
    if (timedOut) {
      unawaited(consentFuture.then((_) {}, onError: (_, _) {}));
      return SessionOverwriteConsentOutcome.timedOut;
    }
    if (!confirmed) return SessionOverwriteConsentOutcome.declinedByUser;
    await (coordinator ?? ProtocolV2DecryptionCoordinator.instance)
        .runPeerSerialized(
      peerUserId: peerUserId,
      action: () => ensurePeerSession(peerUserId: peerUserId, forceAcceptVerifiedChange: false, allowSessionOverwrite: true),
    );
    return SessionOverwriteConsentOutcome.overwritten;
  }

  /// Mengambil & meng-cache pasangan kunci identitas publik v2 lawan beserta
  /// JSON bundle bertanda tangan (`SignedIdentityBundle`) untuk verifikasi
  /// kontak pertama di Rust tanpa mengonsumsi one-time prekey.
  Future<({List<int> x25519, List<int> ed25519, String? bundleJson})?>
      fetchPeerIdentityWithBundle(String peerUserId) {
    return ProtocolV2DecryptionCoordinator.instance.runPeerSerialized(
      peerUserId: peerUserId,
      action: () => _fetchPeerIdentityWithBundleUnlocked(peerUserId),
    );
  }

  Future<({List<int> x25519, List<int> ed25519, String? bundleJson})?>
      _fetchPeerIdentityWithBundleUnlocked(String peerUserId) async {
    final cached = _peerIdentityCache[peerUserId];
    if (cached != null) {
      final ownerId = _activeUserId;
      if (ownerId != null &&
          ownerId.isNotEmpty &&
          _lastEvaluatedTrustOwnerByPeer[peerUserId] != ownerId) {
        await _evaluatePeerV2IdentityTrust(
          peerUserId,
          x25519: cached.x25519,
          ed25519: cached.ed25519,
        );
      }
      return (
        x25519: cached.x25519,
        ed25519: cached.ed25519,
        bundleJson: _peerSignedBundleCache[peerUserId],
      );
    }
    final rawRow = await _transport.fetchPeerSignedIdentityBundle(peerUserId);
    if (rawRow != null) {
      final normalized = normalizeIdentityBundleForRust(rawRow);
      final identity = normalized['identity'] as Map<String, dynamic>;
      final xBytes = (identity['x25519'] as List).cast<int>();
      final edBytes = (identity['ed25519'] as List).cast<int>();
      final bundleJson = jsonEncode(normalized);
      final fetched = (x25519: xBytes, ed25519: edBytes);
      _peerIdentityCache[peerUserId] = fetched;
      _peerSignedBundleCache[peerUserId] = bundleJson;
      await _evaluatePeerV2IdentityTrust(
        peerUserId,
        x25519: xBytes,
        ed25519: edBytes,
      );
      return (x25519: xBytes, ed25519: edBytes, bundleJson: bundleJson);
    }
    final fetched = await _transport.fetchPeerIdentity(peerUserId);
    if (fetched != null) {
      _peerIdentityCache[peerUserId] = fetched;
      await _evaluatePeerV2IdentityTrust(
        peerUserId,
        x25519: fetched.x25519,
        ed25519: fetched.ed25519,
      );
      return (
        x25519: fetched.x25519,
        ed25519: fetched.ed25519,
        bundleJson: _peerSignedBundleCache[peerUserId],
      );
    }
    return null;
  }

  /// Mengambil & meng-cache pasangan kunci identitas publik v2 lawan.
  Future<({List<int> x25519, List<int> ed25519})?> fetchPeerIdentity(
    String peerUserId,
  ) async {
    final res = await fetchPeerIdentityWithBundle(peerUserId);
    if (res == null) return null;
    return (x25519: res.x25519, ed25519: res.ed25519);
  }

  /// Membatalkan cache identitas & bundle v2 lawan lalu mengambil ulang dari server.
  Future<({List<int> x25519, List<int> ed25519, String? bundleJson})?>
      refreshPeerIdentityWithBundle(String peerUserId) {
    return ProtocolV2DecryptionCoordinator.instance.runPeerSerialized(
      peerUserId: peerUserId,
      action: () async {
        _peerIdentityCache.remove(peerUserId);
        _peerSignedBundleCache.remove(peerUserId);
        return _fetchPeerIdentityWithBundleUnlocked(peerUserId);
      },
    );
  }

  /// Membatalkan cache identitas v2 lawan dan mengambil ulang dari server (F-8).
  Future<({List<int> x25519, List<int> ed25519})?> refreshPeerIdentity(
    String peerUserId,
  ) async {
    final res = await refreshPeerIdentityWithBundle(peerUserId);
    if (res == null) return null;
    return (x25519: res.x25519, ed25519: res.ed25519);
  }

  void _classifyAndEmitBootstrapFailure(
    int gen,
    String userId,
    Object error, {
    required String phase,
    required int latencyMs,
  }) {
    if (gen != _bootstrapGeneration) return;
    // Penolakan sesi tidak menyetel failed bila engine MILIK user ini
    // terbuka (C4). Engine user lain dikarantina dan kegagalan
    // dilaporkan jujur, tidak dikoreksi menjadi ready.
    if (_handleId != null && _activeUserId != userId) {
      _quarantineEngineSync();
    }
    if (_handleId != null && _activeUserId == userId) {
      _needsNetworkPublishSync = true;
      _setBootstrapState(gen, const ProtocolV2BootstrapState.ready());
      unawaited(
        OptInDiagnosticsService.instance.recordBootstrapOutcome(
          code: 'OK',
          phase: phase,
          success: true,
          latencyMs: latencyMs,
        ),
      );
      _logger.w(
        'ProtocolV2Service bootstrap jaringan tertunda (offline-ready, fase: $phase)',
      );
      return;
    }
    final code = classifyBootstrapFailure(error);
    _setBootstrapState(
      gen,
      ProtocolV2BootstrapState.failed(code.label, code: code),
    );
    unawaited(
      OptInDiagnosticsService.instance.recordBootstrapOutcome(
        code: code.code,
        phase: phase,
        success: false,
        latencyMs: latencyMs,
      ),
    );
    _logger.w(
      'ProtocolV2Service bootstrap gagal [${code.code}] fase=$phase',
    );
  }

  /// Bootstrap aman non-throwing untuk lifecycle login / startup aplikasi.
  /// D-C4 / R1: Satu classifier, `running` diset sinkron sebelum await pertama,
  /// membuka `.redb` lokal dulu (berbatas timeout), jaringan best-effort.
  Future<void> tryBootstrapForCurrentUser(
    String userId, {
    bool force = false,
    @visibleForTesting String? dbPathOverride,
    @visibleForTesting Future<void> Function(PendingStagedEntry entry)?
        onPendingStagedOverride,
  }) {
    if (!isEnabled) return Future<void>.value();
    // Kelayakan dicek SEBELUM bind (C4): pemanggil basi user lama
    // (retry timer/bootstrap tertunda sesudah ganti akun) atau
    // sesi guest/locked tidak boleh mengikat sesi ke usernya dan
    // mengarantina engine akun aktif. User yang layak adalah
    // user sesi aktif, jadi bind di bawah tetap sinkron sebelum
    // bootstrap/kirim pertama (C7).
    if (!_isSessionEligible(userId)) return Future<void>.value();
    bindActiveSessionUser(userId);
    reconcileBootstrapStateWithEngine();
    if (!force &&
        _handleId != null &&
        _activeUserId == userId &&
        bootstrapStateNotifier.value.isReady) {
      return Future<void>.value();
    }
    // Single-flight hanya bergabung ke job yang generasinya masih
    // hidup (C2). Job basi (dibatalkan timeout/teardown) tidak pernah
    // digabung: pemanggil mengklaim job baru yang antre di belakangnya.
    final live = _liveBootstrapJob;
    if (live != null && live.userId == userId) {
      return live.future;
    }
    // Prolog sinkron: klaim kepemilikan (generasi + job + `running`)
    // dipasang sebelum await pertama, termasuk saat teardown/bootstrap
    // user lain masih berjalan, agar ketukan Coba Lagi jujur seketika.
    final claimed = _claimBootstrapJob(userId);
    final job = claimed.job;
    final gen = job.generation;
    final previous = claimed.previous;
    final sw = Stopwatch()..start();
    var activePhase = 'local';
    () async {
      try {
        final pendingClose = _inFlightClose;
        if (pendingClose != null) {
          try {
            await pendingClose.timeout(_localPhaseTimeout);
          } catch (_) {}
        }
        if (previous != null && !previous.isCompleted) {
          try {
            await previous.future
                .timeout(_localPhaseTimeout + _networkPhaseTimeout);
          } catch (_) {}
        }
        if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
          _settleBootstrapExit(
            gen,
            userId,
            rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
          );
          return;
        }
        if (await _shouldSkipForCleanSlate(userId)) {
          _setBootstrapState(gen, const ProtocolV2BootstrapState.idle());
          return;
        }
        if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
          _settleBootstrapExit(
            gen,
            userId,
            rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
          );
          return;
        }
        final hintArgs = (_lastBootstrapArgs?.userId == userId)
            ? _lastBootstrapArgs
            : null;
        final String dbPath;
        if (dbPathOverride != null && dbPathOverride.isNotEmpty) {
          dbPath = dbPathOverride;
        } else if (hintArgs != null && hintArgs.dbPath.isNotEmpty) {
          dbPath = hintArgs.dbPath;
        } else {
          final dir = await getApplicationSupportDirectory()
              .timeout(_localPhaseTimeout);
          final safeUid = userId.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_');
          dbPath = '${dir.path}/protocol_v2_$safeUid.redb';
        }
        // 1. Buka store lokal lebih dulu (berjalan offline!). Timeout
        // menginvalidasi generasi job ini (lihat _ensureInitializedBounded).
        await _ensureInitializedBounded(
          userId: userId,
          dbPath: dbPath,
          generation: gen,
        );
        if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
          _settleBootstrapExit(
            gen,
            userId,
            rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
          );
          return;
        }
        final deviceId = await DeviceIdentityService.getDeviceId(
          forUserId: userId,
        ).timeout(_localPhaseTimeout);
        if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
          _settleBootstrapExit(
            gen,
            userId,
            rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
          );
          return;
        }
        _lastDeviceId = deviceId;
        // Tandai sinkronisasi jaringan tertunda sebelum fase jaringan.
        _needsNetworkPublishSync = true;
        activePhase = 'network';
        // 2. Sinkronisasi jaringan (best-effort untuk offline resume).
        final int deviceEpoch;
        try {
          deviceEpoch = await _transport
              .fetchActiveDeviceEpoch(deviceId)
              .timeout(_networkPhaseTimeout);
        } on TimeoutException {
          throw const ProtocolV2BootstrapException(
            ProtocolV2BootstrapFailureCode.timeout,
          );
        } on SocketException {
          throw const ProtocolV2BootstrapException(
            ProtocolV2BootstrapFailureCode.network,
          );
        } on PostgrestException {
          throw const ProtocolV2BootstrapException(
            ProtocolV2BootstrapFailureCode.publishRpc,
          );
        }
        if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
          _settleBootstrapExit(
            gen,
            userId,
            rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
          );
          return;
        }
        await bootstrapSession(
          userId: userId,
          dbPath: dbPath,
          deviceId: deviceId,
          deviceEpoch: deviceEpoch,
          onPendingStaged: onPendingStagedOverride ?? hintArgs?.onPendingStaged,
          generation: gen,
        );
        if (gen == _bootstrapGeneration) {
          // needsNetworkPublishSync dikelola bootstrapSession: publish
          // gagal menyisakan true dan tidak boleh ditimpa di sini.
          unawaited(
            OptInDiagnosticsService.instance.recordBootstrapOutcome(
              code: 'OK',
              phase: 'session',
              success: true,
              latencyMs: sw.elapsedMilliseconds,
            ),
          );
        }
      } catch (e) {
        _classifyAndEmitBootstrapFailure(
          gen,
          userId,
          e,
          phase: activePhase,
          latencyMs: sw.elapsedMilliseconds,
        );
      } finally {
        _finishBootstrapJob(job);
      }
    }();
    return job.future;
  }

  /// Mengulangi bootstrap Protokol v2 setara `tryBootstrapForCurrentUser(force: true)`:
  /// memvalidasi sesi aktif (bukan locked/guest/decoy/clean-slate/logged-out),
  /// membuka lokal lebih dulu, lalu menyegarkan epoch/publish best-effort (R1).
  ///
  /// Kepemilikan generasi (desain ulang C3/C8): retry TIDAK menaikkan
  /// generasi sendiri. Bila job bootstrap user yang sama masih hidup,
  /// retry bergabung ke job itu tanpa membatalkannya; bila tidak ada
  /// job hidup (termasuk sesudah timeout), retry mengklaim job baru
  /// lewat [tryBootstrapForCurrentUser] secara sinkron dari ketukan,
  /// sehingga Coba Lagi selalu benar-benar mencoba lagi dan state
  /// berakhir ready/failed bersebab, tidak macet `running`.
  Future<bool> retryBootstrap({String? userIdOverride}) async {
    if (!isEnabled) return false;
    String? resolveActiveUid() {
      if (userIdOverride != null && userIdOverride.trim().isNotEmpty) {
        return userIdOverride.trim();
      }
      final testUid = currentUserIdResolverForTest?.call();
      if (testUid != null && testUid.trim().isNotEmpty) {
        return testUid.trim();
      }
      try {
        final authUid = SupabaseService().currentUserId;
        if (authUid != null && authUid.trim().isNotEmpty) {
          return authUid.trim();
        }
      } catch (_) {}
      return _activeUserId;
    }

    final uid = resolveActiveUid();
    if (uid == null || uid.isEmpty || !_isSessionEligible(uid)) {
      // Penolakan sesi: jangan batalkan job hidup, jangan setel failed
      // bila engine terbuka (C4). Tanpa engine, sebabnya jujur
      // SESSION_NOT_ELIGIBLE, tidak pernah menyuruh memeriksa koneksi.
      final live = _liveBootstrapJob;
      if (live != null) {
        // Tunggu pemilik `running` menyelesaikan state-nya agar
        // pembaca sesudah await tidak membaca sebab dari running.
        await live.future;
      }
      reconcileBootstrapStateWithEngine();
      if (_handleId != null) {
        if (_activeUserId != uid) _quarantineEngineSync();
        return _activeUserId == uid && isEngineReadyFor(uid);
      }
      if (_liveBootstrapJob == null) {
        bootstrapStateNotifier.value = const ProtocolV2BootstrapState.failed(
          'Sesi belum siap',
          code: ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
      }
      return false;
    }
    // Klaim/bergabung sinkron sebelum await pertama: `running` dari
    // ketukan selalu dimiliki job yang benar-benar berjalan.
    await tryBootstrapForCurrentUser(uid, force: true);
    reconcileBootstrapStateWithEngine();
    if (_handleId != null && _activeUserId == uid) return true;
    // Job berakhir tanpa engine dan tanpa sebab (clean-slate menolak
    // di dalam job -> idle): retry wajib berakhir bersebab agar
    // snackbar membaca sebab yang benar, bukan `running`/unknown.
    final state = bootstrapStateNotifier.value;
    if (!state.hasFailed &&
        _liveBootstrapJob == null &&
        _handleId == null &&
        _teardownMarker == null &&
        _isSessionEligible(uid)) {
      bootstrapStateNotifier.value = const ProtocolV2BootstrapState.failed(
        'Sesi belum siap',
        code: ProtocolV2BootstrapFailureCode.sessionNotEligible,
      );
    }
    return false;
  }

  /// Mengidentifikasi apakah error berasal dari belum adanya sesi v2 di store Rust (W-3).
  /// Cocok persis dengan format error di `rust/src/protocol_v2/engine.rs`:
  /// `"Sesi v2 untuk peer {peer_user_id} belum ada"`.
  static bool isMissingSessionError(Object error) {
    if (error is ProtocolV2SessionMissingException) return true;
    final msg = error.toString();
    return msg.contains('Sesi v2 untuk peer ') && msg.contains(' belum ada');
  }

  Future<String> encryptDirectMessage({
    required String peerUserId,
    required String roomId,
    required List<int> plaintext,
  }) async {
    if (isPeerFrozen(peerUserId)) {
      throw ProtocolV2IdentityFreezeException(
        peerUserId: peerUserId,
        message:
            'Kunci keamanan terverifikasi berubah; pengiriman dibekukan sampai ditinjau.',
      );
    }
    try {
      return await _bridge.encryptMessageJson(
        handleId: _requireHandle,
        peerUserId: peerUserId,
        roomId: roomId,
        plaintext: plaintext,
      );
    } catch (e) {
      if (isMissingSessionError(e)) {
        throw ProtocolV2SessionMissingException(
          peerUserId: peerUserId,
          message: e.toString(),
        );
      }
      rethrow;
    }
  }

  Future<List<int>> decryptDirectEnvelope({
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
    required String expectedRoomId,
    required String expectedSenderId,
    String? peerBundleJson,
  }) async {
    if (expectedRoomId.trim().isEmpty || expectedSenderId.trim().isEmpty) {
      throw ArgumentError(
        'CONTEXT_REQUIRED: expectedRoomId dan expectedSenderId wajib diisi.',
      );
    }
    if (expectedSenderId != peerUserId) {
      throw StateError(
        'SENDER_ID_MISMATCH: expectedSenderId ($expectedSenderId) != peerUserId ($peerUserId)',
      );
    }
    final ownerId = _activeUserId;
    if (ownerId == null || ownerId.isEmpty) {
      _setPeerFrozen(peerUserId, true);
      throw StateError('TRUST_OWNER_UNAVAILABLE');
    }
    final eval = await _evaluatePeerV2IdentityTrust(
      peerUserId,
      x25519: peerX25519,
      ed25519: peerEd25519,
    );
    // Fail-closed: error baca trust store tidak boleh ditelan saat dekripsi.
    final storedRecord = await _keyTrustService.readRecordStrict(
      ownerUserId: ownerId,
      peerUserId: peerUserId,
      namespace: KeyTrustNamespace.v2,
    );
    if (eval != null &&
        eval.status == PeerKeyTrustStatus.changedFromVerified &&
        eval.shouldShowBanner) {
      _setPeerFrozen(peerUserId, true);
    }
    final minEpoch = storedRecord?.maxVerifiedBundleEpoch;
    final minSerial = storedRecord?.maxVerifiedBundleSerial;
    final resolvedBundleJson =
        (peerBundleJson != null && peerBundleJson.trim().isNotEmpty)
            ? peerBundleJson
            : _peerSignedBundleCache[peerUserId];
    final payloadJson = jsonEncode({
      'expected_room_id': expectedRoomId,
      'expected_sender_id': expectedSenderId,
      if (minEpoch != null && minEpoch >= 1) 'min_bundle_epoch': minEpoch,
      if (minSerial != null && minSerial >= 1) 'min_bundle_serial': minSerial,
      if (resolvedBundleJson != null && resolvedBundleJson.trim().isNotEmpty)
        'peer_bundle_json': resolvedBundleJson,
      'envelope': jsonDecode(envelopeJson),
    });
    try {
      final plainBytes = await _bridge.decryptEnvelopeJson(
        handleId: _requireHandle,
        messageId: messageId,
        peerUserId: peerUserId,
        peerX25519: peerX25519,
        peerEd25519: peerEd25519,
        envelopeJson: payloadJson,
      );
      _activeSessionIdentityByPeer[peerUserId] = (
        x25519: List<int>.unmodifiable(peerX25519),
        ed25519: List<int>.unmodifiable(peerEd25519),
      );
      return plainBytes;
    } catch (e) {
      if (e.toString().contains('PEER_IDENTITY_CHANGED') &&
          ((eval != null &&
                  (eval.status == PeerKeyTrustStatus.changedFromVerified ||
                      eval.status == PeerKeyTrustStatus.verified)) ||
              storedRecord?.isVerified == true)) {
        // §8: PEER_IDENTITY_CHANGED sesudah ack terverifikasi tetap wajib
        // tampil sebagai keadaan beku aksiabel, bukan transien diam.
        _setPeerFrozen(peerUserId, true);
      }
      rethrow;
    }
  }

  Future<bool> ackMessagePersisted({
    required String messageId,
    required String peerUserId,
    required String roomId,
  }) =>
      _bridge.ackMessagePersisted(
        handleId: _requireHandle,
        messageId: buildDirectAckPayload(
          peerUserId: peerUserId,
          roomId: roomId,
          messageId: messageId,
        ),
      );

  Future<bool> ackStagedEntry(PendingStagedEntry entry) =>
      _bridge.ackMessagePersisted(
        handleId: _requireHandle,
        messageId: entry.toAckPayload(),
      );

  Future<List<PendingStagedEntry>> listPendingStaged() async {
    final rawKeys = await _bridge.listPendingStaged(handleId: _requireHandle);
    return rawKeys.map(PendingStagedEntry.parse).toList(growable: false);
  }

  Future<List<int>> sealSelfMessage({
    required String roomId,
    required List<int> plaintext,
  }) =>
      _bridge.sealSelfMessage(
        handleId: _requireHandle,
        roomId: roomId,
        plaintext: plaintext,
      );

  Future<List<int>> openSelfMessage({
    required String roomId,
    required List<int> blob,
  }) =>
      _bridge.openSelfMessage(
        handleId: _requireHandle,
        roomId: roomId,
        blob: blob,
      );

  Future<String> computeSafetyNumber({
    required List<int> peerX25519,
    required List<int> peerEd25519,
  }) =>
      _bridge.computeSafetyNumber(
        handleId: _requireHandle,
        peerX25519: peerX25519,
        peerEd25519: peerEd25519,
      );

  Future<bool> hasPeerV2Bundle(String peerUserId) =>
      _transport.hasPeerBundle(peerUserId);

  Future<bool> upgradeRoomToV2(String roomId) =>
      _transport.upgradeRoomEncryptionV2(roomId);

  /// Mengambil identitas publik lokal dari engine aktif melalui kontrak bridge abstrak.
  Future<({List<int> x25519, List<int> ed25519})?> getLocalIdentity({
    String? expectedUserId,
  }) async {
    final handle = _handleId;
    if (handle == null) return null;
    if (_sessionUserId != null && _activeUserId != _sessionUserId) {
      return null;
    }
    if (expectedUserId != null &&
        expectedUserId.trim().isNotEmpty &&
        _activeUserId != expectedUserId.trim()) {
      return null;
    }
    try {
      final id = await _bridge.getLocalIdentity(handle);
      if (id.x25519.length != 32 || id.ed25519.length != 32) return null;
      return id;
    } catch (_) {
      return null;
    }
  }

  /// Membandingkan sidik jari identitas v2 lokal perangkat ini terhadap
  /// bundle publik saya yang tersimpan di server (§4).
  Future<OwnIdentityFingerprintStatus> inspectOwnV2IdentityFingerprints() async {
    final uid = _activeUserId;
    if (uid == null || uid.isEmpty || !isEngineReadyFor(uid)) {
      return const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.uninitialized,
      );
    }
    final local = await getLocalIdentity(expectedUserId: uid);
    if (local == null) {
      return const OwnIdentityFingerprintStatus(
        status: OwnIdentitySyncStatus.storageError,
        errorMessage: 'Identitas Protokol v2 lokal belum tersedia.',
      );
    }
    final localFp = E2eeService.getPublicKeyFingerprint(
      base64Encode(local.x25519),
    );
    try {
      final server = await _transport.fetchPeerIdentity(uid);
      if (server == null) {
        return OwnIdentityFingerprintStatus(
          status: _needsNetworkPublishSync
              ? OwnIdentitySyncStatus.publishPending
              : OwnIdentitySyncStatus.serverMissing,
          localFingerprint: localFp,
        );
      }
      final serverFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(server.x25519),
      );
      final matches = listEquals(local.x25519, server.x25519) &&
          listEquals(local.ed25519, server.ed25519);
      return OwnIdentityFingerprintStatus(
        status: matches
            ? OwnIdentitySyncStatus.synced
            : (_needsNetworkPublishSync
                  ? OwnIdentitySyncStatus.publishPending
                  : OwnIdentitySyncStatus.conflictWithServer),
        localFingerprint: localFp,
        serverFingerprint: serverFp,
      );
    } catch (e) {
      return OwnIdentityFingerprintStatus(
        status: _needsNetworkPublishSync
            ? OwnIdentitySyncStatus.publishPending
            : OwnIdentitySyncStatus.uninitialized,
        localFingerprint: localFp,
        errorMessage: e.toString(),
      );
    }
  }

  /// Mengambil identitas lokal otoritatif untuk envelope panggilan v2:
  /// mengambil bundle lokal segar milik [expectedUserId], memverifikasinya
  /// melalui Rust, dan memastikan kunci X25519/Ed25519 cocok byte-for-byte
  /// dengan engine lokal yang sedang aktif.
  Future<LocalCallAuthIdentity?> getLocalCallAuthIdentity({
    required String expectedUserId,
  }) async {
    final cleanUserId = expectedUserId.trim();
    if (cleanUserId.isEmpty) return null;
    final local = await getLocalIdentity(expectedUserId: cleanUserId);
    if (local == null) return null;

    final lookup = await _transport.fetchFreshPeerSignedIdentityBundleStrict(
      cleanUserId,
    );
    if (lookup.status != PeerBundleLookupStatus.found || lookup.row == null) {
      return null;
    }

    try {
      final strictBundle = normalizeCallIdentityBundleStrict(lookup.row!);
      final verified = await _bridge.verifySignedIdentityBundle(
        bundleJson: jsonEncode(strictBundle),
        expectedUserId: cleanUserId,
        minExpectedEpoch: 1,
        minExpectedSerial: 1,
      );
      if (!listEquals(verified.x25519, local.x25519) ||
          !listEquals(verified.ed25519, local.ed25519)) {
        return null;
      }
      final localDeviceId = await DeviceIdentityService.getDeviceId(
        forUserId: cleanUserId,
      );
      if (localDeviceId.isEmpty || verified.deviceId != localDeviceId) {
        return null;
      }
      return LocalCallAuthIdentity(
        userId: verified.userId,
        deviceId: verified.deviceId,
        x25519: verified.x25519,
        ed25519: verified.ed25519,
        bundleEpoch: verified.deviceEpoch,
        bundleSerial: verified.bundleSerial,
      );
    } catch (_) {
      return null;
    }
  }

  /// Normalizer *strict* untuk bundle identitas panggilan v2 (nol default diam-diam).
  static Map<String, dynamic> normalizeCallIdentityBundleStrict(
    Map<String, dynamic> row,
  ) {
    String reqNonEmptyStr(String key) {
      final v = row[key];
      if (v is! String || v.trim().isEmpty) {
        throw FormatException('Field $key hilang atau bukan string valid');
      }
      return v.trim();
    }

    int reqPositiveInt(String key, {int min = 1}) {
      final v = row[key];
      if (v is! int || v < min) {
        throw FormatException('Field $key hilang atau bukan integer >= $min');
      }
      return v;
    }

    List<int> reqCanonicalB64(String key, int expectedLen) {
      final raw = row[key];
      if (raw is! String) {
        throw FormatException('Field $key bukan string Base64');
      }
      final decoded = CallE2eeHelper.decodeCanonicalBase64(
        raw,
        expectedLength: expectedLen,
      );
      if (decoded == null) {
        throw FormatException('Field $key bukan Base64 kanonis $expectedLen byte');
      }
      return decoded;
    }

    final profileId = reqNonEmptyStr('profile_id');
    final deviceId = reqNonEmptyStr('device_id');
    final deviceEpoch = reqPositiveInt('device_epoch', min: 1);
    final bundleVersion = reqPositiveInt('bundle_version', min: 1);
    if (bundleVersion != 2) {
      throw FormatException('bundle_version wajib 2 (diterima $bundleVersion)');
    }
    final bundleSerial = reqPositiveInt('bundle_serial', min: 1);
    final x25519 = reqCanonicalB64('identity_x25519', 32);
    final ed25519 = reqCanonicalB64('identity_ed25519', 32);
    final pqPk = reqCanonicalB64('pq_pk', 1184);
    final signature = reqCanonicalB64('bundle_signature', 64);

    return <String, dynamic>{
      'user_id': profileId,
      'device_id': deviceId,
      'device_epoch': deviceEpoch,
      'bundle_version': bundleVersion,
      'serial': bundleSerial,
      'identity': <String, dynamic>{
        'x25519': x25519,
        'ed25519': ed25519,
      },
      'pq_pk': pqPk,
      'signature': signature,
    };
  }

  /// Memverifikasi bundle identitas peer secara segar & strict untuk panggilan v2
  /// (tanpa cache lama, tanpa klaim OTK, anti-rollback di storage trust).
  Future<CallPeerBundleVerificationResult> verifyPeerBundleForCall({
    required String ownerUserId,
    required String peerUserId,
  }) async {
    final freezeGen = currentPeerFreezeGeneration(peerUserId);
    PeerKeyTrustRecord? trustRecord;
    try {
      trustRecord = await _keyTrustService.readRecordStrict(
        ownerUserId: ownerUserId,
        peerUserId: peerUserId,
        namespace: KeyTrustNamespace.v2,
      );
    } catch (e) {
      return CallPeerBundleVerificationResult(
        bundleStatus: PeerBundleLookupStatus.networkError,
        trustStorageFailed: true,
        error: e.toString(),
      );
    }

    final isPinned = trustRecord?.callAuthPinned ?? false;
    final minEpoch = trustRecord?.maxVerifiedBundleEpoch ?? 1;
    final minSerial = trustRecord?.maxVerifiedBundleSerial ?? 1;

    final lookup = await _transport.fetchFreshPeerSignedIdentityBundleStrict(
      peerUserId,
    );
    if (lookup.status != PeerBundleLookupStatus.found || lookup.row == null) {
      return CallPeerBundleVerificationResult(
        bundleStatus: lookup.status,
        isCallAuthPinned: isPinned,
        error: lookup.error,
      );
    }

    final String strictJson;
    try {
      strictJson = jsonEncode(normalizeCallIdentityBundleStrict(lookup.row!));
    } catch (e) {
      return CallPeerBundleVerificationResult(
        bundleStatus: PeerBundleLookupStatus.malformed,
        isCallAuthPinned: isPinned,
        error: e.toString(),
      );
    }

    final V2VerifiedCallBundle verifiedBundle;
    try {
      verifiedBundle = await _bridge.verifySignedIdentityBundle(
        bundleJson: strictJson,
        expectedUserId: peerUserId,
        minExpectedEpoch: minEpoch,
        minExpectedSerial: minSerial,
      );
    } catch (e) {
      return CallPeerBundleVerificationResult(
        bundleStatus: PeerBundleLookupStatus.malformed,
        isCallAuthPinned: isPinned,
        error: e.toString(),
      );
    }

    final x25519Fp = E2eeService.getPublicKeyFingerprint(
      base64Encode(verifiedBundle.x25519),
    );
    final ed25519Fp = E2eeService.getPublicKeyFingerprint(
      base64Encode(verifiedBundle.ed25519),
    );

    final PeerKeyEvaluation eval;
    try {
      eval = await _keyTrustService.evaluatePeerFingerprintStrict(
        ownerUserId: ownerUserId,
        peerUserId: peerUserId,
        currentFingerprint: x25519Fp,
        currentEd25519Fingerprint: ed25519Fp,
        namespace: KeyTrustNamespace.v2,
        persist: false,
      );
    } catch (e) {
      return CallPeerBundleVerificationResult(
        bundleStatus: PeerBundleLookupStatus.found,
        verifiedBundle: verifiedBundle,
        isCallAuthPinned: isPinned,
        trustStorageFailed: true,
        error: e.toString(),
      );
    }

    await syncPeerIdentityFreezeStateSerialized(
      peerUserId,
      eval,
      expectedGeneration: freezeGen,
    );
    final isFrozen = isPeerFrozen(peerUserId) ||
        (eval.status == PeerKeyTrustStatus.changedFromVerified &&
            eval.shouldShowBanner);

    // TOFU, lantai anti-rollback, dan pin HANYA ditulis sesudah SDP peer terverifikasi
    // melalui commitVerifiedCallPeerTrustAndPin().
    return CallPeerBundleVerificationResult(
      bundleStatus: PeerBundleLookupStatus.found,
      verifiedBundle: verifiedBundle,
      trustEvaluation: eval,
      isCallAuthPinned: isPinned,
      isFrozen: isFrozen,
    );
  }

  /// Menyimpan TOFU, lantai anti-rollback, dan pin wajib-terotentikasi secara atomik
  /// sesudah bundle DAN SDP peer sama-sama terverifikasi. Gagal storage bersifat fail-closed.
  Future<void> commitVerifiedCallPeerTrustAndPin({
    required String ownerUserId,
    required String peerUserId,
    required V2VerifiedCallBundle verifiedBundle,
  }) async {
    final x25519Fp = E2eeService.getPublicKeyFingerprint(
      base64Encode(verifiedBundle.x25519),
    );
    final ed25519Fp = E2eeService.getPublicKeyFingerprint(
      base64Encode(verifiedBundle.ed25519),
    );
    await _keyTrustService.commitVerifiedCallAuthTrustFloorAndPinStrict(
      ownerUserId: ownerUserId,
      peerUserId: peerUserId,
      currentFingerprint: x25519Fp,
      currentEd25519Fingerprint: ed25519Fp,
      bundleEpoch: verifiedBundle.deviceEpoch,
      bundleSerial: verifiedBundle.bundleSerial,
      namespace: KeyTrustNamespace.v2,
    );
  }

  /// Menyematkan pin wajib-terotentikasi sesudah bundle DAN SDP peer terverifikasi.
  Future<void> pinPeerCallAuth({
    required String ownerUserId,
    required String peerUserId,
  }) =>
      _keyTrustService.pinCallAuthStrict(
        ownerUserId: ownerUserId,
        peerUserId: peerUserId,
        namespace: KeyTrustNamespace.v2,
      );

  /// Menandatangani payload kanonis SDP panggilan v2 (`mekaar-v2-call-sdp-v2`).
  Future<List<int>> signCallSdpV2Envelope({
    required CallSdpV2CanonicalInput payload,
  }) =>
      _bridge.signCallSdpV2(
        handleId: _requireHandle,
        payload: payload,
      );

  /// Memverifikasi tanda tangan Ed25519 strict atas payload kanonis SDP panggilan v2.
  Future<bool> verifyCallSdpV2Envelope({
    required CallSdpV2CanonicalInput payload,
    required List<int> signature,
  }) =>
      _bridge.verifyCallSdpV2(
        payload: payload,
        signature: signature,
      );

  /// Bootstrap koeksistensi sesi Protokol v2:
  /// - Bila feature flag nonaktif (`false`), langsung *no-op* tanpa dampak ke v1.
  /// - Bila aktif, membuka engine Rust, refill prekey bila perlu, dan menguras
  ///   pesan `v2_staging` yang tertunda akibat crash sebelumnya.
  Future<({bool enabled, bool refilledPrekeys, int pendingStagedDrained})>
      bootstrapSession({
    required String userId,
    required String dbPath,
    required String deviceId,
    required int deviceEpoch,
    Future<void> Function(PendingStagedEntry entry)? onPendingStaged,
    int? generation,
  }) async {
    if (!isEnabled) {
      return (
        enabled: false,
        refilledPrekeys: false,
        pendingStagedDrained: 0,
      );
    }
    // Pemanggil langsung basi user lama sesudah ganti akun tidak
    // mengikat sesi kembali atau mengklaim job yang menggugurkan
    // state akun aktif (C4). Jalur bergenerasi sudah divalidasi
    // pemilik jobnya; bind-nya user yang sama.
    if (generation == null &&
        _sessionUserId != null &&
        _sessionUserId != userId.trim() &&
        !_isSessionEligible(userId)) {
      return (
        enabled: true,
        refilledPrekeys: false,
        pendingStagedDrained: 0,
      );
    }
    bindActiveSessionUser(userId);
    if (generation == null) {
      // Pemanggil langsung juga wajib memiliki job: `running` tidak
      // pernah dipasang tanpa pemilik yang menyelesaikannya (C1).
      final claimed = _claimBootstrapJob(userId);
      try {
        return await bootstrapSession(
          userId: userId,
          dbPath: dbPath,
          deviceId: deviceId,
          deviceEpoch: deviceEpoch,
          onPendingStaged: onPendingStaged,
          generation: claimed.job.generation,
        );
      } finally {
        _finishBootstrapJob(claimed.job);
      }
    }
    final gen = generation;
    _setBootstrapState(gen, const ProtocolV2BootstrapState.running());
    final sw = Stopwatch()..start();
    var activePhase = 'local';
    try {
      if (await _shouldSkipForCleanSlate(userId)) {
        _setBootstrapState(gen, const ProtocolV2BootstrapState.idle());
        return (
          enabled: true,
          refilledPrekeys: false,
          pendingStagedDrained: 0,
        );
      }
      if (!_isSessionEligible(userId)) {
        _settleBootstrapExit(
          gen,
          userId,
          rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
        return (
          enabled: true,
          refilledPrekeys: false,
          pendingStagedDrained: 0,
        );
      }
      _lastBootstrapArgs = (
        userId: userId,
        dbPath: dbPath,
        deviceId: deviceId,
        deviceEpoch: deviceEpoch,
        onPendingStaged: onPendingStaged,
      );
      await _ensureInitializedBounded(
        userId: userId,
        dbPath: dbPath,
        generation: gen,
      );
      if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
        _settleBootstrapExit(
          gen,
          userId,
          rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
        return (
          enabled: true,
          refilledPrekeys: false,
          pendingStagedDrained: 0,
        );
      }
      activePhase = 'network';
      var refilled = false;
      var selfHealedMissingHandle = false;
      while (true) {
        try {
          refilled = await publishAndRefillPrekeys(
            deviceId: deviceId,
            deviceEpoch: deviceEpoch,
          ).timeout(_networkPhaseTimeout);
          if (gen == _bootstrapGeneration) {
            _needsNetworkPublishSync = false;
          }
          break;
        } catch (netErr) {
          if (gen != _bootstrapGeneration) {
            return (
              enabled: true,
              refilledPrekeys: false,
              pendingStagedDrained: 0,
            );
          }
          if (isMissingHandleError(netErr)) {
            if (selfHealedMissingHandle) {
              // Handle hilang lagi sesudah satu self-heal: jujur gagal,
              // jangan klaim ready di atas handle basi.
              await _closeEngineOnly();
              throw const ProtocolV2BootstrapException(
                ProtocolV2BootstrapFailureCode.rustInit,
              );
            }
            selfHealedMissingHandle = true;
            await _closeEngineOnly();
            if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
              _settleBootstrapExit(
                gen,
                userId,
                rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
              );
              return (
                enabled: true,
                refilledPrekeys: false,
                pendingStagedDrained: 0,
              );
            }
            await _ensureInitializedBounded(
              userId: userId,
              dbPath: dbPath,
              generation: gen,
            );
            continue;
          }
          // R1: engine lokal terbuka untuk user aktif -> ready + pending.
          if (_handleId != null && _activeUserId == userId) {
            _needsNetworkPublishSync = true;
            _logger.w(
              'ProtocolV2Service.bootstrapSession publish tertunda (offline-ready)',
            );
            break;
          }
          rethrow;
        }
      }
      if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
        _settleBootstrapExit(
          gen,
          userId,
          rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
        return (
          enabled: true,
          refilledPrekeys: refilled,
          pendingStagedDrained: 0,
        );
      }
      var drained = 0;
      if (onPendingStaged != null) {
        final pending = await listPendingStaged().timeout(_localPhaseTimeout);
        // Drain berbatas entri per putaran (C2): antrean staged besar
        // tidak menyandera bootstrap; sisa tetap di staging untuk
        // putaran berikutnya. Entri milik akun lain tidak disentuh.
        for (final entry in pending
            .where((e) => e.accountId == userId)
            .take(maxStagedDrainEntriesPerRound)) {
          if (gen != _bootstrapGeneration || !_isSessionEligible(userId)) {
            break;
          }
          // Drain staged berbatas waktu per entri (C4): handler yang
          // menggantung tidak menyandera bootstrap/state `running`.
          await onPendingStaged(entry).timeout(_localPhaseTimeout);
          drained++;
        }
      }
      if (gen == _bootstrapGeneration && !_isSessionEligible(userId)) {
        _settleBootstrapExit(
          gen,
          userId,
          rejectionCode: ProtocolV2BootstrapFailureCode.sessionNotEligible,
        );
        return (
          enabled: true,
          refilledPrekeys: refilled,
          pendingStagedDrained: drained,
        );
      }
      if (!isEngineReadyFor(userId)) {
        // Engine bukan milik user ini: jangan klaim ready (C4).
        if (_handleId != null) _quarantineEngineSync();
        _setBootstrapState(
          gen,
          const ProtocolV2BootstrapState.failed(
            'Sesi belum siap',
            code: ProtocolV2BootstrapFailureCode.sessionNotEligible,
          ),
        );
        return (
          enabled: true,
          refilledPrekeys: refilled,
          pendingStagedDrained: drained,
        );
      }
      _setBootstrapState(gen, const ProtocolV2BootstrapState.ready());
      return (
        enabled: true,
        refilledPrekeys: refilled,
        pendingStagedDrained: drained,
      );
    } catch (e) {
      _classifyAndEmitBootstrapFailure(
        gen,
        userId,
        e,
        phase: activePhase,
        latencyMs: sw.elapsedMilliseconds,
      );
      if (_handleId != null && _activeUserId == userId) {
        return (
          enabled: true,
          refilledPrekeys: false,
          pendingStagedDrained: 0,
        );
      }
      rethrow;
    }
  }
}
