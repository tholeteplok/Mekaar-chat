import '../../../data/models/group_sender_key_models.dart';
import '../../../data/services/group_sender_key_store.dart';
import '../../../data/services/local_message_database.dart';

/// C20/R7 (desain ulang): SATU sumber kebenaran visibilitas karantina
/// SKDM untuk semua permukaan (room grup, detail grup, detail kontak,
/// dismiss banner 1:1/grup).
///
/// Kontrak:
/// - Error baca storage = [checkFailed] (fail-closed: indikator tampil,
///   dismiss terblokir), tidak pernah menyamar sebagai "kosong/aman".
/// - Sesi guest TIDAK blanket-return: kandidat grup yang terlihat tetap
///   terlihat; hanya kandidat milik grup cloaked (vault) yang disaring
///   agar keberadaan vault tidak bocor ke sesi kedua.
/// - Decoy menekan seluruhnya (suppressed) tanpa menandai gagal.
/// - Pengirim bukan peserta tetap masuk [senderIds] — permukaan wajib
///   menampilkannya, bukan hanya mengiterasi daftar peserta.
class QuarantineVisibility {
  const QuarantineVisibility({
    required this.candidates,
    required this.checkFailed,
    required this.suppressed,
  });

  const QuarantineVisibility.suppressed()
    : candidates = const [],
      checkFailed = false,
      suppressed = true;

  const QuarantineVisibility.failed()
    : candidates = const [],
      checkFailed = true,
      suppressed = false;

  final List<QuarantinedSkdmCandidate> candidates;

  /// Cek karantina gagal (storage transient): status tidak diketahui.
  final bool checkFailed;

  /// Ditekan total (decoy): jangan tampilkan apa pun.
  final bool suppressed;

  bool get hasAny => candidates.isNotEmpty;

  /// Dismiss banner wajib terblokir bila ada kandidat atau cek gagal.
  bool get blocksDismiss => !suppressed && (hasAny || checkFailed);

  Set<String> get senderIds => {for (final c in candidates) c.senderId};

  Map<String, List<QuarantinedSkdmCandidate>> get bySender {
    final map = <String, List<QuarantinedSkdmCandidate>>{};
    for (final c in candidates) {
      map.putIfAbsent(c.senderId, () => []).add(c);
    }
    return map;
  }

  /// Gabungan id yang wajib dievaluasi permukaan: peserta + pengirim
  /// karantina (termasuk bukan peserta), tanpa owner sendiri.
  Set<String> memberIdsToEvaluate({
    required Iterable<String> participantIds,
    required String ownerId,
  }) {
    return {
      ...participantIds.where((id) => id.isNotEmpty && id != ownerId),
      ...senderIds.where((id) => id.isNotEmpty && id != ownerId),
    };
  }

  /// Muat visibilitas karantina. [cloakedGroupIds] adalah grup vault
  /// yang tersembunyi di sesi ini (guest); kandidatnya disaring, grup
  /// lain tetap terlihat — bukan blanket-return sesi guest.
  static Future<QuarantineVisibility> load({
    String? groupId,
    String? senderId,
    SenderKeyStore? store,
    bool? isDecoy,
    Set<String> cloakedGroupIds = const {},
  }) async {
    if (isDecoy ?? LocalMessageDatabase.instance.isDecoy) {
      return const QuarantineVisibility.suppressed();
    }
    try {
      final all = await (store ?? SqlCipherSenderKeyStore.instance)
          .getQuarantinedCandidates(groupId: groupId, senderId: senderId);
      final visible = cloakedGroupIds.isEmpty
          ? all
          : all.where((c) => !cloakedGroupIds.contains(c.groupId)).toList();
      return QuarantineVisibility(
        candidates: visible,
        checkFailed: false,
        suppressed: false,
      );
    } catch (_) {
      return const QuarantineVisibility.failed();
    }
  }
}
