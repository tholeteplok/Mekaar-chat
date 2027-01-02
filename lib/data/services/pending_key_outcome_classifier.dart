/// Classifier bersama transient-vs-terminal untuk jalur pending sender key
/// grup (desain ulang R4–R6 sisa: C15/C17).
///
/// Satu-satunya sumber keputusan apakah suatu bukti boleh menghapus
/// registry pending, menandai terminal, menaikkan attempt menuju
/// terminal, atau mengirim request langsung. Prinsipnya: error tak
/// dikenal, hook/guard absen, state terpasang saja, dan kandidat lokal
/// absen BUKAN bukti — semuanya transient, tidak pernah terminal/hapus
/// tanpa bukti plaintext atau penandaan terminal yang terbukti.
enum PendingKeyEvidence {
  /// Plaintext terbukti terdekripsi untuk tuple pending.
  plaintextProven,

  /// Penandaan terminal durabel terbukti selesai (atau sudah terminal).
  terminalMarkingProven,

  /// Request kunci benar-benar sudah dicoba kirim (terkirim/gagal kirim).
  requestAttemptProven,

  /// Sender state terpasang, tetapi plaintext belum terbukti.
  stateInstalledOnly,

  /// Probe dekripsi berjalan tetapi hasilnya belum membuktikan apa pun
  /// (masih ada sisa gagal atau nol kandidat sesudah fetch berhasil).
  decryptProbeInconclusive,

  /// Fetch probe gagal (mis. offline): dekripsi belum pernah terbukti
  /// dicoba atas data lengkap, jadi BUKAN bukti menuju terminal berapa
  /// pun hitungan lain yang menyertainya (C15 slice B).
  decryptProbeFetchFailed,

  /// Hook penandaan terminal tidak terpasang.
  terminalHookAbsent,

  /// Guard cloak/sesi tidak terpasang: kelayakan kirim tak terbukti.
  guardAbsent,

  /// Guard membuktikan room ter-cloak untuk sesi ini.
  guardCloaked,

  /// Tidak ada kandidat lokal yang cocok untuk tuple terminal.
  noLocalCandidate,

  /// Envelope mentah kandidat tidak terambil.
  rawEnvelopeMissing,

  /// Envelope mentah kandidat tidak dapat di-parse.
  rawEnvelopeUnparseable,

  /// Error tak dikenal dari jalur mana pun.
  unknownError,
}

/// Keputusan classifier untuk satu [PendingKeyEvidence].
class PendingKeyDecision {
  const PendingKeyDecision({
    required this.mayDeletePending,
    required this.mayMarkTerminal,
    required this.mayCountAttemptTowardTerminal,
    required this.maySendRequest,
    required this.isTransient,
  });

  /// Registry pending boleh dihapus.
  final bool mayDeletePending;

  /// Pesan boleh dianggap terminal jujur.
  final bool mayMarkTerminal;

  /// Attempt boleh dinaikkan menuju eskalasi terminal.
  final bool mayCountAttemptTowardTerminal;

  /// Request kunci langsung boleh dikirim.
  final bool maySendRequest;

  /// Hasil harus diperlakukan transient (dicoba lagi, bukan processed).
  final bool isTransient;
}

/// Hasil probe dekripsi tuple pending; bentuknya sama dengan hasil
/// `ChatRepository.retryTargetedGroupMessages`.
typedef PendingPlaintextProbeResult = ({
  int recoveredCount,
  int unrecoverableCounterCount,
  int remainingFailedCount,
  bool fetchFailed,
});

/// Penandaan terminal belum terbukti; pemanggil wajib memperlakukannya
/// transient (pending dipertahankan, kontrol tidak processed).
class PendingTerminalMarkingUnprovenException implements Exception {
  const PendingTerminalMarkingUnprovenException(this.evidence);

  final PendingKeyEvidence evidence;

  @override
  String toString() =>
      'PendingTerminalMarkingUnprovenException(${evidence.name})';
}

/// Eskalasi terukur-berbatas untuk probe dekripsi pending yang berulang
/// kali inconclusive (C15 penutup): hitungan probe durabel dikodekan di
/// `last_status` registry (`probeInconclusive:<n>`) agar tidak perlu kolom
/// baru, jeda antar-probe naik eksponensial berplafon, dan sesudah
/// [maxProbeInconclusiveAttempts] probe inconclusive berturut-turut runner
/// wajib menandai terminal jujur (minta kirim ulang) — bukan menjadwal
/// ulang 5 menit selamanya tanpa penjelasan akhir.
///
/// Probe yang tidak dapat berjalan sama sekali (hook absen / error tak
/// dikenal) BUKAN bukti dekripsi gagal: hitungannya terpisah
/// (`probeUnavailable:<n>`), jedanya naik berplafon yang sama, tetapi tidak
/// pernah menandai terminal karena plaintext belum pernah dicoba.
///
/// Fetch probe yang gagal (offline) juga bukan bukti dekripsi gagal
/// (C15 slice B): hitungannya terpisah (`probeFetchFailed:<n>:<inc>`) dan
/// tidak pernah menaikkan hitungan inconclusive menuju terminal. Status
/// komposit membawa hitungan inconclusive lama (`<inc>`) melewati episode
/// fetchFailed/unavailable/deleteFailed agar selang-seling transient tidak
/// mereset eskalasi yang sudah terbukti, dan sebaliknya episode transient
/// tidak ikut menaikkannya. Bentuk lama tanpa segmen kedua
/// (`probeUnavailable:<n>`) berarti inconclusive 0.
abstract final class PendingProbeEscalation {
  /// Batas probe inconclusive berturut-turut sebelum terminal jujur.
  static const int maxProbeInconclusiveAttempts = 8;

  /// Plafon jeda antar-probe / antar-percobaan terminal.
  static const Duration maxProbeDelay = Duration(hours: 4);

  static const String inconclusivePrefix = 'probeInconclusive:';
  static const String unavailablePrefix = 'probeUnavailable:';
  static const String fetchFailedPrefix = 'probeFetchFailed:';
  static const String deleteFailedPrefix = 'pendingDeleteFailed:';

  /// Jeda sesudah probe inconclusive/unavailable ke-[count] (1-based):
  /// 5, 10, 20, 40, 80, 160, 240 menit lalu berplafon [maxProbeDelay].
  static Duration delayForCount(int count) {
    final minutes = 5 << (count - 1).clamp(0, 6);
    final delay = Duration(minutes: minutes);
    return delay > maxProbeDelay ? maxProbeDelay : delay;
  }

  static String inconclusiveStatus(int count) => '$inconclusivePrefix$count';

  /// Status unavailable; segmen inconclusive hanya ditulis bila > 0 agar
  /// bentuk lama `probeUnavailable:<n>` tetap sama persis.
  static String unavailableStatus(int count, {int inconclusiveCount = 0}) =>
      inconclusiveCount > 0
      ? '$unavailablePrefix$count:$inconclusiveCount'
      : '$unavailablePrefix$count';

  /// Status fetchFailed selalu komposit `probeFetchFailed:<n>:<inc>`
  /// (termasuk inc 0) agar sebab transientnya eksplisit.
  static String fetchFailedStatus(int count, {int inconclusiveCount = 0}) =>
      '$fetchFailedPrefix$count:$inconclusiveCount';

  static String deleteFailedStatus(int count, {int inconclusiveCount = 0}) =>
      inconclusiveCount > 0
      ? '$deleteFailedPrefix$count:$inconclusiveCount'
      : '$deleteFailedPrefix$count';

  /// Segmen hitungan [lastStatus] sesudah [prefix] (`<n>` atau
  /// `<n>:<inc>`); kosong bila status bukan eskalasi jenis itu.
  static List<int> _segments(String lastStatus, String prefix) {
    if (!lastStatus.startsWith(prefix)) return const [];
    return lastStatus
        .substring(prefix.length)
        .split(':')
        .map((s) => int.tryParse(s) ?? 0)
        .toList();
  }

  /// Hitungan eskalasi yang terkode di [lastStatus] untuk [prefix];
  /// 0 bila status bukan eskalasi jenis itu.
  static int countFromStatus(String lastStatus, String prefix) {
    final segments = _segments(lastStatus, prefix);
    return segments.isEmpty ? 0 : segments.first;
  }

  /// Hitungan inconclusive terbukti yang dibawa [lastStatus], termasuk
  /// segmen kedua status komposit fetchFailed/unavailable/deleteFailed.
  static int inconclusiveCount(String lastStatus) {
    if (lastStatus.startsWith(inconclusivePrefix)) {
      return countFromStatus(lastStatus, inconclusivePrefix);
    }
    for (final prefix in [
      fetchFailedPrefix,
      unavailablePrefix,
      deleteFailedPrefix,
    ]) {
      final segments = _segments(lastStatus, prefix);
      if (segments.length > 1) return segments[1];
      if (segments.isNotEmpty) return 0;
    }
    return 0;
  }

  static int unavailableCount(String lastStatus) =>
      countFromStatus(lastStatus, unavailablePrefix);
  static int fetchFailedCount(String lastStatus) =>
      countFromStatus(lastStatus, fetchFailedPrefix);
  static int deleteFailedCount(String lastStatus) =>
      countFromStatus(lastStatus, deleteFailedPrefix);

  /// Apakah [lastStatus] memuat hitungan eskalasi probe yang wajib
  /// dipertahankan merge monoton (registrasi ulang tidak meresetnya).
  static bool isEscalationStatus(String lastStatus) =>
      lastStatus.startsWith(inconclusivePrefix) ||
      lastStatus.startsWith(unavailablePrefix) ||
      lastStatus.startsWith(fetchFailedPrefix) ||
      lastStatus.startsWith(deleteFailedPrefix);
}

abstract final class PendingKeyOutcomeClassifier {
  static const PendingKeyDecision _transient = PendingKeyDecision(
    mayDeletePending: false,
    mayMarkTerminal: false,
    mayCountAttemptTowardTerminal: false,
    maySendRequest: false,
    isTransient: true,
  );

  static PendingKeyDecision decide(PendingKeyEvidence evidence) {
    return switch (evidence) {
      PendingKeyEvidence.plaintextProven => const PendingKeyDecision(
        mayDeletePending: true,
        mayMarkTerminal: false,
        mayCountAttemptTowardTerminal: false,
        maySendRequest: false,
        isTransient: false,
      ),
      PendingKeyEvidence.terminalMarkingProven => const PendingKeyDecision(
        mayDeletePending: true,
        mayMarkTerminal: true,
        mayCountAttemptTowardTerminal: false,
        maySendRequest: false,
        isTransient: false,
      ),
      // Attempt hanya boleh dihitung sesudah request benar-benar dicoba;
      // hasil akhirnya tetap transient sampai plaintext/terminal terbukti.
      PendingKeyEvidence.requestAttemptProven => const PendingKeyDecision(
        mayDeletePending: false,
        mayMarkTerminal: false,
        mayCountAttemptTowardTerminal: true,
        maySendRequest: true,
        isTransient: true,
      ),
      PendingKeyEvidence.stateInstalledOnly ||
      PendingKeyEvidence.decryptProbeInconclusive ||
      PendingKeyEvidence.decryptProbeFetchFailed ||
      PendingKeyEvidence.terminalHookAbsent ||
      PendingKeyEvidence.guardAbsent ||
      PendingKeyEvidence.guardCloaked ||
      PendingKeyEvidence.noLocalCandidate ||
      PendingKeyEvidence.rawEnvelopeMissing ||
      PendingKeyEvidence.rawEnvelopeUnparseable ||
      PendingKeyEvidence.unknownError => _transient,
    };
  }

  /// Bukti dari hasil probe dekripsi. Fetch gagal adalah bukti transient
  /// terpisah yang mengalahkan hitungan apa pun yang menyertainya: data
  /// tidak lengkap, jadi recovered/unrecoverable/sisa gagal dari fetch
  /// parsial tidak boleh menghapus pending, menandai terminal, atau
  /// menaikkan eskalasi inconclusive (C15 slice B). Sisa gagal/nol
  /// kandidat sesudah fetch berhasil tetap inconclusive terhitung.
  static PendingKeyEvidence evidenceForDecryptProbe(
    PendingPlaintextProbeResult result,
  ) {
    if (result.fetchFailed) {
      return PendingKeyEvidence.decryptProbeFetchFailed;
    }
    if (result.remainingFailedCount > 0) {
      return PendingKeyEvidence.decryptProbeInconclusive;
    }
    if (result.recoveredCount > 0) {
      return PendingKeyEvidence.plaintextProven;
    }
    if (result.unrecoverableCounterCount > 0) {
      // Probe sudah menandai terminal durabel untuk counter terbukti
      // terlewati; tidak ada sisa yang belum terbukti.
      return PendingKeyEvidence.terminalMarkingProven;
    }
    return PendingKeyEvidence.decryptProbeInconclusive;
  }
}
