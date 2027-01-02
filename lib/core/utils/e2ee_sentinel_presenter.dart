import '../../data/services/e2ee_service.dart';
import '../../data/services/group_e2ee_service.dart';

/// Klasifikasi sentinel internal E2EE yang tidak boleh pernah tampil mentah di UI.
enum E2eeSentinelKind {
  pendingFresh,
  pendingStale,
  unrecoverableCounter,
  undecryptable,
}

/// Pemetaan tunggal sentinel internal E2EE ke teks manusia yang konsisten di
/// seluruh permukaan UI (bubble utama, kutipan balasan, komposer, pratinjau
/// media/dokumen, inbox, dan pencarian).
class E2eeSentinelPresenter {
  const E2eeSentinelPresenter._();

  static const String pendingKeyFreshText = 'Memulihkan kunci pesan...';
  static const String staleOrUnrecoverableText = 'Pesan tidak dapat dipulihkan';
  static const String undecryptableText = 'Pesan tidak dapat dibaca';
  static const Duration pendingKeyStaleThreshold = Duration(minutes: 5);

  /// Mengklasifikasikan [content] jika merupakan sentinel E2EE internal.
  /// Mengembalikan `null` untuk pesan normal.
  static E2eeSentinelKind? classify(
    String? content, {
    DateTime? createdAt,
    DateTime? now,
  }) {
    if (content == null || content.isEmpty) return null;
    if (content == GroupE2eeService.unrecoverableCounterSentinel) {
      return E2eeSentinelKind.unrecoverableCounter;
    }
    if (content == GroupE2eeService.pendingKeySentinel) {
      if (createdAt != null) {
        final referenceNow = (now ?? DateTime.now().toUtc()).toUtc();
        if (referenceNow.difference(createdAt.toUtc()) >=
            pendingKeyStaleThreshold) {
          return E2eeSentinelKind.pendingStale;
        }
      }
      return E2eeSentinelKind.pendingFresh;
    }
    if (content == GroupE2eeService.undecryptableSentinel ||
        content == E2eeService.undecryptableSentinel) {
      return E2eeSentinelKind.undecryptable;
    }
    return null;
  }

  /// Apakah [content] merupakan salah satu sentinel E2EE internal.
  static bool isSentinel(String? content) => classify(content) != null;

  /// Sisa durasi sampai sentinel `pendingFresh` melewati ambang stale (R6/C18).
  /// Mengembalikan `null` jika bukan `pendingFresh` atau sudah stale.
  static Duration? remainingUntilPendingStale(
    String? content, {
    required DateTime createdAt,
    DateTime? now,
  }) {
    if (content != GroupE2eeService.pendingKeySentinel) return null;
    final referenceNow = (now ?? DateTime.now().toUtc()).toUtc();
    final elapsed = referenceNow.difference(createdAt.toUtc());
    if (elapsed >= pendingKeyStaleThreshold) return null;
    return pendingKeyStaleThreshold - elapsed;
  }

  /// Apakah sentinel menandakan pesan lama/terlewat yang dapat diminta kirim ulang.
  static bool isStaleOrUnrecoverable(
    String? content, {
    DateTime? createdAt,
    DateTime? now,
  }) {
    final kind = classify(content, createdAt: createdAt, now: now);
    return kind == E2eeSentinelKind.pendingStale ||
        kind == E2eeSentinelKind.unrecoverableCounter;
  }

  /// Mengembalikan teks manusia untuk [content] bila merupakan sentinel,
  /// atau `null` bila bukan sentinel.
  static String? humanTextFor(
    String? content, {
    DateTime? createdAt,
    DateTime? now,
  }) {
    switch (classify(content, createdAt: createdAt, now: now)) {
      case E2eeSentinelKind.pendingFresh:
        return pendingKeyFreshText;
      case E2eeSentinelKind.pendingStale:
      case E2eeSentinelKind.unrecoverableCounter:
        return staleOrUnrecoverableText;
      case E2eeSentinelKind.undecryptable:
        return undecryptableText;
      case null:
        return null;
    }
  }

  /// Mengganti [content] dengan teks manusia bila berupa sentinel, selain itu
  /// mengembalikan [content] apa adanya.
  static String sanitizeContent(
    String content, {
    DateTime? createdAt,
    DateTime? now,
  }) {
    return humanTextFor(content, createdAt: createdAt, now: now) ?? content;
  }
}
