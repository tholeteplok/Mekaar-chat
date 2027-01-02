import 'dart:async';
import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../features/auth/services/new_device_clean_slate_service.dart';
import '../models/group_sender_key_models.dart';
import '../models/group_skdm_models.dart';
import '../models/message_model.dart';
import '../repositories/chat_repository.dart';
import 'e2ee_key_trust_service.dart';
import 'e2ee_service.dart';
import 'group_e2ee_service.dart';
import 'group_sender_key_store.dart';
import 'local_message_database.dart';
import 'pending_key_outcome_classifier.dart';
import 'protocol_v2_service.dart';
import 'supabase_service.dart';

/// Klasifikasi hasil pemrosesan pesan kontrol E2EE (SKDM / SK Request) (T1).
enum SystemControlProcessOutcome {
  /// Berhasil diproses/didaftarkan — boleh ditandai terproses & disembunyikan permanen.
  processed,

  /// Penolakan permanen terverifikasi (versi tak didukung, bukan anggota aktif,
  /// senderId tidak cocok, kedaluwarsa/future-skew, tanda tangan salah dengan kunci segar)
  /// — boleh ditandai terproses & disembunyikan permanen.
  permanentReject,

  /// Kegagalan sementara (error jaringan/timeout, identitas belum terambil,
  /// exception tak terduga) — JANGAN sembunyikan di server & JANGAN tandai permanen;
  /// tetap disembunyikan dari UI agar bisa dicoba ulang pada sinkronisasi berikutnya.
  transientFailure,

  /// SKDM valid tetapi konflik signing key dengan state lokal yang sudah ada.
  /// Kandidat telah disimpan persisten ke karantina; boleh terminal di server
  /// namun TIDAK boleh dianggap sukses pasang atau memicu retry sebelum verifikasi.
  quarantinedConflict,
}

/// Event pemberitahuan saat konflik SKDM dikarantina atau otomatis diterapkan
/// setelah sidik jari Ed25519 terverifikasi persis.
class GroupKeyConflictEvent {
  final String groupId;
  final String senderId;
  final int keyId;
  final String identityEd25519Fingerprint;
  final bool autoApplied;

  const GroupKeyConflictEvent({
    required this.groupId,
    required this.senderId,
    required this.keyId,
    required this.identityEd25519Fingerprint,
    required this.autoApplied,
  });
}

/// Kategori alasan hasil pemrosesan SKDM / SK Request yang aman dicatat
/// (tanpa materi kunci atau payload).
enum SkdmFailureReason {
  none,
  unsupportedVersion,
  senderMismatch,
  expiredOrFutureSkew,
  membershipDenied,
  membershipCheckTransient,
  identityKeyMissing,
  signatureInvalidFreshKey,
  signingKeyConflictQuarantined,
  quarantineStoreFailed,
  trustStoreTransient,
  invalidChainBackfill,
  parseFailed,
  sendFailed,
  peerIdentityFrozen,
  v2DowngradeBlocked,
  staleEpoch,
  ledgerPersistFailed,
  keyIdUnavailable,
  terminalMarkingUnproven,
  unexpectedError,
}

/// Ringkasan hasil distribusi SKDM per anggota (non-senyap).
class SkdmDistributionReport {
  final int attempted;
  final int succeeded;
  final int failed;
  final List<String> succeededMemberIds;
  final List<String> frozenMemberIds;
  final List<String> v2DowngradeBlockedMemberIds;
  final List<String> failedMemberIds;
  final List<String> deniedMemberIds;
  final bool identityPublished;
  final bool ledgerPersistFailed;

  /// Epoch basi ditemui selama distribusi (record pemenang didistribusikan
  /// ulang; `true` juga bila akhirnya sukses) (C13/C14).
  final bool staleEpoch;

  /// Sebab spesifik per anggota yang menghalangi (C13/R5) — bukan generik.
  final Map<String, SkdmFailureReason> failureCausesByMember;

  const SkdmDistributionReport({
    required this.attempted,
    required this.succeeded,
    required this.failed,
    this.succeededMemberIds = const [],
    this.frozenMemberIds = const [],
    this.v2DowngradeBlockedMemberIds = const [],
    this.failedMemberIds = const [],
    this.deniedMemberIds = const [],
    this.identityPublished = true,
    this.ledgerPersistFailed = false,
    this.staleEpoch = false,
    this.failureCausesByMember = const {},
  });

  bool get allSucceeded =>
      identityPublished &&
      !ledgerPersistFailed &&
      failed == 0 &&
      frozenMemberIds.isEmpty &&
      v2DowngradeBlockedMemberIds.isEmpty;
  bool get hasAnyFailure =>
      !identityPublished ||
      ledgerPersistFailed ||
      failed > 0 ||
      frozenMemberIds.isNotEmpty ||
      v2DowngradeBlockedMemberIds.isNotEmpty;
}

/// Hasil terstruktur pemrosesan pesan kontrol sistem E2EE beserta alasan aman.
class SystemControlProcessResult {
  const SystemControlProcessResult({
    required this.outcome,
    required this.reason,
  });

  final SystemControlProcessOutcome outcome;
  final SkdmFailureReason reason;
}

/// Hasil terstruktur permintaan ulang SKDM (R6/C16).
enum SenderKeyRequestOutcome {
  sent,
  cooldownSuppressed,
  inFlightDeduped,
  blockedSessionOrCloak,
  failed,
}

class SenderKeyRequestResult {
  final SenderKeyRequestOutcome outcome;
  final Duration? retryAfter;
  final Object? error;
  final String? reason;

  const SenderKeyRequestResult({
    required this.outcome,
    this.retryAfter,
    this.error,
    this.reason,
  });

  bool get isSent => outcome == SenderKeyRequestOutcome.sent;
}

/// Token kepemilikan lock distribusi per grup di Zone (C3).
/// Dimatikan di `finally` agar callback lolos (`Timer`/`unawaited`) tidak reentrant.
class _DistLockOwnershipToken {
  bool active = true;
}

/// Entri antrean FIFO lock distribusi yang aman terhadap timeout waiter (R8/C23).
class _FifoLockWaiter {
  final Completer<void> grant = Completer<void>();
  bool cancelled = false;
}

class _FifoLockQueue {
  bool held = false;
  final List<_FifoLockWaiter> waiters = <_FifoLockWaiter>[];
}

/// Service untuk orkestrasi distribusi Sender Key Distribution Message (SKDM),
/// penanganan rekeying otomatis saat perubahan keanggotaan grup, serta mekanisme
/// self-healing request key antar-anggota grup.
class GroupKeyDistributionService {
  GroupKeyDistributionService({
    GroupE2eeService? groupE2eeService,
    ChatRepository? chatRepository,
    SenderKeyStore? senderKeyStore,
    SupabaseService? supabaseService,
    E2eeKeyTrustService? keyTrustService,
    Future<String?> Function(String userId)? identityKeyResolver,
    Future<bool> Function(String groupId, String senderId, String currentUserId)?
        membershipVerifier,
  })  : _groupE2eeService = groupE2eeService ?? GroupE2eeService.instance,
        _chatRepository = chatRepository ?? ChatRepository(SupabaseService()),
        _senderKeyStore = senderKeyStore ?? SqlCipherSenderKeyStore.instance,
        _supabase = supabaseService ?? SupabaseService(),
        _keyTrustService = keyTrustService ?? E2eeKeyTrustService.instance,
        _identityKeyResolver = identityKeyResolver,
        _membershipVerifier = membershipVerifier;

  static final GroupKeyDistributionService instance =
      GroupKeyDistributionService();

  static final Logger _logger = Logger();
  static final Ed25519 _ed25519 = Ed25519();
  static const Duration _controlCooldown = Duration(seconds: 15);
  static const Duration signatureFailureCooldown = Duration(minutes: 5);
  static const Duration _publishedIdentityCacheTtl = Duration(seconds: 60);
  static const String controlTypeSkUnavailable = 'group_sk_unavailable';
  static const int maxPendingRetryAttempts = 6;
  static const Duration defaultLockTimeout = Duration(seconds: 20);
  static const Duration defaultLockOperationTimeout = Duration(seconds: 25);

  final GroupE2eeService _groupE2eeService;
  final ChatRepository _chatRepository;
  final SenderKeyStore _senderKeyStore;
  final SupabaseService _supabase;
  final E2eeKeyTrustService _keyTrustService;
  final Future<String?> Function(String userId)? _identityKeyResolver;
  final Future<bool> Function(
      String groupId, String senderId, String currentUserId)? _membershipVerifier;

  final Map<String, String> _identityKeyCache = {};
  final Map<String, String> _publishedIdentityKeyCache = {};
  final Map<String, DateTime> _publishedIdentityKeyCacheAt = {};
  final Map<String, DateTime> _skRequestCooldown = {};
  final Map<String, Future<SenderKeyRequestResult>> _inFlightSkRequests = {};
  final Map<String, DateTime> _sigFailureRequestCooldown = {};
  final Map<String, Future<bool>> _inFlightSigFailureRequests = {};
  final Map<String, DateTime> _skReplyCooldown = {};
  final Map<String, DateTime> _skUnavailableCooldown = {};
  final Map<SkdmFailureReason, int> _diagnosticsCounters = {};
  final Set<String> _undecryptableControlIds = {};
  final Set<String> _terminalControlIdsCache = {};
  final StreamController<GroupKeyConflictEvent> _conflictController =
      StreamController<GroupKeyConflictEvent>.broadcast();

  /// Hook opsional dipanggil saat `group_sk_unavailable` terverifikasi diterima
  /// untuk mengeskalasi pesan pending ke status terminal jujur (R6/C17).
  Future<void> Function({
    required String groupId,
    required String senderId,
    required int requestedKeyId,
  })? onKeyUnavailableReceived;

  /// Hook kelayakan sesi untuk runner pending durabel (R6 / Adendum 4).
  bool Function(String userId)? pendingRetrySessionGuard;

  /// Probe dekripsi tuple pending untuk runner (C15): mencoba mendekripsi
  /// pesan tuple ini tanpa menuntut room terbuka. Absen = bukti plaintext
  /// tidak dapat diperoleh, sehingga runner tidak menaikkan attempt dan
  /// tidak mengeskalasi terminal (fail-closed, classifier bersama).
  Future<PendingPlaintextProbeResult> Function({
    required String groupId,
    required String senderId,
    required int keyId,
  })? pendingPlaintextProbe;

  /// Hook pengujian daftar grup bersama untuk redistribusi C14.
  @visibleForTesting
  Future<List<String>> Function({
    required String currentUserId,
    required String memberId,
  })? sharedGroupIdsFetcherForTest;

  @visibleForTesting
  Duration? lockTimeoutOverride;

  static final Map<String, _FifoLockQueue> _groupDistLockQueues = {};
  static final Object _groupDistLockZoneKey = Object();

  /// Menjalankan [action] di dalam serialisasi distribusi `dist:<groupId>` (C3 / R8 / C23).
  /// Menggunakan antrean FIFO aman-timeout: waiter yang timeout hanya menandai dirinya
  /// `cancelled` tanpa melepas lock milik pemegang aktif.
  Future<T> runSenderKeyGroupSerialized<T>(
    String groupId,
    Future<T> Function() action, {
    Duration? acquireTimeout,
    Duration? operationTimeout,
  }) async {
    final lockKey = 'dist:$groupId';
    final zoneTokens = Zone.current[_groupDistLockZoneKey]
        as Map<String, _DistLockOwnershipToken>?;
    final currentToken = zoneTokens?[lockKey];
    if (currentToken != null && currentToken.active) {
      return await action();
    }

    final queue =
        _groupDistLockQueues.putIfAbsent(lockKey, () => _FifoLockQueue());
    if (!queue.held) {
      queue.held = true;
    } else {
      final waiter = _FifoLockWaiter();
      queue.waiters.add(waiter);
      final waitLimit =
          acquireTimeout ?? lockTimeoutOverride ?? defaultLockTimeout;
      try {
        await waiter.grant.future.timeout(waitLimit);
      } on TimeoutException {
        // C23: balapan grant-vs-timeout — bila grant sudah terlanjur
        // diberikan, lock sudah berpindah ke waiter ini; mengakuisisi dan
        // menjalankan aksi adalah satu-satunya jalan yang tidak membekukan
        // antrean (melempar di sini meninggalkan held=true tanpa pemegang).
        if (!waiter.grant.isCompleted) {
          waiter.cancelled = true;
          queue.waiters.remove(waiter);
          throw TimeoutException(
            'Timeout menunggu lock distribusi grup $groupId.',
            waitLimit,
          );
        }
      }
    }

    final token = _DistLockOwnershipToken();
    final nextTokens = <String, _DistLockOwnershipToken>{
      ...?zoneTokens,
      lockKey: token,
    };
    var released = false;
    void release() {
      if (released) return;
      released = true;
      token.active = false;
      _FifoLockWaiter? next;
      while (queue.waiters.isNotEmpty) {
        final candidate = queue.waiters.removeAt(0);
        if (!candidate.cancelled && !candidate.grant.isCompleted) {
          next = candidate;
          break;
        }
      }
      if (next != null) {
        // Kepemilikan berpindah; held tetap true sampai pemegang baru lepas.
        next.grant.complete();
      } else {
        queue.held = false;
        if (identical(_groupDistLockQueues[lockKey], queue)) {
          _groupDistLockQueues.remove(lockKey);
        }
      }
    }

    final opLimit = operationTimeout ??
        lockTimeoutOverride ??
        defaultLockOperationTimeout;
    // async wrapper: throw sinkron aksi menjadi future error, bukan lolos
    // sebelum try sehingga lock tidak pernah dilepas.
    final actionFuture = runZoned(
      () async => await action(),
      zoneValues: {_groupDistLockZoneKey: nextTokens},
    );
    try {
      final result = await actionFuture.timeout(opLimit);
      release();
      return result;
    } on TimeoutException {
      // C23: pemanggil menerima timeout, tetapi lock TIDAK dilepas selama
      // aksi lama masih berjalan/mutasi — pelepasan ditunda sampai aksi
      // benar-benar selesai. Waiter berikutnya ber-timeout akuisisi sendiri,
      // jadi kirim grup tidak membeku selamanya, hanya gagal jujur.
      unawaited(
        actionFuture.then<void>(
          (_) => release(),
          onError: (Object e, StackTrace st) => release(),
        ),
      );
      rethrow;
    } catch (_) {
      release();
      rethrow;
    }
  }

  /// Stream event saat SKDM konflik dikarantina atau otomatis diterapkan.
  Stream<GroupKeyConflictEvent> get onGroupKeyConflictChanged =>
      _conflictController.stream;

  void _emitConflictEvent(GroupKeyConflictEvent event) {
    if (!_conflictController.isClosed) {
      _conflictController.add(event);
    }
  }
  /// Gerbang pra-dekripsi opsional untuk mode Guest/vault (dipasang oleh AppRealtimeListener).
  bool Function(String roomId, String senderId)? guestCloakGuard;
  SkdmFailureReason? _lastFailureReason;
  Future<int>? _inFlightControlSync;

  /// Kategori alasan kegagalan SKDM / SK Request terakhir (tanpa materi kunci).
  SkdmFailureReason? get lastFailureReason => _lastFailureReason;

  /// Penghitung diagnostik aman per kategori alasan (tanpa payload/kunci).
  Map<SkdmFailureReason, int> get diagnosticsCounters =>
      Map<SkdmFailureReason, int>.unmodifiable(_diagnosticsCounters);

  SystemControlProcessResult _recordResult(
    SystemControlProcessOutcome outcome,
    SkdmFailureReason reason,
  ) {
    _diagnosticsCounters[reason] = (_diagnosticsCounters[reason] ?? 0) + 1;
    if (reason != SkdmFailureReason.none) {
      _lastFailureReason = reason;
    }
    return SystemControlProcessResult(outcome: outcome, reason: reason);
  }

  /// Membersihkan seluruh cache in-memory saat pengguna logout.
  void clearSession() {
    _identityKeyCache.clear();
    _publishedIdentityKeyCache.clear();
    _publishedIdentityKeyCacheAt.clear();
    _skRequestCooldown.clear();
    _sigFailureRequestCooldown.clear();
    _inFlightSigFailureRequests.clear();
    _skReplyCooldown.clear();
    _diagnosticsCounters.clear();
    _undecryptableControlIds.clear();
    _terminalControlIdsCache.clear();
    _lastFailureReason = null;
    _inFlightControlSync = null;
  }

  /// Menandai ID pesan kontrol E2EE sebagai terminal baik di RAM maupun di [SenderKeyStore].
  Future<void> markControlMessagesTerminal(Iterable<String> messageIds) async {
    final ids = messageIds.where((id) => id.isNotEmpty).toList();
    if (ids.isEmpty) return;
    _terminalControlIdsCache.addAll(ids);
    await _senderKeyStore.markControlMessagesTerminal(ids);
  }

  /// Memetakan baris `room_participants` aktif menjadi tri-state:
  /// - `true`: keduanya aktif
  /// - `false`: terkonfirmasi bukan anggota aktif (minimal satu baris ada, salah satu absen)
  /// - `null`: nol baris (transient, tidak boleh menjadi penolakan permanen)
  @visibleForTesting
  static bool? classifyActiveMembershipRows({
    required List<dynamic> rows,
    required String senderId,
    required String currentUserId,
  }) {
    final activeIds = <String>{
      for (final row in rows)
        if (((row as Map)['profile_id']?.toString() ?? '').isNotEmpty)
          row['profile_id'].toString(),
    };
    if (activeIds.isEmpty) return null;
    return activeIds.contains(senderId) && activeIds.contains(currentUserId);
  }

  /// Hook pengujian untuk melatih pemetaan baris `room_participants` produksi
  /// (mis. mengembalikan `[]` untuk membuktikan baris kosong = transient).
  @visibleForTesting
  Future<List<Map<String, dynamic>>> Function(
    String groupId,
    String senderId,
    String currentUserId,
  )? membershipRowsFetcherForTest;

  /// Memverifikasi apakah pengirim dan pengguna saat ini sama-sama anggota aktif grup (PCS enforcement).
  /// Mengembalikan `true` jika keduanya anggota aktif, `false` jika terkonfirmasi bukan anggota
  /// atau ID kosong, atau `null` jika baris kosong / pemeriksaan gagal sementara.
  Future<bool?> _verifyBothActiveGroupMembersDetailed(
    String groupId,
    String senderId,
    String currentUserId,
  ) async {
    if (groupId.isEmpty || senderId.isEmpty || currentUserId.isEmpty) {
      return false;
    }
    final verifier = _membershipVerifier;
    if (verifier != null) {
      try {
        return await verifier(groupId, senderId, currentUserId);
      } catch (e) {
        _logger.w('Verifier keanggotaan grup $groupId gagal sementara: ${e.runtimeType}');
        return null;
      }
    }
    try {
      final List<dynamic> rows;
      if (membershipRowsFetcherForTest != null) {
        rows = await membershipRowsFetcherForTest!(
          groupId,
          senderId,
          currentUserId,
        );
      } else {
        rows = await _supabase.client
            .from('room_participants')
            .select('profile_id')
            .eq('room_id', groupId)
            .inFilter('profile_id', [senderId, currentUserId])
            .isFilter('deleted_at', null) as List;
      }
      return classifyActiveMembershipRows(
        rows: rows,
        senderId: senderId,
        currentUserId: currentUserId,
      );
    } catch (e) {
      _logger.w('Gagal memverifikasi keanggotaan aktif grup $groupId (transient): ${e.runtimeType}');
      return null;
    }
  }

  /// Hook pengujian untuk mensimulasikan keberhasilan/kegagalan publikasi
  /// `profiles.ed25519_identity_key` tanpa jaringan.
  @visibleForTesting
  Future<bool> Function(String senderId, String pubKeyB64)?
      identityKeyPublisherOverrideForTest;

  /// Sinkronisasi best-effort `profiles.ed25519_identity_key` sebelum menandatangani SKDM
  /// agar penerima tidak menolak SKDM karena kunci profil pengirim basi/kosong.
  /// Mengembalikan `true` bila kunci sudah terkonfirmasi terbit (atau mode resolver test).
  Future<bool> _ensureOwnIdentityKeyPublished(
    String senderId,
    SimpleKeyPair signingIdentityKey, {
    bool forceServerCheck = false,
  }) async {
    try {
      final pub = await signingIdentityKey.extractPublicKey();
      final pubB64 = base64Encode(pub.bytes);
      final publisherOverride = identityKeyPublisherOverrideForTest;
      if (publisherOverride != null) {
        final ok = await publisherOverride(senderId, pubB64);
        if (ok) {
          _publishedIdentityKeyCache[senderId] = pubB64;
          _publishedIdentityKeyCacheAt[senderId] = DateTime.now().toUtc();
          _identityKeyCache[senderId] = pubB64;
        } else {
          _publishedIdentityKeyCache.remove(senderId);
          _publishedIdentityKeyCacheAt.remove(senderId);
        }
        return ok;
      }
      final cachedAt = _publishedIdentityKeyCacheAt[senderId];
      final isCacheFresh = cachedAt != null &&
          DateTime.now().toUtc().difference(cachedAt) <
              _publishedIdentityCacheTtl;
      if (!forceServerCheck &&
          isCacheFresh &&
          _publishedIdentityKeyCache[senderId] == pubB64) {
        return true;
      }
      final serverKey = await _fetchIdentityKeyFromProfile(senderId);
      if (serverKey == pubB64) {
        _publishedIdentityKeyCache[senderId] = pubB64;
        _publishedIdentityKeyCacheAt[senderId] = DateTime.now().toUtc();
        return true;
      }
      if (_identityKeyResolver != null) {
        return true;
      }
      final updated = await _supabase.client
          .from('profiles')
          .update({'ed25519_identity_key': pubB64})
          .eq('id', senderId)
          .select('ed25519_identity_key')
          .maybeSingle();
      final persistedKey = updated?['ed25519_identity_key'] as String?;
      if (persistedKey != pubB64) {
        _publishedIdentityKeyCache.remove(senderId);
        _publishedIdentityKeyCacheAt.remove(senderId);
        _logger.w(
          'Pembaruan ed25519_identity_key di profiles tidak memverifikasi baris terdampak '
          '(matched=${updated != null}); menunda penandaan terdistribusi.',
        );
        return false;
      }
      _publishedIdentityKeyCache[senderId] = pubB64;
      _publishedIdentityKeyCacheAt[senderId] = DateTime.now().toUtc();
      _identityKeyCache[senderId] = pubB64;
      return true;
    } catch (e) {
      _publishedIdentityKeyCache.remove(senderId);
      _publishedIdentityKeyCacheAt.remove(senderId);
      final code = e is PostgrestException ? e.code : null;
      _logger.w(
        'Gagal sinkronisasi ed25519_identity_key sebelum tanda tangan SKDM '
        '(code=${code ?? 'none'}): ${e.runtimeType}',
      );
      return false;
    }
  }

  /// Mengambil kunci identitas Ed25519 langsung dari view public_profiles Supabase
  /// atau menggunakan resolver kustom (misal pada unit testing).
  Future<String?> _fetchIdentityKeyFromProfile(String userId) async {
    final resolver = _identityKeyResolver;
    if (resolver != null) {
      return await resolver(userId);
    }
    try {
      final row = await _supabase.client
          .from('public_profiles')
          .select('ed25519_identity_key')
          .eq('id', userId)
          .maybeSingle();
      return row?['ed25519_identity_key'] as String?;
    } catch (e) {
      _logger.w('Gagal mengambil ed25519_identity_key untuk $userId dari Supabase: $e');
      return null;
    }
  }

  /// Mendaftarkan atau mencache kunci identitas Ed25519 untuk seorang pengguna.
  void cacheUserIdentityKey(String userId, String identityKeyB64) {
    _identityKeyCache[userId] = identityKeyB64;
  }

  /// Tipe payload kontrol sistem untuk distribusi sender key
  static const String controlTypeSkdm = 'group_skdm';

  /// Tipe payload kontrol sistem untuk permintaan kunci ulang (resync)
  static const String controlTypeSkRequest = 'group_sk_request';

  /// Batas usia maksimum paket SKDM (selaras dengan batas rotasi berkala grup 30 hari)
  static const Duration maxSkdmAge = Duration(days: 30);

  /// Toleransi clock-skew ke masa depan untuk stempel waktu SKDM
  static const Duration maxSkdmFutureSkew = Duration(minutes: 5);

  /// Membangun dan menandatangani paket SKDM dari sebuah SenderKeyRecord milik kita
  /// menggunakan Kunci Identitas Ed25519 pengirim (Brief §3.2, D1).
  Future<SenderKeyDistributionMessage> buildSignedSkdm(
    SenderKeyRecord record,
    String senderId, {
    SimpleKeyPair? identityKeyPair,
  }) async {
    final result = await _buildSignedSkdmWithPublishStatus(
      record,
      senderId,
      identityKeyPair: identityKeyPair,
    );
    return result.skdm;
  }

  Future<({SenderKeyDistributionMessage skdm, bool identityPublished})>
      _buildSignedSkdmWithPublishStatus(
    SenderKeyRecord record,
    String senderId, {
    SimpleKeyPair? identityKeyPair,
    bool forceServerCheck = false,
  }) async {
    final now = DateTime.now().toUtc();
    final canonical = SenderKeyDistributionMessage.buildCanonicalPayload(
      groupId: record.groupId,
      senderId: senderId,
      keyId: record.keyId,
      counter: record.counter,
      chainKeyB64: base64Encode(record.chainKey),
      signingPubKeyB64: base64Encode(record.signingPublicKeyBytes),
      isoTime: now.toIso8601String(),
    );

    // Ambil kunci identitas persisten pengirim untuk menandatangani SKDM
    final signingIdentityKey = identityKeyPair ??
        await _groupE2eeService.getOrGenerateIdentityKeyPair(userId: senderId);

    // Pastikan kunci Ed25519 yang diterbitkan di profil sinkron dengan kunci penandatangan lokal.
    var identityPublished = true;
    if (identityKeyPair == null) {
      identityPublished = await _ensureOwnIdentityKeyPublished(
        senderId,
        signingIdentityKey,
        forceServerCheck: forceServerCheck,
      );
    }

    final signature = await _ed25519.sign(
      utf8.encode(canonical),
      keyPair: signingIdentityKey,
    );

    final skdm = SenderKeyDistributionMessage(
      version: SenderKeyDistributionMessage.currentVersion,
      groupId: record.groupId,
      senderId: senderId,
      keyId: record.keyId,
      counter: record.counter,
      chainKey: record.chainKey,
      signingPublicKeyBytes: record.signingPublicKeyBytes,
      createdAt: now,
      signatureB64: base64Encode(signature.bytes),
    );
    return (skdm: skdm, identityPublished: identityPublished);
  }

  /// Versi diagnostik terstruktur dari [verifyAndProcessSkdmWithOutcome] yang
  /// menyertakan [SkdmFailureReason] aman tanpa mencatat materi kunci atau payload.
  Future<SystemControlProcessResult> verifyAndProcessSkdmDetailed(
    SenderKeyDistributionMessage skdm, {
    required String expectedSenderId,
    String? expectedSenderIdentityKeyB64,
    String? currentUserId,
    DateTime? now,
  }) async {
    if (skdm.version != SenderKeyDistributionMessage.currentVersion) {
      _logger.w(
        'Menolak SKDM versi v=${skdm.version} dari ${skdm.senderId}: '
        'protokol mewajibkan SKDM v${SenderKeyDistributionMessage.currentVersion} (MEKAAR_SKDM_V2).',
      );
      return _recordResult(
        SystemControlProcessOutcome.permanentReject,
        SkdmFailureReason.unsupportedVersion,
      );
    }
    if (skdm.senderId != expectedSenderId) {
      _logger.w('SKDM senderId (${skdm.senderId}) tidak cocok dengan pengirim 1:1 ($expectedSenderId)');
      return _recordResult(
        SystemControlProcessOutcome.permanentReject,
        SkdmFailureReason.senderMismatch,
      );
    }

    // Validasi kesegaran SKDM (anti-replay paket lama / clock-skew ekstrem) (K-07)
    final referenceNow = (now ?? DateTime.now()).toUtc();
    final skdmTime = skdm.createdAt.toUtc();
    if (referenceNow.difference(skdmTime) > maxSkdmAge) {
      _logger.w(
        'Menolak SKDM kedaluwarsa dari ${skdm.senderId} untuk grup ${skdm.groupId} '
        '(createdAt=${skdmTime.toIso8601String()})',
      );
      return _recordResult(
        SystemControlProcessOutcome.permanentReject,
        SkdmFailureReason.expiredOrFutureSkew,
      );
    }
    if (skdmTime.difference(referenceNow) > maxSkdmFutureSkew) {
      _logger.w(
        'Menolak SKDM dengan stempel waktu masa depan dari ${skdm.senderId} '
        '(createdAt=${skdmTime.toIso8601String()})',
      );
      return _recordResult(
        SystemControlProcessOutcome.permanentReject,
        SkdmFailureReason.expiredOrFutureSkew,
      );
    }

    // PCS / Group-Membership Enforcement: pastikan pengirim & penerima anggota aktif grup (K-07)
    if (currentUserId != null) {
      final isMember = await _verifyBothActiveGroupMembersDetailed(
        skdm.groupId,
        skdm.senderId,
        currentUserId,
      );
      if (isMember == null) {
        return _recordResult(
          SystemControlProcessOutcome.transientFailure,
          SkdmFailureReason.membershipCheckTransient,
        );
      }
      if (!isMember) {
        _logger.w(
          'PCS BLOCK: Menolak SKDM dari ${skdm.senderId} untuk grup ${skdm.groupId} '
          'karena pengirim atau penerima bukan anggota aktif grup.',
        );
        return _recordResult(
          SystemControlProcessOutcome.permanentReject,
          SkdmFailureReason.membershipDenied,
        );
      }
    }

    try {
      // 1. Ambil atau gunakan kunci identitas pengirim yang terpercaya dari cache/profil
      String? senderIdentityKeyB64 =
          expectedSenderIdentityKeyB64 ?? _identityKeyCache[expectedSenderId];
      if (senderIdentityKeyB64 == null || senderIdentityKeyB64.isEmpty) {
        senderIdentityKeyB64 = await _fetchIdentityKeyFromProfile(expectedSenderId);
        if (senderIdentityKeyB64 != null && senderIdentityKeyB64.isNotEmpty) {
          _identityKeyCache[expectedSenderId] = senderIdentityKeyB64;
        }
      }

      final sigBytes = base64Decode(skdm.signatureB64);
      if (sigBytes.length != 64) {
        _logger.w('Panjang tanda tangan SKDM tidak valid');
        return _recordResult(
          SystemControlProcessOutcome.permanentReject,
          SkdmFailureReason.parseFailed,
        );
      }

      bool isValid = false;
      bool hadValidFreshKey = false;
      if (senderIdentityKeyB64 != null && senderIdentityKeyB64.isNotEmpty) {
        final identityPubKeyBytes = base64Decode(senderIdentityKeyB64);
        if (identityPubKeyBytes.length == 32) {
          hadValidFreshKey = expectedSenderIdentityKeyB64 != null;
          final identityPubKey = SimplePublicKey(
            identityPubKeyBytes,
            type: KeyPairType.ed25519,
          );
          isValid = await _ed25519.verify(
            utf8.encode(skdm.canonicalPayload),
            signature: Signature(sigBytes, publicKey: identityPubKey),
          );
        }
      }

      // Sisa A: Jika verifikasi awal gagal, batalkan cache lokal dan ambil ulang kunci segar dari profil
      if (!isValid) {
        _logger.w('Tanda tangan digital SKDM awal dari ${skdm.senderId} tidak cocok. Membatalkan cache dan mengambil identitas segar...');
        _identityKeyCache.remove(expectedSenderId);
        final freshIdentityKeyB64 = await _fetchIdentityKeyFromProfile(expectedSenderId);
        if (freshIdentityKeyB64 != null && freshIdentityKeyB64.isNotEmpty) {
          final freshBytes = base64Decode(freshIdentityKeyB64);
          if (freshBytes.length == 32) {
            hadValidFreshKey = true;
            if (freshIdentityKeyB64 != senderIdentityKeyB64) {
              final freshPubKey = SimplePublicKey(freshBytes, type: KeyPairType.ed25519);
              final isReverified = await _ed25519.verify(
                utf8.encode(skdm.canonicalPayload),
                signature: Signature(sigBytes, publicKey: freshPubKey),
              );
              if (isReverified) {
                _logger.i('SKDM berhasil diverifikasi ulang dengan kunci identitas segar untuk $expectedSenderId');
                _identityKeyCache[expectedSenderId] = freshIdentityKeyB64;
                senderIdentityKeyB64 = freshIdentityKeyB64;
                isValid = true;
              }
            }
          }
        }
      }

      if (!isValid) {
        if (!hadValidFreshKey) {
          // Kunci identitas belum tersedia / gagal diambil karena jaringan -> transient (retry lagi nanti).
          _logger.w('Kunci identitas profil untuk ${skdm.senderId} belum tersedia; tunda percobaan ulang SKDM.');
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.identityKeyMissing,
          );
        }
        _logger.w('Tanda tangan digital identitas SKDM dari ${skdm.senderId} tetap tidak valid dengan kunci segar / ditolak permanen.');
        return _recordResult(
          SystemControlProcessOutcome.permanentReject,
          SkdmFailureReason.signatureInvalidFreshKey,
        );
      }

      // K-10: Evaluasi & catat sidik jari kunci identitas Ed25519 pengirim secara lokal (non-fatal di test)
      final edFp = (senderIdentityKeyB64 != null &&
              senderIdentityKeyB64.isNotEmpty)
          ? E2eeService.getPublicKeyFingerprint(senderIdentityKeyB64)
          : '';
      PeerKeyEvaluation? edEval;
      if (currentUserId != null && edFp.isNotEmpty) {
        try {
          edEval = await _keyTrustService.evaluatePeerEd25519Fingerprint(
            ownerUserId: currentUserId,
            peerUserId: expectedSenderId,
            currentEd25519Fingerprint: edFp,
            namespace: KeyTrustNamespace.v1,
          );
          if (edEval.hasEd25519Changed) {
            _logger.w(
              'Peringatan K-10: Kunci identitas Ed25519 pengirim $expectedSenderId berubah.',
            );
          }
        } catch (e) {
          // C22/R8: error trust tidak ditelan menjadi unverified-tanpa-banner;
          // SKDM ditunda sebagai transient agar dievaluasi ulang.
          _logger.w(
            'Evaluasi trust Ed25519 pengirim gagal sementara: ${e.runtimeType}',
          );
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.trustStoreTransient,
          );
        }
      }

      // Daftarkan ke engine GroupE2eeService beserta counter akurat dan periksa hasil terstruktur
      final regResult = await _groupE2eeService.registerSenderKeyState(
        groupId: skdm.groupId,
        senderId: skdm.senderId,
        keyId: skdm.keyId,
        chainKey: skdm.chainKey,
        signingPublicKeyBytes: skdm.signingPublicKeyBytes,
        counter: skdm.counter,
      );

      switch (regResult) {
        case SenderKeyRegistrationResult.installed:
        case SenderKeyRegistrationResult.retainedOrBackfilled:
          _logger.i(
            'SKDM dari ${skdm.senderId} berhasil diverifikasi dengan identity key '
            '& didaftarkan untuk grup ${skdm.groupId} (status=$regResult)',
          );
          return _recordResult(
            SystemControlProcessOutcome.processed,
            SkdmFailureReason.none,
          );

        case SenderKeyRegistrationResult.rejectedInvalidChain:
          _logger.w(
            'SKDM backfill dari ${skdm.senderId} untuk grup ${skdm.groupId} '
            '(keyId: ${skdm.keyId}) ditolak karena rantai HKDF tidak cocok/melampaui batas.',
          );
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.invalidChainBackfill,
          );

        case SenderKeyRegistrationResult.signingKeyConflict:
          if (edFp.isEmpty) {
            return _recordResult(
              SystemControlProcessOutcome.transientFailure,
              SkdmFailureReason.identityKeyMissing,
            );
          }

          final alreadyVerifiedExact = currentUserId != null &&
              edEval != null &&
              edEval.ed25519Verified &&
              !edEval.hasEd25519Changed &&
              edEval.currentEd25519Fingerprint == edFp;

          if (alreadyVerifiedExact) {
            await _groupE2eeService.replaceSenderStateWithVerifiedCandidate(
              groupId: skdm.groupId,
              senderId: skdm.senderId,
              keyId: skdm.keyId,
              chainKey: skdm.chainKey,
              signingPublicKeyBytes: skdm.signingPublicKeyBytes,
              counter: skdm.counter,
            );
            await _senderKeyStore.deleteQuarantinedCandidates(
              groupId: skdm.groupId,
              senderId: skdm.senderId,
              keyId: skdm.keyId,
            );
            _emitConflictEvent(
              GroupKeyConflictEvent(
                groupId: skdm.groupId,
                senderId: skdm.senderId,
                keyId: skdm.keyId,
                identityEd25519Fingerprint: edFp,
                autoApplied: true,
              ),
            );
            _logger.i(
              'SKDM konflik dari ${skdm.senderId} otomatis diterapkan karena '
              'sidik jari Ed25519 sudah terverifikasi persis (grup ${skdm.groupId}, keyId: ${skdm.keyId}).',
            );
            return _recordResult(
              SystemControlProcessOutcome.processed,
              SkdmFailureReason.none,
            );
          }

          // Belum terverifikasi atau berubah: karantina persisten sebelum terminal!
          final candidate = QuarantinedSkdmCandidate(
            groupId: skdm.groupId,
            senderId: skdm.senderId,
            keyId: skdm.keyId,
            chainKey: skdm.chainKey,
            signingPublicKeyBytes: skdm.signingPublicKeyBytes,
            counter: skdm.counter,
            identityEd25519Fingerprint: edFp,
            receivedAtUtc: referenceNow,
            expiresAtUtc: referenceNow.add(maxSkdmAge),
          );
          try {
            await _senderKeyStore.saveQuarantinedCandidate(
              candidate,
              maxFingerprintsPerTuple: 3,
            );
          } catch (e) {
            _logger.e(
              'Gagal menyimpan kandidat karantina SKDM (${skdm.groupId}, '
              '${skdm.senderId}, keyId: ${skdm.keyId}): ${e.runtimeType}',
            );
            return _recordResult(
              SystemControlProcessOutcome.transientFailure,
              SkdmFailureReason.quarantineStoreFailed,
            );
          }

          _emitConflictEvent(
            GroupKeyConflictEvent(
              groupId: skdm.groupId,
              senderId: skdm.senderId,
              keyId: skdm.keyId,
              identityEd25519Fingerprint: edFp,
              autoApplied: false,
            ),
          );
          _logger.w(
            'SKDM konflik dari ${skdm.senderId} dikarantina menunggu verifikasi '
            'pengguna (grup ${skdm.groupId}, keyId: ${skdm.keyId}).',
          );
          return _recordResult(
            SystemControlProcessOutcome.quarantinedConflict,
            SkdmFailureReason.signingKeyConflictQuarantined,
          );
      }
    } catch (e) {
      _logger.e('Gagal memproses SKDM (transient): ${e.runtimeType}');
      return _recordResult(
        SystemControlProcessOutcome.transientFailure,
        SkdmFailureReason.unexpectedError,
      );
    }
  }

  /// Versi terstruktur dari [verifyAndProcessSkdm] yang membedakan penolakan
  /// permanen dari kegagalan sementara agar SKDM tidak hilang karena gangguan sesaat (T1).
  Future<SystemControlProcessOutcome> verifyAndProcessSkdmWithOutcome(
    SenderKeyDistributionMessage skdm, {
    required String expectedSenderId,
    String? expectedSenderIdentityKeyB64,
    String? currentUserId,
    DateTime? now,
  }) async {
    return (await verifyAndProcessSkdmDetailed(
      skdm,
      expectedSenderId: expectedSenderId,
      expectedSenderIdentityKeyB64: expectedSenderIdentityKeyB64,
      currentUserId: currentUserId,
      now: now,
    ))
        .outcome;
  }

  /// Memverifikasi tanda tangan digital Ed25519 terhadap kunci identitas pengirim
  /// dan mendaftarkan state pengirim ke GroupE2eeService (Brief §3.2, D1).
  /// Mengembalikan `true` jika valid dan berhasil didaftarkan.
  Future<bool> verifyAndProcessSkdm(
    SenderKeyDistributionMessage skdm, {
    required String expectedSenderId,
    String? expectedSenderIdentityKeyB64,
    String? currentUserId,
    DateTime? now,
  }) async {
    return (await verifyAndProcessSkdmWithOutcome(
          skdm,
          expectedSenderId: expectedSenderId,
          expectedSenderIdentityKeyB64: expectedSenderIdentityKeyB64,
          currentUserId: currentUserId,
          now: now,
        )) ==
        SystemControlProcessOutcome.processed;
  }

  /// Memeriksa apakah himpunan anggota grup menyusut (ada yang keluar / di-kick).
  /// Sesuai Brief §4.2 & Review Sisa B:
  /// Saat keanggotaan menyusut dan pengguna saat ini masih berada di grup:
  /// Picu rekeying otomatis (keyId + 1), hapus state mantan anggota,
  /// dan distribusikan sender key baru ke anggota yang tersisa.
  /// M2: Pemegang sender key aktif diturunkan hanya dari ledger `(groupId, keyId)`
  /// (`intent ∪ sent`) ∪ `{currentUserId}`.
  Future<bool> checkAndRekeyIfMembershipShrunk({
    required String groupId,
    required String currentUserId,
    required List<String> currentMemberIds,
  }) {
    return runSenderKeyGroupSerialized(
      groupId,
      () => _checkAndRekeyIfMembershipShrunkUnlocked(
        groupId: groupId,
        currentUserId: currentUserId,
        currentMemberIds: currentMemberIds,
      ),
    );
  }

  Future<bool> _checkAndRekeyIfMembershipShrunkUnlocked({
    required String groupId,
    required String currentUserId,
    required List<String> currentMemberIds,
  }) async {
    // M2/M4: Daftar kosong (fetch kosong/transient) jangan clear/rotasi/distribusi.
    if (currentMemberIds.isEmpty) {
      return false;
    }
    if (!currentMemberIds.contains(currentUserId)) {
      await _senderKeyStore.clearGroup(groupId);
      return false;
    }

    final sortedCurrent = currentMemberIds.toSet().toList()..sort();
    final SenderKeyRecord? existingKey;
    try {
      existingKey = await _senderKeyStore.getOurSenderKeyStrict(groupId);
    } catch (e) {
      _logger.w(
        'Gagal membaca sender key aktif (strict) untuk deteksi shrink grup $groupId: ${e.runtimeType}',
      );
      return false;
    }

    // M4/C1: Kunci lama wajib cutover -> rotasi CAS & distribusi record pemenang.
    if (existingKey != null && existingKey.ledgerCutoverRequired) {
      try {
        final casRes = await _groupE2eeService.rotateOurSenderKeyCas(
          groupId,
          expected: existingKey,
        );
        final activePeers =
            sortedCurrent.where((id) => id != currentUserId).toList();
        if (activePeers.isEmpty) return !casRes.record.ledgerCutoverRequired;
        final report = await _distributeSenderKeyToGroupMembersDetailedUnlocked(
          groupId: groupId,
          currentUserId: currentUserId,
          memberUserIds: activePeers,
          forceResend: true,
        );
        return report.allSucceeded;
      } catch (e) {
        _logger.e('Gagal melakukan cutover sender key grup $groupId: $e');
        return false;
      }
    }

    final Set<String> previous;
    if (existingKey == null) {
      previous = <String>{currentUserId};
    } else {
      try {
        final ledger = await _senderKeyStore.getHolderLedger(
          groupId,
          existingKey.keyId,
        );
        previous = <String>{currentUserId, ...ledger.holders};
      } catch (e) {
        _logger.w(
          'Gagal membaca ledger pemegang untuk deteksi shrink grup $groupId: ${e.runtimeType}',
        );
        return false;
      }
    }

    // Deteksi apakah ada pemegang yang hilang dari daftar anggota saat ini (membership shrink)
    final removedMembers =
        previous.where((id) => !sortedCurrent.contains(id)).toList();
    if (removedMembers.isNotEmpty) {
      _logger.w(
        'Deteksi pengurangan anggota di grup $groupId: $removedMembers. '
        'Memulai rekeying pengamat pasif...',
      );
      try {
        final remainingMembers =
            sortedCurrent.where((id) => id != currentUserId).toList();
        for (final removedId in removedMembers) {
          await _senderKeyStore.deleteSenderStatesForSender(groupId, removedId);
        }

        // C1: Rekeying via CAS (kalah CAS -> distribusikan record pemenang tanpa rotasi ulang).
        final casRes = await _groupE2eeService.rotateOurSenderKeyCas(
          groupId,
          expected: existingKey,
        );

        if (remainingMembers.isNotEmpty) {
          final report = await _distributeSenderKeyToGroupMembersDetailedUnlocked(
            groupId: groupId,
            currentUserId: currentUserId,
            memberUserIds: remainingMembers,
            forceResend: true,
          );
          if (!report.allSucceeded) {
            _logger.w(
              'Rekeying pengamat pasif grup $groupId belum tuntas '
              '(identityPublished=${report.identityPublished}, '
              'succeeded=${report.succeeded}, failed=${report.failed}, '
              'ledgerPersistFailed=${report.ledgerPersistFailed}).',
            );
            return false;
          }
        }

        _logger.i(
          'Rekeying pengamat pasif berhasil untuk grup $groupId '
          '(keyId: ${casRes.record.keyId}, casWon: ${casRes.won})',
        );
        return true;
      } catch (e) {
        _logger.e('Gagal melakukan rekeying pengamat pasif: $e');
        return false;
      }
    } else {
      final addedMembers = sortedCurrent
          .where((id) => !previous.contains(id) && id != currentUserId)
          .toList();
      if (addedMembers.isNotEmpty) {
        try {
          final report = await _distributeSenderKeyToGroupMembersDetailedUnlocked(
            groupId: groupId,
            currentUserId: currentUserId,
            memberUserIds: addedMembers,
            forceResend: true,
          );
          if (!report.allSucceeded) {
            _logger.w(
              'Distribusi SKDM ke anggota baru $addedMembers grup $groupId belum tuntas '
              '(identityPublished=${report.identityPublished}, failed=${report.failed}, '
              'ledgerPersistFailed=${report.ledgerPersistFailed}).',
            );
            return false;
          }
        } catch (e) {
          _logger.w(
            'Gagal mendistribusikan SKDM ke anggota baru $addedMembers di grup $groupId: $e',
          );
          return false;
        }
      }
      return false;
    }
  }

  /// Melakukan rotasi berkala sender key kita dan mendistribusikannya ke seluruh anggota grup (Brief §4.4, D3).
  Future<SenderKeyRecord> rotateAndDistributeSenderKey({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
  }) {
    return runSenderKeyGroupSerialized(
      groupId,
      () => _rotateAndDistributeSenderKeyUnlocked(
        groupId: groupId,
        currentUserId: currentUserId,
        memberUserIds: memberUserIds,
      ),
    );
  }

  Future<SenderKeyRecord> _rotateAndDistributeSenderKeyUnlocked({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
  }) async {
    final existingKey = await _senderKeyStore.getOurSenderKeyStrict(groupId);
    final casRes = await _groupE2eeService.rotateOurSenderKeyCas(
      groupId,
      expected: existingKey,
    );
    final report = await _distributeSenderKeyToGroupMembersDetailedUnlocked(
      groupId: groupId,
      currentUserId: currentUserId,
      memberUserIds: memberUserIds,
      forceResend: true,
    );
    if (!report.identityPublished) {
      _logger.w(
        'Rotasi berkala sender key grup $groupId belum selesai: '
        'ed25519_identity_key belum terbit di server.',
      );
      throw StateError(
        'Rotasi sender key gagal: identitas Ed25519 belum terbit di server.',
      );
    }
    if (report.hasAnyFailure) {
      _logger.w(
        'Rotasi berkala sender key grup $groupId belum selesai sepenuhnya '
        '(succeeded=${report.succeeded}, failed=${report.failed}, '
        'ledgerPersistFailed=${report.ledgerPersistFailed}).',
      );
      throw StateError(
        'Rotasi sender key belum terdistribusi ke seluruh anggota aktif.',
      );
    }
    _logger.i(
      'Rotasi berkala sender key berhasil untuk grup $groupId '
      '(keyId: ${casRes.record.keyId}, casWon: ${casRes.won})',
    );
    return casRes.record;
  }

  /// Mendistribusikan sender key aktif kita ke seluruh anggota grup via kanal 1:1 E2EE.
  /// Anggota yang sedang offline akan menerima pesan ini saat kembali online (Store-and-Forward).
  /// Menggunakan pelacakan persisten agar tidak membanjiri anggota yang sudah menerima keyId aktif.
  Future<SkdmDistributionReport> distributeSenderKeyToGroupMembers({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
    bool forceResend = false,
  }) {
    return runSenderKeyGroupSerialized(
      groupId,
      () => _distributeSenderKeyToGroupMembersDetailedUnlocked(
        groupId: groupId,
        currentUserId: currentUserId,
        memberUserIds: memberUserIds,
        forceResend: forceResend,
      ),
    );
  }

  /// Versi terperinci dari [distributeSenderKeyToGroupMembers] yang melaporkan
  /// kegagalan maupun pembekuan identitas per anggota tanpa menelan hasil secara senyap.
  Future<SkdmDistributionReport> distributeSenderKeyToGroupMembersDetailed({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
    bool forceResend = false,
    bool forceServerCheck = false,
  }) {
    return runSenderKeyGroupSerialized(
      groupId,
      () => _distributeSenderKeyToGroupMembersDetailedUnlocked(
        groupId: groupId,
        currentUserId: currentUserId,
        memberUserIds: memberUserIds,
        forceResend: forceResend,
        forceServerCheck: forceServerCheck,
      ),
    );
  }

  /// C14/R5: Invalidasi `sent` penerima yang identitasnya berubah lalu
  /// redistribusi SEGERA (awaited) ke anggota itu di semua grup bersama.
  /// Invalidasi durabel lebih dulu: bila redistribusi gagal, baris tetap
  /// `intent` sehingga kirim grup berikutnya mendistribusikan ulang —
  /// kegagalan tidak senyap dan tidak hilang. Tidak pernah throw; hasil
  /// dilaporkan sebagai report agregat.
  Future<SkdmDistributionReport> invalidateAndRedistributeForMember({
    required String memberId,
    required String currentUserId,
  }) async {
    if (memberId.isEmpty || currentUserId.isEmpty || memberId == currentUserId) {
      return const SkdmDistributionReport(
        attempted: 0,
        succeeded: 0,
        failed: 0,
      );
    }
    await _senderKeyStore.invalidateDistributionSentForMember(memberId);
    final List<String> groupIds;
    try {
      groupIds = sharedGroupIdsFetcherForTest != null
          ? await sharedGroupIdsFetcherForTest!(
              currentUserId: currentUserId,
              memberId: memberId,
            )
          : await _fetchSharedGroupIds(
              currentUserId: currentUserId,
              memberId: memberId,
            );
    } catch (e) {
      _logger.w(
        'Redistribusi C14 ke $memberId tertunda: gagal mengambil grup '
        'bersama (${e.runtimeType}); ledger tetap intent.',
      );
      return SkdmDistributionReport(
        attempted: 1,
        succeeded: 0,
        failed: 1,
        failedMemberIds: [memberId],
        failureCausesByMember: {memberId: SkdmFailureReason.sendFailed},
      );
    }
    var attempted = 0;
    var succeeded = 0;
    var failed = 0;
    var identityPublished = true;
    var ledgerPersistFailed = false;
    var staleEpoch = false;
    final succeededIds = <String>{};
    final frozenIds = <String>{};
    final v2Ids = <String>{};
    final failedIds = <String>{};
    final deniedIds = <String>{};
    final causes = <String, SkdmFailureReason>{};
    for (final groupId in groupIds.toSet()) {
      try {
        final r = await distributeSenderKeyToGroupMembersDetailed(
          groupId: groupId,
          currentUserId: currentUserId,
          memberUserIds: [memberId],
          forceResend: true,
        );
        attempted += r.attempted;
        succeeded += r.succeeded;
        failed += r.failed;
        succeededIds.addAll(r.succeededMemberIds);
        frozenIds.addAll(r.frozenMemberIds);
        v2Ids.addAll(r.v2DowngradeBlockedMemberIds);
        failedIds.addAll(r.failedMemberIds);
        deniedIds.addAll(r.deniedMemberIds);
        causes.addAll(r.failureCausesByMember);
        identityPublished = identityPublished && r.identityPublished;
        ledgerPersistFailed = ledgerPersistFailed || r.ledgerPersistFailed;
        staleEpoch = staleEpoch || r.staleEpoch;
      } catch (e) {
        _logger.w(
          'Redistribusi C14 grup $groupId ke $memberId gagal '
          '(${e.runtimeType}); ledger tetap intent.',
        );
        attempted += 1;
        failed += 1;
        failedIds.add(memberId);
        causes[memberId] = SkdmFailureReason.sendFailed;
      }
    }
    return SkdmDistributionReport(
      attempted: attempted,
      succeeded: succeeded,
      failed: failed,
      succeededMemberIds: succeededIds.toList(),
      frozenMemberIds: frozenIds.toList(),
      v2DowngradeBlockedMemberIds: v2Ids.toList(),
      failedMemberIds: failedIds.toList(),
      deniedMemberIds: deniedIds.toList(),
      identityPublished: identityPublished,
      ledgerPersistFailed: ledgerPersistFailed,
      staleEpoch: staleEpoch,
      failureCausesByMember: causes,
    );
  }

  Future<List<String>> _fetchSharedGroupIds({
    required String currentUserId,
    required String memberId,
  }) async {
    final myRows = await _supabase.client
        .from('room_participants')
        .select('room_id, chat_rooms!inner(room_type, encryption_version)')
        .eq('profile_id', currentUserId)
        .isFilter('deleted_at', null);
    final myGroupIds = <String>{};
    for (final row in (myRows as List)) {
      final map = row as Map;
      final room = map['chat_rooms'];
      final roomType = room is Map ? room['room_type']?.toString() : null;
      final encVer =
          room is Map ? ((room['encryption_version'] as num?)?.toInt() ?? 0) : 0;
      final rid = map['room_id']?.toString() ?? '';
      if (rid.isNotEmpty && roomType == 'group' && encVer >= 1) {
        myGroupIds.add(rid);
      }
    }
    if (myGroupIds.isEmpty) return const [];
    final peerRows = await _supabase.client
        .from('room_participants')
        .select('room_id')
        .eq('profile_id', memberId)
        .isFilter('deleted_at', null)
        .inFilter('room_id', myGroupIds.toList());
    return <String>{
      for (final row in (peerRows as List))
        if (((row as Map)['room_id']?.toString() ?? '').isNotEmpty)
          row['room_id'].toString(),
    }.toList();
  }

  Future<SkdmDistributionReport> _distributeSenderKeyToGroupMembersDetailedUnlocked({
    required String groupId,
    required String currentUserId,
    required List<String> memberUserIds,
    bool forceResend = false,
    bool forceServerCheck = false,
    int? requiredKeyId,
  }) async {
    final uniqueTargets =
        memberUserIds.where((id) => id != currentUserId).toSet().toList();

    var sawStaleEpoch = false;
    Map<String, SkdmFailureReason> causesFor(
      Iterable<String> ids,
      SkdmFailureReason reason,
    ) =>
        {for (final id in ids) id: reason};

    for (var epochAttempt = 0; epochAttempt < 3; epochAttempt++) {
      // 1. Ambil/generate kunci (strict/CAS); bila requiredKeyId ditentukan (balasan
      //    group_sk_request), jangan pernah membuat kunci baru secara otomatis (C17).
      SenderKeyRecord ourRecord;
      try {
        if (requiredKeyId != null) {
          final strict = await _senderKeyStore.getOurSenderKeyStrict(groupId);
          if (strict == null || strict.keyId != requiredKeyId) {
            return SkdmDistributionReport(
              attempted: 0,
              succeeded: 0,
              failed: uniqueTargets.length,
              failedMemberIds: List.unmodifiable(uniqueTargets),
              identityPublished: true,
              ledgerPersistFailed: false,
              staleEpoch: sawStaleEpoch,
              failureCausesByMember: causesFor(
                uniqueTargets,
                SkdmFailureReason.keyIdUnavailable,
              ),
            );
          }
          ourRecord = strict;
        } else {
          ourRecord = await _groupE2eeService.getOrGenerateOurSenderKey(groupId);
          var attempts = 0;
          while (ourRecord.ledgerCutoverRequired && attempts < 3) {
            attempts++;
            final casRes = await _groupE2eeService.rotateOurSenderKeyCas(
              groupId,
              expected: ourRecord,
            );
            ourRecord = casRes.record;
          }
          if (ourRecord.ledgerCutoverRequired) {
            throw StateError(
              'Cutover sender key grup $groupId belum tuntas sesudah 3 percobaan CAS.',
            );
          }
        }
      } catch (e) {
        _logger.e('Gagal menyiapkan/cutover sender key grup $groupId: $e');
        final stale = e is SenderKeyStaleEpochException;
        return SkdmDistributionReport(
          attempted: uniqueTargets.length,
          succeeded: 0,
          failed: uniqueTargets.length,
          failedMemberIds: List.unmodifiable(uniqueTargets),
          identityPublished: true,
          ledgerPersistFailed: true,
          staleEpoch: sawStaleEpoch || stale,
          failureCausesByMember: causesFor(
            uniqueTargets,
            stale
                ? SkdmFailureReason.staleEpoch
                : SkdmFailureReason.ledgerPersistFailed,
          ),
        );
      }

      // 2. R1a: Selalu periksa identitas Ed25519 terbit SEBELUM jalan pintas target kosong.
      final built = await _buildSignedSkdmWithPublishStatus(
        ourRecord,
        currentUserId,
        forceServerCheck: forceServerCheck,
      );
      if (!built.identityPublished) {
        _logger.w(
          'Distribusi SKDM grup $groupId ditahan: ed25519_identity_key belum terbit di server.',
        );
        return SkdmDistributionReport(
          attempted: uniqueTargets.length,
          succeeded: 0,
          failed: uniqueTargets.length,
          failedMemberIds: List.unmodifiable(uniqueTargets),
          identityPublished: false,
          staleEpoch: sawStaleEpoch,
          failureCausesByMember: causesFor(
            uniqueTargets,
            SkdmFailureReason.identityKeyMissing,
          ),
        );
      }

      // 3. M1: Baca ledger; gagal baca = tidak kirim ke siapa pun, laporan gagal jujur.
      final SenderKeyHolderLedger ledger;
      try {
        ledger = await _senderKeyStore.getHolderLedger(groupId, ourRecord.keyId);
      } catch (e) {
        _logger.w(
          'Distribusi SKDM grup $groupId ditahan: gagal membaca ledger (${e.runtimeType}).',
        );
        return SkdmDistributionReport(
          attempted: uniqueTargets.length,
          succeeded: 0,
          failed: uniqueTargets.length,
          failedMemberIds: List.unmodifiable(uniqueTargets),
          identityPublished: true,
          ledgerPersistFailed: true,
          staleEpoch: sawStaleEpoch,
          failureCausesByMember: causesFor(
            uniqueTargets,
            SkdmFailureReason.ledgerPersistFailed,
          ),
        );
      }

      // 4. M3: Penerima `sent` dilewati pada distribusi biasa; `intent` dikirim ulang.
      final pendingTargets = forceResend
          ? uniqueTargets
          : uniqueTargets.where((id) => !ledger.sent.contains(id)).toList();

      if (pendingTargets.isEmpty) {
        return SkdmDistributionReport(
          attempted: 0,
          succeeded: 0,
          failed: 0,
          identityPublished: true,
          staleEpoch: sawStaleEpoch,
        );
      }

      final skdm = built.skdm;
      final controlPayload = jsonEncode({
        'type': controlTypeSkdm,
        'payload': skdm.toJson(),
      });

      final newlyDistributed = <String>[];
      final frozenMemberIds = <String>[];
      final v2DowngradeBlockedMemberIds = <String>[];
      final failedMemberIds = <String>[];
      final deniedMemberIds = <String>[];
      final failureCauses = <String, SkdmFailureReason>{};
      var ledgerPersistFailed = false;
      var retryWinnerEpoch = false;

      for (var i = 0; i < pendingTargets.length; i++) {
        final memberId = pendingTargets[i];
        // 5a. D2a/R3: Verifikasi keanggotaan aktif segar (tri-state) sebelum intent/kirim.
        final isAuthorized = await _verifyBothActiveGroupMembersDetailed(
          groupId,
          memberId,
          currentUserId,
        );
        if (isAuthorized == null) {
          failedMemberIds.add(memberId);
          failureCauses[memberId] =
              SkdmFailureReason.membershipCheckTransient;
          _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.membershipCheckTransient,
          );
          _logger.w(
            'Distribusi SKDM ke $memberId tertahan: verifikasi keanggotaan grup $groupId gagal sementara.',
          );
          continue;
        }
        if (!isAuthorized) {
          deniedMemberIds.add(memberId);
          failedMemberIds.add(memberId);
          failureCauses[memberId] = SkdmFailureReason.membershipDenied;
          _logger.w(
            'PCS BLOCK: Distribusi SKDM ke $memberId grup $groupId dibatalkan karena bukan anggota aktif.',
          );
          continue;
        }

        // 5b. M1/C2: Tulis intent durabel berpenjaga epoch SEBELUM SKDM keluar.
        try {
          await _senderKeyStore.recordDistributionIntent(
            groupId,
            ourRecord.keyId,
            [memberId],
            expectedSigningPublicKeyBytes: ourRecord.signingPublicKeyBytes,
          );
        } on SenderKeyStaleEpochException catch (e) {
          sawStaleEpoch = true;
          // R5/C14: Muat ulang record pemenang & distribusikan ulang ke seluruh target.
          _logger.w(
            'Distribusi SKDM grup $groupId menemui epoch basi saat intent (percobaan ${epochAttempt + 1}/3): $e',
          );
          if (requiredKeyId == null && epochAttempt < 2) {
            retryWinnerEpoch = true;
            break;
          }
          ledgerPersistFailed = true;
          for (final id in pendingTargets.sublist(i)) {
            failureCauses[id] = SkdmFailureReason.staleEpoch;
          }
          failedMemberIds.addAll(pendingTargets.sublist(i));
          break;
        } catch (e) {
          ledgerPersistFailed = true;
          failedMemberIds.add(memberId);
          failureCauses[memberId] = SkdmFailureReason.ledgerPersistFailed;
          _logger.w(
            'Distribusi SKDM ke $memberId dibatalkan: gagal menulis intent ledger (${e.runtimeType}).',
          );
          continue;
        }

        try {
          final directRoomId = await _chatRepository.createRoom(memberId, 'normal');
          await _chatRepository.sendMessage(
            directRoomId,
            controlPayload,
            type: MessageType.system,
            isGroup: false,
          );
        } on ProtocolV2IdentityFreezeException {
          frozenMemberIds.add(memberId);
          failureCauses[memberId] = SkdmFailureReason.peerIdentityFrozen;
          _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.peerIdentityFrozen,
          );
          _logger.w(
            'Distribusi SKDM ke $memberId tertahan: identitas v2 terverifikasi berubah (frozen).',
          );
          continue;
        } on ProtocolV2DowngradeBlockedException {
          v2DowngradeBlockedMemberIds.add(memberId);
          failureCauses[memberId] = SkdmFailureReason.v2DowngradeBlocked;
          _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.v2DowngradeBlocked,
          );
          _logger.w(
            'Distribusi SKDM ke $memberId tertahan: ruang 1:1 sudah Protokol v2 sedangkan aplikasi berjalan tanpa Protokol v2.',
          );
          continue;
        } catch (e) {
          failedMemberIds.add(memberId);
          failureCauses[memberId] = SkdmFailureReason.sendFailed;
          _logger.w('Gagal mendistribusikan SKDM ke anggota $memberId: $e');
          continue;
        }

        // 5c. M3/C2: Konfirmasi intent -> sent berpenjaga epoch.
        try {
          await _senderKeyStore.confirmDistributionSent(
            groupId,
            ourRecord.keyId,
            [memberId],
            expectedSigningPublicKeyBytes: ourRecord.signingPublicKeyBytes,
          );
          newlyDistributed.add(memberId);
          _logger.d(
            'SKDM terkirim ke anggota $memberId untuk grup $groupId '
            '(keyId: ${ourRecord.keyId}, ctr: ${ourRecord.counter})',
          );
        } on SenderKeyStaleEpochException catch (e) {
          sawStaleEpoch = true;
          _logger.w(
            'Distribusi SKDM grup $groupId menemui epoch basi saat confirm (percobaan ${epochAttempt + 1}/3): $e',
          );
          if (requiredKeyId == null && epochAttempt < 2) {
            retryWinnerEpoch = true;
            break;
          }
          ledgerPersistFailed = true;
          for (final id in pendingTargets.sublist(i)) {
            failureCauses[id] = SkdmFailureReason.staleEpoch;
          }
          failedMemberIds.addAll(pendingTargets.sublist(i));
          break;
        } catch (e) {
          ledgerPersistFailed = true;
          failedMemberIds.add(memberId);
          failureCauses[memberId] = SkdmFailureReason.ledgerPersistFailed;
          _logger.w(
            'SKDM terkirim ke $memberId tetapi gagal konfirmasi ledger (${e.runtimeType}).',
          );
        }
      }

      if (retryWinnerEpoch) {
        continue;
      }

      return SkdmDistributionReport(
        attempted: pendingTargets.length,
        succeeded: newlyDistributed.length,
        failed: frozenMemberIds.length +
            v2DowngradeBlockedMemberIds.length +
            failedMemberIds.length,
        succeededMemberIds: List.unmodifiable(newlyDistributed),
        frozenMemberIds: List.unmodifiable(frozenMemberIds),
        v2DowngradeBlockedMemberIds:
            List.unmodifiable(v2DowngradeBlockedMemberIds),
        failedMemberIds: List.unmodifiable(failedMemberIds),
        deniedMemberIds: List.unmodifiable(deniedMemberIds),
        identityPublished: true,
        ledgerPersistFailed: ledgerPersistFailed,
        staleEpoch: sawStaleEpoch,
        failureCausesByMember: Map.unmodifiable(failureCauses),
      );
    }

    return SkdmDistributionReport(
      attempted: uniqueTargets.length,
      succeeded: 0,
      failed: uniqueTargets.length,
      failedMemberIds: List.unmodifiable(uniqueTargets),
      identityPublished: true,
      ledgerPersistFailed: true,
      staleEpoch: sawStaleEpoch,
      failureCausesByMember: causesFor(
        uniqueTargets,
        SkdmFailureReason.staleEpoch,
      ),
    );
  }

  /// Mendaftarkan tuple `(groupId, senderId, keyId)` ke registry pending durabel (R6/C15).
  Future<void> registerPendingKeyRequest({
    required String groupId,
    required String senderId,
    required int keyId,
    DateTime? now,
  }) async {
    if (groupId.isEmpty || senderId.isEmpty || keyId <= 0) return;
    // Pending grup cloaked tidak didaftarkan dari sesi guest/decoy.
    if (LocalMessageDatabase.instance.isDecoy ||
        (guestCloakGuard != null && guestCloakGuard!(groupId, senderId))) {
      return;
    }
    final ref = (now ?? DateTime.now()).toUtc();
    try {
      await _senderKeyStore.upsertPendingKeyRequest(
        PendingGroupKeyRequest(
          groupId: groupId,
          senderId: senderId,
          keyId: keyId,
          firstSeenAtUtc: ref,
          nextRetryAtUtc: ref,
          attemptCount: 0,
          lastStatus: 'pending',
        ),
      );
    } catch (e) {
      _logger.w('Gagal mencatat pending key request ($groupId, $senderId, $keyId): ${e.runtimeType}');
    }
  }

  /// Menghapus tuple `(groupId, senderId, keyId)` dari registry pending durabel
  /// HANYA bila plaintext terbukti terdekripsi (C15/R6). State sender key
  /// terpasang saja bukan bukti plaintext; terminal jujur menghapus lewat
  /// jalur unavailable/eskalasi, bukan fungsi ini.
  Future<void> resolvePendingKeyRequest({
    required String groupId,
    required String senderId,
    required int keyId,
    required bool plaintextProven,
  }) async {
    if (!plaintextProven) return;
    try {
      await _senderKeyStore.deletePendingKeyRequest(groupId, senderId, keyId);
    } catch (e) {
      _logger.w(
        'Gagal menghapus pending sesudah plaintext terbukti '
        '($groupId, $senderId, $keyId): ${e.runtimeType}',
      );
    }
  }

  /// Runner backoff pending durabel (berjalan tanpa room terbuka, ber-guard sesi — Adendum 4).
  Future<int> processDuePendingKeyRequests({
    required String currentUserId,
    DateTime? now,
    int limit = 10,
  }) async {
    if (currentUserId.isEmpty || LocalMessageDatabase.instance.isDecoy) {
      return 0;
    }
    // C15/Adendum 4: guard absen = fail-closed. Tanpa guard sesi kita tidak
    // bisa membuktikan bukan guest/decoy/terkunci/logout; tanpa cloak guard
    // kita tidak bisa membuktikan room bukan vault guest.
    final sessionGuard = pendingRetrySessionGuard;
    if (sessionGuard == null || guestCloakGuard == null) {
      return 0;
    }
    if (!sessionGuard(currentUserId)) {
      return 0;
    }
    if (await NewDeviceCleanSlateService.instance
        .shouldSkipBackgroundIdentityInit(currentUserId)) {
      return 0;
    }
    final ref = (now ?? DateTime.now()).toUtc();
    List<PendingGroupKeyRequest> due;
    try {
      due = await _senderKeyStore.getDuePendingKeyRequests(now: ref, limit: limit);
    } catch (_) {
      return 0;
    }
    var attempted = 0;
    for (final entry in due) {
      if (LocalMessageDatabase.instance.isDecoy) break;
      if (!sessionGuard(currentUserId)) {
        break;
      }
      if (guestCloakGuard!(entry.groupId, entry.senderId)) {
        continue;
      }
      Future<void> reschedule({
        required int attemptCount,
        required Duration delay,
        required String status,
        DateTime? lastRequestedAtUtc,
      }) async {
        try {
          await _senderKeyStore.upsertPendingKeyRequest(
            PendingGroupKeyRequest(
              groupId: entry.groupId,
              senderId: entry.senderId,
              keyId: entry.keyId,
              firstSeenAtUtc: entry.firstSeenAtUtc,
              lastRequestedAtUtc:
                  lastRequestedAtUtc ?? entry.lastRequestedAtUtc,
              nextRetryAtUtc: ref.add(delay),
              attemptCount: attemptCount,
              lastStatus: status,
            ),
          );
        } catch (e) {
          _logger.w(
            'Gagal menjadwal ulang pending (${entry.groupId}, '
            '${entry.senderId}, ${entry.keyId}): ${e.runtimeType}',
          );
        }
      }

      Duration backoffFor(int attempt) => Duration(
            seconds: (30 * (1 << attempt.clamp(0, 6))).clamp(30, 1800),
          );

      // C15 (classifier bersama): state terpasang BUKAN bukti plaintext.
      // Runner wajib mencoba dekripsi (probe) lebih dulu; attempt request
      // TIDAK naik di jalur ini dan pesan yang terbukti bisa didekripsi
      // tidak pernah terminal durabel hanya karena room tidak dibuka.
      // Probe inconclusive berulang dieskalasi terukur-berbatas
      // (PendingProbeEscalation) menuju terminal jujur sesudah batasnya.
      // Pemeriksaan ini mendahului eskalasi terminal request agar state
      // yang tiba terlambat tetap diprobe.
      SenderKeyState? existingState;
      try {
        existingState = await _senderKeyStore.getSenderState(
          entry.groupId,
          entry.senderId,
          entry.keyId,
        );
      } catch (_) {
        // Error tak dikenal = transient: tanpa hapus, tanpa hitung attempt.
        await reschedule(
          attemptCount: entry.attemptCount,
          delay: const Duration(seconds: 60),
          status: 'storageTransient',
        );
        continue;
      }
      if (existingState != null) {
        // C15 penutup: eskalasi probe terukur-berbatas. Hitungan durabel
        // dikodekan di last_status (PendingProbeEscalation); attempt
        // request tidak naik, tetapi probe inconclusive berulang tidak
        // lagi dijadwal ulang 5 menit selamanya.
        // C15 slice B: episode transient (unavailable/fetchFailed) membawa
        // hitungan inconclusive lama apa adanya — tidak menaikkan, tidak
        // mereset — agar offline selang-seling tidak membakar maupun
        // menghapus eskalasi dekripsi-gagal yang sudah terbukti.
        final preservedInconclusive =
            PendingProbeEscalation.inconclusiveCount(entry.lastStatus);
        Future<void> rescheduleProbeUnavailable() async {
          final count =
              PendingProbeEscalation.unavailableCount(entry.lastStatus) + 1;
          await reschedule(
            attemptCount: entry.attemptCount,
            delay: PendingProbeEscalation.delayForCount(count),
            status: PendingProbeEscalation.unavailableStatus(
              count,
              inconclusiveCount: preservedInconclusive,
            ),
          );
        }

        final probe = pendingPlaintextProbe;
        if (probe == null) {
          // Hook probe absen: plaintext belum pernah dicoba, jadi tidak
          // pernah terminal — tetapi jeda naik berplafon dan status
          // menjelaskan sebabnya, bukan 5 menit selamanya.
          await rescheduleProbeUnavailable();
          continue;
        }
        PendingKeyEvidence evidence;
        try {
          final probeResult = await probe(
            groupId: entry.groupId,
            senderId: entry.senderId,
            keyId: entry.keyId,
          );
          evidence =
              PendingKeyOutcomeClassifier.evidenceForDecryptProbe(probeResult);
        } catch (e) {
          _logger.w(
            'Probe dekripsi pending gagal transient (${entry.groupId}, '
            '${entry.senderId}, ${entry.keyId}): ${e.runtimeType}',
          );
          evidence = PendingKeyEvidence.unknownError;
        }
        if (evidence == PendingKeyEvidence.unknownError) {
          await rescheduleProbeUnavailable();
          continue;
        }
        if (evidence == PendingKeyEvidence.decryptProbeFetchFailed) {
          // Fetch gagal (offline) bukan bukti dekripsi gagal: attempt dan
          // hitungan inconclusive tidak naik, tidak ada terminal berapa
          // kali pun berulang; hanya jeda fetchFailed yang naik berplafon.
          final count =
              PendingProbeEscalation.fetchFailedCount(entry.lastStatus) + 1;
          await reschedule(
            attemptCount: entry.attemptCount,
            delay: PendingProbeEscalation.delayForCount(count),
            status: PendingProbeEscalation.fetchFailedStatus(
              count,
              inconclusiveCount: preservedInconclusive,
            ),
          );
          continue;
        }
        final decision = PendingKeyOutcomeClassifier.decide(evidence);
        if (decision.mayDeletePending) {
          try {
            await _senderKeyStore.deletePendingKeyRequest(
              entry.groupId,
              entry.senderId,
              entry.keyId,
            );
          } catch (e) {
            _logger.w(
              'Gagal menghapus pending sesudah bukti ${evidence.name} '
              '(${entry.groupId}, ${entry.senderId}, '
              '${entry.keyId}): ${e.runtimeType}',
            );
            final count =
                PendingProbeEscalation.deleteFailedCount(entry.lastStatus) +
                1;
            await reschedule(
              attemptCount: entry.attemptCount,
              delay: PendingProbeEscalation.delayForCount(count),
              status: PendingProbeEscalation.deleteFailedStatus(
                count,
                inconclusiveCount: preservedInconclusive,
              ),
            );
          }
          continue;
        }
        // Probe inconclusive: naikkan hitungan durabel + jeda eksponensial
        // berplafon. Sesudah batas, terminal jujur minta kirim ulang —
        // hanya dihapus sesudah penandaan terminal terbukti (hook absen /
        // unproven mempertahankan registry pada jeda plafon dengan status
        // eskalasi yang menjelaskan, dan probe berikutnya tetap memberi
        // kesempatan plaintext terbukti sebelum terminal dicoba lagi).
        final probeCount =
            PendingProbeEscalation.inconclusiveCount(entry.lastStatus) + 1;
        if (probeCount >=
            PendingProbeEscalation.maxProbeInconclusiveAttempts) {
          final terminalHook = onKeyUnavailableReceived;
          var terminalProven = false;
          if (terminalHook != null) {
            try {
              await terminalHook(
                groupId: entry.groupId,
                senderId: entry.senderId,
                requestedKeyId: entry.keyId,
              );
              await _senderKeyStore.deletePendingKeyRequest(
                entry.groupId,
                entry.senderId,
                entry.keyId,
              );
              terminalProven = true;
            } catch (e) {
              _logger.w(
                'Terminal probe inconclusive belum terbukti '
                '(${entry.groupId}, ${entry.senderId}, '
                '${entry.keyId}): ${e.runtimeType}',
              );
            }
          }
          if (!terminalProven) {
            await reschedule(
              attemptCount: entry.attemptCount,
              delay: PendingProbeEscalation.maxProbeDelay,
              status: PendingProbeEscalation.inconclusiveStatus(
                PendingProbeEscalation.maxProbeInconclusiveAttempts,
              ),
            );
          }
          continue;
        }
        await reschedule(
          attemptCount: entry.attemptCount,
          delay: PendingProbeEscalation.delayForCount(probeCount),
          status: PendingProbeEscalation.inconclusiveStatus(probeCount),
        );
        continue;
      }

      if (entry.attemptCount >= maxPendingRetryAttempts) {
        // Terminal jujur hanya sesudah penandaan durabel terbukti: hook
        // absen bukan bukti, registry tidak dihapus (C15/C17).
        final terminalHook = onKeyUnavailableReceived;
        if (terminalHook == null) {
          // Classifier: terminalHookAbsent tidak boleh menghapus pending.
          await reschedule(
            attemptCount: entry.attemptCount,
            delay: backoffFor(entry.attemptCount),
            status: 'terminalHookAbsent',
          );
          continue;
        }
        try {
          await terminalHook(
            groupId: entry.groupId,
            senderId: entry.senderId,
            requestedKeyId: entry.keyId,
          );
          await _senderKeyStore.deletePendingKeyRequest(
            entry.groupId,
            entry.senderId,
            entry.keyId,
          );
        } catch (e) {
          _logger.w(
            'Terminal pending gagal ditandai durabel (${entry.groupId}, '
            '${entry.senderId}, ${entry.keyId}): ${e.runtimeType}',
          );
          await reschedule(
            attemptCount: entry.attemptCount,
            delay: backoffFor(entry.attemptCount),
            status: e is PendingTerminalMarkingUnprovenException
                ? 'terminalMarkingUnproven'
                : 'terminalMarkFailed',
          );
        }
        continue;
      }
      attempted++;
      final result = await requestSenderKeyFromMember(
        groupId: entry.groupId,
        currentUserId: currentUserId,
        targetSenderId: entry.senderId,
        keyId: entry.keyId,
      );
      // Eskalasi terukur (classifier bersama): attempt hanya naik sesudah
      // request benar-benar dicoba kirim; cooldown/blokir sesi/guard absen
      // tidak membakar eskalasi menuju terminal.
      final countsAttempt = (result.isSent ||
              result.outcome == SenderKeyRequestOutcome.failed) &&
          PendingKeyOutcomeClassifier.decide(
            PendingKeyEvidence.requestAttemptProven,
          ).mayCountAttemptTowardTerminal;
      final nextAttempt =
          countsAttempt ? entry.attemptCount + 1 : entry.attemptCount;
      final nextDelay = result.outcome == SenderKeyRequestOutcome.cooldownSuppressed
          ? (result.retryAfter ?? _controlCooldown)
          : backoffFor(nextAttempt);
      await reschedule(
        attemptCount: nextAttempt,
        delay: nextDelay,
        status: result.outcome.name,
        lastRequestedAtUtc: result.isSent ? ref : entry.lastRequestedAtUtc,
      );
    }
    return attempted;
  }

  /// Meminta kunci ulang (resync / self-healing) ke pengirim spesifik saat dekripsi pesan tertunda.
  /// Mengembalikan [SenderKeyRequestResult] terstruktur; cooldown hanya dibakar sesudah
  /// pesan `group_sk_request` benar-benar ter-insert (R6/C16).
  Future<SenderKeyRequestResult> requestSenderKeyFromMember({
    required String groupId,
    required String currentUserId,
    required String targetSenderId,
    required int keyId,
    bool bypassCooldown = false,
    bool throwOnError = false,
  }) async {
    // C15 (classifier bersama): guard absen = kelayakan kirim tak terbukti,
    // request langsung fail-closed (bukan fail-open).
    final cloakGuard = guestCloakGuard;
    if (LocalMessageDatabase.instance.isDecoy ||
        cloakGuard == null ||
        cloakGuard(groupId, targetSenderId)) {
      return SenderKeyRequestResult(
        outcome: SenderKeyRequestOutcome.blockedSessionOrCloak,
        reason: cloakGuard == null ? 'guard_absent' : 'session_or_cloak',
      );
    }
    final cooldownKey = '$groupId:$targetSenderId:$keyId';
    final now = DateTime.now().toUtc();
    final lastSent = _skRequestCooldown[cooldownKey];
    if (!bypassCooldown &&
        lastSent != null &&
        now.difference(lastSent) < _controlCooldown) {
      final remaining = _controlCooldown - now.difference(lastSent);
      return SenderKeyRequestResult(
        outcome: SenderKeyRequestOutcome.cooldownSuppressed,
        retryAfter: remaining,
        reason: 'cooldown',
      );
    }

    final existing = _inFlightSkRequests[cooldownKey];
    if (existing != null) {
      return const SenderKeyRequestResult(
        outcome: SenderKeyRequestOutcome.inFlightDeduped,
        reason: 'in_flight',
      );
    }

    final request = SenderKeyRequest(
      groupId: groupId,
      requesterId: currentUserId,
      targetSenderId: targetSenderId,
      keyId: keyId,
      requestedAt: now,
    );

    final controlPayload = jsonEncode({
      'type': controlTypeSkRequest,
      'payload': request.toJson(),
    });

    final job = () async {
      try {
        final directRoomId =
            await _chatRepository.createRoom(targetSenderId, 'normal');
        await _chatRepository.sendMessage(
          directRoomId,
          controlPayload,
          type: MessageType.system,
          isGroup: false,
        );
        // R6/C16: Cooldown dibakar HANYA sesudah insert sukses (termasuk bypass manual).
        _skRequestCooldown[cooldownKey] = DateTime.now().toUtc();
        _logger.i(
          'sender_key_request dikirim ke $targetSenderId untuk grup $groupId (keyId: $keyId)',
        );
        return const SenderKeyRequestResult(
          outcome: SenderKeyRequestOutcome.sent,
        );
      } catch (e) {
        _logger.e('Gagal mengirim sender_key_request ke $targetSenderId: $e');
        if (throwOnError) rethrow;
        return SenderKeyRequestResult(
          outcome: SenderKeyRequestOutcome.failed,
          error: e,
          reason: e.runtimeType.toString(),
        );
      } finally {
        _inFlightSkRequests.remove(cooldownKey);
      }
    }();
    _inFlightSkRequests[cooldownKey] = job;
    return job;
  }

  /// Meminta SKDM terarah akibat kegagalan verifikasi tanda tangan pesan grup.
  /// Dilindungi single-flight per `(groupId, targetSenderId, keyId)`, cooldown
  /// 5 menit, verifikasi keanggotaan aktif, dan gerbang guest/decoy.
  Future<bool> requestSenderKeyOnSignatureFailure({
    required String groupId,
    required String currentUserId,
    required String targetSenderId,
    required int keyId,
    DateTime? now,
  }) {
    if (groupId.isEmpty ||
        currentUserId.isEmpty ||
        targetSenderId.isEmpty ||
        targetSenderId == currentUserId ||
        keyId <= 0) {
      return Future<bool>.value(false);
    }
    final cloakGuard = guestCloakGuard;
    if (LocalMessageDatabase.instance.isDecoy ||
        (cloakGuard != null && cloakGuard(groupId, targetSenderId))) {
      return Future<bool>.value(false);
    }
    if (cloakGuard == null) {
      // Guard absen: request tidak dikirim (fail-closed C15), tetapi
      // pending durabel tetap didaftarkan (C22) agar runner ber-guard
      // mencoba lagi sesudah wiring sesi terpasang.
      return registerPendingKeyRequest(
        groupId: groupId,
        senderId: targetSenderId,
        keyId: keyId,
        now: (now ?? DateTime.now()).toUtc(),
      ).then((_) => false);
    }

    final tupleKey = '$groupId:$targetSenderId:$keyId';
    final inFlight = _inFlightSigFailureRequests[tupleKey];
    if (inFlight != null) return inFlight;

    final refNow = (now ?? DateTime.now()).toUtc();
    final lastSent = _sigFailureRequestCooldown[tupleKey];
    if (lastSent != null &&
        refNow.difference(lastSent) < signatureFailureCooldown) {
      // Cooldown request bukan alasan tanpa pending: pastikan registry ada.
      return registerPendingKeyRequest(
        groupId: groupId,
        senderId: targetSenderId,
        keyId: keyId,
        now: refNow,
      ).then((_) => false);
    }

    late final Future<bool> future;
    future = () async {
      try {
        final isMember = await _verifyBothActiveGroupMembersDetailed(
          groupId,
          targetSenderId,
          currentUserId,
        );
        if (isMember == null) {
          // C22/R8: keanggotaan tidak diketahui (transient) bukan vonis
          // bukan-anggota — daftarkan pending durabel agar runner mencoba
          // lagi; pesan tetap pending, bukan undecryptable tanpa request.
          await registerPendingKeyRequest(
            groupId: groupId,
            senderId: targetSenderId,
            keyId: keyId,
            now: refNow,
          );
          return false;
        }
        if (!isMember) {
          return false;
        }
        _sigFailureRequestCooldown[tupleKey] = refNow;

        final request = SenderKeyRequest(
          groupId: groupId,
          requesterId: currentUserId,
          targetSenderId: targetSenderId,
          keyId: keyId,
          requestedAt: refNow,
        );
        final controlPayload = jsonEncode({
          'type': controlTypeSkRequest,
          'payload': request.toJson(),
        });
        try {
          final directRoomId =
              await _chatRepository.createRoom(targetSenderId, 'normal');
          await _chatRepository.sendMessage(
            directRoomId,
            controlPayload,
            type: MessageType.system,
            isGroup: false,
          );
          _logger.i(
            'sender_key_request (sig_failure) dikirim ke $targetSenderId '
            'untuk grup $groupId (keyId: $keyId)',
          );
          return true;
        } catch (e) {
          _sigFailureRequestCooldown.remove(tupleKey);
          _logger.e(
            'Gagal mengirim sender_key_request (sig_failure) ke $targetSenderId: ${e.runtimeType}',
          );
          await registerPendingKeyRequest(
            groupId: groupId,
            senderId: targetSenderId,
            keyId: keyId,
            now: refNow,
          );
          return false;
        }
      } finally {
        if (identical(_inFlightSigFailureRequests[tupleKey], future)) {
          _inFlightSigFailureRequests.remove(tupleKey);
        }
      }
    }();
    _inFlightSigFailureRequests[tupleKey] = future;
    return future;
  }

  /// Versi diagnostik terstruktur dari [handleIncomingSystemControlMessageWithOutcome].
  Future<SystemControlProcessResult> handleIncomingSystemControlMessageDetailed({
    required String senderId,
    required String currentUserId,
    required String rawContent,
  }) async {
    try {
      final map = jsonDecode(rawContent);
      if (map is! Map<String, dynamic>) {
        return _recordResult(
          SystemControlProcessOutcome.permanentReject,
          SkdmFailureReason.parseFailed,
        );
      }

      final type = map['type'] as String?;
      final payload = map['payload'];

      if (type == controlTypeSkdm) {
        final skdm = SenderKeyDistributionMessage.tryParse(payload);
        if (skdm == null) {
          final versionErr =
              SenderKeyDistributionMessage.detectUnsupportedVersionError(payload);
          if (versionErr != null) {
            _logger.w(versionErr);
            return _recordResult(
              SystemControlProcessOutcome.permanentReject,
              SkdmFailureReason.unsupportedVersion,
            );
          }
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.parseFailed,
          );
        }
        return await verifyAndProcessSkdmDetailed(
          skdm,
          expectedSenderId: senderId,
          currentUserId: currentUserId,
        );
      } else if (type == controlTypeSkRequest) {
        final req = SenderKeyRequest.tryParse(payload);
        if (req == null) {
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.parseFailed,
          );
        }
        if (req.targetSenderId != currentUserId) {
          return _recordResult(
            SystemControlProcessOutcome.processed,
            SkdmFailureReason.none,
          );
        }
        if (req.requesterId != senderId || senderId == currentUserId) {
          _logger.w('Menolak sender_key_request palsu: requesterId (${req.requesterId}) != senderId ($senderId)');
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.senderMismatch,
          );
        }

        // PCS Enforcement: Verifikasi bahwa peminta dan kita masih anggota aktif grup!
        final isAuthorized = await _verifyBothActiveGroupMembersDetailed(
          req.groupId,
          senderId,
          currentUserId,
        );
        if (isAuthorized == null) {
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.membershipCheckTransient,
          );
        }
        if (!isAuthorized) {
          _logger.w(
            'PCS BLOCK: Menolak sender_key_request dari $senderId untuk grup ${req.groupId} '
            'karena bukan anggota aktif.',
          );
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.membershipDenied,
          );
        }

        // R6/C17: Kepemilikan keyId dicek SEBELUM cooldown balasan SKDM.
        // Cooldown balasan tidak boleh menelan group_sk_unavailable untuk
        // keyId yang sudah tidak dimiliki (adendum 3).
        final replyCooldownKey = '${req.groupId}:$senderId:${req.keyId}';
        final now = DateTime.now().toUtc();

        // Periksa apakah keyId yang diminta masih kita miliki (tanpa auto-generate!).
        SenderKeyRecord? currentRecord;
        try {
          currentRecord =
              await _senderKeyStore.getOurSenderKeyStrict(req.groupId);
        } catch (e) {
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.unexpectedError,
          );
        }

        // D1/R6: Bila identitas Ed25519 belum terbit, tahan sebagai transientFailure
        // (jangan membalas group_sk_unavailable atau menandai processed sebelum identitas terbit).
        if (currentRecord == null) {
          try {
            final identityKey = await _groupE2eeService
                .getOrGenerateIdentityKeyPair(userId: currentUserId);
            final published = await _ensureOwnIdentityKeyPublished(
              currentUserId,
              identityKey,
              forceServerCheck: true,
            );
            if (!published) {
              return _recordResult(
                SystemControlProcessOutcome.transientFailure,
                SkdmFailureReason.identityKeyMissing,
              );
            }
          } catch (_) {
            return _recordResult(
              SystemControlProcessOutcome.transientFailure,
              SkdmFailureReason.identityKeyMissing,
            );
          }
        }

        if (currentRecord == null || currentRecord.keyId != req.keyId) {
          // Adendum 3: Kirim group_sk_unavailable dengan cooldown terpisah
          // agar tidak tertelan oleh cooldown balasan SKDM.
          final unavailKey = '${req.groupId}:$senderId:${req.keyId}';
          final lastUnavail = _skUnavailableCooldown[unavailKey];
          if (lastUnavail == null ||
              now.difference(lastUnavail) >= _controlCooldown) {
            final notice = SenderKeyUnavailableNotice(
              groupId: req.groupId,
              senderId: currentUserId,
              targetRequesterId: senderId,
              requestedKeyId: req.keyId,
              currentKeyId: currentRecord?.keyId,
              sentAt: now,
            );
            final unavailPayload = jsonEncode({
              'type': controlTypeSkUnavailable,
              'payload': notice.toJson(),
            });
            try {
              final directRoomId =
                  await _chatRepository.createRoom(senderId, 'normal');
              await _chatRepository.sendMessage(
                directRoomId,
                unavailPayload,
                type: MessageType.system,
                isGroup: false,
              );
              _skUnavailableCooldown[unavailKey] = now;
            } catch (e) {
              _logger.w(
                'Gagal mengirim group_sk_unavailable ke $senderId: ${e.runtimeType}',
              );
              return _recordResult(
                SystemControlProcessOutcome.transientFailure,
                SkdmFailureReason.sendFailed,
              );
            }
          }
          // Jika kita punya keyId baru aktif yang belum `sent` ke peminta, kirimkan juga.
          if (currentRecord != null) {
            try {
              final ledger = await _senderKeyStore.getHolderLedger(
                req.groupId,
                currentRecord.keyId,
              );
              if (!ledger.sent.contains(senderId)) {
                await runSenderKeyGroupSerialized(
                  req.groupId,
                  () => _distributeSenderKeyToGroupMembersDetailedUnlocked(
                    groupId: req.groupId,
                    currentUserId: currentUserId,
                    memberUserIds: [senderId],
                    forceResend: false,
                    forceServerCheck: true,
                  ),
                );
              }
            } catch (_) {}
          }
          return _recordResult(
            SystemControlProcessOutcome.processed,
            SkdmFailureReason.none,
          );
        }

        // Rate-limit HANYA balasan SKDM (keyId masih dimiliki) per
        // (groupId, senderId, keyId) agar tidak badai loop.
        final lastReply = _skReplyCooldown[replyCooldownKey];
        if (lastReply != null && now.difference(lastReply) < _controlCooldown) {
          return _recordResult(
            SystemControlProcessOutcome.processed,
            SkdmFailureReason.none,
          );
        }

        // M6/C3/C17: Auto-reply mengunci distribusi SK-request via lock dist:<groupId>
        // dan terikat tepat pada req.keyId.
        final report = await runSenderKeyGroupSerialized(
          req.groupId,
          () => _distributeSenderKeyToGroupMembersDetailedUnlocked(
            groupId: req.groupId,
            currentUserId: currentUserId,
            memberUserIds: [senderId],
            forceResend: true,
            forceServerCheck: true,
            requiredKeyId: req.keyId,
          ),
        );
        if (report.allSucceeded) {
          _skReplyCooldown[replyCooldownKey] = now;
          _logger.i(
            'Auto-reply SKDM dikirimkan balik ke $senderId untuk grup ${req.groupId}',
          );
          return _recordResult(
            SystemControlProcessOutcome.processed,
            SkdmFailureReason.none,
          );
        }
        if (report.deniedMemberIds.contains(senderId)) {
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.membershipDenied,
          );
        }
        if (!report.identityPublished) {
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.identityKeyMissing,
          );
        }
        if (report.frozenMemberIds.isNotEmpty) {
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.peerIdentityFrozen,
          );
        }
        if (report.ledgerPersistFailed) {
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.unexpectedError,
          );
        }
        return _recordResult(
          SystemControlProcessOutcome.transientFailure,
          _lastFailureReason == SkdmFailureReason.membershipCheckTransient
              ? SkdmFailureReason.membershipCheckTransient
              : SkdmFailureReason.sendFailed,
        );
      } else if (type == controlTypeSkUnavailable) {
        final notice = SenderKeyUnavailableNotice.tryParse(payload);
        if (notice == null) {
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.parseFailed,
          );
        }
        if (notice.targetRequesterId != currentUserId) {
          return _recordResult(
            SystemControlProcessOutcome.processed,
            SkdmFailureReason.none,
          );
        }
        if (notice.senderId != senderId || senderId == currentUserId) {
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.senderMismatch,
          );
        }
        final isAuthorized = await _verifyBothActiveGroupMembersDetailed(
          notice.groupId,
          senderId,
          currentUserId,
        );
        if (isAuthorized == null) {
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.membershipCheckTransient,
          );
        }
        if (!isAuthorized) {
          return _recordResult(
            SystemControlProcessOutcome.permanentReject,
            SkdmFailureReason.membershipDenied,
          );
        }
        // C17 (classifier bersama): terminal durabel dulu (awaited); hook
        // absen/gagal menandai = transient agar kontrol dicoba ulang dan
        // registry pending dipertahankan, bukan processed/hapus tanpa
        // penandaan. Registry hanya dihapus sesudah penandaan terbukti.
        final terminalHook = onKeyUnavailableReceived;
        if (terminalHook == null) {
          // Classifier: terminalHookAbsent tidak boleh menghapus pending
          // atau mengembalikan processed.
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.terminalMarkingUnproven,
          );
        }
        try {
          await terminalHook(
            groupId: notice.groupId,
            senderId: notice.senderId,
            requestedKeyId: notice.requestedKeyId,
          );
        } catch (e) {
          _logger.w(
            'Gagal menandai terminal group_sk_unavailable '
            '(${notice.groupId}, ${notice.senderId}, '
            '${notice.requestedKeyId}): ${e.runtimeType}',
          );
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            e is PendingTerminalMarkingUnprovenException
                ? SkdmFailureReason.terminalMarkingUnproven
                : SkdmFailureReason.unexpectedError,
          );
        }
        try {
          await _senderKeyStore.deletePendingKeyRequest(
            notice.groupId,
            notice.senderId,
            notice.requestedKeyId,
          );
        } catch (e) {
          _logger.w(
            'Gagal menghapus pending terminal (${notice.groupId}, '
            '${notice.senderId}, ${notice.requestedKeyId}): ${e.runtimeType}',
          );
          return _recordResult(
            SystemControlProcessOutcome.transientFailure,
            SkdmFailureReason.unexpectedError,
          );
        }
        return _recordResult(
          SystemControlProcessOutcome.processed,
          SkdmFailureReason.none,
        );
      }

      return _recordResult(
        SystemControlProcessOutcome.permanentReject,
        SkdmFailureReason.parseFailed,
      );
    } on FormatException {
      return _recordResult(
        SystemControlProcessOutcome.permanentReject,
        SkdmFailureReason.parseFailed,
      );
    } catch (e) {
      _logger.w('Gagal menangani pesan kontrol sistem (transient): ${e.runtimeType}');
      return _recordResult(
        SystemControlProcessOutcome.transientFailure,
        SkdmFailureReason.unexpectedError,
      );
    }
  }

  /// Versi terstruktur dari [handleIncomingSystemControlMessage] yang membedakan
  /// hasil berhasil, penolakan permanen, dan kegagalan sementara (T1).
  Future<SystemControlProcessOutcome> handleIncomingSystemControlMessageWithOutcome({
    required String senderId,
    required String currentUserId,
    required String rawContent,
  }) async {
    return (await handleIncomingSystemControlMessageDetailed(
      senderId: senderId,
      currentUserId: currentUserId,
      rawContent: rawContent,
    ))
        .outcome;
  }

  /// Menangani pesan sistem kontrol 1:1 masuk (SKDM atau sender_key_request) secara otomatis.
  /// Mengembalikan `true` jika pesan berhasil diidentifikasi dan ditangani sebagai kontrol E2EE grup.
  Future<bool> handleIncomingSystemControlMessage({
    required String senderId,
    required String currentUserId,
    required String rawContent,
  }) async {
    return (await handleIncomingSystemControlMessageWithOutcome(
          senderId: senderId,
          currentUserId: currentUserId,
          rawContent: rawContent,
        )) ==
        SystemControlProcessOutcome.processed;
  }

  /// Memanen pesan kontrol E2EE 1:1 (SKDM / SK Request) yang tiba saat pengguna sedang offline
  /// agar pertukaran kunci grup langsung selesai tanpa harus membuka ruang obrolan 1:1 pengirim.
  ///
  /// **A3:** Mendukung dekripsi v1 maupun Protokol v2 melalui `ChatRepository.decryptAndHandleDirectMessage`
  /// serta opsional gerbang pra-dekripsi Guest ([isGuestCloaked]).
  /// Mengambil batch **terbaru** terlebih dahulu (descending, lalu diproses kronologis)
  /// agar antrean lama >50 yang gagal sementara tidak pernah menghalangi SKDM baru (T1).
  Future<int> syncPendingControlMessages({
    bool Function(String roomId)? isGuestCloaked,
  }) {
    final existing = _inFlightControlSync;
    if (existing != null) return existing;
    if (LocalMessageDatabase.instance.isDecoy) return Future<int>.value(0);
    final currentUserId = _supabase.currentUserId;
    if (currentUserId == null) return Future<int>.value(0);

    late final Future<int> future;
    future = _runSyncPendingControlMessages(
      currentUserId: currentUserId,
      isGuestCloaked: isGuestCloaked,
    ).whenComplete(() {
      if (identical(_inFlightControlSync, future)) {
        _inFlightControlSync = null;
      }
    });
    _inFlightControlSync = future;
    return future;
  }

  Future<int> _runSyncPendingControlMessages({
    required String currentUserId,
    bool Function(String roomId)? isGuestCloaked,
  }) async {
    int processedCount = 0;
    try {
      final persistedTerminalIds =
          await _senderKeyStore.getTerminalControlMessageIds();
      _terminalControlIdsCache.addAll(persistedTerminalIds);

      final hiddenRows = await _supabase.client
          .from('hidden_messages')
          .select('message_id')
          .eq('profile_id', currentUserId)
          .timeout(const Duration(seconds: 4));
      final hiddenIds = (hiddenRows as List)
          .map((r) => r['message_id'] as String?)
          .whereType<String>()
          .toSet();

      final rawControlRows = await _supabase.client
          .from('messages')
          .select(
            'id, room_id, sender_id, content, msg_type, is_encrypted, '
            'encryption_version, is_control_event, created_at, updated_at',
          )
          .eq('is_control_event', true)
          .eq('is_encrypted', true)
          .eq('is_deleted', false)
          .eq('is_silent_deleted', false)
          .neq('sender_id', currentUserId)
          .order('created_at', ascending: false)
          .limit(150)
          .timeout(const Duration(seconds: 6));

      final rawLegacyRows = await _supabase.client
          .from('messages')
          .select(
            'id, room_id, sender_id, content, msg_type, is_encrypted, '
            'encryption_version, is_control_event, created_at, updated_at',
          )
          .eq('msg_type', 'system')
          .eq('is_control_event', false)
          .eq('is_encrypted', true)
          .eq('is_deleted', false)
          .eq('is_silent_deleted', false)
          .neq('sender_id', currentUserId)
          .order('created_at', ascending: false)
          .limit(80)
          .timeout(const Duration(seconds: 6));

      final byId = <String, Map<String, dynamic>>{};
      for (final raw in [...(rawControlRows as List), ...(rawLegacyRows as List)]) {
        if (raw is Map) {
          final map = Map<String, dynamic>.from(raw);
          final id = map['id'] as String?;
          if (id != null && id.isNotEmpty) {
            byId[id] = map;
          }
        }
      }

      final rescueCutoff =
          DateTime.now().toUtc().subtract(const Duration(days: 14));
      final candidates = <Map<String, dynamic>>[];
      for (final row in byId.values) {
        final msgId = row['id'] as String?;
        final roomId = row['room_id'] as String?;
        final senderId = row['sender_id'] as String?;
        final rawContent = row['content'] as String?;
        if (msgId == null ||
            roomId == null ||
            senderId == null ||
            rawContent == null ||
            rawContent.isEmpty) {
          continue;
        }
        if (_terminalControlIdsCache.contains(msgId) ||
            _undecryptableControlIds.contains(msgId)) {
          continue;
        }
        final rowIsControlEvent = row['is_control_event'] == true;
        final isHidden = hiddenIds.contains(msgId);
        if (isHidden) {
          // Rescue satu kali hanya untuk baris is_control_event=true terbaru
          // yang belum pernah tercatat terminal (tersembunyi prematur oleh short-circuit).
          if (!rowIsControlEvent) continue;
          final createdAtRaw = row['created_at'] as String?;
          final createdAt = createdAtRaw != null
              ? DateTime.tryParse(createdAtRaw)?.toUtc()
              : null;
          if (createdAt != null && createdAt.isBefore(rescueCutoff)) {
            continue;
          }
        }
        candidates.add(row);
      }

      // Urutkan kronologis per pengirim (created_at ASC, tie-break id ASC)
      // agar SKDM counter awal selalu diproses sebelum balasan counter lebih tinggi.
      candidates.sort((a, b) {
        final aTs = DateTime.tryParse(a['created_at'] as String? ?? '')?.toUtc();
        final bTs = DateTime.tryParse(b['created_at'] as String? ?? '')?.toUtc();
        if (aTs != null && bTs != null) {
          final cmp = aTs.compareTo(bTs);
          if (cmp != 0) return cmp;
        } else if (aTs != null) {
          return -1;
        } else if (bTs != null) {
          return 1;
        }
        return (a['id'] as String? ?? '').compareTo(b['id'] as String? ?? '');
      });

      for (final row in candidates) {
        final msgId = row['id'] as String;
        final roomId = row['room_id'] as String;
        final senderId = row['sender_id'] as String;
        final rawContent = row['content'] as String;
        final rowIsControlEvent = row['is_control_event'] == true;

        // Gerbang pra-dekripsi Guest: jangan memicu dekripsi/ack/penandaan terminal
        // pada room tertutup mode tamu.
        final cloaked = (isGuestCloaked != null && isGuestCloaked(roomId)) ||
            (guestCloakGuard != null && guestCloakGuard!(roomId, senderId));
        if (cloaked) {
          continue;
        }

        try {
          final nowIso = DateTime.now().toUtc().toIso8601String();
          final msg = Message.fromJson({
            'id': msgId,
            'room_id': roomId,
            'sender_id': senderId,
            'content': rawContent,
            'msg_type': row['msg_type'] ?? 'system',
            'is_encrypted': row['is_encrypted'] ?? true,
            'encryption_version': row['encryption_version'] ?? 0,
            'is_control_event': rowIsControlEvent,
            'created_at': row['created_at'] ?? nowIso,
            'updated_at': row['updated_at'] ?? nowIso,
          });

          final res = await _chatRepository.decryptAndHandleDirectMessage(
            roomId: roomId,
            msg: msg,
            currentUserId: currentUserId,
          );
          if (res.isUndecryptable) {
            if (res.isPermanentDecryptFailure) {
              // Kegagalan kriptografi / ratchet lama dicatat terminal secara persisten
              // agar tidak berputar ulang setiap restart aplikasi.
              await markControlMessagesTerminal([msgId]);
              if (rowIsControlEvent && !hiddenIds.contains(msgId)) {
                unawaited(
                  _chatRepository.hideMessageForMe(msgId, roomId: roomId),
                );
              }
            }
            continue;
          }
          if (res.isControl) {
            if (res.handledByControl) processedCount++;
            if (res.shouldHidePermanently) {
              await markControlMessagesTerminal([msgId]);
              if (!hiddenIds.contains(msgId)) {
                unawaited(
                  _chatRepository.hideMessageForMe(msgId, roomId: roomId),
                );
              }
            }
          }
        } catch (e) {
          _logger.w(
            'Gagal menyinkronkan pesan kontrol ($msgId): ${e.runtimeType}',
          );
        }
      }
    } catch (e) {
      _logger.w('syncPendingControlMessages gagal: ${e.runtimeType}');
    }
    return processedCount;
  }

  /// Menjalankan Rekeying Wajib saat ada anggota yang keluar atau dikeluarkan (Kick) dari grup.
  /// Sesuai §4.2:
  /// - Sender key lama dimusnahkan.
  /// - Kunci baru (keyId + 1) dibuat.
  /// - State anggota yang dikeluarkan dibersihkan dari DB lokal.
  /// - Sender key baru didistribusikan HANYA kepada anggota yang tersisa.
  Future<SkdmDistributionReport> rekeyGroupOnMembershipChange({
    required String groupId,
    required String currentUserId,
    required List<String> remainingMemberIds,
    String? excludedMemberId,
  }) {
    return runSenderKeyGroupSerialized(
      groupId,
      () => _rekeyGroupOnMembershipChangeUnlocked(
        groupId: groupId,
        currentUserId: currentUserId,
        remainingMemberIds: remainingMemberIds,
        excludedMemberId: excludedMemberId,
      ),
    );
  }

  Future<SkdmDistributionReport> _rekeyGroupOnMembershipChangeUnlocked({
    required String groupId,
    required String currentUserId,
    required List<String> remainingMemberIds,
    String? excludedMemberId,
  }) async {
    _logger.i('Memulai Rekeying grup $groupId akibat perubahan keanggotaan...');
    final targets = remainingMemberIds
        .where((id) => id != currentUserId && id != excludedMemberId)
        .toList();

    // 1. Baca strict & rotasi lewat CAS (nextRotationKeyId, bukan manual +1) (C1/C5).
    final SenderKeyCasResult casRes;
    try {
      final existingKey = await _senderKeyStore.getOurSenderKeyStrict(groupId);
      casRes = await _groupE2eeService.rotateOurSenderKeyCas(
        groupId,
        expected: existingKey,
      );
    } catch (e) {
      _logger.e('Gagal merotasi sender key saat rekey grup $groupId: $e');
      return SkdmDistributionReport(
        attempted: targets.length,
        succeeded: 0,
        failed: targets.length,
        failedMemberIds: List.unmodifiable(targets),
        identityPublished: true,
        ledgerPersistFailed: true,
      );
    }

    // 2. Jika ada anggota yang dikeluarkan, hapus seluruh state pengirim miliknya
    if (excludedMemberId != null && excludedMemberId.isNotEmpty) {
      await _senderKeyStore.deleteSenderStatesForSender(groupId, excludedMemberId);
      _logger.d('State sender key untuk anggota tereksklusi $excludedMemberId dihapus');
    }

    // 3. Distribusikan kunci pemenang lewat jalur kanonis unlocked
    final report = await _distributeSenderKeyToGroupMembersDetailedUnlocked(
      groupId: groupId,
      currentUserId: currentUserId,
      memberUserIds: targets,
      forceResend: true,
    );
    if (report.hasAnyFailure) {
      _logger.w(
        'Rekeying grup $groupId belum tuntas '
        '(identityPublished=${report.identityPublished}, '
        'succeeded=${report.succeeded}, failed=${report.failed}, '
        'ledgerPersistFailed=${report.ledgerPersistFailed})',
      );
    } else {
      _logger.i(
        'Rekeying grup $groupId selesai '
        '(KeyId baru: ${casRes.record.keyId}, casWon: ${casRes.won})',
      );
    }
    return report;
  }
}
