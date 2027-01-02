import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../data/models/group_sender_key_models.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/group_e2ee_service.dart';
import '../../../data/services/group_key_distribution_service.dart';
import '../../../data/services/group_sender_key_store.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/services/supabase_service.dart';

/// Status hasil pemulihan satu ketuk kunci anggota grup v1.
enum GroupKeyRecoveryStatus {
  appliedAndRecovered,
  verifiedAwaitingSkdm,
  fingerprintChangedMidFlight,
  notActiveMember,
  guestCloakedBlocked,
  failed,
}

/// Ringkasan hasil operasi pemulihan satu ketuk yang jujur untuk UI.
@immutable
class GroupKeyRecoveryResult {
  final GroupKeyRecoveryStatus status;
  final int recoveredCount;
  final int unrecoverableCounterCount;
  final int remainingFailedCount;
  final List<int> appliedKeyIds;
  final bool requestedSkdm;
  final String? refreshedX25519Fingerprint;
  final String? refreshedEd25519Fingerprint;
  final String? errorMessage;

  /// C19: pemulihan grup berjalan di sesi kedua (guest) / ada grup bersama
  /// cloaked, sehingga trust global sengaja TIDAK ditandai. Pemanggil yang
  /// menandai trust sendiri wajib menghormati flag ini.
  final bool trustMarkSuppressed;

  const GroupKeyRecoveryResult({
    required this.status,
    this.recoveredCount = 0,
    this.unrecoverableCounterCount = 0,
    this.remainingFailedCount = 0,
    this.appliedKeyIds = const [],
    this.requestedSkdm = false,
    this.refreshedX25519Fingerprint,
    this.refreshedEd25519Fingerprint,
    this.errorMessage,
    this.trustMarkSuppressed = false,
  });

  bool get isSuccess =>
      status == GroupKeyRecoveryStatus.appliedAndRecovered ||
      status == GroupKeyRecoveryStatus.verifiedAwaitingSkdm;

  /// Pesan jujur untuk snackbar/dialog pasca-pemulihan sesuai hasil aktual.
  String buildHonestSummary(String memberName) {
    if (trustMarkSuppressed && isSuccess) {
      final counts = unrecoverableCounterCount > 0
          ? ' $unrecoverableCounterCount pesan sebelumnya terlewati dan perlu kirim ulang.'
          : recoveredCount > 0
              ? ' $recoveredCount pesan dipulihkan.'
              : remainingFailedCount > 0
                  ? ' $remainingFailedCount pesan lama belum pulih dan akan dicoba lagi.'
                  : '';
      return status == GroupKeyRecoveryStatus.verifiedAwaitingSkdm
          ? 'Kunci pesan grup $memberName sedang diminta untuk sesi ini; '
              'verifikasi kunci penuh dilakukan di sesi utama.$counts'
          : 'Pemulihan grup $memberName selesai untuk sesi ini; '
              'verifikasi kunci penuh dilakukan di sesi utama.$counts';
    }
    switch (status) {
      case GroupKeyRecoveryStatus.appliedAndRecovered:
        if (unrecoverableCounterCount > 0) {
          return 'Kunci $memberName terverifikasi. Pesan baru berikutnya akan terbaca; '
              '$unrecoverableCounterCount pesan sebelumnya terlewati dan perlu kirim ulang.';
        }
        if (recoveredCount > 0) {
          return 'Kunci $memberName terverifikasi. $recoveredCount pesan dipulihkan dan pesan baru akan terbaca.';
        }
        if (remainingFailedCount > 0) {
          return 'Kunci $memberName terverifikasi. Pesan baru berikutnya akan terbaca; '
              '$remainingFailedCount pesan lama belum pulih dan akan dicoba lagi.';
        }
        return 'Kunci $memberName terverifikasi. Pesan baru kini dapat dibaca.';
      case GroupKeyRecoveryStatus.verifiedAwaitingSkdm:
        if (remainingFailedCount > 0) {
          return 'Kunci $memberName terverifikasi. Kunci pesan grup sedang diminta secara otomatis; '
              '$remainingFailedCount pesan lama belum pulih.';
        }
        return 'Kunci $memberName terverifikasi. Kunci pesan grup sedang diminta secara otomatis.';
      case GroupKeyRecoveryStatus.fingerprintChangedMidFlight:
        return 'Sidik jari $memberName kembali berubah. Cocokkan ulang sidik jari terbaru sebelum memverifikasi.';
      case GroupKeyRecoveryStatus.notActiveMember:
        return '$memberName sudah tidak aktif di grup ini sehingga pemulihan dibatalkan.';
      case GroupKeyRecoveryStatus.guestCloakedBlocked:
        return 'Pemulihan tidak dijalankan pada ruang yang disembunyikan di sesi kedua.';
      case GroupKeyRecoveryStatus.failed:
        return errorMessage ?? 'Gagal memverifikasi kunci $memberName. Coba lagi nanti.';
    }
  }
}

/// Port opsional agar [GroupKeyRecoveryCoordinator] dapat diuji deterministik
/// tanpa jaringan atau Supabase live.
typedef PeerKeyFetcher = Future<({String? x25519PublicKey, String? ed25519IdentityKey})>
    Function(String userId);
typedef ActiveMemberChecker = Future<bool> Function(
  String groupId,
  String memberUserId,
  String ownerUserId,
);
typedef SharedGroupsFinder = Future<List<String>> Function(
  String ownerUserId,
  String peerUserId,
);
typedef SkdmRequester = Future<void> Function({
  required String groupId,
  required String currentUserId,
  required String targetSenderId,
  required int keyId,
});
typedef TargetedRetryRunner = Future<
    ({
      int recoveredCount,
      int unrecoverableCounterCount,
      int remainingFailedCount,
      bool fetchFailed,
    })> Function({
  required String roomId,
  required String senderId,
  int? keyId,
});

/// Koordinator tunggal single-flight untuk verifikasi sidik jari v1 dan
/// pemulihan Sender State grup (dipakai banner ChatScreen, Detail Grup,
/// dan Info Kontak).
class GroupKeyRecoveryCoordinator {
  GroupKeyRecoveryCoordinator({
    E2eeKeyTrustService? keyTrustService,
    GroupE2eeService? groupE2eeService,
    SenderKeyStore? senderKeyStore,
    GroupKeyDistributionService? distributionService,
    PeerKeyFetcher? peerKeyFetcher,
    ActiveMemberChecker? activeMemberChecker,
    SharedGroupsFinder? sharedGroupsFinder,
    SkdmRequester? skdmRequester,
    TargetedRetryRunner? targetedRetryRunner,
    bool Function(String groupId, String senderId)? guestCloakGuard,
    bool Function()? isDecoyChecker,
    bool Function()? isGuestChecker,
  })  : isGuestChecker = isGuestChecker,
        _keyTrustService = keyTrustService ?? E2eeKeyTrustService.instance,
        _groupE2eeService = groupE2eeService ?? GroupE2eeService.instance,
        _senderKeyStore = senderKeyStore ?? SqlCipherSenderKeyStore.instance,
        _distributionService =
            distributionService ?? GroupKeyDistributionService.instance,
        _peerKeyFetcher = peerKeyFetcher,
        _activeMemberChecker = activeMemberChecker,
        _sharedGroupsFinder = sharedGroupsFinder,
        _skdmRequester = skdmRequester,
        _targetedRetryRunner = targetedRetryRunner,
        _guestCloakGuard = guestCloakGuard,
        _isDecoyChecker = isDecoyChecker;

  static final GroupKeyRecoveryCoordinator instance =
      GroupKeyRecoveryCoordinator();

  final E2eeKeyTrustService _keyTrustService;
  final GroupE2eeService _groupE2eeService;
  final SenderKeyStore _senderKeyStore;
  final GroupKeyDistributionService _distributionService;
  final PeerKeyFetcher? _peerKeyFetcher;
  final ActiveMemberChecker? _activeMemberChecker;
  final SharedGroupsFinder? _sharedGroupsFinder;
  final SkdmRequester? _skdmRequester;
  final TargetedRetryRunner? _targetedRetryRunner;
  final bool Function(String groupId, String senderId)? _guestCloakGuard;
  final bool Function()? _isDecoyChecker;

  /// C19: pemeriksa sesi kedua (guest) untuk singleton produksi; diikat
  /// bersama `guestCloakGuard` dari lapisan provider (satu sumber sesi).
  /// Null = tidak diketahui; cek cloaked grup bersama tetap berlaku.
  bool Function()? isGuestChecker;

  final Map<String, Future<GroupKeyRecoveryResult>> _inFlight = {};

  bool _isCloaked(String groupId, String senderId) {
    try {
      final isDecoy =
          _isDecoyChecker?.call() ?? LocalMessageDatabase.instance.isDecoy;
      if (isDecoy) return true;
      final guard = _guestCloakGuard ?? _distributionService.guestCloakGuard;
      return guard?.call(groupId, senderId) ?? false;
    } catch (_) {
      // C19 fail-closed: guard sesi gagal dibaca = anggap cloaked, jangan
      // menandai trust global dari sesi yang tidak terbukti utama.
      return true;
    }
  }

  bool get _isGuestSession {
    try {
      return isGuestChecker?.call() ?? false;
    } catch (_) {
      return true;
    }
  }

  /// C19: apakah anggota ini punya grup bersama lain yang cloaked di sesi
  /// ini (kandidat karantina / daftar grup bersama). Error baca =
  /// fail-closed (suppress), bukan menganggap tidak ada grup cloaked.
  Future<bool> _hasCloakedSharedGroup({
    required String ownerUserId,
    required String memberUserId,
  }) async {
    try {
      final groupIds = <String>{
        for (final c in await _senderKeyStore.getQuarantinedCandidates(
          senderId: memberUserId,
        ))
          c.groupId,
      };
      final finder = _sharedGroupsFinder;
      if (finder != null) {
        groupIds.addAll(await finder(ownerUserId, memberUserId));
      }
      return groupIds.any((gid) => _isCloaked(gid, memberUserId));
    } catch (_) {
      return true;
    }
  }

  Future<({String? x25519PublicKey, String? ed25519IdentityKey})> _fetchFreshPeerKeys(
    String userId,
  ) async {
    final custom = _peerKeyFetcher;
    if (custom != null) return custom(userId);
    return E2eeService.instance.getPeerPublicKeys(userId);
  }

  /// Tri-state cek keanggotaan (C22 / R8): `true` aktif, `false` terbukti keluar,
  /// `null` error transient (jangan mengklaim bukan anggota).
  Future<bool?> _isActiveMember(
    String groupId,
    String memberUserId,
    String ownerUserId,
    ChatRepository chatRepository,
  ) async {
    final custom = _activeMemberChecker;
    if (custom != null) return custom(groupId, memberUserId, ownerUserId);
    try {
      final rows = await SupabaseService()
          .client
          .from('room_participants')
          .select('profile_id')
          .eq('room_id', groupId)
          .inFilter('profile_id', [memberUserId, ownerUserId])
          .isFilter('deleted_at', null);
      final ids = (rows as List)
          .map((p) => p['profile_id'] as String?)
          .whereType<String>()
          .where((id) => id.isNotEmpty)
          .toSet();
      // C22/R8: nol baris bukan bukti bukan-anggota (RLS/jaringan bisa
      // mengembalikan kosong sesaat); perlakukan transient.
      if (ids.isEmpty) return null;
      return ids.contains(memberUserId) && ids.contains(ownerUserId);
    } catch (_) {
      return null;
    }
  }

  Future<void> _requestSkdm({
    required String groupId,
    required String currentUserId,
    required String targetSenderId,
    required int keyId,
  }) async {
    final custom = _skdmRequester;
    if (custom != null) {
      await custom(
        groupId: groupId,
        currentUserId: currentUserId,
        targetSenderId: targetSenderId,
        keyId: keyId,
      );
      return;
    }
    final res = await _distributionService.requestSenderKeyFromMember(
      groupId: groupId,
      currentUserId: currentUserId,
      targetSenderId: targetSenderId,
      keyId: keyId,
      bypassCooldown: true,
      throwOnError: true,
    );
    if (!res.isSent) {
      if (res.outcome == SenderKeyRequestOutcome.cooldownSuppressed &&
          res.retryAfter != null) {
        final secs = res.retryAfter!.inSeconds.clamp(1, 3600);
        throw StateError(
          'Permintaan kunci grup sedang jeda ($secs dtk lagi). Coba lagi sebentar.',
        );
      }
      throw StateError(
        res.reason ?? 'Permintaan kunci grup belum terkirim.',
      );
    }
  }

  Future<
      ({
        int recoveredCount,
        int unrecoverableCounterCount,
        int remainingFailedCount,
        bool fetchFailed,
      })> _runTargetedRetry({
    required ChatRepository chatRepository,
    required String roomId,
    required String senderId,
    int? keyId,
  }) async {
    final custom = _targetedRetryRunner;
    if (custom != null) {
      return custom(roomId: roomId, senderId: senderId, keyId: keyId);
    }
    return chatRepository.retryTargetedGroupMessages(
      roomId: roomId,
      senderId: senderId,
      keyId: keyId,
    );
  }

  /// Operasi satu ketuk 7 langkah (single-flight per `(groupId, memberUserId)`).
  Future<GroupKeyRecoveryResult> verifyAndRecoverGroupMember({
    required String groupId,
    required String ownerUserId,
    required String memberUserId,
    required String displayedX25519Fingerprint,
    required String displayedEd25519Fingerprint,
    required ChatRepository chatRepository,
    int? preferredKeyId,
    bool suppressTrustMark = false,
  }) {
    final key = '$groupId:$memberUserId';
    final existing = _inFlight[key];
    if (existing != null) return existing;

    late final Future<GroupKeyRecoveryResult> future;
    future = _executeSingleGroupRecovery(
      groupId: groupId,
      ownerUserId: ownerUserId,
      memberUserId: memberUserId,
      displayedX25519Fingerprint: displayedX25519Fingerprint,
      displayedEd25519Fingerprint: displayedEd25519Fingerprint,
      chatRepository: chatRepository,
      preferredKeyId: preferredKeyId,
      suppressTrustMark: suppressTrustMark,
    ).whenComplete(() {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    });
    _inFlight[key] = future;
    return future;
  }

  Future<GroupKeyRecoveryResult> _executeSingleGroupRecovery({
    required String groupId,
    required String ownerUserId,
    required String memberUserId,
    required String displayedX25519Fingerprint,
    required String displayedEd25519Fingerprint,
    required ChatRepository chatRepository,
    int? preferredKeyId,
    bool suppressTrustMark = false,
  }) async {
    if (_isCloaked(groupId, memberUserId)) {
      return const GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.guestCloakedBlocked,
      );
    }

    // 1. Ambil ulang kunci profil segar dan pastikan sidik jari masih sama persis.
    String freshXFp = '';
    String freshEdFp = '';
    try {
      final freshKeys = await _fetchFreshPeerKeys(memberUserId);
      final xPub = freshKeys.x25519PublicKey;
      final edPub = freshKeys.ed25519IdentityKey;
      freshXFp = (xPub != null && xPub.isNotEmpty)
          ? E2eeService.getPublicKeyFingerprint(xPub)
          : '';
      freshEdFp = (edPub != null && edPub.isNotEmpty)
          ? E2eeService.getPublicKeyFingerprint(edPub)
          : '';
    } catch (_) {
      return const GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
        errorMessage: 'Gagal memeriksa kunci terbaru dari server. Coba lagi.',
      );
    }

    final normDispX = displayedX25519Fingerprint.trim();
    final normDispEd = displayedEd25519Fingerprint.trim();
    // C19 / R7: Sidik jari kosong bukan sukses dan bukan fingerprintChangedMidFlight.
    if (freshXFp.isEmpty ||
        freshEdFp.isEmpty ||
        normDispX.isEmpty ||
        normDispEd.isEmpty) {
      return const GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
        errorMessage:
            'Sidik jari enkripsi anggota belum lengkap atau gagal dimuat. Coba lagi.',
      );
    }
    if (freshXFp != normDispX || freshEdFp != normDispEd) {
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.fingerprintChangedMidFlight,
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }

    // 2. Pastikan pengirim masih anggota aktif grup (null = error transient).
    final isActive = await _isActiveMember(
      groupId,
      memberUserId,
      ownerUserId,
      chatRepository,
    );
    if (isActive == null) {
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
        errorMessage:
            'Gagal memverifikasi status keanggotaan grup. Periksa koneksi lalu coba lagi.',
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }
    if (!isActive) {
      return const GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.notActiveMember,
      );
    }

    // 3. Tandai sidik jari v1 persis itu terverifikasi (TIDAK bypass v2).
    // C19: verifikasi grup yang TERLIHAT di sesi kedua (guest) tidak boleh
    // menandai trust global — trust itu juga berlaku untuk kontak/grup
    // vault yang tidak terlihat di sesi ini (guest = master minus vault).
    // Suppress berlaku bila pemanggil meminta, sesi ini guest, atau ada
    // grup bersama cloaked; pemulihan grup terlihat tetap berjalan.
    final effectiveSuppressTrustMark = suppressTrustMark ||
        _isGuestSession ||
        await _hasCloakedSharedGroup(
          ownerUserId: ownerUserId,
          memberUserId: memberUserId,
        );
    final verifiedPrefix = effectiveSuppressTrustMark
        ? 'Verifikasi penuh belum dilakukan di sesi ini; '
        : 'Kunci terverifikasi, tetapi ';
    if (!effectiveSuppressTrustMark) {
    try {
      await _keyTrustService.markVerified(
        ownerUserId: ownerUserId,
        peerUserId: memberUserId,
        currentFingerprint: freshXFp,
        currentEd25519Fingerprint: freshEdFp.isNotEmpty ? freshEdFp : null,
        namespace: KeyTrustNamespace.v1,
      );
    } catch (_) {
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
        errorMessage: 'Gagal menyimpan status verifikasi kunci. Coba lagi.',
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }
    }

    // 4. Terapkan kandidat karantina yang sidik jari Ed25519-nya sama persis.
    final List<QuarantinedSkdmCandidate> candidates;
    try {
      candidates = await _senderKeyStore.getQuarantinedCandidates(
        groupId: groupId,
        senderId: memberUserId,
      );
    } catch (_) {
      // C22/R8: error storage karantina = transient, bukan "tidak ada kandidat".
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
          trustMarkSuppressed: effectiveSuppressTrustMark,
        errorMessage:
            '${verifiedPrefix}penyimpanan kunci grup sementara '
            'tidak dapat dibaca. Coba lagi.',
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }
    final matching = candidates
        .where((c) => c.identityEd25519Fingerprint == freshEdFp)
        .toList();

    if (matching.isNotEmpty) {
      final appliedKeyIds = <int>[];
      int totalRecovered = 0;
      int totalUnrecoverable = 0;
      int totalRemaining = 0;
      var anyFetchFailed = false;

      try {
        for (final candidate in matching) {
          await _groupE2eeService.replaceSenderStateWithVerifiedCandidate(
            groupId: groupId,
            senderId: memberUserId,
            keyId: candidate.keyId,
            chainKey: candidate.chainKey,
            signingPublicKeyBytes: candidate.signingPublicKeyBytes,
            counter: candidate.counter,
          );
          await _senderKeyStore.deleteQuarantinedCandidates(
            groupId: groupId,
            senderId: memberUserId,
            keyId: candidate.keyId,
            identityEd25519Fingerprint: freshEdFp,
          );
          appliedKeyIds.add(candidate.keyId);

          final retryRes = await _runTargetedRetry(
            chatRepository: chatRepository,
            roomId: groupId,
            senderId: memberUserId,
            keyId: candidate.keyId,
          );
          totalRecovered += retryRes.recoveredCount;
          totalUnrecoverable += retryRes.unrecoverableCounterCount;
          totalRemaining += retryRes.remainingFailedCount;
          // C19/R7: fetch envelope gagal di cabang karantina bukan sukses.
          if (retryRes.fetchFailed) anyFetchFailed = true;
        }
      } catch (_) {
        return GroupKeyRecoveryResult(
          status: GroupKeyRecoveryStatus.failed,
          trustMarkSuppressed: effectiveSuppressTrustMark,
          errorMessage:
              '${verifiedPrefix}pemulihan kunci pesan grup '
              'belum selesai. Coba lagi.',
          recoveredCount: totalRecovered,
          unrecoverableCounterCount: totalUnrecoverable,
          remainingFailedCount: totalRemaining,
          appliedKeyIds: appliedKeyIds,
          refreshedX25519Fingerprint: freshXFp,
          refreshedEd25519Fingerprint: freshEdFp,
        );
      }

      if (anyFetchFailed) {
        return GroupKeyRecoveryResult(
          status: GroupKeyRecoveryStatus.failed,
          trustMarkSuppressed: effectiveSuppressTrustMark,
          errorMessage:
              '${verifiedPrefix}kunci terpasang, tetapi gagal mengambil '
              'pesan lama untuk dipulihkan. Coba lagi.',
          recoveredCount: totalRecovered,
          unrecoverableCounterCount: totalUnrecoverable,
          remainingFailedCount: totalRemaining,
          appliedKeyIds: appliedKeyIds,
          refreshedX25519Fingerprint: freshXFp,
          refreshedEd25519Fingerprint: freshEdFp,
        );
      }

      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.appliedAndRecovered,
          trustMarkSuppressed: effectiveSuppressTrustMark,
        recoveredCount: totalRecovered,
        unrecoverableCounterCount: totalUnrecoverable,
        remainingFailedCount: totalRemaining,
        appliedKeyIds: appliedKeyIds,
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }

    // 5. Jika kandidat belum ada, kirim group_sk_request untuk grup/pengirim/keyId relevan.
    final reqKeyId = preferredKeyId ?? 1;
    try {
      await _requestSkdm(
        groupId: groupId,
        currentUserId: ownerUserId,
        targetSenderId: memberUserId,
        keyId: reqKeyId,
      );
    } on ProtocolV2DowngradeBlockedException {
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
          trustMarkSuppressed: effectiveSuppressTrustMark,
        errorMessage:
            '${verifiedPrefix}permintaan kunci grup tertahan karena '
            'Enkripsi v2 belum siap. Muat ulang enkripsi v2 lalu coba lagi.',
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    } catch (_) {
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
          trustMarkSuppressed: effectiveSuppressTrustMark,
        errorMessage:
            '${verifiedPrefix}gagal meminta kunci pesan grup. '
            'Periksa koneksi lalu coba lagi.',
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }

    // 6. Retry terarah pesan gagal bila ada state yang sudah cocok.
    final ({
      int recoveredCount,
      int unrecoverableCounterCount,
      int remainingFailedCount,
      bool fetchFailed,
    }) retryRes;
    try {
      retryRes = await _runTargetedRetry(
        chatRepository: chatRepository,
        roomId: groupId,
        senderId: memberUserId,
      );
    } catch (_) {
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
          trustMarkSuppressed: effectiveSuppressTrustMark,
        errorMessage:
            '${verifiedPrefix}kunci diminta, tetapi pemulihan pesan lama '
            'belum selesai. Coba lagi.',
        requestedSkdm: true,
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }
    if (retryRes.fetchFailed) {
      return GroupKeyRecoveryResult(
        status: GroupKeyRecoveryStatus.failed,
          trustMarkSuppressed: effectiveSuppressTrustMark,
        errorMessage:
            '${verifiedPrefix}gagal mengambil pesan lama untuk dipulihkan. Coba lagi.',
        recoveredCount: retryRes.recoveredCount,
        unrecoverableCounterCount: retryRes.unrecoverableCounterCount,
        remainingFailedCount: retryRes.remainingFailedCount,
        requestedSkdm: true,
        refreshedX25519Fingerprint: freshXFp,
        refreshedEd25519Fingerprint: freshEdFp,
      );
    }

    return GroupKeyRecoveryResult(
      status: GroupKeyRecoveryStatus.verifiedAwaitingSkdm,
          trustMarkSuppressed: effectiveSuppressTrustMark,
      recoveredCount: retryRes.recoveredCount,
      unrecoverableCounterCount: retryRes.unrecoverableCounterCount,
      remainingFailedCount: retryRes.remainingFailedCount,
      requestedSkdm: true,
      refreshedX25519Fingerprint: freshXFp,
      refreshedEd25519Fingerprint: freshEdFp,
    );
  }

  /// Dipanggil dari Info Kontak saat verifikasi namespace v1 dilakukan:
  /// memulihkan seluruh grup aktif bersama (termasuk yang memiliki kandidat karantina).
  Future<GroupKeyRecoveryResult> recoverSharedGroupsForVerifiedContact({
    required String ownerUserId,
    required String peerUserId,
    required String displayedX25519Fingerprint,
    required String displayedEd25519Fingerprint,
    required ChatRepository chatRepository,
  }) {
    final key = 'contact:$peerUserId';
    final existing = _inFlight[key];
    if (existing != null) return existing;

    late final Future<GroupKeyRecoveryResult> future;
    future = () async {
      // C19 / R7: Tolak verifikasi bila sidik jari yang ditampilkan kosong.
      final normX = displayedX25519Fingerprint.trim();
      final normEd = displayedEd25519Fingerprint.trim();
      if (normX.isEmpty || normEd.isEmpty) {
        return const GroupKeyRecoveryResult(
          status: GroupKeyRecoveryStatus.failed,
          errorMessage:
              'Sidik jari enkripsi kontak belum lengkap. Muat ulang lalu coba lagi.',
        );
      }

      // Ambil daftar kandidat karantina untuk peer ini terlebih dahulu.
      final List<QuarantinedSkdmCandidate> quarantined;
      try {
        quarantined = await _senderKeyStore.getQuarantinedCandidates(
          senderId: peerUserId,
        );
      } catch (_) {
        return const GroupKeyRecoveryResult(
          status: GroupKeyRecoveryStatus.failed,
          errorMessage:
              'Penyimpanan kunci grup sementara tidak dapat dibaca. Coba lagi.',
        );
      }
      final groupIds = <String>{
        for (final c in quarantined) c.groupId,
      };
      final customFinder = _sharedGroupsFinder;
      if (customFinder != null) {
        try {
          groupIds.addAll(await customFinder(ownerUserId, peerUserId));
        } catch (_) {
          return const GroupKeyRecoveryResult(
            status: GroupKeyRecoveryStatus.failed,
            errorMessage:
                'Gagal memeriksa grup bersama kontak ini. Coba lagi.',
          );
        }
      }

      final visibleGroupIds =
          groupIds.where((gid) => !_isCloaked(gid, peerUserId)).toList();
      // C19: grup cloaked sebagian TIDAK disaring keluar dari agregasi —
      // sukses grup terlihat bukan sukses penuh selama ada grup cloaked.
      final cloakedGroupCount = groupIds.length - visibleGroupIds.length;

      if (visibleGroupIds.isEmpty) {
        if (groupIds.isNotEmpty) {
          // Semua grup berkandidat tersembunyi di sesi ini: bukan sukses,
          // dan jangan mengakui karantina lewat markVerified dari sini.
          return const GroupKeyRecoveryResult(
            status: GroupKeyRecoveryStatus.guestCloakedBlocked,
          );
        }
        // C19: di sesi kedua trust global tidak ditandai walau tidak ada
        // grup berkandidat; pemanggil menghormati trustMarkSuppressed.
        final guestSuppress = _isGuestSession;
        if (!guestSuppress) {
        try {
          await _keyTrustService.markVerified(
          ownerUserId: ownerUserId,
          peerUserId: peerUserId,
          currentFingerprint: normX,
            currentEd25519Fingerprint: normEd,
            namespace: KeyTrustNamespace.v1,
          );
        } catch (_) {
          return const GroupKeyRecoveryResult(
            status: GroupKeyRecoveryStatus.failed,
            errorMessage:
                'Gagal menyimpan status verifikasi kunci. Coba lagi.',
          );
        }
        }
        unawaited(
          chatRepository.invalidateDirectRoomKeyAndRetry(
            peerUserId: peerUserId,
            refreshV2: false,
          ),
        );
        return GroupKeyRecoveryResult(
          status: GroupKeyRecoveryStatus.appliedAndRecovered,
          trustMarkSuppressed: guestSuppress,
          refreshedX25519Fingerprint: normX,
          refreshedEd25519Fingerprint: normEd,
        );
      }

      int totalRecovered = 0;
      int totalUnrecoverable = 0;
      int totalRemaining = 0;
      final appliedKeyIds = <int>[];
      bool requestedSkdm = false;
      bool anyApplied = false;
      bool anyAwaiting = false;
      var failedGroups = 0;
      var notActiveGroups = 0;
      var cloakedGroups = cloakedGroupCount;
      var anyTrustSuppressed = cloakedGroupCount > 0 || _isGuestSession;
      String? firstFailureMessage;

      for (final groupId in visibleGroupIds) {
        final res = await verifyAndRecoverGroupMember(
          groupId: groupId,
          ownerUserId: ownerUserId,
          memberUserId: peerUserId,
          displayedX25519Fingerprint: displayedX25519Fingerprint,
          displayedEd25519Fingerprint: displayedEd25519Fingerprint,
          chatRepository: chatRepository,
          suppressTrustMark: cloakedGroupCount > 0 || _isGuestSession,
        );
        if (res.status == GroupKeyRecoveryStatus.fingerprintChangedMidFlight) {
          return GroupKeyRecoveryResult(
            status: res.status,
            recoveredCount: totalRecovered + res.recoveredCount,
            unrecoverableCounterCount:
                totalUnrecoverable + res.unrecoverableCounterCount,
            remainingFailedCount: totalRemaining + res.remainingFailedCount,
            appliedKeyIds: [...appliedKeyIds, ...res.appliedKeyIds],
            trustMarkSuppressed: anyTrustSuppressed || res.trustMarkSuppressed,
            requestedSkdm: requestedSkdm || res.requestedSkdm,
            refreshedX25519Fingerprint: res.refreshedX25519Fingerprint,
            refreshedEd25519Fingerprint: res.refreshedEd25519Fingerprint,
          );
        }
        switch (res.status) {
          case GroupKeyRecoveryStatus.appliedAndRecovered:
            anyApplied = true;
            appliedKeyIds.addAll(res.appliedKeyIds);
          case GroupKeyRecoveryStatus.verifiedAwaitingSkdm:
            anyAwaiting = true;
          case GroupKeyRecoveryStatus.failed:
            failedGroups++;
            firstFailureMessage ??= res.errorMessage;
          case GroupKeyRecoveryStatus.notActiveMember:
            notActiveGroups++;
          case GroupKeyRecoveryStatus.guestCloakedBlocked:
            cloakedGroups++;
          case GroupKeyRecoveryStatus.fingerprintChangedMidFlight:
            break;
        }
        if (res.requestedSkdm) requestedSkdm = true;
        if (res.trustMarkSuppressed) anyTrustSuppressed = true;
        totalRecovered += res.recoveredCount;
        totalUnrecoverable += res.unrecoverableCounterCount;
        totalRemaining += res.remainingFailedCount;
      }

      // C19/R7: agregasi jujur — semua/sebagian grup gagal bukan sukses.
      final incomplete = failedGroups + notActiveGroups + cloakedGroups;
      if (incomplete > 0) {
        final onlyNotActive = notActiveGroups == groupIds.length &&
            !anyApplied &&
            !anyAwaiting;
        final onlyCloaked = cloakedGroups == groupIds.length &&
            !anyApplied &&
            !anyAwaiting;
        return GroupKeyRecoveryResult(
          status: onlyNotActive
              ? GroupKeyRecoveryStatus.notActiveMember
              : onlyCloaked
                  ? GroupKeyRecoveryStatus.guestCloakedBlocked
                  : GroupKeyRecoveryStatus.failed,
          errorMessage: onlyNotActive || onlyCloaked
              ? null
              : (anyApplied || anyAwaiting
                  ? 'Sebagian grup belum pulih ($incomplete dari '
                      '${groupIds.length} grup). Coba lagi untuk '
                      'menyelesaikan sisanya.'
                  : firstFailureMessage ??
                      'Pemulihan kunci grup belum berhasil. Coba lagi.'),
          recoveredCount: totalRecovered,
          unrecoverableCounterCount: totalUnrecoverable,
          remainingFailedCount: totalRemaining,
          appliedKeyIds: appliedKeyIds,
          trustMarkSuppressed: anyTrustSuppressed,
          requestedSkdm: requestedSkdm,
          refreshedX25519Fingerprint: displayedX25519Fingerprint,
          refreshedEd25519Fingerprint: displayedEd25519Fingerprint,
        );
      }
      return GroupKeyRecoveryResult(
        status: anyApplied
            ? GroupKeyRecoveryStatus.appliedAndRecovered
            : GroupKeyRecoveryStatus.verifiedAwaitingSkdm,
        recoveredCount: totalRecovered,
        unrecoverableCounterCount: totalUnrecoverable,
        remainingFailedCount: totalRemaining,
        appliedKeyIds: appliedKeyIds,
        trustMarkSuppressed: anyTrustSuppressed,
        requestedSkdm: requestedSkdm,
        refreshedX25519Fingerprint: displayedX25519Fingerprint,
        refreshedEd25519Fingerprint: displayedEd25519Fingerprint,
      );
    }().whenComplete(() {
      if (identical(_inFlight[key], future)) {
        _inFlight.remove(key);
      }
    });
    _inFlight[key] = future;
    return future;
  }

  /// Helper untuk mengetahui apakah masih ada kandidat karantina aktif bagi
  /// `(groupId, senderId)` yang belum kedaluwarsa.
  static Future<List<QuarantinedSkdmCandidate>> activeCandidatesFor({
    required String groupId,
    required String senderId,
    SenderKeyStore? store,
  }) {
    return (store ?? SqlCipherSenderKeyStore.instance).getQuarantinedCandidates(
      groupId: groupId,
      senderId: senderId,
    );
  }
}
