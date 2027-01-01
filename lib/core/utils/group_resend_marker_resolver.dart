import '../../data/models/message_model.dart';
import '../../data/services/group_e2ee_service.dart';
import 'e2ee_sentinel_presenter.dart';

/// Peran penanda sistem kirim ulang pesan grup (Opsi A).
enum GroupResendMarkerRole {
  /// Pengirim asli yang memiliki plaintext pesan dan dapat mengirim ulang.
  senderActionable,

  /// Pengirim asli, tetapi pesan asli tidak tersedia sebagai plaintext/teks.
  senderUnavailable,

  /// Anggota yang sudah mengirim permintaan kirim ulang untuk pesan ini.
  requesterPending,

  /// Anggota lain yang hanya melihat penanda tunggu tanpa aksi.
  observerWaiting,
}

/// Ringkasan satu penanda kirim ulang yang menempel pada sebuah pesan asli grup.
class GroupResendMarkerState {
  final String originalMessageId;
  final GroupResendMarkerRole role;
  final int requesterCount;
  final bool requestedByMe;
  final DateTime latestRequestAt;

  const GroupResendMarkerState({
    required this.originalMessageId,
    required this.role,
    required this.requesterCount,
    required this.requestedByMe,
    required this.latestRequestAt,
  });

  bool get canApprove => role == GroupResendMarkerRole.senderActionable;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is GroupResendMarkerState &&
          runtimeType == other.runtimeType &&
          originalMessageId == other.originalMessageId &&
          role == other.role &&
          requesterCount == other.requesterCount &&
          requestedByMe == other.requestedByMe &&
          latestRequestAt == other.latestRequestAt;

  @override
  int get hashCode => Object.hash(
    originalMessageId,
    role,
    requesterCount,
    requestedByMe,
    latestRequestAt,
  );
}

class _ResendRequestAccumulator {
  final Set<String> requesterIds = <String>{};
  DateTime latestRequestAt;

  _ResendRequestAccumulator(this.latestRequestAt);
}

/// Menyaring pesan permintaan kirim ulang grup dan menggabungkannya menjadi
/// satu penanda sistem kecil per pesan asli (tanpa bubble permintaan menetap).
class GroupResendMarkerResolver {
  const GroupResendMarkerResolver._();

  static const String controlAppendOnlyResentReplyText =
      'Pembaruan pesan telah dikirim ulang.';
  static const String controlSkdmResentReplyText =
      'Kunci pesan grup telah dikirim ulang.';
  static const String controlMetaMissingSkdmResyncedReplyText =
      'Kunci grup aktif sudah disinkronkan ulang, tetapi pembaruan pesan lama (seperti edit atau reaksi) tidak lagi tersimpan di perangkat pengirim.';
  static const String controlMetaMissingUnavailableReplyText =
      'Pembaruan pesan lama tidak lagi tersimpan di perangkat pengirim sehingga tidak dapat dipulihkan.';

  static const Set<String> fullRecoveryControlReplyTexts = {
    controlAppendOnlyResentReplyText,
    controlSkdmResentReplyText,
  };

  /// Apakah [msg] merupakan pesan permintaan kirim ulang grup berbasis teks
  /// yang mengutip pesan asli (`replyToId` terisi).
  static bool isResendRequestMessage(Message msg) {
    return msg.type == MessageType.text &&
        !msg.isDeleted &&
        !msg.isSilentDeleted &&
        msg.content == GroupE2eeService.groupResendRequestText &&
        msg.replyToId != null &&
        msg.replyToId!.isNotEmpty;
  }

  /// Apakah [message] merupakan sentinel kontrol permanen yang sudah
  /// benar-benar dipulihkan penuh oleh balasan resmi pengirim asli yang
  /// mengutip `message.id`. Balasan jujur meta-absen/tidak tersedia TIDAK
  /// menyembunyikan sentinel agar peminta tidak kehilangan informasi.
  static bool isFulfilledPermanentControlSentinel({
    required Message message,
    required List<Message> messages,
  }) {
    if (!message.isControlEvent || !message.isPermanentDecryptFailure) {
      return false;
    }
    DateTime? latestRequestAt;
    for (final m in messages) {
      if (m.replyToId == message.id && isResendRequestMessage(m)) {
        final reqTime = m.createdAt.toUtc();
        if (latestRequestAt == null || reqTime.isAfter(latestRequestAt)) {
          latestRequestAt = reqTime;
        }
      }
    }
    return messages.any((r) {
      if (r.id == message.id) return false;
      if (r.isDeleted || r.isSilentDeleted) return false;
      if (r.senderId != message.senderId) return false;
      if (r.replyToId != message.id) return false;
      if (isResendRequestMessage(r)) return false;
      if (E2eeSentinelPresenter.isSentinel(r.content)) return false;
      if (latestRequestAt != null &&
          !r.isSending &&
          r.createdAt.toUtc().isBefore(latestRequestAt)) {
        return false;
      }
      return fullRecoveryControlReplyTexts.contains(r.content.trim());
    });
  }

  /// Menyusun peta `originalMessageId -> GroupResendMarkerState` untuk ruang
  /// grup maupun 1:1 (tanpa format wire/protokol baru).
  static Map<String, GroupResendMarkerState> resolve({
    required List<Message> messages,
    required String? currentUserId,
    required bool isGroup,
    Set<String> inFlightRequestedMessageIds = const {},
    DateTime? now,
  }) {
    final byId = <String, Message>{};
    final requestsByTarget = <String, _ResendRequestAccumulator>{};
    final repliesByTarget = <String, List<Message>>{};

    for (final msg in messages) {
      byId[msg.id] = msg;
      final targetId = msg.replyToId;
      if (targetId == null || targetId.isEmpty) continue;

      if (isResendRequestMessage(msg)) {
        final reqTime = msg.createdAt.toUtc();
        final acc = requestsByTarget[targetId];
        if (acc == null) {
          requestsByTarget[targetId] = _ResendRequestAccumulator(reqTime)
            ..requesterIds.add(msg.senderId);
        } else {
          acc.requesterIds.add(msg.senderId);
          if (reqTime.isAfter(acc.latestRequestAt)) {
            acc.latestRequestAt = reqTime;
          }
        }
      } else if (!msg.isDeleted && !msg.isSilentDeleted) {
        repliesByTarget.putIfAbsent(targetId, () => <Message>[]).add(msg);
      }
    }

    if (currentUserId != null && inFlightRequestedMessageIds.isNotEmpty) {
      final fallbackTime = (now ?? DateTime.now().toUtc()).toUtc();
      for (final targetId in inFlightRequestedMessageIds) {
        final acc = requestsByTarget[targetId];
        if (acc == null) {
          requestsByTarget[targetId] = _ResendRequestAccumulator(fallbackTime)
            ..requesterIds.add(currentUserId);
        } else {
          acc.requesterIds.add(currentUserId);
        }
      }
    }

    if (requestsByTarget.isEmpty) return const {};

    final result = <String, GroupResendMarkerState>{};
    for (final entry in requestsByTarget.entries) {
      final targetId = entry.key;
      final info = entry.value;
      final original = byId[targetId];
      if (original == null || original.isDeleted || original.isSilentDeleted) {
        continue;
      }

      final originalIsSentinel = E2eeSentinelPresenter.isSentinel(
        original.content,
      );
      final replies = repliesByTarget[targetId];
      final isFulfilled = replies != null &&
          replies.any((r) {
            if (r.id == original.id) return false;
            if (r.senderId != original.senderId) return false;
            if (E2eeSentinelPresenter.isSentinel(r.content)) return false;
            if (!r.isSending &&
                r.createdAt.toUtc().isBefore(info.latestRequestAt)) {
              return false;
            }
            if (!originalIsSentinel) {
              // Sisi pengirim asli & anggota pembaca: isi & media harus identik
              // agar balasan biasa dari pengirim tidak memadamkan penanda.
              return r.type == original.type &&
                  r.content == original.content &&
                  r.mediaUrl == original.mediaUrl;
            }
            // Batas jujur yang diterima (Keputusan 5A — tanpa perubahan protokol):
            // Di sisi peminta, pesan asli masih berupa sentinel (tanpa plaintext
            // lokal), sehingga kesamaan isi tidak dapat diverifikasi secara lokal.
            // Setiap balasan non-sentinel terbaca dari pengirim asli yang
            // mengutip pesan asli sesudah permintaan akan memadamkan penanda di
            // sisi peminta.
            return r.content.trim().isNotEmpty ||
                (r.mediaUrl?.isNotEmpty ?? false);
          });

      if (isFulfilled) continue;

      final isOriginalSender =
          currentUserId != null && original.senderId == currentUserId;
      final requestedByMe =
          currentUserId != null && info.requesterIds.contains(currentUserId);

      final nowUtc = (now ?? DateTime.now().toUtc()).toUtc();
      final isExpired = original.autoDeleteAt != null &&
          !original.autoDeleteAt!.toUtc().isAfter(nowUtc);
      final GroupResendMarkerRole role;
      if (isOriginalSender) {
        final canApprove = !original.isViewOnce &&
            !originalIsSentinel &&
            !isExpired &&
            (original.content.isNotEmpty ||
                (original.mediaUrl?.isNotEmpty ?? false));
        role = canApprove
            ? GroupResendMarkerRole.senderActionable
            : GroupResendMarkerRole.senderUnavailable;
      } else if (requestedByMe) {
        role = GroupResendMarkerRole.requesterPending;
      } else {
        role = GroupResendMarkerRole.observerWaiting;
      }

      result[targetId] = GroupResendMarkerState(
        originalMessageId: targetId,
        role: role,
        requesterCount: info.requesterIds.length,
        requestedByMe: requestedByMe,
        latestRequestAt: info.latestRequestAt,
      );
    }

    return result;
  }
}
