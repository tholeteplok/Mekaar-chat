import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/utils/call_e2ee_helper.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/protocol_v2_service.dart';

/// Mode otentikasi panggilan Gelombang 4.
enum CallAuthMode {
  authenticatedV2,
  legacyUnauthenticated,
  blocked,
}

/// Hasil pembacaan `chat_rooms.encryption_version`.
enum CallRoomEncryptionLookup {
  provedLegacyV1,
  provedV2OrHigher,
  lookupFailed,
}

/// Status trust identitas v2 lawan bicara untuk keputusan panggilan.
enum CallPeerIdentityTrustState {
  verified,
  unverifiedTofu,
  changedFromUnverified,
  changedFromVerifiedOrFrozen,
  unavailable,
}

/// Masukan eksplisit matriks keputusan mode panggilan (nol boolean kabur).
class CallModeDecisionInput {
  final bool flagEnabled;
  final CallRoomEncryptionLookup roomEncryption;
  final PeerBundleLookupStatus bundleStatus;
  final CallPeerIdentityTrustState trustState;
  final bool isPeerCallAuthPinned;
  final bool localEngineReady;
  final bool localIdentityMatchesBundle;
  final bool receivedAuthEnvelopePresent;
  final bool trustStorageFailed;

  const CallModeDecisionInput({
    required this.flagEnabled,
    required this.roomEncryption,
    required this.bundleStatus,
    required this.trustState,
    required this.isPeerCallAuthPinned,
    required this.localEngineReady,
    required this.localIdentityMatchesBundle,
    this.receivedAuthEnvelopePresent = false,
    this.trustStorageFailed = false,
  });
}

class CallModeDecisionResult {
  final CallAuthMode mode;
  final String? userMessage;
  final bool retryable;
  final CallPeerIdentityTrustState identityTrustState;
  final bool showKeyChangeWarning;

  const CallModeDecisionResult({
    required this.mode,
    this.userMessage,
    this.retryable = false,
    this.identityTrustState = CallPeerIdentityTrustState.unavailable,
    this.showKeyChangeWarning = false,
  });
}

/// Matriks keputusan mode panggilan murni sesuai Aturan 1–8 Brief Gelombang 4.
CallModeDecisionResult decideInitialCallAuthMode(CallModeDecisionInput input) {
  final requiresStrictV2 =
      input.roomEncryption == CallRoomEncryptionLookup.provedV2OrHigher ||
      input.isPeerCallAuthPinned ||
      input.receivedAuthEnvelopePresent;

  // Aturan 4: gagal baca room atau gagal storage trust bukan bukti peer legacy.
  if (input.roomEncryption == CallRoomEncryptionLookup.lookupFailed ||
      input.trustStorageFailed) {
    return const CallModeDecisionResult(
      mode: CallAuthMode.blocked,
      userMessage: 'Status keamanan panggilan tidak dapat diperiksa. Coba lagi.',
      retryable: true,
    );
  }

  // Aturan 1 & 2 & 7: room v2+, peer ter-pin, atau envelope hadir menuntut v2 penuh.
  if (requiresStrictV2) {
    if (!input.flagEnabled ||
        !input.localEngineReady ||
        !input.localIdentityMatchesBundle) {
      return const CallModeDecisionResult(
        mode: CallAuthMode.blocked,
        userMessage: 'Panggilan ini memerlukan Protokol v2 atau versi aplikasi yang lebih baru.',
      );
    }
    if (input.bundleStatus == PeerBundleLookupStatus.networkError) {
      return const CallModeDecisionResult(
        mode: CallAuthMode.blocked,
        userMessage: 'Identitas panggilan tidak dapat diambil. Periksa koneksi dan coba lagi.',
        retryable: true,
      );
    }
    if (input.bundleStatus != PeerBundleLookupStatus.found) {
      return const CallModeDecisionResult(
        mode: CallAuthMode.blocked,
        userMessage: 'Panggilan tidak dapat diverifikasi.',
      );
    }
    if (input.trustState ==
            CallPeerIdentityTrustState.changedFromVerifiedOrFrozen ||
        input.trustState == CallPeerIdentityTrustState.unavailable) {
      return const CallModeDecisionResult(
        mode: CallAuthMode.blocked,
        userMessage: 'Identitas keamanan lawan bicara berubah atau belum dapat diverifikasi.',
      );
    }
    return CallModeDecisionResult(
      mode: CallAuthMode.authenticatedV2,
      identityTrustState: input.trustState,
      showKeyChangeWarning:
          input.trustState == CallPeerIdentityTrustState.changedFromUnverified,
    );
  }

  // Aturan 6: flag mati + room terbukti v1 + tidak ada pin + tidak ada envelope.
  if (!input.flagEnabled) {
    return const CallModeDecisionResult(
      mode: CallAuthMode.legacyUnauthenticated,
      identityTrustState: CallPeerIdentityTrustState.unavailable,
    );
  }

  // Aturan 4 (saat flag hidup): error jaringan/server atau bundle rusak = blocked.
  if (input.bundleStatus == PeerBundleLookupStatus.networkError) {
    return const CallModeDecisionResult(
      mode: CallAuthMode.blocked,
      userMessage: 'Identitas panggilan tidak dapat diambil. Periksa koneksi dan coba lagi.',
      retryable: true,
    );
  }
  if (input.bundleStatus == PeerBundleLookupStatus.malformed) {
    return const CallModeDecisionResult(
      mode: CallAuthMode.blocked,
      userMessage: 'Panggilan tidak dapat diverifikasi.',
    );
  }

  // Aturan 5: room v1 tanpa pin + peer terbukti tidak punya bundle v2 -> legacy jujur.
  if (input.bundleStatus == PeerBundleLookupStatus.notFound) {
    return const CallModeDecisionResult(
      mode: CallAuthMode.legacyUnauthenticated,
      identityTrustState: CallPeerIdentityTrustState.unavailable,
    );
  }

  // Aturan 3 & 8: flag hidup + bundle valid.
  if (!input.localEngineReady || !input.localIdentityMatchesBundle) {
    return const CallModeDecisionResult(
      mode: CallAuthMode.blocked,
      userMessage: 'Kunci keamanan perangkat belum siap. Coba lagi sebentar.',
      retryable: true,
    );
  }
  if (input.trustState ==
          CallPeerIdentityTrustState.changedFromVerifiedOrFrozen ||
      input.trustState == CallPeerIdentityTrustState.unavailable) {
    return const CallModeDecisionResult(
      mode: CallAuthMode.blocked,
      userMessage: 'Identitas keamanan lawan bicara berubah atau belum dapat diverifikasi.',
    );
  }

  return CallModeDecisionResult(
    mode: CallAuthMode.authenticatedV2,
    identityTrustState: input.trustState,
    showKeyChangeWarning:
        input.trustState == CallPeerIdentityTrustState.changedFromUnverified,
  );
}

/// Envelope `data.auth` SDP panggilan v2 sesuai format wire terkunci Gelombang 4.
class CallSdpAuthEnvelope {
  final int v;
  final String kind;
  final String senderId;
  final String receiverId;
  final String roomId;
  final String callId;
  final String callType;
  final String role;
  final int sdpSeq;
  final String sdpSha256B64;
  final List<String> fingerprintsHex64;
  final String identityEd25519B64;
  final int bundleEpoch;
  final int bundleSerial;
  final String signatureB64;

  const CallSdpAuthEnvelope({
    this.v = 2,
    this.kind = 'v2',
    required this.senderId,
    required this.receiverId,
    required this.roomId,
    required this.callId,
    required this.callType,
    required this.role,
    required this.sdpSeq,
    required this.sdpSha256B64,
    required this.fingerprintsHex64,
    required this.identityEd25519B64,
    required this.bundleEpoch,
    required this.bundleSerial,
    required this.signatureB64,
  });

  Map<String, dynamic> toJson() => <String, dynamic>{
        'v': v,
        'kind': kind,
        'sender_id': senderId,
        'receiver_id': receiverId,
        'room_id': roomId,
        'call_id': callId,
        'call_type': callType,
        'role': role,
        'sdp_seq': sdpSeq,
        'sdp_sha256': sdpSha256B64,
        'fingerprints': fingerprintsHex64,
        'identity_ed25519': identityEd25519B64,
        'bundle_epoch': bundleEpoch,
        'bundle_serial': bundleSerial,
        'signature': signatureB64,
      };

  static const Set<String> _allowedEnvelopeKeys = <String>{
    'v',
    'kind',
    'sender_id',
    'receiver_id',
    'room_id',
    'call_id',
    'call_type',
    'role',
    'sdp_seq',
    'sdp_sha256',
    'fingerprints',
    'identity_ed25519',
    'bundle_epoch',
    'bundle_serial',
    'signature',
  };

  static CallSdpAuthEnvelope? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    if (map.keys.any((k) => !_allowedEnvelopeKeys.contains(k))) {
      return null;
    }
    final v = map['v'];
    final kind = map['kind'];
    final senderId = map['sender_id'];
    final receiverId = map['receiver_id'];
    final roomId = map['room_id'];
    final callId = map['call_id'];
    final callType = map['call_type'];
    final role = map['role'];
    final sdpSeq = map['sdp_seq'];
    final sdpSha256B64 = map['sdp_sha256'];
    final rawFps = map['fingerprints'];
    final identityEd25519B64 = map['identity_ed25519'];
    final bundleEpoch = map['bundle_epoch'];
    final bundleSerial = map['bundle_serial'];
    final signatureB64 = map['signature'];

    if (v != 2 || kind != 'v2') return null;
    for (final s in [senderId, receiverId, roomId, callId]) {
      if (s is! String || s.trim().isEmpty || s.length > 128) return null;
    }
    if (callType != 'voice' && callType != 'video') return null;
    if (role != 'offer' && role != 'answer') return null;
    if (sdpSeq is! int || sdpSeq < 0) return null;
    if (bundleEpoch is! int || bundleEpoch < 1) return null;
    if (bundleSerial is! int || bundleSerial < 1) return null;
    if (sdpSha256B64 is! String ||
        CallE2eeHelper.decodeCanonicalBase64(sdpSha256B64, expectedLength: 32) ==
            null) {
      return null;
    }
    if (identityEd25519B64 is! String ||
        CallE2eeHelper.decodeCanonicalBase64(
              identityEd25519B64,
              expectedLength: 32,
            ) ==
            null) {
      return null;
    }
    if (signatureB64 is! String ||
        CallE2eeHelper.decodeCanonicalBase64(signatureB64, expectedLength: 64) ==
            null) {
      return null;
    }
    if (rawFps is! List ||
        rawFps.isEmpty ||
        rawFps.length > CallE2eeHelper.maxCanonicalFingerprints) {
      return null;
    }
    final fps = <String>[];
    for (final item in rawFps) {
      if (item is! String || CallE2eeHelper.hex64ToBytes(item) == null) {
        return null;
      }
      fps.add(item);
    }
    // Pastikan unik dan terurut naik.
    for (int i = 1; i < fps.length; i++) {
      if (fps[i - 1].compareTo(fps[i]) >= 0) return null;
    }

    return CallSdpAuthEnvelope(
      senderId: senderId as String,
      receiverId: receiverId as String,
      roomId: roomId as String,
      callId: callId as String,
      callType: callType as String,
      role: role as String,
      sdpSeq: sdpSeq,
      sdpSha256B64: sdpSha256B64,
      fingerprintsHex64: fps,
      identityEd25519B64: identityEd25519B64,
      bundleEpoch: bundleEpoch,
      bundleSerial: bundleSerial,
      signatureB64: signatureB64,
    );
  }

  /// Membuat masukan kanonis untuk penandatanganan/verifikasi Rust.
  CallSdpV2CanonicalInput? toCanonicalInput() {
    final hashBytes = CallE2eeHelper.decodeCanonicalBase64(
      sdpSha256B64,
      expectedLength: 32,
    );
    final edBytes = CallE2eeHelper.decodeCanonicalBase64(
      identityEd25519B64,
      expectedLength: 32,
    );
    if (hashBytes == null || edBytes == null) return null;
    final fpBytes = <List<int>>[];
    for (final hex in fingerprintsHex64) {
      final raw = CallE2eeHelper.hex64ToBytes(hex);
      if (raw == null) return null;
      fpBytes.add(raw);
    }
    return CallSdpV2CanonicalInput(
      senderId: senderId,
      receiverId: receiverId,
      roomId: roomId,
      callId: callId,
      callType: callType,
      role: role == 'offer' ? 1 : 2,
      sdpSeq: sdpSeq,
      bundleEpoch: bundleEpoch,
      bundleSerial: bundleSerial,
      sdpSha256: hashBytes,
      fingerprints: fpBytes,
      identityEd25519: edBytes,
    );
  }
}

enum SdpVerifyOutcome {
  verifiedNew,
  verifiedDuplicate,
  rejected,
  downgradeToLegacyAllowed,
}

class SdpVerifyResult {
  final SdpVerifyOutcome outcome;
  final List<String> fingerprintsHex64;
  final CallSdpAuthEnvelope? envelope;
  final String? error;

  const SdpVerifyResult({
    required this.outcome,
    this.fingerprintsHex64 = const <String>[],
    this.envelope,
    this.error,
  });
}

/// Koordinator penandatanganan & verifikasi SDP terotentikasi per sesi panggilan.
class CallAuthSessionCoordinator {
  CallAuthMode mode;
  final String myUserId;
  final String peerUserId;
  final String roomId;
  final String callId;
  final String callType;
  final bool allowFirstContactLegacyFallback;
  final CallPeerIdentityTrustState identityTrustState;
  final bool showKeyChangeWarning;

  final LocalCallAuthIdentity? localIdentity;
  final V2VerifiedCallBundle? peerBundle;

  final Future<List<int>> Function(CallSdpV2CanonicalInput payload)? signFn;
  final Future<bool> Function(
    CallSdpV2CanonicalInput payload,
    List<int> signature,
  )? verifyFn;
  final Future<void> Function()? onPinCallAuth;

  int _nextOutgoingSeq = 0;
  int? _lastRemoteAcceptedSeq;
  String? _lastRemoteAcceptedSdp;
  String? _lastRemoteAcceptedAuthJson;

  List<String>? localVerifiedFingerprints;
  List<String>? remoteVerifiedFingerprints;
  List<String>? legacyLocalFingerprints;
  List<String>? legacyRemoteFingerprints;
  bool _localSdpSigned = false;
  bool _localSdpSent = false;
  bool _remoteSdpVerified = false;
  bool _pinned = false;
  bool _seenAuthEnvelope = false;

  bool get hasSeenAuthEnvelope =>
      _seenAuthEnvelope || CallAuthEnvelopeRegistry.hasSeen(callId);

  void markLocalSdpSent() {
    if (_localSdpSigned) {
      _localSdpSent = true;
    }
  }

  void recordLegacyLocalSdp(String? sdp) {
    final fps = CallE2eeHelper.extractCanonicalSha256FingerprintsFromSdp(sdp);
    if (fps != null && fps.isNotEmpty) {
      legacyLocalFingerprints = fps;
    }
  }

  void recordLegacyRemoteSdp(String? sdp) {
    final fps = CallE2eeHelper.extractCanonicalSha256FingerprintsFromSdp(sdp);
    if (fps != null && fps.isNotEmpty) {
      legacyRemoteFingerprints = fps;
    }
  }

  CallAuthSessionCoordinator({
    required this.mode,
    required this.myUserId,
    required this.peerUserId,
    required this.roomId,
    required this.callId,
    required this.callType,
    this.allowFirstContactLegacyFallback = false,
    this.identityTrustState = CallPeerIdentityTrustState.unavailable,
    this.showKeyChangeWarning = false,
    this.localIdentity,
    this.peerBundle,
    this.signFn,
    this.verifyFn,
    this.onPinCallAuth,
    bool initialSeenAuthEnvelope = false,
  }) : _seenAuthEnvelope =
            initialSeenAuthEnvelope || CallAuthEnvelopeRegistry.hasSeen(callId) {
    if (initialSeenAuthEnvelope) {
      CallAuthEnvelopeRegistry.markSeen(callId);
    }
  }

  bool get bothSdpsVerified =>
      mode == CallAuthMode.authenticatedV2 &&
      _localSdpSigned &&
      _localSdpSent &&
      _remoteSdpVerified &&
      localVerifiedFingerprints != null &&
      remoteVerifiedFingerprints != null;

  /// Menandatangani SDP lokal baru (meningkatkan `sdp_seq` secara monoton).
  /// Jangan dipanggil untuk retransmisi — pakai ulang envelope cache yang sama persis.
  Future<Map<String, dynamic>?> signOutgoingSdp({
    required String sdp,
    required String role,
  }) async {
    if (mode == CallAuthMode.blocked) {
      return null;
    }
    if (mode != CallAuthMode.authenticatedV2) {
      recordLegacyLocalSdp(sdp);
      return <String, dynamic>{'sdp': sdp, 'type': role};
    }
    final local = localIdentity;
    final signer = signFn;
    if (local == null || signer == null) return null;
    if (role != 'offer' && role != 'answer') return null;

    final fps = CallE2eeHelper.extractCanonicalSha256FingerprintsFromSdp(sdp);
    if (fps == null || fps.isEmpty) return null;
    final sdpHash = CallE2eeHelper.computeSdpSha256Bytes(sdp);

    // Reservasi sequence secara sinkron sebelum await agar dua penandatanganan
    // konkuren selalu memperoleh seq unik monoton mulai dari 0.
    final seq = _nextOutgoingSeq++;
    final envelope = CallSdpAuthEnvelope(
      senderId: myUserId,
      receiverId: peerUserId,
      roomId: roomId,
      callId: callId,
      callType: callType,
      role: role,
      sdpSeq: seq,
      sdpSha256B64: base64Encode(sdpHash),
      fingerprintsHex64: fps,
      identityEd25519B64: base64Encode(local.ed25519),
      bundleEpoch: local.bundleEpoch,
      bundleSerial: local.bundleSerial,
      signatureB64: base64Encode(List<int>.filled(64, 0)),
    );
    final canonical = envelope.toCanonicalInput();
    if (canonical == null) return null;

    final sigBytes = await signer(canonical);
    if (sigBytes.length != 64) return null;

    final signedEnvelope = CallSdpAuthEnvelope(
      senderId: envelope.senderId,
      receiverId: envelope.receiverId,
      roomId: envelope.roomId,
      callId: envelope.callId,
      callType: envelope.callType,
      role: envelope.role,
      sdpSeq: envelope.sdpSeq,
      sdpSha256B64: envelope.sdpSha256B64,
      fingerprintsHex64: envelope.fingerprintsHex64,
      identityEd25519B64: envelope.identityEd25519B64,
      bundleEpoch: envelope.bundleEpoch,
      bundleSerial: envelope.bundleSerial,
      signatureB64: base64Encode(sigBytes),
    );

    localVerifiedFingerprints = fps;
    _localSdpSigned = true;

    return <String, dynamic>{
      'sdp': sdp,
      'type': role,
      'auth': signedEnvelope.toJson(),
    };
  }

  /// Memverifikasi SDP masuk sebelum `setRemoteDescription` & flush kandidat.
  Future<SdpVerifyResult> verifyIncomingSdp({
    required String signalSenderId,
    required Map<String, dynamic> data,
    required String expectedRole,
  }) async {
    final sdp = data['sdp'];
    final type = data['type'];
    if (sdp is! String ||
        type is! String ||
        type != expectedRole ||
        sdp.trim().isEmpty) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Bentuk SDP atau role tidak cocok',
      );
    }

    final rawAuth = data['auth'];
    if (mode == CallAuthMode.legacyUnauthenticated) {
      if (rawAuth != null) {
        // Envelope hadir pada mode legacy => catat agar tidak turun legacy lagi.
        CallAuthEnvelopeRegistry.markSeen(callId);
        return const SdpVerifyResult(
          outcome: SdpVerifyOutcome.rejected,
          error: 'Envelope otentikasi tak terduga',
        );
      }
      final fps = CallE2eeHelper.extractCanonicalSha256FingerprintsFromSdp(sdp) ??
          const <String>[];
      return SdpVerifyResult(
        outcome: SdpVerifyOutcome.verifiedNew,
        fingerprintsHex64: fps,
      );
    }

    if (mode == CallAuthMode.blocked) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Mode panggilan diblokir',
      );
    }

    // Mode authenticatedV2:
    if (rawAuth != null) {
      _seenAuthEnvelope = true;
      CallAuthEnvelopeRegistry.markSeen(callId);
    }
    if (rawAuth == null) {
      if (_seenAuthEnvelope || CallAuthEnvelopeRegistry.hasSeen(callId)) {
        return const SdpVerifyResult(
          outcome: SdpVerifyOutcome.rejected,
          error: 'SDP polos setelah envelope terotentikasi terlihat ditolak',
        );
      }
      if (allowFirstContactLegacyFallback && !_remoteSdpVerified) {
        final fps =
            CallE2eeHelper.extractCanonicalSha256FingerprintsFromSdp(sdp) ??
                const <String>[];
        return SdpVerifyResult(
          outcome: SdpVerifyOutcome.downgradeToLegacyAllowed,
          fingerprintsHex64: fps,
        );
      }
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'SDP tanpa otentikasi v2 ditolak',
      );
    }

    final env = CallSdpAuthEnvelope.tryParse(rawAuth);
    if (env == null) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Envelope SDP v2 rusak',
      );
    }

    final bundle = peerBundle;
    final verifier = verifyFn;
    if (bundle == null || verifier == null) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Bundle atau verifier peer tidak tersedia',
      );
    }

    if (signalSenderId != env.senderId ||
        env.senderId != peerUserId ||
        env.receiverId != myUserId ||
        env.roomId != roomId ||
        env.callId != callId ||
        env.callType != callType ||
        env.role != expectedRole) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Konteks sesi envelope tidak cocok',
      );
    }

    if (env.bundleEpoch != bundle.deviceEpoch ||
        env.bundleSerial != bundle.bundleSerial ||
        env.identityEd25519B64 != base64Encode(bundle.ed25519)) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Identitas/epoch/serial berubah di tengah panggilan',
      );
    }

    final extractedFps =
        CallE2eeHelper.extractCanonicalSha256FingerprintsFromSdp(sdp);
    if (extractedFps == null ||
        !listEquals(extractedFps, env.fingerprintsHex64)) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Fingerprint SDP tidak cocok dengan envelope',
      );
    }

    final expectedHashB64 =
        base64Encode(CallE2eeHelper.computeSdpSha256Bytes(sdp));
    if (env.sdpSha256B64 != expectedHashB64) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Hash SHA-256 SDP tidak cocok',
      );
    }

    // Cek replay/duplikat sequence sebelum verifikasi mahal.
    final authJson = jsonEncode(env.toJson());
    if (_lastRemoteAcceptedSeq != null) {
      if (env.sdpSeq < _lastRemoteAcceptedSeq!) {
        return const SdpVerifyResult(
          outcome: SdpVerifyOutcome.rejected,
          error: 'sdp_seq lebih lama ditolak',
        );
      }
      if (env.sdpSeq == _lastRemoteAcceptedSeq!) {
        if (sdp == _lastRemoteAcceptedSdp &&
            authJson == _lastRemoteAcceptedAuthJson) {
          return SdpVerifyResult(
            outcome: SdpVerifyOutcome.verifiedDuplicate,
            fingerprintsHex64: extractedFps,
            envelope: env,
          );
        }
        return const SdpVerifyResult(
          outcome: SdpVerifyOutcome.rejected,
          error: 'Replay sdp_seq sama dengan payload berbeda ditolak',
        );
      }
    }

    final canonical = env.toCanonicalInput();
    final sigBytes = CallE2eeHelper.decodeCanonicalBase64(
      env.signatureB64,
      expectedLength: 64,
    );
    if (canonical == null || sigBytes == null) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Bytes kanonis atau tanda tangan tidak valid',
      );
    }

    final ok = await verifier(canonical, sigBytes);
    if (!ok) {
      return const SdpVerifyResult(
        outcome: SdpVerifyOutcome.rejected,
        error: 'Tanda tangan Ed25519 SDP tidak valid',
      );
    }

    return SdpVerifyResult(
      outcome: SdpVerifyOutcome.verifiedNew,
      fingerprintsHex64: extractedFps,
      envelope: env,
    );
  }

  /// Mencatat SDP remote terverifikasi HANYA sesudah `setRemoteDescription` sukses.
  Future<void> markRemoteSdpApplied({
    required String sdp,
    required SdpVerifyResult verifyResult,
  }) async {
    if (verifyResult.outcome == SdpVerifyOutcome.downgradeToLegacyAllowed) {
      mode = CallAuthMode.legacyUnauthenticated;
      legacyRemoteFingerprints = verifyResult.fingerprintsHex64;
      remoteVerifiedFingerprints = verifyResult.fingerprintsHex64;
      return;
    }
    final env = verifyResult.envelope;
    final prevRemoteFps = remoteVerifiedFingerprints;
    remoteVerifiedFingerprints = verifyResult.fingerprintsHex64;
    if (mode == CallAuthMode.legacyUnauthenticated) {
      legacyRemoteFingerprints = verifyResult.fingerprintsHex64;
      return;
    }
    if (mode == CallAuthMode.authenticatedV2 && env != null) {
      final prevSeq = _lastRemoteAcceptedSeq;
      final prevSdp = _lastRemoteAcceptedSdp;
      final prevAuthJson = _lastRemoteAcceptedAuthJson;
      final prevVerified = _remoteSdpVerified;
      _lastRemoteAcceptedSeq = env.sdpSeq;
      _lastRemoteAcceptedSdp = sdp;
      _lastRemoteAcceptedAuthJson = jsonEncode(env.toJson());
      _remoteSdpVerified = true;
      if (!_pinned && onPinCallAuth != null) {
        try {
          await onPinCallAuth!();
          _pinned = true;
        } catch (_) {
          // Rollback agar retransmisi offer yang sama tidak menggantung & gagal tertutup.
          _lastRemoteAcceptedSeq = prevSeq;
          _lastRemoteAcceptedSdp = prevSdp;
          _lastRemoteAcceptedAuthJson = prevAuthJson;
          _remoteSdpVerified = prevVerified;
          remoteVerifiedFingerprints = prevRemoteFps;
          rethrow;
        }
      }
    }
  }
}

/// Hasil bootstrap keputusan mode panggilan produksi.
class CallAuthBootstrapResult {
  final CallModeDecisionResult decision;
  final CallAuthSessionCoordinator coordinator;

  const CallAuthBootstrapResult({
    required this.decision,
    required this.coordinator,
  });
}

/// Helper produksi terpusat untuk menentukan mode panggilan dan membangun
/// [CallAuthSessionCoordinator] non-null sebelum offer/answer/`joined`/`answered`.
class CallAuthBootstrap {
  CallAuthBootstrap._();

  static Future<CallAuthBootstrapResult> evaluateForCall({
    required String myUserId,
    required String peerUserId,
    required String roomId,
    required String callId,
    required String callType,
    required ProtocolV2Service v2Service,
    required E2eeKeyTrustService trustService,
    required Future<CallRoomEncryptionLookup> Function(String roomId)
        lookupRoomEncryption,
    bool receivedAuthEnvelopePresent = false,
  }) async {
    final roomEncryption = await lookupRoomEncryption(roomId);

    var trustStorageFailed = false;
    var isPinned = false;
    try {
      final record = await trustService.readRecordStrict(
        ownerUserId: myUserId,
        peerUserId: peerUserId,
        namespace: KeyTrustNamespace.v2,
      );
      isPinned = record?.callAuthPinned ?? false;
    } catch (_) {
      trustStorageFailed = true;
    }

    final needsV2Check = !trustStorageFailed &&
        (v2Service.isEnabled ||
            roomEncryption == CallRoomEncryptionLookup.provedV2OrHigher ||
            isPinned ||
            receivedAuthEnvelopePresent);

    var bundleStatus = PeerBundleLookupStatus.notFound;
    var trustState = CallPeerIdentityTrustState.unavailable;
    V2VerifiedCallBundle? verifiedPeerBundle;
    LocalCallAuthIdentity? localIdentity;
    var localEngineReady = false;
    var localIdentityMatchesBundle = false;

    if (needsV2Check) {
      final peerResult = await v2Service.verifyPeerBundleForCall(
        ownerUserId: myUserId,
        peerUserId: peerUserId,
      );
      bundleStatus = peerResult.bundleStatus;
      isPinned = isPinned || peerResult.isCallAuthPinned;
      verifiedPeerBundle = peerResult.verifiedBundle;
      final eval = peerResult.trustEvaluation;
      trustStorageFailed = trustStorageFailed || peerResult.trustStorageFailed;
      if (peerResult.isFrozen) {
        trustState = CallPeerIdentityTrustState.changedFromVerifiedOrFrozen;
      } else if (eval == null) {
        trustState = CallPeerIdentityTrustState.unavailable;
      } else if (eval.status == PeerKeyTrustStatus.changedFromVerified) {
        trustState = CallPeerIdentityTrustState.changedFromVerifiedOrFrozen;
      } else if (eval.status == PeerKeyTrustStatus.changedFromUnverified) {
        trustState = CallPeerIdentityTrustState.changedFromUnverified;
      } else if (eval.status == PeerKeyTrustStatus.verified) {
        trustState = CallPeerIdentityTrustState.verified;
      } else {
        trustState = CallPeerIdentityTrustState.unverifiedTofu;
      }

      localIdentity = await v2Service.getLocalCallAuthIdentity(
        expectedUserId: myUserId,
      );
      localEngineReady = localIdentity != null;
      localIdentityMatchesBundle = localIdentity != null;
    }

    if (receivedAuthEnvelopePresent) {
      CallAuthEnvelopeRegistry.markSeen(callId);
    }
    final effectiveSeenEnvelope =
        receivedAuthEnvelopePresent || CallAuthEnvelopeRegistry.hasSeen(callId);

    final decision = decideInitialCallAuthMode(
      CallModeDecisionInput(
        flagEnabled: v2Service.isEnabled,
        roomEncryption: roomEncryption,
        bundleStatus: bundleStatus,
        trustState: trustState,
        isPeerCallAuthPinned: isPinned,
        localEngineReady: localEngineReady,
        localIdentityMatchesBundle: localIdentityMatchesBundle,
        receivedAuthEnvelopePresent: effectiveSeenEnvelope,
        trustStorageFailed: trustStorageFailed,
      ),
    );

    final allowFirstContactFallback =
        roomEncryption == CallRoomEncryptionLookup.provedLegacyV1 &&
            !isPinned &&
            !effectiveSeenEnvelope;

    final coordinator = CallAuthSessionCoordinator(
      mode: decision.mode,
      myUserId: myUserId,
      peerUserId: peerUserId,
      roomId: roomId,
      callId: callId,
      callType: callType,
      allowFirstContactLegacyFallback: allowFirstContactFallback,
      identityTrustState: decision.identityTrustState,
      showKeyChangeWarning: decision.showKeyChangeWarning,
      localIdentity: localIdentity,
      peerBundle: verifiedPeerBundle,
      initialSeenAuthEnvelope: effectiveSeenEnvelope,
      signFn: (payload) => v2Service.signCallSdpV2Envelope(payload: payload),
      verifyFn: (payload, sig) => v2Service.verifyCallSdpV2Envelope(
        payload: payload,
        signature: sig,
      ),
      onPinCallAuth: verifiedPeerBundle == null
          ? null
          : () => v2Service.commitVerifiedCallPeerTrustAndPin(
                ownerUserId: myUserId,
                peerUserId: peerUserId,
                verifiedBundle: verifiedPeerBundle!,
              ),
    );

    return CallAuthBootstrapResult(
      decision: decision,
      coordinator: coordinator,
    );
  }
}

/// Registri persisten lintas proses untuk menyimpan status bahwa envelope
/// terotentikasi sudah pernah terlihat untuk suatu `callId`, sehingga
/// pembuatan ulang `CallAuthSessionCoordinator` maupun restart proses pada
/// panggilan yang sama tidak pernah kembali membuka fallback legacy (W3d).
class CallAuthEnvelopeRegistry {
  CallAuthEnvelopeRegistry._();

  static const int _maxEntries = 256;
  static const String _prefsSeenKey = 'call_auth_seen_envelopes_v1';
  static const String _prefsOverflowKey =
      'call_auth_seen_envelopes_overflow_v1';
  static final Set<String> _seenCallIds = <String>{};
  static bool _overflowed = false;
  static bool _hydrated = false;

  /// Muat ulang status envelope dari `SharedPreferences` (aman dipanggil berulang).
  static Future<void> hydrate() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getStringList(_prefsSeenKey) ?? const <String>[];
      _seenCallIds.addAll(saved.map((e) => e.trim()).where((e) => e.isNotEmpty));
      _overflowed =
          _overflowed || (prefs.getBool(_prefsOverflowKey) ?? false);
      _hydrated = true;
    } catch (_) {}
  }

  static Future<void> _persistNow() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_prefsSeenKey, _seenCallIds.toList());
      await prefs.setBool(_prefsOverflowKey, _overflowed);
    } catch (_) {}
  }

  static void markSeen(String? callId) {
    final clean = callId?.trim() ?? '';
    if (clean.isEmpty) return;
    if (_seenCallIds.length >= _maxEntries && !_seenCallIds.contains(clean)) {
      _seenCallIds.remove(_seenCallIds.first);
      // W3d: Eviction tidak boleh mengembalikan first-contact legacy.
      _overflowed = true;
    }
    _seenCallIds.add(clean);
    unawaited(_persistNow());
  }

  static bool hasSeen(String? callId) {
    final clean = callId?.trim() ?? '';
    if (clean.isEmpty) return false;
    if (_overflowed) return true;
    return _seenCallIds.contains(clean);
  }

  static bool get hasHydrated => _hydrated;

  static void clear(String? callId) {
    final clean = callId?.trim() ?? '';
    if (clean.isEmpty) return;
    _seenCallIds.remove(clean);
    unawaited(_persistNow());
  }

  /// Hanya membersihkan cache RAM untuk mensimulasikan restart proses pada uji.
  @visibleForTesting
  static void clearMemoryOnlyForTest() {
    _seenCallIds.clear();
    _overflowed = false;
    _hydrated = false;
  }

  @visibleForTesting
  static void resetForTest() {
    _seenCallIds.clear();
    _overflowed = false;
    _hydrated = false;
    unawaited(_persistNow());
  }
}
