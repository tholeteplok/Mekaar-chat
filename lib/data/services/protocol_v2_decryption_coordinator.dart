import 'dart:async';

import 'protocol_v2_service.dart';

/// Koordinator dekripsi serial tunggal untuk Protokol v2 (*Single Decryption Coordinator*).
///
/// Menjamin:
/// 1. Dekripsi 1:1 diserialkan per `peer:<peerUserId>` (D-16 B: dual room
///    `normal` vs `guardian` berbagi satu sesi Olm+PQ tanpa race condition).
/// 2. Dekripsi grup diserialkan per `group:<groupId>`.
/// 3. *Two-Phase Staging*: `ackMessagePersisted` hanya dipanggil SETELAH
///    `persistLocal` berhasil, sehingga crash di antara DB Rust dan DB Dart
///    tidak pernah menghilangkan pesan.
class ProtocolV2DecryptionCoordinator {
  ProtocolV2DecryptionCoordinator({ProtocolV2Service? service})
      : _service = service ?? ProtocolV2Service.instance;

  static final ProtocolV2DecryptionCoordinator instance =
      ProtocolV2DecryptionCoordinator();

  final ProtocolV2Service _service;
  final Map<String, Future<void>> _locks = {};
  final Set<String> _inFlightStagedKeys = {};
  static final Object _heldLockKeysZoneKey = Object();

  Future<T> _runSerialized<T>(String lockKey, Future<T> Function() action) async {
    final held =
        (Zone.current[_heldLockKeysZoneKey] as Map<String, _LockOwnershipToken>?) ??
            const <String, _LockOwnershipToken>{};
    final existingToken = held[lockKey];
    if (existingToken != null && existingToken.active) {
      return action();
    }
    final prev = _locks[lockKey] ?? Future<void>.value();
    final completer = Completer<void>();
    _locks[lockKey] = completer.future;
    _LockOwnershipToken? ownToken;
    try {
      await prev;
      ownToken = _LockOwnershipToken();
      return await runZoned(
        action,
        zoneValues: {_heldLockKeysZoneKey: {...held, lockKey: ownToken}},
      );
    } finally {
      if (ownToken != null) {
        ownToken.active = false;
      }
      if (!completer.isCompleted) {
        completer.complete();
      }
      if (identical(_locks[lockKey], completer.future)) {
        _locks.remove(lockKey);
      }
    }
  }

  /// Menjalankan operasi sesi 1:1 (dekripsi, kirim/ensurePeerSession, accept
  /// verifikasi, atau reset sesi) di bawah kunci serial per-peer yang sama
  /// (`peer:<peerUserId>`).
  Future<T> runPeerSerialized<T>({
    required String peerUserId,
    required Future<T> Function() action,
  }) {
    if (peerUserId.trim().isEmpty) {
      throw ArgumentError('peerUserId tidak boleh kosong untuk lock serial v2.');
    }
    return _runSerialized('peer:$peerUserId', action);
  }

  /// Menjalankan siklus *Two-Phase Staging* 1:1 secara serial per `peerUserId`.
  ///
  /// Bila [tryLoadCachedPlaintext] disediakan, cache RAM/SQLite dicek ulang
  /// DI DALAM lock serial sebelum menyentuh Rust agar dua listener konkuren
  /// (`MessageNotificationListener` & `streamMessages`) tidak mendekripsi
  /// amplop yang sama dua kali.
  Future<List<int>> decryptAndPersistDirect({
    required String messageId,
    required String peerUserId,
    required List<int> peerX25519,
    required List<int> peerEd25519,
    required String envelopeJson,
    required String expectedRoomId,
    required String expectedSenderId,
    String? peerBundleJson,
    required Future<void> Function(List<int> plaintext) persistLocal,
    Future<List<int>?> Function()? tryLoadCachedPlaintext,
  }) async {
    if (expectedRoomId.trim().isEmpty || expectedSenderId.trim().isEmpty) {
      throw ArgumentError(
        'CONTEXT_REQUIRED: expectedRoomId dan expectedSenderId wajib diisi.',
      );
    }
    var didDecrypt = false;
    final plaintext = await runPeerSerialized(
      peerUserId: peerUserId,
      action: () async {
        if (tryLoadCachedPlaintext != null) {
          final cached = await tryLoadCachedPlaintext();
          if (cached != null) {
            return cached;
          }
        }
        final decrypted = await _service.decryptDirectEnvelope(
          messageId: messageId,
          peerUserId: peerUserId,
          peerX25519: peerX25519,
          peerEd25519: peerEd25519,
          envelopeJson: envelopeJson,
          expectedRoomId: expectedRoomId,
          expectedSenderId: expectedSenderId,
          peerBundleJson: peerBundleJson,
        );
        // Bila persistLocal melempar error, ack TIDAK dipanggil agar
        // staging Rust tetap utuh untuk retry idempoten.
        await persistLocal(decrypted);
        await _service.ackMessagePersisted(
          messageId: messageId,
          peerUserId: peerUserId,
          roomId: expectedRoomId,
        );
        didDecrypt = true;
        return decrypted;
      },
    );
    // 2A: bila pesan PreKey masuk memakai *last-resort fallback*, putar &
    // unggah fallback baru di luar lock serial agar RPC jaringan tidak
    // menahan dekripsi pesan berikutnya dari peer yang sama.
    if (didDecrypt) {
      unawaited(
        _service.rotateFallbackPrekeyIfNeeded().catchError((_) => false),
      );
    }
    return plaintext;
  }

  /// Menjalankan aksi grup secara serial per `groupId`.
  Future<T> runGroupSerialized<T>({
    required String groupId,
    required Future<T> Function() action,
  }) =>
      _runSerialized('group:$groupId', action);

  /// Menarik daftar entri `v2_staging` sadar-namespace yang belum sempat di-`ack`
  /// saat crash. Melacak `entry.rawKey` in-flight tanpa memegang `_runSerialized`
  /// peer/group agar pemanggilan `decryptAndPersistDirect` di dalam callback tidak
  /// deadlock, namun drain serentak tidak memproses kunci namespace identik dua kali.
  Future<int> drainPendingStaged({
    required Future<void> Function(PendingStagedEntry entry) onPendingStaged,
  }) async {
    final pendingEntries = await _service.listPendingStaged();
    var processed = 0;
    // Drain berbatas entri per putaran (C2): sisa tetap di staging
    // Rust (tidak di-ack) untuk putaran drain berikutnya.
    for (final entry in pendingEntries.take(
      ProtocolV2Service.maxStagedDrainEntriesPerRound,
    )) {
      if (!_inFlightStagedKeys.add(entry.rawKey)) {
        continue;
      }
      try {
        await onPendingStaged(entry);
        processed++;
      } finally {
        _inFlightStagedKeys.remove(entry.rawKey);
      }
    }
    return processed;
  }
}

class _LockOwnershipToken {
  bool active = true;
}
