import 'dart:async';

import 'group_e2ee_service.dart';
import 'group_sender_key_store.dart';

/// C22/R8 (desain ulang): satu classifier transient-vs-terminal bersama
/// untuk dekripsi grup, notifikasi, dan jalur retry.
///
/// Aturan pokok: error yang tidak terbukti permanen TIDAK PERNAH menjadi
/// `undecryptable`/terminal. Kegagalan tanda tangan berarti state sender
/// key yang terpasang tidak cocok (kandidat SKDM baru mungkin belum
/// tiba/diterima) — itu pending + request kunci, bukan vonis permanen;
/// eskalasi terminal hanya lewat registry pending durabel sesudah
/// percobaan berulang terbukti gagal. Hanya counter terlewati/replay
/// yang terbukti tak dapat dipulihkan.
enum DecryptFailureDisposition {
  /// Transient/tidak diketahui: tampilkan pending, coba lagi, jangan
  /// simpan sentinel permanen, jangan hapus pending/request.
  pendingTransient,

  /// Terbukti tak dapat dipulihkan (counter terlewati/replay).
  unrecoverableCounter,
}

class DecryptFailureClassifier {
  const DecryptFailureClassifier._();

  static DecryptFailureDisposition classify(Object error) {
    if (error is GroupE2eeReplayOrMissingKeyException ||
        error is GroupE2eeMaxSkippedKeysExceededException) {
      return DecryptFailureDisposition.unrecoverableCounter;
    }
    // Signature, missing state, storage, timeout, trust, jaringan, dan
    // error tak dikenal semuanya transient sampai terbukti sebaliknya.
    return DecryptFailureDisposition.pendingTransient;
  }

  /// Apakah kegagalan ini wajib memicu request SKDM + pending durabel
  /// (state terpasang tidak cocok / belum ada), bukan sekadar retry lokal.
  static bool needsKeyRequest(Object error) =>
      error is GroupE2eeSignatureException ||
      error is GroupE2eeMissingSenderStateException;

  /// Sentinel tampilan untuk disposition ini (grup maupun 1:1 memakai
  /// sentinel pending yang sama agar tidak pernah terbaca permanen).
  static String sentinelFor(DecryptFailureDisposition disposition) =>
      switch (disposition) {
        DecryptFailureDisposition.pendingTransient =>
          GroupE2eeService.pendingKeySentinel,
        DecryptFailureDisposition.unrecoverableCounter =>
          GroupE2eeService.unrecoverableCounterSentinel,
      };

  /// Sentinel tampilan langsung dari error (catch luar room/notifikasi
  /// memakai ini agar error lolos tidak menjadi sentinel permanen).
  static String sentinelForError(Object error) =>
      sentinelFor(classify(error));

  /// Hanya error terbukti tak dapat dipulihkan yang permanen.
  static bool isPermanentError(Object error) =>
      classify(error) == DecryptFailureDisposition.unrecoverableCounter;

  static bool isTransientError(Object error) =>
      error is SenderKeyStorageException ||
      error is TimeoutException ||
      classify(error) == DecryptFailureDisposition.pendingTransient;
}
