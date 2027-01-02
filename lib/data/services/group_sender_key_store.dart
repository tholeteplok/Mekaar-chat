import 'dart:async';
import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'package:logger/logger.dart';
import 'package:sqflite_sqlcipher/sqflite.dart';

import '../models/group_sender_key_models.dart';
import 'local_message_database.dart';
import 'pending_key_outcome_classifier.dart';

/// Dilempar bila transaksi CAS atau penjaga epoch ledger mendeteksi record aktif
/// sudah berubah dari snapshot `(keyId, signingPublicKeyBytes)` yang diharapkan (C1/C2).
class SenderKeyStaleEpochException extends StateError {
  SenderKeyStaleEpochException(super.message);
}

/// Dilempar bila operasi baca/tulis penyimpanan sender key gagal secara teknis
/// sehingga pemanggil wajib memperlakukannya sebagai *transient* (bukan state absen) (R8/C22).
class SenderKeyStorageException implements Exception {
  final String message;
  final Object? cause;
  const SenderKeyStorageException(this.message, [this.cause]);

  @override
  String toString() => 'SenderKeyStorageException: $message';
}

/// Entri registry pending pemulihan sender key grup yang durabel (R6/C15).
class PendingGroupKeyRequest {
  final String groupId;
  final String senderId;
  final int keyId;
  final DateTime firstSeenAtUtc;
  final DateTime? lastRequestedAtUtc;
  final DateTime nextRetryAtUtc;
  final int attemptCount;
  final String lastStatus;

  const PendingGroupKeyRequest({
    required this.groupId,
    required this.senderId,
    required this.keyId,
    required this.firstSeenAtUtc,
    this.lastRequestedAtUtc,
    required this.nextRetryAtUtc,
    this.attemptCount = 0,
    this.lastStatus = 'pending',
  });
}

/// Merge monoton dua entri pending tuple sama (C15/R6): registrasi ulang
/// tidak mereset `attemptCount`/`nextRetryAtUtc`/`firstSeenAtUtc`.
PendingGroupKeyRequest mergePendingKeyRequest(
  PendingGroupKeyRequest existing,
  PendingGroupKeyRequest incoming,
) {
  // C15 penutup: hitungan eskalasi probe yang terkode di last_status tidak
  // boleh tereset registrasi ulang ('pending' attempt 0) — tanpa ini probe
  // inconclusive tidak pernah mencapai batas terminal. Status eskalasi
  // masuk yang lebih baru tetap menang; status non-eskalasi dengan attempt
  // lebih tinggi (request benar-benar terkirim lagi) juga menang karena
  // itu siklus kunci baru.
  final preserveEscalation =
      PendingProbeEscalation.isEscalationStatus(existing.lastStatus) &&
      !PendingProbeEscalation.isEscalationStatus(incoming.lastStatus) &&
      incoming.attemptCount <= existing.attemptCount;
  final incomingWinsStatus = !preserveEscalation &&
      incoming.attemptCount >= existing.attemptCount;
  DateTime? lastRequested;
  final a = existing.lastRequestedAtUtc;
  final b = incoming.lastRequestedAtUtc;
  if (a == null) {
    lastRequested = b;
  } else if (b == null) {
    lastRequested = a;
  } else {
    lastRequested = a.isAfter(b) ? a : b;
  }
  return PendingGroupKeyRequest(
    groupId: existing.groupId,
    senderId: existing.senderId,
    keyId: existing.keyId,
    firstSeenAtUtc: existing.firstSeenAtUtc.isBefore(incoming.firstSeenAtUtc)
        ? existing.firstSeenAtUtc
        : incoming.firstSeenAtUtc,
    lastRequestedAtUtc: lastRequested,
    nextRetryAtUtc: existing.nextRetryAtUtc.isAfter(incoming.nextRetryAtUtc)
        ? existing.nextRetryAtUtc
        : incoming.nextRetryAtUtc,
    attemptCount: existing.attemptCount > incoming.attemptCount
        ? existing.attemptCount
        : incoming.attemptCount,
    lastStatus: incomingWinsStatus ? incoming.lastStatus : existing.lastStatus,
  );
}

/// Snapshot satu sumber kebenaran ledger pemegang sender key `(groupId, keyId)`.
/// [holders] = seluruh baris `intent ∪ sent`; [sent] = subset yang sudah dikonfirmasi `sent`.
class SenderKeyHolderLedger {
  final Set<String> holders;
  final Set<String> sent;

  const SenderKeyHolderLedger({
    required this.holders,
    required this.sent,
  });
}

/// Kontrak penyimpanan state sender key kriptografi grup (Chain Key, Skipped Keys, Counter).
abstract class SenderKeyStore {
  /// Menyimpan atau memperbarui sender key milik kita sendiri untuk grup tertentu.
  Future<void> saveOurSenderKey(SenderKeyRecord record);

  /// Mengambil sender key aktif milik kita sendiri untuk grup tertentu.
  Future<SenderKeyRecord?> getOurSenderKey(String groupId);

  /// Seperti [getOurSenderKey], tetapi error baca store dilempar (bukan `null`) (C5).
  Future<SenderKeyRecord?> getOurSenderKeyStrict(String groupId);

  /// Menyimpan [next] secara atomik (dan membuang baris ledger keyId lain) hanya
  /// bila record aktif saat transaksi masih cocok dengan [expected] (`keyId +
  /// signingPublicKeyBytes`; bila [exactSnapshot] = `true`, juga `chainKey + counter`).
  /// Mengembalikan `true` bila menang CAS, `false` bila tidak cocok (C1/C2).
  Future<bool> trySaveOurSenderKeyCas({
    required SenderKeyRecord? expected,
    required SenderKeyRecord next,
    bool exactSnapshot = false,
  });

  /// Menghapus sender key milik kita sendiri (misal saat keluar dari grup).
  Future<void> deleteOurSenderKey(String groupId);

  /// Menyimpan atau memperbarui state sender key milik anggota lain.
  Future<void> saveSenderState(SenderKeyState state);

  /// Mengambil state sender key milik anggota lain untuk grup, pengirim, dan keyId spesifik.
  Future<SenderKeyState?> getSenderState(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Menghapus state sender key anggota lain untuk grup, pengirim, dan keyId spesifik.
  Future<void> deleteSenderState(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Menghapus seluruh state sender key untuk seorang anggota dalam suatu grup (misal saat anggota di-kick/keluar).
  Future<void> deleteSenderStatesForSender(String groupId, String senderId);

  /// Menghapus seluruh state sender key untuk suatu grup (misal saat grup dihapus atau di-reset).
  Future<void> deleteSenderStatesForGroup(String groupId);

  /// Membersihkan seluruh kunci pengirim kita dan state anggota untuk suatu grup (misal saat keluar grup).
  Future<void> clearGroup(String groupId);

  /// Menyimpan message key yang terlewati saat pesan tiba di luar urutan (out-of-order).
  Future<void> saveSkippedKey(SkippedMessageKey skippedKey);

  /// Mengambil dan **seketika menghapus** message key terlewati dari penyimpanan (Zeroisasi/Forward Secrecy).
  /// Mengembalikan `null` jika kunci tidak ditemukan atau sudah pernah dipakai.
  Future<SkippedMessageKey?> takeSkippedKey(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  );

  /// Menghitung jumlah skipped keys yang saat ini disimpan untuk pengirim tertentu.
  Future<int> getSkippedKeyCount(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Membersihkan skipped keys yang sudah kedaluwarsa.
  Future<void> purgeExpiredSkippedKeys([DateTime? now]);

  /// Mencatat baris ledger `(groupId, keyId, memberId, delivery_state='intent')`
  /// secara durabel SEBELUM SKDM dikirim (M1). Baris `sent` yang sudah ada tidak
  /// diturunkan menjadi `intent`. Di dalam transaksi yang sama memverifikasi
  /// record aktif masih `(keyId, expectedSigningPublicKeyBytes)` (C2).
  /// Melempar [SenderKeyStaleEpochException] bila basi, atau error pada kegagalan tulis.
  Future<void> recordDistributionIntent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  });

  /// Mengonfirmasi baris ledger `intent` -> `sent` sesudah SKDM berhasil dikirim (M3).
  /// Baris yang tidak ada adalah error (intent-first dilanggar). Di dalam transaksi
  /// yang sama memverifikasi record aktif masih `(keyId, expectedSigningPublicKeyBytes)` (C2).
  /// Melempar [SenderKeyStaleEpochException] bila basi, atau error pada kegagalan tulis.
  Future<void> confirmDistributionSent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  });

  /// Membaca ledger pemegang `(groupId, keyId)` — mengembalikan [SenderKeyHolderLedger]
  /// dengan `holders` (`intent ∪ sent`) dan `sent`. Melempar pada kegagalan baca.
  Future<SenderKeyHolderLedger> getHolderLedger(String groupId, int keyId);

  /// Menurunkan status ledger `sent` -> `intent` untuk [memberId] ketika identitas
  /// penerima berubah (R5/C14) agar SKDM didistribusikan ulang sambil tetap menjaga
  /// `holders` untuk deteksi shrink/PCS.
  Future<void> invalidateDistributionSentForMember(
    String memberId, {
    String? groupId,
  });

  /// Registry pending durabel per `(groupId, senderId, keyId)` (R6/C15).
  Future<void> upsertPendingKeyRequest(PendingGroupKeyRequest entry);
  Future<List<PendingGroupKeyRequest>> getDuePendingKeyRequests({
    DateTime? now,
    int limit = 20,
  });
  Future<void> deletePendingKeyRequest(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Menyimpan beberapa state sender key terakhir per `(groupId, senderId)`
  /// berdasarkan kebaruan `updated_at DESC`; state dengan [keepKeyId] tidak dibuang.
  /// Skipped keys milik state yang dibuang ikut dihapus.
  Future<void> pruneSenderStatesByRecency(
    String groupId,
    String senderId, {
    int maxStates = 3,
    int? keepKeyId,
  });

  /// Menghapus seluruh skipped keys untuk `(groupId, senderId, keyId)` tertentu
  /// (dipakai saat mengganti sender state konflik secara atomik).
  Future<void> deleteSkippedKeysForSenderKey(
    String groupId,
    String senderId,
    int keyId,
  );

  /// Menyimpan kandidat SKDM konflik secara persisten ke karantina.
  Future<void> saveQuarantinedCandidate(
    QuarantinedSkdmCandidate candidate, {
    int maxFingerprintsPerTuple = 3,
  });

  /// Mengambil kandidat karantina aktif (belum kedaluwarsa) sesuai filter opsional.
  Future<List<QuarantinedSkdmCandidate>> getQuarantinedCandidates({
    String? groupId,
    String? senderId,
    int? keyId,
    DateTime? now,
  });

  /// Menghapus kandidat karantina sesuai filter opsional.
  Future<void> deleteQuarantinedCandidates({
    String? groupId,
    String? senderId,
    int? keyId,
    String? identityEd25519Fingerprint,
  });

  /// Mengambil himpunan ID pesan kontrol E2EE yang sudah selesai diproses secara terminal
  /// (berhasil diproses, ditolak permanen, atau gagal ratchet/kripto permanen).
  Future<Set<String>> getTerminalControlMessageIds();

  /// Menandai ID pesan kontrol E2EE sebagai terminal secara persisten.
  Future<void> markControlMessagesTerminal(Iterable<String> messageIds);

  /// Menghapus seluruh state sender key (misal saat logout atau wipe).
  Future<void> clearAll();
}

/// Implementasi penyimpanan SenderKeyStore berbasis memori (In-Memory).
/// Digunakan untuk unit testing, lingkungan headless, atau isolasi deterministik.
class InMemorySenderKeyStore implements SenderKeyStore {
  final Map<String, SenderKeyRecord> _ourKeys = {};
  final Map<String, SenderKeyState> _senderStates = {};
  final Map<String, SkippedMessageKey> _skippedKeys = {};
  final Map<String, Map<String, String>> _ledgerStates = {};

  /// Epoch (signing public key base64) per baris ledger `(group:keyId) -> member`.
  /// Baris `sent` di bawah epoch lama BUKAN bukti anggota menerima record
  /// pemenang keyId sama (C14/R5).
  final Map<String, Map<String, String>> _ledgerEpochs = {};
  final Set<String> _terminalControlIds = {};
  final Map<String, QuarantinedSkdmCandidate> _quarantinedCandidates = {};
  final Map<String, PendingGroupKeyRequest> _pendingKeyRequests = {};

  String _pendingKeyId(String groupId, String senderId, int keyId) =>
      '$groupId:$senderId:$keyId';

  String _quarantineKey(
    String groupId,
    String senderId,
    int keyId,
    String identityEd25519Fp,
  ) =>
      '$groupId:$senderId:$keyId:$identityEd25519Fp';

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  String _senderStateKey(String groupId, String senderId, int keyId) =>
      '$groupId:$senderId:$keyId';

  String _skippedKeyId(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  ) =>
      '$groupId:$senderId:$keyId:$counter';

  @override
  Future<void> saveOurSenderKey(SenderKeyRecord record) async {
    _ourKeys[record.groupId] = record;
    // M5: Buang baris ledger keyId lain secara atomik agar reuse keyId tidak menghidupkan pemegang lama.
    _ledgerStates.removeWhere(
      (k, _) => k.startsWith('${record.groupId}:') && k != '${record.groupId}:${record.keyId}',
    );
    _ledgerEpochs.removeWhere(
      (k, _) => k.startsWith('${record.groupId}:') && k != '${record.groupId}:${record.keyId}',
    );
  }

  static bool _matchesExpectedRecord(
    SenderKeyRecord? current,
    SenderKeyRecord? expected,
    bool exactSnapshot,
  ) {
    if (expected == null) return current == null;
    if (current == null) return false;
    if (current.keyId != expected.keyId) return false;
    if (!_bytesEqual(current.signingPublicKeyBytes, expected.signingPublicKeyBytes)) {
      return false;
    }
    if (exactSnapshot) {
      if (current.counter != expected.counter) return false;
      if (!_bytesEqual(current.chainKey, expected.chainKey)) return false;
    }
    return true;
  }

  @override
  Future<SenderKeyRecord?> getOurSenderKey(String groupId) async {
    return _ourKeys[groupId];
  }

  @override
  Future<SenderKeyRecord?> getOurSenderKeyStrict(String groupId) async {
    return _ourKeys[groupId];
  }

  @override
  Future<bool> trySaveOurSenderKeyCas({
    required SenderKeyRecord? expected,
    required SenderKeyRecord next,
    bool exactSnapshot = false,
  }) async {
    final current = _ourKeys[next.groupId];
    if (!_matchesExpectedRecord(current, expected, exactSnapshot)) {
      return false;
    }
    _ourKeys[next.groupId] = next;
    _ledgerStates.removeWhere(
      (k, _) => k.startsWith('${next.groupId}:') && k != '${next.groupId}:${next.keyId}',
    );
    _ledgerEpochs.removeWhere(
      (k, _) => k.startsWith('${next.groupId}:') && k != '${next.groupId}:${next.keyId}',
    );
    return true;
  }

  @override
  Future<void> deleteOurSenderKey(String groupId) async {
    _ourKeys.remove(groupId);
  }

  @override
  Future<void> saveSenderState(SenderKeyState state) async {
    final key = _senderStateKey(state.groupId, state.senderId, state.keyId);
    _senderStates[key] = state;
  }

  @override
  Future<SenderKeyState?> getSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    final key = _senderStateKey(groupId, senderId, keyId);
    return _senderStates[key];
  }

  @override
  Future<void> deleteSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    final key = _senderStateKey(groupId, senderId, keyId);
    _senderStates.remove(key);
  }

  @override
  Future<void> deleteSenderStatesForSender(String groupId, String senderId) async {
    _senderStates.removeWhere((k, _) => k.startsWith('$groupId:$senderId:'));
    _skippedKeys.removeWhere((k, _) => k.startsWith('$groupId:$senderId:'));
    _quarantinedCandidates.removeWhere(
      (_, v) => v.groupId == groupId && v.senderId == senderId,
    );
  }

  @override
  Future<void> deleteSenderStatesForGroup(String groupId) async {
    _senderStates.removeWhere((k, _) => k.startsWith('$groupId:'));
    _skippedKeys.removeWhere((k, _) => k.startsWith('$groupId:'));
    _quarantinedCandidates.removeWhere((_, v) => v.groupId == groupId);
  }

  @override
  Future<void> clearGroup(String groupId) async {
    await deleteOurSenderKey(groupId);
    await deleteSenderStatesForGroup(groupId);
    _ledgerStates.removeWhere((k, _) => k.startsWith('$groupId:'));
    _ledgerEpochs.removeWhere((k, _) => k.startsWith('$groupId:'));
  }

  @override
  Future<void> recordDistributionIntent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  }) async {
    final ids = memberIds.toList();
    if (ids.isEmpty) return;
    final current = _ourKeys[groupId];
    if (current == null ||
        current.keyId != keyId ||
        !_bytesEqual(current.signingPublicKeyBytes, expectedSigningPublicKeyBytes)) {
      throw SenderKeyStaleEpochException(
        'Epoch sender key basi saat intent ($groupId, keyId=$keyId).',
      );
    }
    final map =
        _ledgerStates.putIfAbsent('$groupId:$keyId', () => <String, String>{});
    final epochs =
        _ledgerEpochs.putIfAbsent('$groupId:$keyId', () => <String, String>{});
    final epochB64 = base64Encode(expectedSigningPublicKeyBytes);
    for (final memberId in ids) {
      // `sent` epoch sama tidak diturunkan; `sent` epoch lama wajib intent
      // ulang agar record pemenang benar-benar dikirim ke anggota itu.
      if (map[memberId] == 'sent' && epochs[memberId] == epochB64) continue;
      map[memberId] = 'intent';
      epochs[memberId] = epochB64;
    }
  }

  @override
  Future<void> confirmDistributionSent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  }) async {
    final ids = memberIds.toList();
    if (ids.isEmpty) return;
    final current = _ourKeys[groupId];
    if (current == null ||
        current.keyId != keyId ||
        !_bytesEqual(current.signingPublicKeyBytes, expectedSigningPublicKeyBytes)) {
      throw SenderKeyStaleEpochException(
        'Epoch sender key basi saat confirm ($groupId, keyId=$keyId).',
      );
    }
    final map = _ledgerStates['$groupId:$keyId'];
    for (final memberId in ids) {
      if (map == null || !map.containsKey(memberId)) {
        throw StateError(
          'Pelanggaran intent-first: baris ledger tidak ditemukan '
          'untuk ($groupId, $keyId, $memberId).',
        );
      }
    }
    final epochs =
        _ledgerEpochs.putIfAbsent('$groupId:$keyId', () => <String, String>{});
    for (final memberId in ids) {
      map![memberId] = 'sent';
      epochs[memberId] = base64Encode(expectedSigningPublicKeyBytes);
    }
  }

  @override
  Future<SenderKeyHolderLedger> getHolderLedger(
    String groupId,
    int keyId,
  ) async {
    final map = _ledgerStates['$groupId:$keyId'];
    if (map == null || map.isEmpty) {
      return const SenderKeyHolderLedger(holders: <String>{}, sent: <String>{});
    }
    final holders = <String>{};
    final sent = <String>{};
    final active = _ourKeys[groupId];
    final activeEpochB64 = (active != null && active.keyId == keyId)
        ? base64Encode(active.signingPublicKeyBytes)
        : null;
    final epochs = _ledgerEpochs['$groupId:$keyId'];
    map.forEach((memberId, state) {
      holders.add(memberId);
      // C14: `sent` hanya berlaku untuk epoch aktif; epoch lama/absen
      // (baris legacy tanpa epoch) tidak membuktikan record pemenang terpasang.
      if (state == 'sent' &&
          (activeEpochB64 == null || epochs?[memberId] == activeEpochB64)) {
        sent.add(memberId);
      }
    });
    return SenderKeyHolderLedger(holders: holders, sent: sent);
  }

  @override
  Future<void> invalidateDistributionSentForMember(
    String memberId, {
    String? groupId,
  }) async {
    if (memberId.isEmpty) return;
    _ledgerStates.forEach((key, map) {
      if (groupId != null && !key.startsWith('$groupId:')) return;
      if (map[memberId] == 'sent') {
        map[memberId] = 'intent';
      }
    });
  }

  @override
  Future<void> upsertPendingKeyRequest(PendingGroupKeyRequest entry) async {
    final key = _pendingKeyId(entry.groupId, entry.senderId, entry.keyId);
    final existing = _pendingKeyRequests[key];
    // C15: registrasi ulang tidak boleh mereset backoff/eskalasi. Merge
    // monoton: attempt/nextRetry hanya maju, firstSeen hanya mundur.
    _pendingKeyRequests[key] =
        existing == null ? entry : mergePendingKeyRequest(existing, entry);
  }

  @override
  Future<List<PendingGroupKeyRequest>> getDuePendingKeyRequests({
    DateTime? now,
    int limit = 20,
  }) async {
    final ref = (now ?? DateTime.now()).toUtc();
    final due = _pendingKeyRequests.values
        .where((e) => !e.nextRetryAtUtc.toUtc().isAfter(ref))
        .toList()
      ..sort((a, b) => a.nextRetryAtUtc.compareTo(b.nextRetryAtUtc));
    if (due.length > limit) return due.sublist(0, limit);
    return due;
  }

  @override
  Future<void> deletePendingKeyRequest(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    _pendingKeyRequests.remove(_pendingKeyId(groupId, senderId, keyId));
  }

  @override
  Future<void> pruneSenderStatesByRecency(
    String groupId,
    String senderId, {
    int maxStates = 3,
    int? keepKeyId,
  }) async {
    final limit = maxStates < 1 ? 1 : maxStates;
    final states = _senderStates.values
        .where((v) => v.groupId == groupId && v.senderId == senderId)
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));

    final keepIds = <int>{};
    if (keepKeyId != null) keepIds.add(keepKeyId);
    for (final s in states) {
      if (keepIds.length >= limit) break;
      keepIds.add(s.keyId);
    }

    final droppedIds = <int>{};
    for (final s in states) {
      if (!keepIds.contains(s.keyId)) {
        droppedIds.add(s.keyId);
      }
    }
    if (droppedIds.isEmpty) return;

    _senderStates.removeWhere(
      (_, v) =>
          v.groupId == groupId &&
          v.senderId == senderId &&
          droppedIds.contains(v.keyId),
    );
    _skippedKeys.removeWhere(
      (_, v) =>
          v.groupId == groupId &&
          v.senderId == senderId &&
          droppedIds.contains(v.keyId),
    );
  }

  @override
  Future<void> deleteSkippedKeysForSenderKey(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    _skippedKeys.removeWhere(
      (_, v) =>
          v.groupId == groupId &&
          v.senderId == senderId &&
          v.keyId == keyId,
    );
  }

  @override
  Future<void> saveQuarantinedCandidate(
    QuarantinedSkdmCandidate candidate, {
    int maxFingerprintsPerTuple = 3,
  }) async {
    final key = _quarantineKey(
      candidate.groupId,
      candidate.senderId,
      candidate.keyId,
      candidate.identityEd25519Fingerprint,
    );
    final existing = _quarantinedCandidates[key];
    if (existing != null) {
      if (_bytesEqual(
        existing.signingPublicKeyBytes,
        candidate.signingPublicKeyBytes,
      )) {
        // Kandidat identik: pertahankan counter terkecil yang valid.
        if (candidate.counter < existing.counter) {
          _quarantinedCandidates[key] = candidate;
        } else {
          _quarantinedCandidates[key] = existing.copyWith(
            receivedAtUtc: candidate.receivedAtUtc.isAfter(existing.receivedAtUtc)
                ? candidate.receivedAtUtc
                : existing.receivedAtUtc,
            expiresAtUtc: candidate.expiresAtUtc.isAfter(existing.expiresAtUtc)
                ? candidate.expiresAtUtc
                : existing.expiresAtUtc,
          );
        }
      } else {
        _quarantinedCandidates[key] = candidate;
      }
    } else {
      _quarantinedCandidates[key] = candidate;
    }

    // Batasi maksimal N sidik jari berbeda per (groupId, senderId, keyId) secara LRU.
    final cap = maxFingerprintsPerTuple < 1 ? 1 : maxFingerprintsPerTuple;
    final sameTuple = _quarantinedCandidates.entries
        .where(
          (e) =>
              e.value.groupId == candidate.groupId &&
              e.value.senderId == candidate.senderId &&
              e.value.keyId == candidate.keyId,
        )
        .toList()
      ..sort((a, b) => b.value.receivedAtUtc.compareTo(a.value.receivedAtUtc));
    if (sameTuple.length > cap) {
      for (final dropped in sameTuple.sublist(cap)) {
        _quarantinedCandidates.remove(dropped.key);
      }
    }
  }

  @override
  Future<List<QuarantinedSkdmCandidate>> getQuarantinedCandidates({
    String? groupId,
    String? senderId,
    int? keyId,
    DateTime? now,
  }) async {
    final ref = (now ?? DateTime.now()).toUtc();
    _quarantinedCandidates.removeWhere((_, v) => v.isExpired(ref));
    return _quarantinedCandidates.values
        .where((v) =>
            (groupId == null || v.groupId == groupId) &&
            (senderId == null || v.senderId == senderId) &&
            (keyId == null || v.keyId == keyId))
        .toList()
      ..sort((a, b) => b.receivedAtUtc.compareTo(a.receivedAtUtc));
  }

  @override
  Future<void> deleteQuarantinedCandidates({
    String? groupId,
    String? senderId,
    int? keyId,
    String? identityEd25519Fingerprint,
  }) async {
    _quarantinedCandidates.removeWhere((k, v) =>
        (groupId == null || v.groupId == groupId) &&
        (senderId == null || v.senderId == senderId) &&
        (keyId == null || v.keyId == keyId) &&
        (identityEd25519Fingerprint == null ||
            v.identityEd25519Fingerprint == identityEd25519Fingerprint));
  }

  @override
  Future<void> saveSkippedKey(SkippedMessageKey skippedKey) async {
    final key = _skippedKeyId(
      skippedKey.groupId,
      skippedKey.senderId,
      skippedKey.keyId,
      skippedKey.counter,
    );
    _skippedKeys[key] = skippedKey;
  }

  @override
  Future<SkippedMessageKey?> takeSkippedKey(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  ) async {
    final key = _skippedKeyId(groupId, senderId, keyId, counter);
    final found = _skippedKeys.remove(key);
    if (found != null && found.expiresAt.isBefore(DateTime.now())) {
      return null;
    }
    return found;
  }

  @override
  Future<int> getSkippedKeyCount(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    final prefix = '$groupId:$senderId:$keyId:';
    return _skippedKeys.keys.where((k) => k.startsWith(prefix)).length;
  }

  @override
  Future<void> purgeExpiredSkippedKeys([DateTime? now]) async {
    final threshold = now ?? DateTime.now();
    _skippedKeys.removeWhere((_, v) => v.expiresAt.isBefore(threshold));
  }

  @override
  Future<Set<String>> getTerminalControlMessageIds() async {
    return Set<String>.from(_terminalControlIds);
  }

  @override
  Future<void> markControlMessagesTerminal(Iterable<String> messageIds) async {
    for (final id in messageIds) {
      if (id.isNotEmpty) {
        _terminalControlIds.add(id);
      }
    }
  }

  @override
  Future<void> clearAll() async {
    _ourKeys.clear();
    _senderStates.clear();
    _skippedKeys.clear();
    _ledgerStates.clear();
    _ledgerEpochs.clear();
    _terminalControlIds.clear();
    _quarantinedCandidates.clear();
    _pendingKeyRequests.clear();
  }
}

/// Implementasi penyimpanan SenderKeyStore berbasis SQLCipher (AES-256 terenkripsi lokal).
/// Menggunakan tabel di LocalMessageDatabase untuk menjamin persistensi aman at-rest.
class SqlCipherSenderKeyStore implements SenderKeyStore {
  SqlCipherSenderKeyStore._();
  static final SqlCipherSenderKeyStore instance = SqlCipherSenderKeyStore._();

  static final Logger _logger = Logger();
  static const String tableOurKeys = 'group_sender_keys';
  static const String tableSenderStates = 'group_sender_states';
  static const String tableSkippedKeys = 'group_skipped_keys';
  static const String tableSkdmDistributed = 'group_skdm_distributed';
  static const String tableProcessedControls = 'group_processed_controls';
  static const String tableSkdmQuarantine = 'group_skdm_quarantine';
  static const String tablePendingKeyRequests = 'group_pending_key_requests';
  static const int _maxProcessedControls = 3000;
  static const int _retainedProcessedControls = 2500;

  static final Ed25519 _ed25519 = Ed25519();

  Future<Database> get _db async => await LocalMessageDatabase.instance.database;

  bool _ledgerEpochColumnEnsured = false;

  /// C14: pastikan kolom epoch ledger ada walau DB dibuat jalur lama
  /// (upgrade v15 terlewat / skema uji lama). Sekali per instance.
  Future<void> _ensureLedgerEpochColumn(Database db) async {
    if (_ledgerEpochColumnEnsured) return;
    final cols = await db.rawQuery('PRAGMA table_info($tableSkdmDistributed)');
    if (cols.isNotEmpty && !cols.any((c) => c['name'] == 'signing_pub_key')) {
      await db.execute(
        'ALTER TABLE $tableSkdmDistributed ADD COLUMN signing_pub_key TEXT',
      );
    }
    _ledgerEpochColumnEnsured = true;
  }

  /// Inisialisasi skema tabel SQLCipher untuk sender keys (dipanggil pada open/upgrade DB).
  static Future<void> createTables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableOurKeys (
        group_id TEXT PRIMARY KEY,
        key_id INTEGER NOT NULL,
        chain_key TEXT NOT NULL,
        signing_seed TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        ledger_cutover_required INTEGER NOT NULL DEFAULT 0
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableSenderStates (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        chain_key TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY (group_id, sender_id, key_id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableSkippedKeys (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        counter INTEGER NOT NULL,
        message_key TEXT NOT NULL,
        expires_at TEXT NOT NULL,
        PRIMARY KEY (group_id, sender_id, key_id, counter)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableSkdmDistributed (
        group_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        member_id TEXT NOT NULL,
        delivery_state TEXT NOT NULL DEFAULT 'sent'
          CHECK (delivery_state IN ('intent','sent')),
        signing_pub_key TEXT,
        distributed_at TEXT NOT NULL,
        PRIMARY KEY (group_id, key_id, member_id)
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableProcessedControls (
        message_id TEXT PRIMARY KEY,
        recorded_at TEXT NOT NULL
      )
    ''');

    // C14: DB lama belum punya kolom epoch ledger; baris legacy NULL tidak
    // membuktikan `sent` untuk epoch aktif (diredistribusi sekali).
    final ledgerCols = await db.rawQuery(
      'PRAGMA table_info($tableSkdmDistributed)',
    );
    final hasEpochCol =
        ledgerCols.any((c) => c['name'] == 'signing_pub_key');
    if (!hasEpochCol) {
      await db.execute(
        'ALTER TABLE $tableSkdmDistributed ADD COLUMN signing_pub_key TEXT',
      );
    }

    await _ensureQuarantineTable(db);
  }

  static Future<void> _ensureQuarantineTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableSkdmQuarantine (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        identity_ed25519_fp TEXT NOT NULL,
        chain_key TEXT NOT NULL,
        signing_pub_key TEXT NOT NULL,
        counter INTEGER NOT NULL,
        received_at TEXT NOT NULL,
        expires_at TEXT NOT NULL,
        PRIMARY KEY (group_id, sender_id, key_id, identity_ed25519_fp)
      )
    ''');
  }

  static bool _sqlBytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  Future<void> saveOurSenderKey(SenderKeyRecord record) async {
    try {
      final db = await _db;
      final seed = await record.signingKeyPair.extractPrivateKeyBytes();
      await db.transaction((txn) async {
        await txn.insert(
          tableOurKeys,
          {
            'group_id': record.groupId,
            'key_id': record.keyId,
            'chain_key': base64Encode(record.chainKey),
            'signing_seed': base64Encode(seed),
            'signing_pub_key': base64Encode(record.signingPublicKeyBytes),
            'counter': record.counter,
            'created_at': record.createdAt.toIso8601String(),
            'updated_at': record.updatedAt.toIso8601String(),
            'ledger_cutover_required': record.ledgerCutoverRequired ? 1 : 0,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        // M5: Buang baris ledger keyId lama secara atomik dalam transaksi yang sama.
        await txn.delete(
          tableSkdmDistributed,
          where: 'group_id = ? AND key_id != ?',
          whereArgs: [record.groupId, record.keyId],
        );
      });
    } catch (e) {
      _logger.e('Gagal menyimpan our sender key: $e');
      rethrow;
    }
  }

  @override
  Future<SenderKeyRecord?> getOurSenderKey(String groupId) async {
    try {
      return await getOurSenderKeyStrict(groupId);
    } catch (e) {
      _logger.w('Gagal membaca our sender key untuk grup $groupId: $e');
      return null;
    }
  }

  @override
  Future<SenderKeyRecord?> getOurSenderKeyStrict(String groupId) async {
    final db = await _db;
    final rows = await db.query(
      tableOurKeys,
      where: 'group_id = ?',
      whereArgs: [groupId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;

    final seed = base64Decode(row['signing_seed'] as String);
    final keyPair = await _ed25519.newKeyPairFromSeed(seed);
    final pubKeyBytes = base64Decode(row['signing_pub_key'] as String);

    return SenderKeyRecord(
      groupId: row['group_id'] as String,
      keyId: row['key_id'] as int,
      chainKey: base64Decode(row['chain_key'] as String),
      signingKeyPair: keyPair,
      signingPublicKeyBytes: pubKeyBytes,
      counter: row['counter'] as int,
      createdAt: DateTime.parse(row['created_at'] as String),
      updatedAt: DateTime.parse(row['updated_at'] as String),
      ledgerCutoverRequired:
          ((row['ledger_cutover_required'] as int?) ?? 0) == 1,
    );
  }

  @override
  Future<bool> trySaveOurSenderKeyCas({
    required SenderKeyRecord? expected,
    required SenderKeyRecord next,
    bool exactSnapshot = false,
  }) async {
    final db = await _db;
    final seed = await next.signingKeyPair.extractPrivateKeyBytes();
    return db.transaction((txn) async {
      final rows = await txn.query(
        tableOurKeys,
        where: 'group_id = ?',
        whereArgs: [next.groupId],
        limit: 1,
      );
      if (expected == null) {
        if (rows.isNotEmpty) return false;
      } else {
        if (rows.isEmpty) return false;
        final row = rows.first;
        if ((row['key_id'] as int) != expected.keyId) return false;
        final currentPub = base64Decode(row['signing_pub_key'] as String);
        if (!_sqlBytesEqual(currentPub, expected.signingPublicKeyBytes)) {
          return false;
        }
        if (exactSnapshot) {
          if ((row['counter'] as int) != expected.counter) return false;
          final currentChain = base64Decode(row['chain_key'] as String);
          if (!_sqlBytesEqual(currentChain, expected.chainKey)) {
            return false;
          }
        }
      }
      await txn.insert(
        tableOurKeys,
        {
          'group_id': next.groupId,
          'key_id': next.keyId,
          'chain_key': base64Encode(next.chainKey),
          'signing_seed': base64Encode(seed),
          'signing_pub_key': base64Encode(next.signingPublicKeyBytes),
          'counter': next.counter,
          'created_at': next.createdAt.toIso8601String(),
          'updated_at': next.updatedAt.toIso8601String(),
          'ledger_cutover_required': next.ledgerCutoverRequired ? 1 : 0,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      // M5/C1: Buang baris ledger keyId lama secara atomik dalam transaksi CAS.
      await txn.delete(
        tableSkdmDistributed,
        where: 'group_id = ? AND key_id != ?',
        whereArgs: [next.groupId, next.keyId],
      );
      return true;
    });
  }

  Future<void> _assertActiveEpochInTxn(
    Transaction txn,
    String groupId,
    int keyId,
    List<int> expectedSigningPublicKeyBytes,
    String op,
  ) async {
    final rows = await txn.query(
      tableOurKeys,
      columns: ['key_id', 'signing_pub_key'],
      where: 'group_id = ?',
      whereArgs: [groupId],
      limit: 1,
    );
    if (rows.isEmpty) {
      throw SenderKeyStaleEpochException(
        'Epoch sender key basi saat $op ($groupId, keyId=$keyId): record absen.',
      );
    }
    final row = rows.first;
    final currentPub = base64Decode(row['signing_pub_key'] as String);
    if ((row['key_id'] as int) != keyId ||
        !_sqlBytesEqual(currentPub, expectedSigningPublicKeyBytes)) {
      throw SenderKeyStaleEpochException(
        'Epoch sender key basi saat $op ($groupId, keyId=$keyId).',
      );
    }
  }

  @override
  Future<void> deleteOurSenderKey(String groupId) async {
    try {
      final db = await _db;
      await db.delete(
        tableOurKeys,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus our sender key: $e');
    }
  }

  @override
  Future<void> saveSenderState(SenderKeyState state) async {
    try {
      final db = await _db;
      await db.insert(
        tableSenderStates,
        {
          'group_id': state.groupId,
          'sender_id': state.senderId,
          'key_id': state.keyId,
          'chain_key': base64Encode(state.chainKey),
          'signing_pub_key': base64Encode(state.signingPublicKeyBytes),
          'counter': state.counter,
          'updated_at': state.updatedAt.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.e('Gagal menyimpan sender state: ${e.runtimeType}');
      throw SenderKeyStorageException('Gagal menyimpan sender state', e);
    }
  }

  @override
  Future<SenderKeyState?> getSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      final rows = await db.query(
        tableSenderStates,
        where: 'group_id = ? AND sender_id = ? AND key_id = ?',
        whereArgs: [groupId, senderId, keyId],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;

      return SenderKeyState(
        groupId: row['group_id'] as String,
        senderId: row['sender_id'] as String,
        keyId: row['key_id'] as int,
        chainKey: base64Decode(row['chain_key'] as String),
        signingPublicKeyBytes:
            base64Decode(row['signing_pub_key'] as String),
        counter: row['counter'] as int,
        updatedAt: DateTime.parse(row['updated_at'] as String),
      );
    } catch (e) {
      _logger.w('Gagal membaca sender state ($groupId, $senderId, $keyId): $e');
      throw SenderKeyStorageException(
        'Gagal membaca sender state ($groupId, $senderId, $keyId)',
        e,
      );
    }
  }

  @override
  Future<void> deleteSenderState(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      await db.delete(
        tableSenderStates,
        where: 'group_id = ? AND sender_id = ? AND key_id = ?',
        whereArgs: [groupId, senderId, keyId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus sender state: $e');
    }
  }

  @override
  Future<void> deleteSenderStatesForSender(String groupId, String senderId) async {
    try {
      final db = await _db;
      await db.delete(
        tableSenderStates,
        where: 'group_id = ? AND sender_id = ?',
        whereArgs: [groupId, senderId],
      );
      await db.delete(
        tableSkippedKeys,
        where: 'group_id = ? AND sender_id = ?',
        whereArgs: [groupId, senderId],
      );
      await _ensureQuarantineTable(db);
      await db.delete(
        tableSkdmQuarantine,
        where: 'group_id = ? AND sender_id = ?',
        whereArgs: [groupId, senderId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus sender states ($groupId, $senderId): $e');
    }
  }

  @override
  Future<void> deleteSenderStatesForGroup(String groupId) async {
    try {
      final db = await _db;
      await db.delete(
        tableSenderStates,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
      await db.delete(
        tableSkippedKeys,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
      await _ensureQuarantineTable(db);
      await db.delete(
        tableSkdmQuarantine,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
    } catch (e) {
      _logger.e('Gagal menghapus sender states grup $groupId: $e');
    }
  }

  @override
  Future<void> clearGroup(String groupId) async {
    try {
      final db = await _db;
      await deleteOurSenderKey(groupId);
      await deleteSenderStatesForGroup(groupId);
      await db.delete(
        tableSkdmDistributed,
        where: 'group_id = ?',
        whereArgs: [groupId],
      );
    } catch (e) {
      _logger.e('Gagal clear group $groupId: $e');
    }
  }

  @override
  Future<void> recordDistributionIntent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  }) async {
    final ids = memberIds.toList();
    if (ids.isEmpty) return;
    try {
      final db = await _db;
      await _ensureLedgerEpochColumn(db);
      final now = DateTime.now().toUtc().toIso8601String();
      await db.transaction((txn) async {
        await _assertActiveEpochInTxn(
          txn,
          groupId,
          keyId,
          expectedSigningPublicKeyBytes,
          'intent',
        );
        final epochB64 = base64Encode(expectedSigningPublicKeyBytes);
        for (final memberId in ids) {
          // M1/M3 + C14: baris 'sent' epoch sama tidak diturunkan; baris
          // 'sent' epoch lama/legacy (NULL) turun ke intent epoch aktif agar
          // record pemenang keyId sama benar-benar dikirim ulang.
          await txn.rawInsert(
            'INSERT INTO $tableSkdmDistributed '
            '(group_id, key_id, member_id, delivery_state, signing_pub_key, distributed_at) '
            'VALUES (?, ?, ?, ?, ?, ?) '
            'ON CONFLICT(group_id, key_id, member_id) DO UPDATE SET '
            'delivery_state = CASE WHEN $tableSkdmDistributed.delivery_state = \'sent\' '
            'AND $tableSkdmDistributed.signing_pub_key = excluded.signing_pub_key '
            'THEN \'sent\' ELSE \'intent\' END, '
            'signing_pub_key = excluded.signing_pub_key, '
            'distributed_at = excluded.distributed_at',
            [groupId, keyId, memberId, 'intent', epochB64, now],
          );
        }
      });
    } catch (e) {
      _logger.e('Gagal mencatat intent ledger ($groupId, $keyId): $e');
      rethrow;
    }
  }

  @override
  Future<void> confirmDistributionSent(
    String groupId,
    int keyId,
    Iterable<String> memberIds, {
    required List<int> expectedSigningPublicKeyBytes,
  }) async {
    final ids = memberIds.toList();
    if (ids.isEmpty) return;
    try {
      final db = await _db;
      await _ensureLedgerEpochColumn(db);
      final now = DateTime.now().toUtc().toIso8601String();
      await db.transaction((txn) async {
        await _assertActiveEpochInTxn(
          txn,
          groupId,
          keyId,
          expectedSigningPublicKeyBytes,
          'confirm',
        );
        for (final memberId in ids) {
          final updated = await txn.update(
            tableSkdmDistributed,
            {
              'delivery_state': 'sent',
              'signing_pub_key': base64Encode(expectedSigningPublicKeyBytes),
              'distributed_at': now,
            },
            where: 'group_id = ? AND key_id = ? AND member_id = ?',
            whereArgs: [groupId, keyId, memberId],
          );
          if (updated == 0) {
            throw StateError(
              'Pelanggaran intent-first: baris ledger tidak ditemukan '
              'untuk ($groupId, $keyId, $memberId).',
            );
          }
        }
      });
    } catch (e) {
      _logger.e('Gagal mengonfirmasi sent ledger ($groupId, $keyId): $e');
      rethrow;
    }
  }

  @override
  Future<SenderKeyHolderLedger> getHolderLedger(
    String groupId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      await _ensureLedgerEpochColumn(db);
      final rows = await db.query(
        tableSkdmDistributed,
        columns: ['member_id', 'delivery_state', 'signing_pub_key'],
        where: 'group_id = ? AND key_id = ?',
        whereArgs: [groupId, keyId],
      );
      final activeRows = await db.query(
        tableOurKeys,
        columns: ['key_id', 'signing_pub_key'],
        where: 'group_id = ?',
        whereArgs: [groupId],
        limit: 1,
      );
      final activeEpochB64 = (activeRows.isNotEmpty &&
              (activeRows.first['key_id'] as int?) == keyId)
          ? activeRows.first['signing_pub_key'] as String?
          : null;
      final holders = <String>{};
      final sent = <String>{};
      for (final row in rows) {
        final memberId = row['member_id'] as String;
        final state = row['delivery_state'] as String? ?? 'sent';
        holders.add(memberId);
        // C14: `sent` epoch lama/legacy bukan bukti record pemenang terpasang.
        if (state == 'sent' &&
            (activeEpochB64 == null ||
                row['signing_pub_key'] == activeEpochB64)) {
          sent.add(memberId);
        }
      }
      return SenderKeyHolderLedger(holders: holders, sent: sent);
    } catch (e) {
      _logger.e('Gagal membaca ledger pemegang ($groupId, $keyId): $e');
      rethrow;
    }
  }

  @override
  Future<void> pruneSenderStatesByRecency(
    String groupId,
    String senderId, {
    int maxStates = 3,
    int? keepKeyId,
  }) async {
    try {
      final db = await _db;
      final limit = maxStates < 1 ? 1 : maxStates;
      final rows = await db.query(
        tableSenderStates,
        columns: ['key_id', 'updated_at'],
        where: 'group_id = ? AND sender_id = ?',
        whereArgs: [groupId, senderId],
        orderBy: 'updated_at DESC',
      );
      final keepIds = <int>{};
      if (keepKeyId != null) keepIds.add(keepKeyId);
      for (final row in rows) {
        if (keepIds.length >= limit) break;
        final kid = row['key_id'] as int?;
        if (kid != null) keepIds.add(kid);
      }

      for (final row in rows) {
        final kid = row['key_id'] as int?;
        if (kid == null || keepIds.contains(kid)) continue;
        await db.delete(
          tableSenderStates,
          where: 'group_id = ? AND sender_id = ? AND key_id = ?',
          whereArgs: [groupId, senderId, kid],
        );
        await db.delete(
          tableSkippedKeys,
          where: 'group_id = ? AND sender_id = ? AND key_id = ?',
          whereArgs: [groupId, senderId, kid],
        );
      }
    } catch (e) {
      _logger.w('Gagal merapikan sender state ($groupId, $senderId): $e');
    }
  }

  @override
  Future<void> deleteSkippedKeysForSenderKey(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      await db.delete(
        tableSkippedKeys,
        where: 'group_id = ? AND sender_id = ? AND key_id = ?',
        whereArgs: [groupId, senderId, keyId],
      );
    } catch (e) {
      _logger.w(
        'Gagal menghapus skipped keys ($groupId, $senderId, $keyId): $e',
      );
    }
  }

  @override
  Future<void> saveQuarantinedCandidate(
    QuarantinedSkdmCandidate candidate, {
    int maxFingerprintsPerTuple = 3,
  }) async {
    final db = await _db;
    await _ensureQuarantineTable(db);

    final existingRows = await db.query(
      tableSkdmQuarantine,
      where:
          'group_id = ? AND sender_id = ? AND key_id = ? AND identity_ed25519_fp = ?',
      whereArgs: [
        candidate.groupId,
        candidate.senderId,
        candidate.keyId,
        candidate.identityEd25519Fingerprint,
      ],
      limit: 1,
    );

    QuarantinedSkdmCandidate toStore = candidate;
    if (existingRows.isNotEmpty) {
      final row = existingRows.first;
      final existingSigPub = base64Decode(row['signing_pub_key'] as String);
      final existingCtr = row['counter'] as int;
      final existingReceived =
          DateTime.parse(row['received_at'] as String).toUtc();
      final existingExpires =
          DateTime.parse(row['expires_at'] as String).toUtc();
      if (_sqlBytesEqual(existingSigPub, candidate.signingPublicKeyBytes) &&
          candidate.counter >= existingCtr) {
        toStore = QuarantinedSkdmCandidate(
          groupId: candidate.groupId,
          senderId: candidate.senderId,
          keyId: candidate.keyId,
          chainKey: base64Decode(row['chain_key'] as String),
          signingPublicKeyBytes: existingSigPub,
          counter: existingCtr,
          identityEd25519Fingerprint: candidate.identityEd25519Fingerprint,
          receivedAtUtc: candidate.receivedAtUtc.isAfter(existingReceived)
              ? candidate.receivedAtUtc.toUtc()
              : existingReceived,
          expiresAtUtc: candidate.expiresAtUtc.isAfter(existingExpires)
              ? candidate.expiresAtUtc.toUtc()
              : existingExpires,
        );
      }
    }

    await db.insert(
      tableSkdmQuarantine,
      {
        'group_id': toStore.groupId,
        'sender_id': toStore.senderId,
        'key_id': toStore.keyId,
        'identity_ed25519_fp': toStore.identityEd25519Fingerprint,
        'chain_key': base64Encode(toStore.chainKey),
        'signing_pub_key': base64Encode(toStore.signingPublicKeyBytes),
        'counter': toStore.counter,
        'received_at': toStore.receivedAtUtc.toUtc().toIso8601String(),
        'expires_at': toStore.expiresAtUtc.toUtc().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );

    final cap = maxFingerprintsPerTuple < 1 ? 1 : maxFingerprintsPerTuple;
    final rows = await db.query(
      tableSkdmQuarantine,
      columns: ['identity_ed25519_fp'],
      where: 'group_id = ? AND sender_id = ? AND key_id = ?',
      whereArgs: [candidate.groupId, candidate.senderId, candidate.keyId],
      orderBy: 'received_at DESC',
    );
    if (rows.length > cap) {
      for (final dropped in rows.sublist(cap)) {
        final fp = dropped['identity_ed25519_fp'] as String?;
        if (fp == null) continue;
        await db.delete(
          tableSkdmQuarantine,
          where:
              'group_id = ? AND sender_id = ? AND key_id = ? AND identity_ed25519_fp = ?',
          whereArgs: [candidate.groupId, candidate.senderId, candidate.keyId, fp],
        );
      }
    }
  }

  @override
  Future<List<QuarantinedSkdmCandidate>> getQuarantinedCandidates({
    String? groupId,
    String? senderId,
    int? keyId,
    DateTime? now,
  }) async {
    try {
      final db = await _db;
      await _ensureQuarantineTable(db);
      final refIso = (now ?? DateTime.now()).toUtc().toIso8601String();
      await db.delete(
        tableSkdmQuarantine,
        where: 'expires_at < ?',
        whereArgs: [refIso],
      );

      final clauses = <String>[];
      final args = <Object?>[];
      if (groupId != null) {
        clauses.add('group_id = ?');
        args.add(groupId);
      }
      if (senderId != null) {
        clauses.add('sender_id = ?');
        args.add(senderId);
      }
      if (keyId != null) {
        clauses.add('key_id = ?');
        args.add(keyId);
      }

      final rows = await db.query(
        tableSkdmQuarantine,
        where: clauses.isEmpty ? null : clauses.join(' AND '),
        whereArgs: args.isEmpty ? null : args,
        orderBy: 'received_at DESC',
      );
      return rows
          .map(
            (r) => QuarantinedSkdmCandidate(
              groupId: r['group_id'] as String,
              senderId: r['sender_id'] as String,
              keyId: r['key_id'] as int,
              chainKey: base64Decode(r['chain_key'] as String),
              signingPublicKeyBytes:
                  base64Decode(r['signing_pub_key'] as String),
              counter: r['counter'] as int,
              identityEd25519Fingerprint: r['identity_ed25519_fp'] as String,
              receivedAtUtc:
                  DateTime.parse(r['received_at'] as String).toUtc(),
              expiresAtUtc: DateTime.parse(r['expires_at'] as String).toUtc(),
            ),
          )
          .toList();
    } catch (e) {
      _logger.w('Gagal membaca kandidat karantina SKDM: ${e.runtimeType}');
      throw SenderKeyStorageException(
        'Gagal membaca kandidat karantina SKDM',
        e,
      );
    }
  }

  @override
  Future<void> deleteQuarantinedCandidates({
    String? groupId,
    String? senderId,
    int? keyId,
    String? identityEd25519Fingerprint,
  }) async {
    try {
      final db = await _db;
      await _ensureQuarantineTable(db);
      final clauses = <String>[];
      final args = <Object?>[];
      if (groupId != null) {
        clauses.add('group_id = ?');
        args.add(groupId);
      }
      if (senderId != null) {
        clauses.add('sender_id = ?');
        args.add(senderId);
      }
      if (keyId != null) {
        clauses.add('key_id = ?');
        args.add(keyId);
      }
      if (identityEd25519Fingerprint != null) {
        clauses.add('identity_ed25519_fp = ?');
        args.add(identityEd25519Fingerprint);
      }
      await db.delete(
        tableSkdmQuarantine,
        where: clauses.isEmpty ? null : clauses.join(' AND '),
        whereArgs: args.isEmpty ? null : args,
      );
    } catch (e) {
      _logger.w('Gagal menghapus kandidat karantina SKDM: ${e.runtimeType}');
      throw SenderKeyStorageException(
        'Gagal menghapus kandidat karantina SKDM',
        e,
      );
    }
  }

  @override
  Future<void> saveSkippedKey(SkippedMessageKey skippedKey) async {
    try {
      final db = await _db;
      await db.insert(
        tableSkippedKeys,
        {
          'group_id': skippedKey.groupId,
          'sender_id': skippedKey.senderId,
          'key_id': skippedKey.keyId,
          'counter': skippedKey.counter,
          'message_key': base64Encode(skippedKey.messageKey),
          'expires_at': skippedKey.expiresAt.toIso8601String(),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e) {
      _logger.e('Gagal menyimpan skipped message key: ${e.runtimeType}');
      throw SenderKeyStorageException(
        'Gagal menyimpan skipped message key',
        e,
      );
    }
  }

  @override
  Future<SkippedMessageKey?> takeSkippedKey(
    String groupId,
    String senderId,
    int keyId,
    int counter,
  ) async {
    try {
      final db = await _db;
      final rows = await db.query(
        tableSkippedKeys,
        where:
            'group_id = ? AND sender_id = ? AND key_id = ? AND counter = ?',
        whereArgs: [groupId, senderId, keyId, counter],
        limit: 1,
      );
      if (rows.isEmpty) return null;
      final row = rows.first;

      // Seketika hapus kunci dari DB (Zeroisasi Forward Secrecy)
      await db.delete(
        tableSkippedKeys,
        where:
            'group_id = ? AND sender_id = ? AND key_id = ? AND counter = ?',
        whereArgs: [groupId, senderId, keyId, counter],
      );

      final expiresAt = DateTime.parse(row['expires_at'] as String);
      if (expiresAt.isBefore(DateTime.now())) {
        return null;
      }

      return SkippedMessageKey(
        groupId: row['group_id'] as String,
        senderId: row['sender_id'] as String,
        keyId: row['key_id'] as int,
        counter: row['counter'] as int,
        messageKey: base64Decode(row['message_key'] as String),
        expiresAt: expiresAt,
      );
    } catch (e) {
      _logger.w('Gagal mengambil skipped key: $e');
      throw SenderKeyStorageException('Gagal mengambil skipped key', e);
    }
  }

  @override
  Future<int> getSkippedKeyCount(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      final count = Sqflite.firstIntValue(await db.rawQuery(
        'SELECT COUNT(*) FROM $tableSkippedKeys WHERE group_id = ? AND sender_id = ? AND key_id = ?',
        [groupId, senderId, keyId],
      ));
      return count ?? 0;
    } catch (e) {
      throw SenderKeyStorageException('Gagal menghitung skipped keys', e);
    }
  }

  @override
  Future<void> purgeExpiredSkippedKeys([DateTime? now]) async {
    try {
      final db = await _db;
      final threshold = (now ?? DateTime.now()).toIso8601String();
      await db.delete(
        tableSkippedKeys,
        where: 'expires_at < ?',
        whereArgs: [threshold],
      );
    } catch (e) {
      _logger.w('Gagal membersihkan skipped keys kedaluwarsa: $e');
    }
  }

  Future<void> _ensureProcessedControlsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tableProcessedControls (
        message_id TEXT PRIMARY KEY,
        recorded_at TEXT NOT NULL
      )
    ''');
  }

  @override
  Future<Set<String>> getTerminalControlMessageIds() async {
    try {
      final db = await _db;
      await _ensureProcessedControlsTable(db);
      final rows = await db.query(
        tableProcessedControls,
        columns: ['message_id'],
        orderBy: 'recorded_at DESC',
        limit: _maxProcessedControls,
      );
      return rows
          .map((r) => r['message_id'] as String?)
          .whereType<String>()
          .toSet();
    } catch (e) {
      _logger.w('Gagal membaca processed controls: $e');
      throw SenderKeyStorageException('Gagal membaca processed controls', e);
    }
  }

  @override
  Future<void> markControlMessagesTerminal(Iterable<String> messageIds) async {
    final ids = messageIds.where((id) => id.isNotEmpty).toSet().toList();
    if (ids.isEmpty) return;
    try {
      final db = await _db;
      await _ensureProcessedControlsTable(db);
      final now = DateTime.now().toUtc().toIso8601String();
      final batch = db.batch();
      for (final id in ids) {
        batch.insert(
          tableProcessedControls,
          {
            'message_id': id,
            'recorded_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
      }
      await batch.commit(noResult: true);

      final count = Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM $tableProcessedControls'),
          ) ??
          0;
      if (count > _maxProcessedControls) {
        await db.rawDelete(
          '''
          DELETE FROM $tableProcessedControls
          WHERE message_id NOT IN (
            SELECT message_id FROM $tableProcessedControls
            ORDER BY recorded_at DESC
            LIMIT ?
          )
          ''',
          [_retainedProcessedControls],
        );
      }
    } catch (e) {
      _logger.w('Gagal menandai processed controls: $e');
    }
  }

  @override
  Future<void> invalidateDistributionSentForMember(
    String memberId, {
    String? groupId,
  }) async {
    if (memberId.isEmpty) return;
    try {
      final db = await _db;
      if (groupId != null && groupId.isNotEmpty) {
        await db.update(
          tableSkdmDistributed,
          {'delivery_state': 'intent'},
          where: 'group_id = ? AND member_id = ? AND delivery_state = ?',
          whereArgs: [groupId, memberId, 'sent'],
        );
      } else {
        await db.update(
          tableSkdmDistributed,
          {'delivery_state': 'intent'},
          where: 'member_id = ? AND delivery_state = ?',
          whereArgs: [memberId, 'sent'],
        );
      }
    } catch (e) {
      throw SenderKeyStorageException(
        'Gagal menurunkan status ledger sent untuk $memberId',
        e,
      );
    }
  }

  Future<void> _ensurePendingKeyRequestsTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $tablePendingKeyRequests (
        group_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        key_id INTEGER NOT NULL,
        first_seen_at TEXT NOT NULL,
        last_requested_at TEXT,
        next_retry_at TEXT NOT NULL,
        attempt_count INTEGER NOT NULL DEFAULT 0,
        last_status TEXT NOT NULL DEFAULT 'pending',
        PRIMARY KEY (group_id, sender_id, key_id)
      )
    ''');
  }

  @override
  Future<void> upsertPendingKeyRequest(PendingGroupKeyRequest entry) async {
    try {
      final db = await _db;
      await _ensurePendingKeyRequestsTable(db);
      // C15: merge monoton — registrasi ulang tidak mereset backoff/eskalasi.
      await db.rawInsert(
        'INSERT INTO $tablePendingKeyRequests '
        '(group_id, sender_id, key_id, first_seen_at, last_requested_at, '
        'next_retry_at, attempt_count, last_status) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(group_id, sender_id, key_id) DO UPDATE SET '
        'first_seen_at = MIN($tablePendingKeyRequests.first_seen_at, excluded.first_seen_at), '
        'last_requested_at = CASE '
        'WHEN $tablePendingKeyRequests.last_requested_at IS NULL THEN excluded.last_requested_at '
        'WHEN excluded.last_requested_at IS NULL THEN $tablePendingKeyRequests.last_requested_at '
        'ELSE MAX($tablePendingKeyRequests.last_requested_at, excluded.last_requested_at) END, '
        'next_retry_at = MAX($tablePendingKeyRequests.next_retry_at, excluded.next_retry_at), '
        // C15 penutup: cermin mergePendingKeyRequest — status eskalasi
        // probe lama dipertahankan terhadap registrasi ulang non-eskalasi
        // dengan attempt tidak lebih tinggi.
        'last_status = CASE '
        'WHEN ($tablePendingKeyRequests.last_status LIKE \'probeInconclusive:%\' '
        'OR $tablePendingKeyRequests.last_status LIKE \'probeUnavailable:%\' '
        'OR $tablePendingKeyRequests.last_status LIKE \'probeFetchFailed:%\' '
        'OR $tablePendingKeyRequests.last_status LIKE \'pendingDeleteFailed:%\') '
        'AND excluded.last_status NOT LIKE \'probeInconclusive:%\' '
        'AND excluded.last_status NOT LIKE \'probeUnavailable:%\' '
        'AND excluded.last_status NOT LIKE \'probeFetchFailed:%\' '
        'AND excluded.last_status NOT LIKE \'pendingDeleteFailed:%\' '
        'AND excluded.attempt_count <= $tablePendingKeyRequests.attempt_count '
        'THEN $tablePendingKeyRequests.last_status '
        'WHEN excluded.attempt_count >= $tablePendingKeyRequests.attempt_count '
        'THEN excluded.last_status ELSE $tablePendingKeyRequests.last_status END, '
        'attempt_count = MAX($tablePendingKeyRequests.attempt_count, excluded.attempt_count)',
        [
          entry.groupId,
          entry.senderId,
          entry.keyId,
          entry.firstSeenAtUtc.toUtc().toIso8601String(),
          entry.lastRequestedAtUtc?.toUtc().toIso8601String(),
          entry.nextRetryAtUtc.toUtc().toIso8601String(),
          entry.attemptCount,
          entry.lastStatus,
        ],
      );
    } catch (e) {
      throw SenderKeyStorageException(
        'Gagal menyimpan pending key request (${entry.groupId}, ${entry.senderId}, ${entry.keyId})',
        e,
      );
    }
  }

  @override
  Future<List<PendingGroupKeyRequest>> getDuePendingKeyRequests({
    DateTime? now,
    int limit = 20,
  }) async {
    try {
      final db = await _db;
      await _ensurePendingKeyRequestsTable(db);
      final ref = (now ?? DateTime.now()).toUtc().toIso8601String();
      final rows = await db.query(
        tablePendingKeyRequests,
        where: 'next_retry_at <= ?',
        whereArgs: [ref],
        orderBy: 'next_retry_at ASC',
        limit: limit,
      );
      return rows
          .map(
            (r) => PendingGroupKeyRequest(
              groupId: r['group_id'] as String,
              senderId: r['sender_id'] as String,
              keyId: r['key_id'] as int,
              firstSeenAtUtc:
                  DateTime.parse(r['first_seen_at'] as String).toUtc(),
              lastRequestedAtUtc: r['last_requested_at'] != null
                  ? DateTime.parse(r['last_requested_at'] as String).toUtc()
                  : null,
              nextRetryAtUtc:
                  DateTime.parse(r['next_retry_at'] as String).toUtc(),
              attemptCount: (r['attempt_count'] as int?) ?? 0,
              lastStatus: (r['last_status'] as String?) ?? 'pending',
            ),
          )
          .toList();
    } catch (e) {
      throw SenderKeyStorageException(
        'Gagal membaca daftar pending key request',
        e,
      );
    }
  }

  @override
  Future<void> deletePendingKeyRequest(
    String groupId,
    String senderId,
    int keyId,
  ) async {
    try {
      final db = await _db;
      await _ensurePendingKeyRequestsTable(db);
      await db.delete(
        tablePendingKeyRequests,
        where: 'group_id = ? AND sender_id = ? AND key_id = ?',
        whereArgs: [groupId, senderId, keyId],
      );
    } catch (e) {
      throw SenderKeyStorageException(
        'Gagal menghapus pending key request ($groupId, $senderId, $keyId)',
        e,
      );
    }
  }

  @override
  Future<void> clearAll() async {
    try {
      final db = await _db;
      await db.delete(tableOurKeys);
      await db.delete(tableSenderStates);
      await db.delete(tableSkippedKeys);
      try {
        await db.delete(tableSkdmDistributed);
      } catch (_) {}
      try {
        await _ensureProcessedControlsTable(db);
        await db.delete(tableProcessedControls);
      } catch (_) {}
      try {
        await _ensureQuarantineTable(db);
        await db.delete(tableSkdmQuarantine);
      } catch (_) {}
      try {
        await _ensurePendingKeyRequestsTable(db);
        await db.delete(tablePendingKeyRequests);
      } catch (_) {}
    } catch (e) {
      _logger.e('Gagal clear all sender keys: $e');
    }
  }
}
