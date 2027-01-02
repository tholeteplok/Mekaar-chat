import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import '../../core/services/opt_in_diagnostics_service.dart';
import '../../core/utils/call_history_presenter.dart';
import '../../core/utils/e2ee_sentinel_presenter.dart';
import '../../core/utils/error_resolver.dart';
import '../../core/utils/group_resend_marker_resolver.dart';
import '../../core/utils/message_preview_resolver.dart';
import '../../core/utils/validators.dart';
import '../../core/widgets/bubbles/bubble_media_helper.dart';
import '../services/supabase_service.dart';
import '../models/call_model.dart';
import '../models/location_payload.dart';
import '../models/message_model.dart';
import '../models/group_sender_key_models.dart';
import '../models/room_participant_preferences.dart';
import '../services/decrypt_failure_classifier.dart';
import '../services/e2ee_service.dart';
import '../services/group_e2ee_service.dart';
import '../services/group_key_distribution_service.dart';
import '../services/group_sender_key_store.dart';
import '../services/local_message_database.dart';
import '../services/pending_key_outcome_classifier.dart';
import '../services/aegis_shredder_service.dart';
import '../services/media_compressor.dart';
import '../services/media_upload_service.dart';
import '../services/protocol_v2_control_events.dart';
import '../services/protocol_v2_decryption_coordinator.dart';
import '../services/protocol_v2_service.dart';
import '../services/push_notification_service.dart';
import '../services/system_control_payload_guard.dart';
import 'call_repository.dart';
import 'reconnect_policy.dart';

/// Sinyal internal untuk menahan `ackMessagePersisted` saat kontrol v2 gagal sementara (T1).
class _TransientV2ControlException implements Exception {
  const _TransientV2ControlException();
}

enum _V2ControlApplyOutcome { applied, rejected, targetMissing }

/// Status pemuatan metadata `history_cleared_at` untuk suatu room aktif.
enum _RoomHistoryMetadataStatus { loading, known, failedUnknown }

/// Payload ringan saat reaksi baru dari pihak lain diterapkan langsung
/// (bukan dari antrean pending target-missing) pada jalur event v2.
class IncomingReactionNotificationEvent {
  final String roomId;
  final String messageId;
  final String targetOwnerId;
  final String reactorUserId;
  final String emoji;
  final String source; // 'v1' | 'v2'
  final DateTime occurredAtUtc;
  final DateTime? targetCreatedAtUtc;

  const IncomingReactionNotificationEvent({
    required this.roomId,
    required this.messageId,
    required this.targetOwnerId,
    required this.reactorUserId,
    required this.emoji,
    required this.source,
    required this.occurredAtUtc,
    this.targetCreatedAtUtc,
  });
}

/// Exception terstruktur untuk kegagalan distribusi SKDM pra-enkripsi grup (R5 / C13).
class GroupSenderKeyDistributionException implements Exception {
  final String roomId;
  final SkdmDistributionReport report;
  final List<String> blockingMemberIds;
  final List<String> blockingMemberNames;
  final Map<String, String> causesByMember;
  final bool identityUnpublished;
  final bool ledgerPersistFailed;
  final bool staleEpoch;

  const GroupSenderKeyDistributionException({
    required this.roomId,
    required this.report,
    required this.blockingMemberIds,
    required this.blockingMemberNames,
    this.causesByMember = const {},
    this.identityUnpublished = false,
    this.ledgerPersistFailed = false,
    this.staleEpoch = false,
  });

  String toUserMessage() {
    if (identityUnpublished) {
      return 'Identitas enkripsi grup belum terbit di server. Coba lagi.';
    }
    final names = blockingMemberNames.isNotEmpty
        ? blockingMemberNames.join(', ')
        : (blockingMemberIds.isNotEmpty
            ? blockingMemberIds.join(', ')
            : 'anggota grup');
    // Sebab spesifik per anggota (C13) didahulukan; ringkasan report hanya
    // pelengkap bila peta sebab kosong (report lama/fake).
    final causes = <String>{...causesByMember.values}.toList();
    if (report.v2DowngradeBlockedMemberIds.isNotEmpty &&
        !causes.any((c) => c.contains('Protokol v2'))) {
      causes.add('ruang 1:1 sudah Protokol v2');
    }
    if (report.frozenMemberIds.isNotEmpty &&
        !causes.any((c) => c.contains('diverifikasi'))) {
      causes.add('identitas anggota perlu diverifikasi');
    }
    if (ledgerPersistFailed &&
        !causes.any((c) => c.contains('catatan distribusi'))) {
      causes.add('gagal menyimpan catatan distribusi kunci');
    }
    if (staleEpoch && !causes.any((c) => c.contains('berubah bersamaan'))) {
      causes.add('kunci grup berubah bersamaan');
    }
    if (report.failed > 0 && causes.isEmpty) {
      causes.add('kendala jaringan atau pengiriman kunci');
    }
    final causeText = causes.isNotEmpty
        ? causes.join('; ')
        : 'distribusi kunci gagal';
    return 'Gagal mengirim ke grup karena $names ($causeText). Coba lagi.';
  }

  @override
  String toString() =>
      'GroupSenderKeyDistributionException($roomId): ${toUserMessage()}';
}

/// Hasil terstruktur dekripsi pesan 1:1 (v1 / v2 / v2-self).
class DirectMessageDecryptResult {
  final String content;
  final bool isControl;
  final bool isUndecryptable;
  final bool isPermanentDecryptFailure;
  final DirectDecryptFailureReason failureReason;
  final int encryptionVersion;
  final bool handledByControl;
  final bool shouldHidePermanently;

  const DirectMessageDecryptResult({
    required this.content,
    this.isControl = false,
    this.isUndecryptable = false,
    this.isPermanentDecryptFailure = false,
    this.failureReason = DirectDecryptFailureReason.none,
    this.encryptionVersion = 1,
    this.handledByControl = false,
    this.shouldHidePermanently = false,
  });
}

/// Hasil eksekusi penghapusan riwayat room (`burn_on_exit` / `scheduled_wipe`) (P2-2).
enum RoomDeletionOutcome { completed, heldByLegalHold, failed }

class ChatRepository {
  final SupabaseService _supabaseService;
  final Future<void> Function(String url)? _deleteMediaByUrlOverride;

  /// Mengenali penolakan RPC akibat Legal Hold (`LEGAL_HOLD_BLOCKED: ...`).
  static bool isLegalHoldBlockedError(Object error) {
    return error.toString().toUpperCase().contains('LEGAL_HOLD_BLOCKED');
  }

  /// Menghitung batas waktu baca efektif room dengan memilih stempel terbaru
  /// antara `last_read_at` server dan penanda baca lokal (`local_last_read_at`) (P1-2).
  static DateTime? resolveEffectiveLastReadAt({
    DateTime? serverLastReadAt,
    DateTime? localLastReadAt,
  }) {
    final serverUtc = serverLastReadAt?.toUtc();
    final localUtc = localLastReadAt?.toUtc();
    if (serverUtc == null) return localUtc;
    if (localUtc == null) return serverUtc;
    return localUtc.isAfter(serverUtc) ? localUtc : serverUtc;
  }

  @visibleForTesting
  static bool isMessagePersistenceEqual(Message a, Message b) {
    if (a.id != b.id ||
        a.roomId != b.roomId ||
        a.senderId != b.senderId ||
        a.content != b.content ||
        a.mediaUrl != b.mediaUrl ||
        a.type != b.type ||
        a.isViewOnce != b.isViewOnce ||
        a.isOpened != b.isOpened ||
        a.openedAt?.toUtc() != b.openedAt?.toUtc() ||
        a.replyToId != b.replyToId ||
        a.isDeleted != b.isDeleted ||
        a.isSilentDeleted != b.isSilentDeleted ||
        a.autoDeleteAt?.toUtc() != b.autoDeleteAt?.toUtc() ||
        a.editedAt?.toUtc() != b.editedAt?.toUtc() ||
        a.createdAt.toUtc() != b.createdAt.toUtc() ||
        a.updatedAt.toUtc() != b.updatedAt.toUtc() ||
        a.isEncrypted != b.isEncrypted ||
        a.isForwarded != b.isForwarded) {
      return false;
    }
    if (a.reactions.length != b.reactions.length) return false;
    for (final entry in a.reactions.entries) {
      final otherList = b.reactions[entry.key];
      if (otherList == null || !listEquals(entry.value, otherList)) {
        return false;
      }
    }
    return true;
  }

  /// Cache in-memory untuk pesan terdekripsi per pesan (id -> decryptedContent).
  /// Menghindari dekripsi kriptografis berulang terhadap ratusan pesan setiap kali
  /// Realtime stream memancarkan batch pembaruan.
  final Map<String, String> _decryptedContentCache = {};

  /// Menyimpan timestamp updatedAt terakhir yang sudah didekripsi untuk tiap messageId
  /// agar pembaruan pesan (edit / live location) otomatis membatalkan cache basi.
  final Map<String, DateTime> _decryptedUpdatedAtCache = {};

  /// Menyimpan ciphertext terakhir yang berhasil didekripsi per messageId agar
  /// pembaruan metadata saja (mis. reaksi emoji yang menaikkan `updated_at`)
  /// tidak memicu re-dekripsi kriptografis yang merusak ratchet v2/Sender Keys.
  final Map<String, String> _decryptedCiphertextCache = {};

  /// Single-flight dekripsi pesan grup per `messageId` agar beberapa jalur
  /// (listener notifikasi, `processBatch`, preview inbox, pagination, retry)
  /// tidak pernah memajukan ratchet Sender Key 2x untuk pesan yang sama.
  final Map<String, Future<({String plain, bool persisted})>>
      _inFlightGroupDecrypts = {};

  /// Hook pengujian untuk isolasi unit test `decryptGroupMessageOnce`.
  @visibleForTesting
  GroupE2eeService? groupE2eeServiceOverrideForTest;

  @visibleForTesting
  Future<Message?> Function(String messageId)? loadLocalMessageOverrideForTest;

  @visibleForTesting
  Future<void> Function(Message message)? saveLocalMessageOverrideForTest;

  /// Hook pengujian transport per-halaman stub retry terarah (C21 slice B):
  /// menggantikan query Supabase per halaman, tetapi paginasi keyset
  /// produksinya ([fetchTargetedGroupStubsKeyset]) tetap yang berjalan.
  @visibleForTesting
  Future<List<Message>> Function({
    required String roomId,
    required String senderId,
    DateTime? afterCreatedAtUtc,
    String? afterId,
    required int limit,
  })?
  targetedStubPageFetcherForTest;

  /// Hook pengujian memuat pesan lokal satu room (terminal C17 tanpa pool).
  @visibleForTesting
  Future<List<Message>> Function(String roomId)?
      loadRoomMessagesOverrideForTest;

  /// Hook pengujian mengambil konten mentah pesan per id (terminal C17).
  @visibleForTesting
  Future<Map<String, String>> Function(List<String> messageIds)?
      fetchRawMessageContentsOverrideForTest;

  @visibleForTesting
  Future<void> Function({
    required String controlMessageId,
    required String roomId,
    required String targetId,
    required String actorUserId,
    required String rawJson,
  })?
  savePendingV2ControlEventOverrideForTest;

  @visibleForTesting
  Future<
      List<
          ({
            String controlMessageId,
            String roomId,
            String targetId,
            String actorUserId,
            String rawJson,
      })
    >
  >
  Function({required String roomId, required String targetId})?
  loadPendingV2ControlEventsOverrideForTest;

  @visibleForTesting
  Future<void> Function(String controlMessageId)?
      deletePendingV2ControlEventOverrideForTest;

  /// Hook pengujian metadata cutoff (gerbang mutasi reaksi C29).
  @visibleForTesting
  Future<({bool isKnown, DateTime? historyClearedAt})> Function(String roomId)?
      resolveHistoryClearedMetaOverrideForTest;

  /// Satu pintu single-flight untuk dekripsi pesan grup E2EE (Sender Keys).
  /// Urutan cek: cache RAM -> SQLite lokal -> Future in-flight -> dekripsi kripto.
  /// Setelah berhasil, plaintext langsung di-cache di RAM & disimpan ke SQLite
  /// sebelum Future selesai sehingga pemanggil konkuren maupun restart app tidak
  /// pernah mengalami replay error / flip-flop sentinel.
  Future<String> decryptGroupMessageOnce({
    required String roomId,
    required Message msg,
    String? rawEnvelopeJson,
  }) async {
    final result = await _decryptGroupMessageOnceDetailed(
      roomId: roomId,
      msg: msg,
      rawEnvelopeJson: rawEnvelopeJson,
    );
    return result.plain;
  }

  /// Seperti [decryptGroupMessageOnce], plus apakah plaintext hasil
  /// pemulihan sudah persist durabel di jalur ini (atau sudah ada di
  /// cache/lokal). Pemanggil retry memakai ini agar tidak menyimpan
  /// pesan yang sama dua kali, tetapi tetap menyimpan batch bila
  /// persist di sini gagal (C21 slice B).
  Future<({String plain, bool persisted})>
  _decryptGroupMessageOnceDetailed({
    required String roomId,
    required Message msg,
    String? rawEnvelopeJson,
  }) {
    final envelope = rawEnvelopeJson ?? msg.content;
    final cached = _decryptedContentCache[msg.id];
    if (isDecryptedCacheUsableForMessage(
      incoming: msg,
      cachedPlaintext: cached,
      cachedUpdatedAt: _decryptedUpdatedAtCache[msg.id],
      cachedCiphertext: _decryptedCiphertextCache[msg.id],
    )) {
      _decryptedUpdatedAtCache[msg.id] = msg.updatedAt.toUtc();
      _decryptedCiphertextCache[msg.id] = envelope;
      return Future.value((plain: cached!, persisted: true));
    }

    final existing = _inFlightGroupDecrypts[msg.id];
    if (existing != null) return existing;

    late final Future<({String plain, bool persisted})> future;
    future = () async {
      try {
        try {
          final localMsg = loadLocalMessageOverrideForTest != null
              ? await loadLocalMessageOverrideForTest!(msg.id)
              : await LocalMessageDatabase.instance.getMessage(msg.id);
          if (localMsg != null &&
              isDecryptedCacheUsableForMessage(
                incoming: msg,
                cachedPlaintext: localMsg.content,
                cachedUpdatedAt: localMsg.updatedAt.toUtc(),
              )) {
            _decryptedContentCache[msg.id] = localMsg.content;
            _decryptedUpdatedAtCache[msg.id] = msg.updatedAt.toUtc();
            _decryptedCiphertextCache[msg.id] = envelope;
            return (plain: localMsg.content, persisted: true);
          }
        } catch (_) {}

        final engine =
            groupE2eeServiceOverrideForTest ?? GroupE2eeService.instance;
        final plain = await engine.decryptGroupMessage(
          groupId: roomId,
          senderId: msg.senderId,
          envelopeJson: envelope,
        );

        final isExcluded = OptInDiagnosticsService.instance.isRoomExcluded(
          roomId,
          isGroup: true,
          isGuardianRoom: _roomTypeCache[roomId] == 'guardian',
        );
        if (plain.isNotEmpty &&
            !E2eeService.isUndecryptable(plain) &&
            !GroupE2eeService.isUndecryptable(plain)) {
          OptInDiagnosticsService.instance.chatCollector.recordDecrypt(
            isGroup: true,
            encryptionVersion: 1,
            success: true,
            isExcludedRoom: isExcluded,
          );
          if (_decryptedContentCache.length > 2000) {
            final keysToRemove = _decryptedContentCache.keys.take(500).toList();
            for (final k in keysToRemove) {
              _decryptedContentCache.remove(k);
              _decryptedUpdatedAtCache.remove(k);
              _decryptedCiphertextCache.remove(k);
            }
          }
          _decryptedContentCache[msg.id] = plain;
          _decryptedUpdatedAtCache[msg.id] = msg.updatedAt.toUtc();
          _decryptedCiphertextCache[msg.id] = envelope;

          final savedMsg = msg.copyWith(content: plain);
          try {
            if (saveLocalMessageOverrideForTest != null) {
              await saveLocalMessageOverrideForTest!(savedMsg);
            } else {
              await LocalMessageDatabase.instance.saveMessage(savedMsg);
            }
            return (plain: plain, persisted: true);
          } catch (_) {
            // Plaintext terbukti tetapi belum durabel: pemanggil retry
            // wajib mencoba persist batch-nya, bukan menganggap selesai.
            return (plain: plain, persisted: false);
          }
        } else {
          OptInDiagnosticsService.instance.chatCollector.recordDecrypt(
            isGroup: true,
            encryptionVersion: 1,
            success: false,
            isPermanentFailure: !GroupE2eeService.isPendingKey(plain),
            isExcludedRoom: isExcluded,
          );
        }

        return (plain: plain, persisted: false);
      } finally {
        if (identical(_inFlightGroupDecrypts[msg.id], future)) {
          _inFlightGroupDecrypts.remove(msg.id);
        }
      }
    }();
    _inFlightGroupDecrypts[msg.id] = future;
    return future;
  }

  /// Resolusi murni apakah hasil batch boleh menimpa/menghapus entri `messagePool`.
  /// Menolak menimpa plaintext valid dengan sentinel gagal/pending (1:1 maupun grup).
  @visibleForTesting
  static ({Message? messageToStore, bool shouldRemove, bool shouldPersist})
      resolvePoolMessageUpdate({
    required Message incoming,
    Message? existing,
    String? cachedPlaintext,
  }) {
    final isGroupFailureSentinel = GroupE2eeService.isUndecryptable(
      incoming.content,
    );
    final isDirectFailureSentinel = E2eeService.isUndecryptable(
      incoming.content,
    );

    if (!isGroupFailureSentinel && !isDirectFailureSentinel) {
      final shouldPersist =
          existing == null || !isMessagePersistenceEqual(existing, incoming);
      return (
        messageToStore: incoming,
        shouldRemove: false,
        shouldPersist: shouldPersist,
      );
    }

    final hasValidExisting =
        existing != null &&
        existing.content.isNotEmpty &&
        !E2eeService.isUndecryptable(existing.content) &&
        !GroupE2eeService.isUndecryptable(existing.content);
    if (hasValidExisting) {
      return (messageToStore: null, shouldRemove: false, shouldPersist: false);
    }
    final hasValidCached =
        cachedPlaintext != null &&
        cachedPlaintext.isNotEmpty &&
        !E2eeService.isUndecryptable(cachedPlaintext) &&
        !GroupE2eeService.isUndecryptable(cachedPlaintext);
    if (hasValidCached) {
      return (
        messageToStore: incoming.copyWith(
          content: cachedPlaintext,
          isPermanentDecryptFailure: false,
        ),
        shouldRemove: false,
        shouldPersist: false,
      );
    }
    // Baik sentinel grup maupun 1:1 tetap masuk pool (terlihat di room),
    // tidak pernah dihapus diam-diam dan tidak pernah dipersist ke SQLite sebagai plaintext.
    return (
      messageToStore: incoming,
      shouldRemove: false,
      shouldPersist: false,
    );
  }

  /// Menentukan secara murni apakah plaintext cache/SQLite masih sah dipakai
  /// untuk pesan masuk [incoming], tanpa memicu dekripsi ulang bila hanya
  /// metadata (seperti `reactions`) yang berubah.
  @visibleForTesting
  static bool isDecryptedCacheUsableForMessage({
    required Message incoming,
    required String? cachedPlaintext,
    required DateTime? cachedUpdatedAt,
    String? cachedCiphertext,
  }) {
    if (cachedPlaintext == null || cachedPlaintext.isEmpty) return false;
    if (E2eeService.isUndecryptable(cachedPlaintext) ||
        GroupE2eeService.isUndecryptable(cachedPlaintext)) {
      return false;
    }
    if (cachedCiphertext != null && cachedCiphertext == incoming.content) {
      return true;
    }
    if (cachedUpdatedAt == null ||
        !incoming.updatedAt.toUtc().isAfter(cachedUpdatedAt.toUtc())) {
      return true;
    }
    if (!incoming.isEdited && incoming.type != MessageType.location) {
      return true;
    }
    return false;
  }

  /// Mencatat waktu injeksi pesan terbaru per room (dari `ingestIncomingMessage`
  /// atau `sendMessage`) agar snapshot Realtime/REST yang lebih tua tidak
  /// mengeviksi pesan baru sebelum server mengembalikan baris tersebut.
  final Map<String, Map<String, DateTime>> _recentlyIngestedAtByRoom = {};

  /// Generasi dekripsi per room; naik tiap kali cache kunci room diinvalidasi
  /// agar batch lama yang selesai sesudah retry verifikasi tidak menimpa hasil baru.
  final Map<String, int> _roomDecryptGeneration = {};

  /// Peta peerId -> roomId untuk room 1:1 yang pernah diketahui di sesi ini.
  final Map<String, Set<String>> _directRoomsByPeerId = {};

  /// Mencatat hubungan room 1:1 <-> peerId agar invalidasi/retry sesudah
  /// verifikasi selalu mencakup seluruh room milik peer (termasuk non-aktif).
  void registerDirectRoomForPeer(String? peerUserId, String? roomId) {
    final cleanPeer = peerUserId?.trim() ?? '';
    final cleanRoom = roomId?.trim() ?? '';
    if (cleanPeer.isEmpty || cleanRoom.isEmpty) return;
    String? myUid;
    try {
      myUid = _supabaseService.currentUserId;
    } catch (_) {
      myUid = null;
    }
    if (myUid != null && myUid.isNotEmpty && cleanPeer == myUid) return;
    if (_roomTypeCache[cleanRoom] == 'group') return;
    _directRoomsByPeerId
        .putIfAbsent(cleanPeer, () => <String>{})
        .add(cleanRoom);
  }

  /// Hook pengujian untuk invalidasi & retry kunci room 1:1.
  @visibleForTesting
  Future<void> Function(String roomId)? roomSyncOverrideForTest;

  /// Hook pengujian untuk memverifikasi retry sentinel di room non-aktif peer.
  @visibleForTesting
  Future<void> Function(String roomId, String peerUserId)?
      retryNonActiveRoomOverrideForTest;

  @visibleForTesting
  Set<String> debugKnownDirectRoomsForPeer(String peerUserId) =>
      Set<String>.unmodifiable(_directRoomsByPeerId[peerUserId] ?? const {});

  @visibleForTesting
  int debugRoomDecryptGeneration(String roomId) =>
      _roomDecryptGeneration[roomId] ?? 0;

  @visibleForTesting
  void attachRoomPoolForTest({
    required String roomId,
    required StreamController<List<Message>> controller,
    required Map<String, Message> pool,
    Future<void> Function({bool forceResubscribe})? syncCallback,
    String? peerUserId,
  }) {
    _activeRoomControllers[roomId] = controller;
    _activeRoomMessagePools[roomId] = pool;
    if (syncCallback != null) {
      _activeRoomSyncCallbacks[roomId] = syncCallback;
    }
    if (peerUserId != null && peerUserId.isNotEmpty) {
      _directRoomsByPeerId
          .putIfAbsent(peerUserId, () => <String>{})
          .add(roomId);
    }
  }

  /// Menginvalidasi cache kunci room 1:1 (termasuk cooldown force-refresh),
  /// menaikkan generasi dekripsi agar batch lama tidak menimpa retry baru,
  /// mengambil kunci publik/bundle lawan segar secara best-effort, dan
  /// memicu sync/retry (atau penggantian sync bila sedang in-flight) di
  /// SELURUH room milik peer tersebut (aktif maupun non-aktif).
  Future<void> invalidateDirectRoomKeyAndRetry({
    String? roomId,
    required String peerUserId,
    bool refreshV2 = false,
  }) async {
    final targetRooms = <String>{
      if (roomId != null && roomId.isNotEmpty) roomId,
      ...?_directRoomsByPeerId[peerUserId],
    };
    if (peerUserId.isNotEmpty) {
      for (final entry in _activeRoomMessagePools.entries) {
        if (_roomTypeCache[entry.key] == 'group') continue;
        if (entry.value.values.any((m) => m.senderId == peerUserId)) {
          targetRooms.add(entry.key);
        }
      }
      if (!LocalMessageDatabase.instance.isDecoy) {
        try {
          final cachedRooms = await LocalMessageDatabase.instance
              .getCachedRooms();
          for (final r in cachedRooms) {
            final rid = r['id']?.toString() ?? '';
            final isGroup = r['isGroup'] == true || r['room_type'] == 'group';
            final otherId = (r['otherUserId'] ?? r['other_user_id'])
                ?.toString();
            if (!isGroup && rid.isNotEmpty && otherId == peerUserId) {
              targetRooms.add(rid);
              registerDirectRoomForPeer(peerUserId, rid);
            }
          }
        } catch (_) {}
      }
      E2eeService.instance.invalidateRoomKeysForPeer(peerUserId);
    }
    for (final rid in targetRooms) {
      E2eeService.instance.invalidateRoomKey(rid);
      _roomDecryptGeneration[rid] = (_roomDecryptGeneration[rid] ?? 0) + 1;
      if (peerUserId.isNotEmpty) {
        registerDirectRoomForPeer(peerUserId, rid);
      }
      final pool = _activeRoomMessagePools[rid];
      if (pool != null) {
        var resetPool = false;
        for (final entry in pool.entries.toList()) {
          final m = entry.value;
          if (E2eeService.isUndecryptable(m.content) &&
              (peerUserId.isEmpty || m.senderId == peerUserId)) {
            _decryptedContentCache.remove(m.id);
            _decryptedUpdatedAtCache.remove(m.id);
            _decryptedCiphertextCache.remove(m.id);
            if (m.isPermanentDecryptFailure) {
              pool[entry.key] = m.copyWith(isPermanentDecryptFailure: false);
              resetPool = true;
            }
          }
        }
        final ctrl = _activeRoomControllers[rid];
        if (resetPool && ctrl != null && !ctrl.isClosed) {
          final sorted = pool.values.toList()
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
          ctrl.add(sorted);
        }
      }
    }

    if (peerUserId.isNotEmpty && !LocalMessageDatabase.instance.isDecoy) {
      try {
        await E2eeService.instance.getPeerPublicKeys(peerUserId);
      } catch (_) {}
      if (refreshV2 &&
          ProtocolV2Service.instance.isEnabled &&
          ProtocolV2Service.instance.isEngineReady) {
        try {
          await ProtocolV2DecryptionCoordinator.instance.runPeerSerialized(
            peerUserId: peerUserId,
            action: () => ProtocolV2Service.instance
                .refreshPeerIdentityWithBundle(peerUserId),
          );
        } catch (_) {}
      }
    }

    for (final rid in targetRooms) {
      if (roomSyncOverrideForTest != null) {
        await roomSyncOverrideForTest!(rid);
      } else if (_activeRoomSyncCallbacks.containsKey(rid)) {
        await syncRoomMessagesNow(rid, scheduleFollowUpIfInFlight: true);
      } else if (retryNonActiveRoomOverrideForTest != null) {
        await retryNonActiveRoomOverrideForTest!(rid, peerUserId);
      } else if (!LocalMessageDatabase.instance.isDecoy) {
        await _retryNonActiveDirectRoomSentinels(rid, peerUserId);
      }
    }
  }

  final Map<String, String> _pendingNonActiveDirectRetryPeers = {};
  final Map<String, int> _nonActiveDirectRetryAttempts = {};
  final Set<String> _inFlightNonActiveDirectRetryRooms = {};
  Timer? _nonActiveDirectRetryTimer;
  bool Function()? isAppLockedCheck;
  static const int maxNonActiveDirectRetryAttempts = 5;

  @visibleForTesting
  Set<String> get pendingNonActiveDirectRetryRoomIds =>
      Set.unmodifiable(_pendingNonActiveDirectRetryPeers.keys);

  @visibleForTesting
  int nonActiveDirectRetryAttemptCount(String roomId) =>
      _nonActiveDirectRetryAttempts[roomId] ?? 0;

  void _scheduleNonActiveDirectRetry(String roomId, String peerUserId) {
    final nextAttempt = (_nonActiveDirectRetryAttempts[roomId] ?? 0) + 1;
    if (nextAttempt > maxNonActiveDirectRetryAttempts) {
      _pendingNonActiveDirectRetryPeers.remove(roomId);
      return;
    }
    _nonActiveDirectRetryAttempts[roomId] = nextAttempt;
    _pendingNonActiveDirectRetryPeers[roomId] = peerUserId;
    if (_nonActiveDirectRetryTimer?.isActive ?? false) return;
    final delaySec = 5 * (1 << (nextAttempt - 1));
    _nonActiveDirectRetryTimer = Timer(Duration(seconds: delaySec), () {
      _nonActiveDirectRetryTimer = null;
      unawaited(retryPendingNonActiveDirectRooms());
    });
  }

  /// Mencoba ulang daftar room 1:1 non-aktif yang sempat gagal di tengah batch.
  Future<void> retryPendingNonActiveDirectRooms({
    @visibleForTesting String? currentUserIdOverride,
  }) async {
    if (LocalMessageDatabase.instance.isDecoy) return;
    if (_pendingNonActiveDirectRetryPeers.isEmpty) return;
    if (isAppLockedCheck?.call() == true) {
      if (!(_nonActiveDirectRetryTimer?.isActive ?? false)) {
        _nonActiveDirectRetryTimer = Timer(const Duration(seconds: 10), () {
          _nonActiveDirectRetryTimer = null;
          unawaited(retryPendingNonActiveDirectRooms());
        });
      }
      return;
    }
    final entries = Map<String, String>.from(_pendingNonActiveDirectRetryPeers);
    for (final entry in entries.entries) {
      final rid = entry.key;
      final peerId = entry.value;
      _pendingNonActiveDirectRetryPeers.remove(rid);
      if (_activeRoomSyncCallbacks.containsKey(rid)) {
        _nonActiveDirectRetryAttempts.remove(rid);
        unawaited(syncRoomMessagesNow(rid, scheduleFollowUpIfInFlight: true));
        continue;
      }
      await _retryNonActiveDirectRoomSentinels(
        rid,
        peerId,
        currentUserIdOverride: currentUserIdOverride,
      );
    }
  }

  @visibleForTesting
  Future<List<Message>> Function(
    String roomId, {
    DateTime? beforeCreatedAtUtc,
    String? beforeId,
    int limit,
  })?
  fetchNonActiveDirectEncryptedBatchOverrideForTest;

  @visibleForTesting
  Future<void> retryNonActiveDirectRoomSentinelsForTest(
    String roomId,
    String peerUserId, {
    String? currentUserIdOverride,
  }) => _retryNonActiveDirectRoomSentinels(
        roomId,
        peerUserId,
        currentUserIdOverride: currentUserIdOverride,
      );

  /// Mencoba mendekripsi ulang seluruh pesan sentinel/terenkripsi pada room 1:1
  /// yang sedang tidak dibuka di layar secara berurutan dengan keyset pagination
  /// `(created_at, id)` dalam batch terbatas hingga habis atau diinterupsi
  /// pembukaan room maupun pesan baru.
  Future<void> _retryNonActiveDirectRoomSentinels(
    String roomId,
    String peerUserId, {
    String? currentUserIdOverride,
  }) async {
    final myId = currentUserIdOverride ?? _supabaseService.currentUserId;
    if (myId == null || myId.isEmpty) return;
    if (isAppLockedCheck?.call() == true) {
      _scheduleNonActiveDirectRetry(roomId, peerUserId);
      return;
    }
    if (!_inFlightNonActiveDirectRetryRooms.add(roomId)) return;
    const batchSize = 50;
    final startGen = _roomDecryptGeneration[roomId] ?? 0;
    final seenIds = <String>{};
    DateTime? cursorBeforeUtc;
    String? cursorBeforeId;

    try {
      while (true) {
        if (isAppLockedCheck?.call() == true) {
          _scheduleNonActiveDirectRetry(roomId, peerUserId);
          return;
        }
        if ((_roomDecryptGeneration[roomId] ?? 0) != startGen ||
            _activeRoomSyncCallbacks.containsKey(roomId)) {
          if (_activeRoomSyncCallbacks.containsKey(roomId)) {
            unawaited(
              syncRoomMessagesNow(roomId, scheduleFollowUpIfInFlight: true),
            );
          }
          break;
        }

        final List<Message> batch;
        if (fetchNonActiveDirectEncryptedBatchOverrideForTest != null) {
          batch = await fetchNonActiveDirectEncryptedBatchOverrideForTest!(
            roomId,
            beforeCreatedAtUtc: cursorBeforeUtc,
            beforeId: cursorBeforeId,
            limit: batchSize,
          );
        } else {
          var query = _supabaseService.client
              .from('messages')
              .select()
              .eq('room_id', roomId)
              .eq('is_encrypted', true);
          if (cursorBeforeUtc != null &&
              cursorBeforeId != null &&
              cursorBeforeId.isNotEmpty) {
            final tsIso = cursorBeforeUtc.toIso8601String();
            query = query.or(
              'created_at.lt.$tsIso,and(created_at.eq.$tsIso,id.lt.$cursorBeforeId)',
            );
          }
          final rows = await query
              .order('created_at', ascending: false)
              .order('id', ascending: false)
              .limit(batchSize);
          batch = (rows as List)
              .map((e) => Message.fromJson(Map<String, dynamic>.from(e as Map)))
              .toList();
        }
        if (batch.isEmpty) break;

        DateTime? oldestTs;
        String? oldestId;
        for (final m in batch) {
          final ts = m.createdAt.toUtc();
          if (oldestTs == null ||
              ts.isBefore(oldestTs) ||
              (ts.isAtSameMomentAs(oldestTs) &&
                  oldestId != null &&
                  m.id.compareTo(oldestId) < 0)) {
            oldestTs = ts;
            oldestId = m.id;
          }
        }

        final filtered =
            batch
            .where(
              (m) =>
                      !m.isDeleted && !m.isSilentDeleted && seenIds.add(m.id),
            )
            .toList()
          ..sort((a, b) {
            final cmp = a.createdAt.compareTo(b.createdAt);
            return cmp != 0 ? cmp : a.id.compareTo(b.id);
          });

        for (final msg in filtered) {
          if ((_roomDecryptGeneration[roomId] ?? 0) != startGen ||
              _activeRoomSyncCallbacks.containsKey(roomId)) {
            return;
          }
          final local = loadLocalMessageOverrideForTest != null
              ? await loadLocalMessageOverrideForTest!(msg.id)
              : await LocalMessageDatabase.instance.getMessage(msg.id);
          final needsRetry =
              local == null || E2eeService.isUndecryptable(local.content);
          if (!needsRetry) continue;
          final res = await decryptAndHandleDirectMessage(
            roomId: roomId,
            msg: msg,
            currentUserId: myId,
          );
          if (!res.isControl &&
              !res.isUndecryptable &&
              !E2eeService.isUndecryptable(res.content)) {
            _decryptedContentCache[msg.id] = res.content;
            _decryptedUpdatedAtCache[msg.id] = msg.updatedAt.toUtc();
            _decryptedCiphertextCache[msg.id] = msg.content;
            final saved = msg.copyWith(
              content: res.content,
              isPermanentDecryptFailure: false,
            );
            if (saveLocalMessageOverrideForTest != null) {
              await saveLocalMessageOverrideForTest!(saved);
            } else {
              await LocalMessageDatabase.instance.saveMessage(saved);
            }
          }
        }

        if (batch.length < batchSize || oldestTs == null || oldestId == null) {
          break;
        }
        if (cursorBeforeUtc != null &&
            cursorBeforeId != null &&
            oldestTs.isAtSameMomentAs(cursorBeforeUtc) &&
            oldestId == cursorBeforeId) {
          break;
        }
        cursorBeforeUtc = oldestTs;
        cursorBeforeId = oldestId;
      }
      _pendingNonActiveDirectRetryPeers.remove(roomId);
      _nonActiveDirectRetryAttempts.remove(roomId);
    } catch (_) {
      _scheduleNonActiveDirectRetry(roomId, peerUserId);
    } finally {
      _inFlightNonActiveDirectRetryRooms.remove(roomId);
    }
  }

  /// Cooldown throttle pemeriksaan penyusutan anggota grup (KG-02).
  final Map<String, DateTime> _lastGroupShrinkCheckAt = {};

  /// Cache daftar ID anggota aktif grup hasil pemeriksaan keanggotaan terakhir.
  final Map<String, Set<String>> _roomActiveMemberIds = {};

  /// Cooldown 60 detik percobaan `syncPendingControlMessages` per pengirim/keyId
  /// agar polling 12 detik tidak memblokir UI 1.2 detik terus-menerus.
  final Map<String, DateTime> _lastPendingKeySyncAttempt = {};

  /// Pelacakan idempoten pemenuhan kirim ulang kontrol keluar lokal per sesi+pengguna+requestId.
  final Map<String, Future<bool>> _inFlightOutboundControlResendFutures = {};
  int _outboundControlResendSessionEpoch = 0;

  /// Antrean retry terjadwal untuk kegagalan sementara kirim ulang kontrol keluar.
  final Map<String, ({String roomId, Message requestMsg, String currentUserId})>
      _pendingRetryOutboundControlResends = {};
  final Map<String, int> _outboundControlResendRetryAttempts = {};
  Timer? _outboundControlResendRetryTimer;
  static const int maxOutboundControlResendRetryAttempts = 5;

  /// Throttle fallback SKDM recovery per peer untuk mencegah spam RPC/kunci.
  final Map<String, DateTime> _lastFallbackSkdmRecoveryAtByPeer = {};
  static const Duration fallbackSkdmRecoveryCooldown = Duration(seconds: 60);

  @visibleForTesting
  Set<String> get pendingOutboundControlResendRetryIds =>
      Set.unmodifiable(_pendingRetryOutboundControlResends.keys);

  @visibleForTesting
  int outboundControlResendRetryAttemptCount(String requestId) =>
      _outboundControlResendRetryAttempts[requestId] ?? 0;

  @visibleForTesting
  int get outboundControlResendSessionEpochForTest =>
      _outboundControlResendSessionEpoch;

  void _scheduleOutboundControlResendRetry({
    required String roomId,
    required Message requestMsg,
    required String currentUserId,
    int? expectedEpoch,
  }) {
    if (expectedEpoch != null &&
        expectedEpoch != _outboundControlResendSessionEpoch) {
      return;
    }
    final scheduledEpoch = _outboundControlResendSessionEpoch;
    final reqId = requestMsg.id;
    final nextAttempt = (_outboundControlResendRetryAttempts[reqId] ?? 0) + 1;
    if (nextAttempt > maxOutboundControlResendRetryAttempts) {
      _pendingRetryOutboundControlResends.remove(reqId);
      return;
    }
    _outboundControlResendRetryAttempts[reqId] = nextAttempt;
    _pendingRetryOutboundControlResends[reqId] = (
      roomId: roomId,
      requestMsg: requestMsg,
      currentUserId: currentUserId,
    );
    if (_outboundControlResendRetryTimer?.isActive ?? false) return;
    final delaySec = 5 * (1 << (nextAttempt - 1));
    _outboundControlResendRetryTimer = Timer(Duration(seconds: delaySec), () {
      _outboundControlResendRetryTimer = null;
      if (scheduledEpoch != _outboundControlResendSessionEpoch) return;
      unawaited(retryPendingOutboundControlResends());
    });
  }

  /// Mencoba ulang antrean kirim ulang kontrol keluar yang gagal sementara.
  Future<void> retryPendingOutboundControlResends() async {
    if (LocalMessageDatabase.instance.isDecoy) return;
    if (_pendingRetryOutboundControlResends.isEmpty) return;
    final startEpoch = _outboundControlResendSessionEpoch;
    if (isAppLockedCheck?.call() == true) {
      if (!(_outboundControlResendRetryTimer?.isActive ?? false)) {
        _outboundControlResendRetryTimer = Timer(
          const Duration(seconds: 10),
          () {
            _outboundControlResendRetryTimer = null;
            if (startEpoch != _outboundControlResendSessionEpoch) return;
            unawaited(retryPendingOutboundControlResends());
          },
        );
      }
      return;
    }
    final entries =
        Map<
      String,
      ({String roomId, Message requestMsg, String currentUserId})
    >.from(_pendingRetryOutboundControlResends);
    for (final entry in entries.entries) {
      // D3a: hentikan item lama berikutnya bila logout/clear/lock terjadi di tengah loop.
      if (startEpoch != _outboundControlResendSessionEpoch ||
          isAppLockedCheck?.call() == true ||
          LocalMessageDatabase.instance.isDecoy) {
        return;
      }
      final reqId = entry.key;
      final item = entry.value;
      _pendingRetryOutboundControlResends.remove(reqId);
      await handleIncomingResendRequestIfOutboundControl(
        roomId: item.roomId,
        requestMsg: item.requestMsg,
        currentUserId: item.currentUserId,
      );
    }
  }

  /// Membersihkan seluruh status memori kirim ulang kontrol & retry room non-aktif
  /// (dipanggil saat logout/hapus akun bersama `LocalMessageDatabase.clearAll`).
  /// Epoch dinaikkan dan map `_inFlightOutboundControlResendFutures` sengaja
  /// TIDAK di-clear agar future sesi lama terisolasi dan membatalkan dirinya
  /// sendiri sebelum menulis DB / mengirim jaringan.
  void clearOutboundControlResendMemoryState() {
    ++_outboundControlResendSessionEpoch;
    _pendingRetryOutboundControlResends.clear();
    _outboundControlResendRetryAttempts.clear();
    _outboundControlResendRetryTimer?.cancel();
    _outboundControlResendRetryTimer = null;
    _lastFallbackSkdmRecoveryAtByPeer.clear();
    _pendingNonActiveDirectRetryPeers.clear();
    _nonActiveDirectRetryAttempts.clear();
    _inFlightNonActiveDirectRetryRooms.clear();
    _nonActiveDirectRetryTimer?.cancel();
    _nonActiveDirectRetryTimer = null;
  }

  @visibleForTesting
  Future<
      ({
        String controlMsgId,
        String roomId,
        String kind,
        String targetId,
        String? payloadJson,
    })?
  >
  Function(String controlMsgId)?
      loadOutboundControlResendMetaOverrideForTest;

  @visibleForTesting
  Future<
      ({
        String requestMsgId,
        String controlMsgId,
        String status,
        DateTime updatedAtUtc,
    })?
  >
  Function(String requestMsgId)?
      getOutboundControlResendRequestStateOverrideForTest;

  @visibleForTesting
  Future<void> Function({
    required String requestMsgId,
    required String controlMsgId,
    required String status,
  })?
  upsertOutboundControlResendRequestStateOverrideForTest;

  @visibleForTesting
  Future<void> Function(String requestMsgId)?
      deleteOutboundControlResendRequestStateOverrideForTest;

  @visibleForTesting
  Future<bool> Function({
    required String roomId,
    required String replyToId,
    required String senderId,
    required DateTime sinceUtc,
    String? expectedContent,
  })?
  hasOutboundReplySinceOverrideForTest;

  @visibleForTesting
  Future<bool?> Function({
    required String groupId,
    required String currentUserId,
    required String peerUserId,
  })?
  areBothActiveGroupMembersOverrideForTest;

  /// Hook pengujian untuk melatih pemetaan baris `room_participants` produksi
  /// pada jalur meta-SKDM (mis. baris kosong `[]` = transient).
  @visibleForTesting
  Future<List<Map<String, dynamic>>> Function({
    required String groupId,
    required String currentUserId,
    required String peerUserId,
  })?
  activeGroupMemberRowsOverrideForTest;

  @visibleForTesting
  Future<bool> Function({
    required String roomId,
    required String controlMsgId,
    required String currentUserId,
  })?
  isOwnOutboundControlMessageOverrideForTest;

  @visibleForTesting
  Future<({int sharedGroupCount, SkdmDistributionReport report})> Function({
    required String requesterId,
    required String currentUserId,
  })?
  recoverSharedGroupSkdmForPeerOverrideForTest;

  @visibleForTesting
  Future<void> Function({
    required String roomId,
    required String replyToId,
    required String text,
  })?
  sendOutboundControlResendReplyOverrideForTest;

  @visibleForTesting
  Future<SkdmDistributionReport> Function({
    required String roomId,
    required String kind,
    required String targetId,
    String? payloadJson,
    required String requesterId,
  })?
  resendOutboundControlOverrideForTest;

  Future<void> _sendOutboundControlResendReply({
    required String roomId,
    required String replyToId,
    required String text,
  }) async {
    if (sendOutboundControlResendReplyOverrideForTest != null) {
      await sendOutboundControlResendReplyOverrideForTest!(
        roomId: roomId,
        replyToId: replyToId,
        text: text,
      );
      return;
    }
    DateTime? autoDeleteAt;
    try {
      final prefs = await getRoomPreferences(roomId);
      final hours = prefs?.disappearingOverrideHours;
      if (hours != null && hours > 0) {
        autoDeleteAt = DateTime.now().toUtc().add(Duration(hours: hours));
      }
    } catch (_) {}
    await sendMessage(
      roomId,
      text,
      type: MessageType.text,
      replyToId: replyToId,
      autoDeleteAt: autoDeleteAt,
      isGroup: false,
    );
  }

  /// Memetakan baris `room_participants` aktif menjadi tri-state:
  /// - `true`: keduanya aktif
  /// - `false`: terkonfirmasi bukan anggota aktif (minimal satu baris ada, salah satu absen)
  /// - `null`: nol baris (transient, tidak boleh menjadi penolakan permanen)
  @visibleForTesting
  static bool? classifyActiveGroupMemberRows({
    required List<dynamic> rows,
    required String currentUserId,
    required String peerUserId,
  }) {
    final activeIds = <String>{
      for (final row in rows)
        if (((row as Map)['profile_id']?.toString() ?? '').isNotEmpty)
          row['profile_id'].toString(),
    };
    if (activeIds.isEmpty) return null;
    return activeIds.contains(currentUserId) && activeIds.contains(peerUserId);
  }

  Future<bool?> _areBothActiveGroupMembers({
    required String groupId,
    required String currentUserId,
    required String peerUserId,
  }) async {
    if (groupId.isEmpty || currentUserId.isEmpty || peerUserId.isEmpty) {
      return false;
    }
    if (areBothActiveGroupMembersOverrideForTest != null) {
      try {
        return await areBothActiveGroupMembersOverrideForTest!(
          groupId: groupId,
          currentUserId: currentUserId,
          peerUserId: peerUserId,
        );
      } catch (_) {
        return null;
      }
    }
    try {
      final List<dynamic> rows;
      if (activeGroupMemberRowsOverrideForTest != null) {
        rows = await activeGroupMemberRowsOverrideForTest!(
          groupId: groupId,
          currentUserId: currentUserId,
          peerUserId: peerUserId,
        );
      } else {
        rows =
            await _supabaseService.client
            .from('room_participants')
            .select('profile_id')
            .eq('room_id', groupId)
            .inFilter('profile_id', [currentUserId, peerUserId])
                    .isFilter('deleted_at', null)
                as List;
      }
      return classifyActiveGroupMemberRows(
        rows: rows,
        currentUserId: currentUserId,
        peerUserId: peerUserId,
      );
    } catch (_) {
      return null;
    }
  }

  bool _isSemanticallyValidV2AppendOnlyMeta(
    V2AppendOnlyEnvelope env, {
    required DateTime nowUtc,
  }) {
    final p = env.payload;
    switch (env.type) {
      case V2AppendOnlyEventType.edit:
        final targetId = p['target_message_id'];
        final newBody = p['new_body'];
        final editedAtMs = p['edited_at_ms'];
        return targetId is String &&
            targetId.isNotEmpty &&
            newBody is String &&
            editedAtMs is int &&
            editedAtMs > 0;
      case V2AppendOnlyEventType.reaction:
        final targetId = p['target_message_id'];
        final emoji = p['emoji'];
        final remove = p['remove'];
        return targetId is String &&
            targetId.isNotEmpty &&
            emoji is String &&
            emoji.isNotEmpty &&
            remove is bool;
      case V2AppendOnlyEventType.liveLocationUpdate:
        final sessionId = p['session_id'];
        final lat = p['lat'];
        final lng = p['lng'];
        final expiresAtMs = p['expires_at_ms'];
        if (sessionId is! String || sessionId.isEmpty) return false;
        if (lat is! num || !lat.isFinite || lat < -90 || lat > 90) return false;
        if (lng is! num || !lng.isFinite || lng < -180 || lng > 180) {
          return false;
        }
        if (expiresAtMs is! int ||
            expiresAtMs <= nowUtc.millisecondsSinceEpoch) {
          return false;
        }
        return true;
      case V2AppendOnlyEventType.text:
      case V2AppendOnlyEventType.media:
        return false;
    }
  }

  Future<bool> _isOwnOutboundControlMessage({
    required String roomId,
    required String controlMsgId,
    required String currentUserId,
  }) async {
    if (isOwnOutboundControlMessageOverrideForTest != null) {
      return isOwnOutboundControlMessageOverrideForTest!(
        roomId: roomId,
        controlMsgId: controlMsgId,
        currentUserId: currentUserId,
      );
    }
    final row = await _supabaseService.client
        .from('messages')
        .select('id, sender_id, is_control_event')
        .eq('id', controlMsgId)
        .eq('room_id', roomId)
        .maybeSingle();
    if (row == null) return false;
    return row['sender_id'] == currentUserId && row['is_control_event'] == true;
  }

  Future<({int sharedGroupCount, SkdmDistributionReport report})>
      _recoverSharedGroupSkdmForPeer({
    required String requesterId,
    required String currentUserId,
  }) async {
    if (recoverSharedGroupSkdmForPeerOverrideForTest != null) {
      return recoverSharedGroupSkdmForPeerOverrideForTest!(
        requesterId: requesterId,
        currentUserId: currentUserId,
      );
    }
    final myRows = await _supabaseService.client
        .from('room_participants')
        .select('room_id, chat_rooms!inner(room_type, encryption_version)')
        .eq('profile_id', currentUserId)
        .isFilter('deleted_at', null);
    final myGroupIds = <String>{};
    for (final row in (myRows as List)) {
      final map = row as Map;
      final room = map['chat_rooms'];
      final roomType = room is Map ? room['room_type']?.toString() : null;
      final encVer = room is Map
          ? ((room['encryption_version'] as num?)?.toInt() ?? 0)
          : 0;
      final rid = map['room_id']?.toString() ?? '';
      if (rid.isNotEmpty && roomType == 'group' && encVer >= 1) {
        myGroupIds.add(rid);
      }
    }
    if (myGroupIds.isEmpty) {
      return (
        sharedGroupCount: 0,
        report: const SkdmDistributionReport(
          attempted: 0,
          succeeded: 0,
          failed: 0,
        ),
      );
    }
    final peerRows = await _supabaseService.client
        .from('room_participants')
        .select('room_id')
        .eq('profile_id', requesterId)
        .isFilter('deleted_at', null)
        .inFilter('room_id', myGroupIds.toList());
    final sharedGroupIds = <String>{
      for (final row in (peerRows as List))
        if (((row as Map)['room_id']?.toString() ?? '').isNotEmpty)
          row['room_id'].toString(),
    };
    if (sharedGroupIds.isEmpty) {
      return (
        sharedGroupCount: 0,
        report: const SkdmDistributionReport(
          attempted: 0,
          succeeded: 0,
          failed: 0,
        ),
      );
    }
    return aggregateSharedGroupSkdmReports(
      groupIds: sharedGroupIds,
      requesterId: requesterId,
      distributeForGroup: (gid) => GroupKeyDistributionService.instance
          .distributeSenderKeyToGroupMembersDetailed(
            groupId: gid,
            currentUserId: currentUserId,
            memberUserIds: [requesterId],
            forceResend: true,
          ),
    );
  }

  /// M3: Agregator laporan fallback grup bersama — menggabungkan seluruh field
  /// kegagalan termasuk `identityPublished` (AND), `ledgerPersistFailed` (OR),
  /// dan `succeededMemberIds`.
  @visibleForTesting
  static Future<({int sharedGroupCount, SkdmDistributionReport report})>
      aggregateSharedGroupSkdmReports({
    required Iterable<String> groupIds,
    required String requesterId,
    required Future<SkdmDistributionReport> Function(String groupId)
        distributeForGroup,
  }) async {
    final ids = groupIds.toList();
    var attempted = 0;
    var succeeded = 0;
    var failed = 0;
    final succeededIds = <String>{};
    final frozenIds = <String>{};
    final v2Ids = <String>{};
    final failedIds = <String>{};
    final deniedIds = <String>{};
    final causes = <String, SkdmFailureReason>{};
    var identityPublished = true;
    var ledgerPersistFailed = false;
    var staleEpoch = false;
    for (final gid in ids) {
      try {
        final r = await distributeForGroup(gid);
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
      } catch (_) {
        attempted += 1;
        failed += 1;
        failedIds.add(requesterId);
        causes[requesterId] = SkdmFailureReason.sendFailed;
        identityPublished = false;
        ledgerPersistFailed = true;
      }
    }
    return (
      sharedGroupCount: ids.length,
      report: SkdmDistributionReport(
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
      ),
    );
  }

  Future<
      ({
        String requestMsgId,
        String controlMsgId,
        String status,
        DateTime updatedAtUtc,
    })?
  >
  _getResendRequestState(String requestMsgId) {
    if (getOutboundControlResendRequestStateOverrideForTest != null) {
      return getOutboundControlResendRequestStateOverrideForTest!(requestMsgId);
    }
    return LocalMessageDatabase.instance.getOutboundControlResendRequestState(
      requestMsgId,
    );
  }

  Future<void> _upsertResendRequestState({
    required String requestMsgId,
    required String controlMsgId,
    required String status,
  }) {
    if (upsertOutboundControlResendRequestStateOverrideForTest != null) {
      return upsertOutboundControlResendRequestStateOverrideForTest!(
        requestMsgId: requestMsgId,
        controlMsgId: controlMsgId,
        status: status,
      );
    }
    return LocalMessageDatabase.instance
        .upsertOutboundControlResendRequestState(
      requestMsgId: requestMsgId,
      controlMsgId: controlMsgId,
      status: status,
    );
  }

  Future<void> _deleteResendRequestState(String requestMsgId) {
    if (deleteOutboundControlResendRequestStateOverrideForTest != null) {
      return deleteOutboundControlResendRequestStateOverrideForTest!(
        requestMsgId,
      );
    }
    return LocalMessageDatabase.instance
        .deleteOutboundControlResendRequestState(requestMsgId);
  }

  Future<bool> _hasOutboundReplySince({
    required String roomId,
    required String replyToId,
    required String senderId,
    required DateTime sinceUtc,
    String? expectedContent,
  }) {
    if (hasOutboundReplySinceOverrideForTest != null) {
      return hasOutboundReplySinceOverrideForTest!(
        roomId: roomId,
        replyToId: replyToId,
        senderId: senderId,
        sinceUtc: sinceUtc,
        expectedContent: expectedContent,
      );
    }
    return LocalMessageDatabase.instance.hasOutboundReplyToMessageSince(
      roomId: roomId,
      replyToId: replyToId,
      senderId: senderId,
      sinceUtc: sinceUtc,
      expectedContent: expectedContent,
    );
  }

  /// Memenuhi permintaan kirim ulang untuk kontrol keluar lokal (SKDM, event
  /// *append-only* v2, maupun fallback jujur untuk kontrol lama/meta korup)
  /// secara idempoten per `epoch:currentUserId:requestMsg.id` dengan state
  /// machine lokal durabel (`in_progress` -> `control_sent` -> `completed`).
  Future<bool> handleIncomingResendRequestIfOutboundControl({
    required String roomId,
    required Message requestMsg,
    required String currentUserId,
  }) {
    if (!GroupResendMarkerResolver.isResendRequestMessage(requestMsg) ||
        requestMsg.senderId == currentUserId) {
      return Future.value(false);
    }
    final targetControlId = requestMsg.replyToId;
    if (targetControlId == null ||
        targetControlId.isEmpty ||
        requestMsg.id.isEmpty) {
      return Future.value(false);
    }
    final startEpoch = _outboundControlResendSessionEpoch;
    final flightKey = '$startEpoch:$currentUserId:${requestMsg.id}';
    // Single-flight per epoch+user+requestMsg.id: pemanggil konkuren kedua
    // MENUNGGU hasil asli pertama (bukan menerima true prematur saat gagal).
    final existing = _inFlightOutboundControlResendFutures[flightKey];
    if (existing != null) return existing;

    final future = _executeOutboundControlResendRequest(
      roomId: roomId,
      requestMsg: requestMsg,
      targetControlId: targetControlId,
      currentUserId: currentUserId,
      startEpoch: startEpoch,
    );
    _inFlightOutboundControlResendFutures[flightKey] = future;
    future.whenComplete(() {
      if (identical(_inFlightOutboundControlResendFutures[flightKey], future)) {
        _inFlightOutboundControlResendFutures.remove(flightKey);
      }
    });
    return future;
  }

  Future<bool> _executeOutboundControlResendRequest({
    required String roomId,
    required Message requestMsg,
    required String targetControlId,
    required String currentUserId,
    required int startEpoch,
  }) async {
    final requestId = requestMsg.id;
    String currentStatus = 'none';
    var permanentReject = false;
    bool isSessionStale() => startEpoch != _outboundControlResendSessionEpoch;

    try {
      if (isSessionStale()) return false;
      final existingState = await _getResendRequestState(requestId);
      if (isSessionStale()) return false;
      if (existingState != null) {
        if (existingState.controlMsgId != targetControlId) {
          permanentReject = true;
          return false;
        }
        if (existingState.status == 'completed') {
          _pendingRetryOutboundControlResends.remove(requestId);
          _outboundControlResendRetryAttempts.remove(requestId);
          return true;
        }
        currentStatus = existingState.status;
      }

      if (currentStatus == 'none') {
        if (isSessionStale()) return false;
        // Durable-first: gagal baca/tulis DB -> fail-closed tanpa mengirim apa pun.
        await _upsertResendRequestState(
          requestMsgId: requestId,
          controlMsgId: targetControlId,
          status: 'in_progress',
        );
        currentStatus = 'in_progress';
      }

      if (isSessionStale()) return false;
      final nowUtc = DateTime.now().toUtc();

      // Resolve metadata & apakah perlu jalur fallback jujur.
      final meta = loadOutboundControlResendMetaOverrideForTest != null
          ? await loadOutboundControlResendMetaOverrideForTest!(targetControlId)
          : await LocalMessageDatabase.instance.getOutboundControlResendMeta(
              targetControlId,
            );
      if (isSessionStale()) return false;

      String? replyText;
      var metaHandled = false;
      var targetUnavailable = false;

      if (meta != null && meta.roomId == roomId) {
        if (meta.kind == 'v2_append_only') {
          V2AppendOnlyEnvelope? parsedEnv;
          if (meta.payloadJson != null && meta.payloadJson!.isNotEmpty) {
            try {
              parsedEnv = V2AppendOnlyEnvelope.decodeJson(meta.payloadJson!);
            } catch (_) {
              parsedEnv = null;
            }
          }
          if (parsedEnv != null &&
              _isSemanticallyValidV2AppendOnlyMeta(parsedEnv, nowUtc: nowUtc)) {
            final targetMsgId =
                parsedEnv.payload['target_message_id'] as String?;
            if (targetMsgId != null && targetMsgId.isNotEmpty) {
              Message? localTarget;
              try {
                localTarget = loadLocalMessageOverrideForTest != null
                    ? await loadLocalMessageOverrideForTest!(targetMsgId)
                    : await LocalMessageDatabase.instance.getMessage(
                        targetMsgId,
                      );
              } catch (_) {
                localTarget = null;
              }
              if (isSessionStale()) return false;
              if (localTarget != null &&
                  (localTarget.isDeleted ||
                      localTarget.isSilentDeleted ||
                      (localTarget.autoDeleteAt != null &&
                          !localTarget.autoDeleteAt!.toUtc().isAfter(
                            nowUtc,
                          )))) {
                targetUnavailable = true;
              }
            }
            if (!targetUnavailable) {
              metaHandled = true;
              if (currentStatus != 'control_sent') {
                if (isSessionStale()) return false;
                if (resendOutboundControlOverrideForTest != null) {
                  final rep = await resendOutboundControlOverrideForTest!(
                    roomId: roomId,
                    kind: meta.kind,
                    targetId: meta.targetId,
                    payloadJson: meta.payloadJson,
                    requesterId: requestMsg.senderId,
                  );
                  if (isSessionStale()) return false;
                  if (rep.hasAnyFailure) {
                    await _deleteResendRequestState(requestId);
                    _scheduleOutboundControlResendRetry(
                      roomId: roomId,
                      requestMsg: requestMsg,
                      currentUserId: currentUserId,
                      expectedEpoch: startEpoch,
                    );
                    return false;
                  }
                } else {
                  await _sendV2AppendOnlyControlEvent(
                    roomId: roomId,
                    envelope: parsedEnv,
                    isGroup: false,
                  );
                }
                if (isSessionStale()) return false;
                await _upsertResendRequestState(
                  requestMsgId: requestId,
                  controlMsgId: targetControlId,
                  status: 'control_sent',
                );
                currentStatus = 'control_sent';
              }
              replyText =
                  GroupResendMarkerResolver.controlAppendOnlyResentReplyText;
            }
          }
        } else if (meta.kind == 'skdm') {
          metaHandled = true;
          if (currentStatus != 'control_sent') {
            final bothActive = await _areBothActiveGroupMembers(
              groupId: meta.targetId,
              currentUserId: currentUserId,
              peerUserId: requestMsg.senderId,
            );
            if (isSessionStale()) return false;
            if (bothActive == null) {
              // R3b: query kosong/gagal sesaat = transient; jangan hapus state sebagai terminal.
              _scheduleOutboundControlResendRetry(
                roomId: roomId,
                requestMsg: requestMsg,
                currentUserId: currentUserId,
                expectedEpoch: startEpoch,
              );
              return false;
            }
            if (!bothActive) {
              await _deleteResendRequestState(requestId);
              permanentReject = true;
              return false;
            }
            final SkdmDistributionReport report;
            if (resendOutboundControlOverrideForTest != null) {
              report = await resendOutboundControlOverrideForTest!(
                roomId: roomId,
                kind: meta.kind,
                targetId: meta.targetId,
                payloadJson: meta.payloadJson,
                requesterId: requestMsg.senderId,
              );
            } else {
              report = await GroupKeyDistributionService.instance
                  .distributeSenderKeyToGroupMembersDetailed(
                    groupId: meta.targetId,
                    currentUserId: currentUserId,
                    memberUserIds: [requestMsg.senderId],
                    forceResend: true,
                  );
            }
            if (isSessionStale()) return false;
            if (report.hasAnyFailure) {
              await _deleteResendRequestState(requestId);
              _scheduleOutboundControlResendRetry(
                roomId: roomId,
                requestMsg: requestMsg,
                currentUserId: currentUserId,
                expectedEpoch: startEpoch,
              );
              return false;
            }
            await _upsertResendRequestState(
              requestMsgId: requestId,
              controlMsgId: targetControlId,
              status: 'control_sent',
            );
            currentStatus = 'control_sent';
          }
          replyText = GroupResendMarkerResolver.controlSkdmResentReplyText;
        }
      }

      if (targetUnavailable) {
        metaHandled = true;
        replyText =
            GroupResendMarkerResolver.controlMetaMissingUnavailableReplyText;
        if (currentStatus != 'control_sent') {
          if (isSessionStale()) return false;
          await _upsertResendRequestState(
            requestMsgId: requestId,
            controlMsgId: targetControlId,
            status: 'control_sent',
          );
          currentStatus = 'control_sent';
        }
      }

      if (!metaHandled) {
        // Fallback jujur untuk kontrol lama (pra-f01fcdf68), meta absen, atau
        // meta korup/kedaluwarsa (kind tak dikenal / payload rusak).
        if (currentStatus == 'control_sent:fallback_skdm') {
          replyText =
              GroupResendMarkerResolver.controlMetaMissingSkdmResyncedReplyText;
        } else if (currentStatus == 'control_sent:fallback_unavailable' ||
            currentStatus == 'control_sent') {
          replyText =
              GroupResendMarkerResolver.controlMetaMissingUnavailableReplyText;
        } else {
          try {
            final localMsg = loadLocalMessageOverrideForTest != null
                ? await loadLocalMessageOverrideForTest!(targetControlId)
                : await LocalMessageDatabase.instance.getMessage(
                    targetControlId,
                  );
            if (isSessionStale()) return false;
            if (localMsg != null && !localMsg.isControlEvent) {
              await _deleteResendRequestState(requestId);
              permanentReject = true;
              return false;
            }
          } catch (_) {}
          final isOwnControl = await _isOwnOutboundControlMessage(
            roomId: roomId,
            controlMsgId: targetControlId,
            currentUserId: currentUserId,
          );
          if (isSessionStale()) return false;
          if (!isOwnControl) {
            await _deleteResendRequestState(requestId);
            permanentReject = true;
            return false;
          }

          final lastRecovery =
              _lastFallbackSkdmRecoveryAtByPeer[requestMsg.senderId];
          if (lastRecovery != null &&
              nowUtc.difference(lastRecovery) < fallbackSkdmRecoveryCooldown) {
            await _deleteResendRequestState(requestId);
            _scheduleOutboundControlResendRetry(
              roomId: roomId,
              requestMsg: requestMsg,
              currentUserId: currentUserId,
              expectedEpoch: startEpoch,
            );
            return false;
          }
          _lastFallbackSkdmRecoveryAtByPeer[requestMsg.senderId] = nowUtc;

          final recovery = await _recoverSharedGroupSkdmForPeer(
            requesterId: requestMsg.senderId,
            currentUserId: currentUserId,
          );
          if (isSessionStale()) return false;
          if (recovery.sharedGroupCount > 0) {
            if (recovery.report.hasAnyFailure) {
              // Non-terminal: jangan klaim berhasil & jangan tandai completed.
              await _deleteResendRequestState(requestId);
              _scheduleOutboundControlResendRetry(
                roomId: roomId,
                requestMsg: requestMsg,
                currentUserId: currentUserId,
                expectedEpoch: startEpoch,
              );
              return false;
            }
            replyText = GroupResendMarkerResolver
                .controlMetaMissingSkdmResyncedReplyText;
            currentStatus = 'control_sent:fallback_skdm';
          } else {
            replyText = GroupResendMarkerResolver
                .controlMetaMissingUnavailableReplyText;
            currentStatus = 'control_sent:fallback_unavailable';
          }
          if (isSessionStale()) return false;
          await _upsertResendRequestState(
            requestMsgId: requestId,
            controlMsgId: targetControlId,
            status: currentStatus,
          );
        }
      }

      if (isSessionStale()) return false;
      // Deduplikasi balasan pasca-crash sebelum mengirim balasan kutipan.
      final alreadyReplied = await _hasOutboundReplySince(
        roomId: roomId,
        replyToId: targetControlId,
        senderId: currentUserId,
        sinceUtc: requestMsg.createdAt.toUtc(),
        expectedContent: replyText!,
      );
      if (isSessionStale()) return false;
      if (!alreadyReplied) {
        await _sendOutboundControlResendReply(
          roomId: roomId,
          replyToId: targetControlId,
          text: replyText,
        );
      }

      if (isSessionStale()) return false;
      await _upsertResendRequestState(
        requestMsgId: requestId,
        controlMsgId: targetControlId,
        status: 'completed',
      );
      _pendingRetryOutboundControlResends.remove(requestId);
      _outboundControlResendRetryAttempts.remove(requestId);
      return true;
    } catch (_) {
      if (!isSessionStale() && currentStatus == 'in_progress') {
        try {
          await _deleteResendRequestState(requestId);
        } catch (_) {}
      }
      if (!isSessionStale() && !permanentReject) {
        _scheduleOutboundControlResendRetry(
          roomId: roomId,
          requestMsg: requestMsg,
          currentUserId: currentUserId,
          expectedEpoch: startEpoch,
        );
      }
      return false;
    }
  }

  /// Pelacakan idempoten pesan kontrol internal (SKDM / SK Request) yang sudah diproses.
  final Set<String> _processedControlMessageIds = {};

  /// Pelacakan pesan kontrol yang sedang diproses secara konkuren (mencegah eksekusi ganda).
  final Set<String> _inFlightControlMessageIds = {};

  /// Handler pengujian terpusat untuk memvalidasi pemrosesan kontrol tanpa jaringan.
  @visibleForTesting
  Future<bool> Function({
    required String senderId,
    required String currentUserId,
    required String rawContent,
  })?
  controlHandlerOverrideForTest;

  /// Handler pengujian terstruktur (processed / permanentReject / transientFailure).
  @visibleForTesting
  Future<SystemControlProcessOutcome> Function({
    required String senderId,
    required String currentUserId,
    required String rawContent,
  })?
  controlOutcomeHandlerOverrideForTest;

  /// Hook pengujian untuk mensimulasikan dekripsi 1:1 tanpa dependensi keystore.
  @visibleForTesting
  Future<String> Function(String roomId, String content)?
      decryptDirectOverrideForTest;

  /// Hook pengujian untuk mencatat ID pesan yang disembunyikan tanpa Supabase.
  @visibleForTesting
  Future<void> Function(String messageId, {String? roomId})?
      hideMessageOverrideForTest;

  /// Hook pengujian untuk mengamati pemicu retry pesan grup tertunda.
  @visibleForTesting
  void Function(String roomId)? retryGroupTriggerOverrideForTest;

  /// Hook pengujian untuk menyuntikkan [ProtocolV2Service] deterministik.
  @visibleForTesting
  ProtocolV2Service? protocolV2ServiceOverrideForTest;

  /// Hook pengujian untuk menyuntikkan [ProtocolV2DecryptionCoordinator] deterministik.
  @visibleForTesting
  ProtocolV2DecryptionCoordinator? protocolV2CoordinatorOverrideForTest;

  /// Memicu pemeriksaan rekey pasif saat keanggotaan grup v1 menyusut dengan throttle 30 detik.
  Future<void> _checkGroupShrinkIfDue(
    String roomId,
    String userId, {
    Duration cooldown = const Duration(seconds: 30),
  }) async {
    final now = DateTime.now().toUtc();
    final last = _lastGroupShrinkCheckAt[roomId];
    if (last != null && now.difference(last) < cooldown) {
      return;
    }
    _lastGroupShrinkCheckAt[roomId] = now;
    try {
      final encVersion = await getRoomEncryptionVersion(roomId);
      if (encVersion < 1) return;
      final membersResp = await _supabaseService.client
          .from('room_participants')
          .select('profile_id')
          .eq('room_id', roomId)
          .isFilter('deleted_at', null);
      final memberIds = (membersResp as List)
          .map((r) => r['profile_id'] as String)
          .toList();
      if (memberIds.isNotEmpty && memberIds.contains(userId)) {
        _roomActiveMemberIds[roomId] = memberIds.toSet();
      }
      await GroupKeyDistributionService.instance
          .checkAndRekeyIfMembershipShrunk(
        groupId: roomId,
        currentUserId: userId,
        currentMemberIds: memberIds,
      );
    } catch (_) {}
  }

  /// Ukuran jendela awal & halaman pagination pesan per room (A3).
  static const int defaultRoomPageSize = 300;

  /// Registri lemah seluruh instance aktif agar logout/ganti akun dapat
  /// membersihkan cache lintas provider tanpa kebocoran memori (D-M1..M3).
  static final List<WeakReference<ChatRepository>> _liveInstances = [];

  /// Membersihkan cache in-memory di seluruh instance [ChatRepository] aktif.
  static void clearAllSessionCaches() {
    _liveInstances.removeWhere((ref) => ref.target == null);
    for (final ref in _liveInstances.toList()) {
      ref.target?.clearSessionCaches();
    }
  }

  /// Buffer event kontrol *append-only* v2 (`edit`, `reaction`, `live_location_update`)
  /// yang tiba sebelum pesan target termuat di pool lokal (*out-of-order*).
  final Map<
    String,
    List<({String roomId, String actorUserId, V2AppendOnlyEnvelope event})>
  >
      _pendingV2ControlEventsByTargetId = {};

  /// Pelacakan idempoten event kontrol *append-only* v2 yang sudah diterapkan.
  final Set<String> _appliedV2ControlEventIds = {};

  @visibleForTesting
  void setDecryptedCacheForTest(String messageId, String plaintext) {
    _decryptedContentCache[messageId] = plaintext;
  }

  /// Membersihkan seluruh cache sesi in-memory saat logout atau ganti akun.
  void clearSessionCaches() {
    _decryptedContentCache.clear();
    _decryptedUpdatedAtCache.clear();
    _decryptedCiphertextCache.clear();
    _inFlightGroupDecrypts.clear();
    _recentlyIngestedAtByRoom.clear();
    _lastGroupShrinkCheckAt.clear();
    _roomActiveMemberIds.clear();
    _lastPendingKeySyncAttempt.clear();
    _processedControlMessageIds.clear();
    _inFlightControlMessageIds.clear();
    _pendingV2ControlEventsByTargetId.clear();
    _appliedV2ControlEventIds.clear();
    _roomEncryptionVersions.clear();
    _roomEncryptionVersionFetchedAt.clear();
    _knownV2OrHigherRoomIds.clear();
    _roomTypeCache.clear();
    _activeRoomMessagePools.clear();
    _activeRoomSyncCallbacks.clear();
    _inFlightRoomSyncs.clear();
    _inFlightRoomSyncGeneration.clear();
    for (final follow in _pendingFollowUpRoomSyncs.values) {
      if (!follow.completer.isCompleted) follow.completer.complete();
    }
    _pendingFollowUpRoomSyncs.clear();
    _directRoomsByPeerId.clear();
    _roomDecryptGeneration.clear();
    _roomHasMoreOlderMessages.clear();
    _roomLoadingOlderMessages.clear();
    _roomOldestCursor.clear();
    _roomHistoryClearedAt.clear();
    _lastKnownHistoryClearedAt.clear();
    _roomMetadataStatus.clear();
    _pendingIngestedByRoom.clear();
    _roomHiddenMessageIds.clear();
    clearOutboundControlResendMemoryState();
    for (final controller in _activeRoomControllers.values) {
      if (!controller.isClosed) {
        unawaited(controller.close());
      }
    }
    _activeRoomControllers.clear();
  }

  /// Parsing timestamp `history_cleared_at` dari server ke UTC tanpa memotong
  /// (clamp) ke jam lokal perangkat, agar clock-skew ponsel tidak meloloskan
  /// pesan pra-bergabung.
  static DateTime? parseHistoryClearedAt(Object? raw) {
    if (raw == null) return null;
    if (raw is DateTime) return raw.toUtc();
    if (raw is String && raw.trim().isNotEmpty) {
      return DateTime.tryParse(raw.trim())?.toUtc();
    }
    return null;
  }

  /// Mengembalikan true bila pesan dibuat sesudah batas [historyClearedAt]
  /// (atau bila tidak ada batas riwayat).
  static bool isAllowedByHistoryClearedAt(
    DateTime messageCreatedAt,
    DateTime? historyClearedAt,
  ) {
    if (historyClearedAt == null) return true;
    return messageCreatedAt.toUtc().isAfter(historyClearedAt.toUtc());
  }

  /// Resolusi metadata cutoff satu room: cache RAM -> meta lokal ->
  /// server (disimpan). `isKnown:false` = permukaan pra-cutoff wajib
  /// fail-closed (C29 / R10), bukan dianggap tanpa batas.
  Future<({bool isKnown, DateTime? historyClearedAt})>
  resolveHistoryClearedMeta(String roomId) async {
    final override = resolveHistoryClearedMetaOverrideForTest;
    if (override != null) return override(roomId);
    if (_roomMetadataStatus[roomId] == _RoomHistoryMetadataStatus.known) {
      return (
        isKnown: true,
        historyClearedAt:
            _roomHistoryClearedAt[roomId] ?? _lastKnownHistoryClearedAt[roomId],
      );
    }
    if (!LocalMessageDatabase.instance.isDecoy) {
      final local = await LocalMessageDatabase.instance
          .getRoomHistoryClearedMeta(roomId);
      if (local.isKnown) {
        _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
        _lastKnownHistoryClearedAt[roomId] = local.historyClearedAt;
        _roomHistoryClearedAt[roomId] = local.historyClearedAt;
        return local;
      }
      final userId = _supabaseService.currentUserId;
      if (userId != null) {
        try {
          final row = await _supabaseService.client
              .from('room_participants')
              .select('history_cleared_at')
              .eq('room_id', roomId)
              .eq('profile_id', userId)
              .maybeSingle()
              .timeout(const Duration(milliseconds: 2500));
          if (row != null) {
            final raw = row['history_cleared_at'];
            final parsed = parseHistoryClearedAt(raw);
            if (raw != null && parsed == null) {
              return (isKnown: false, historyClearedAt: null);
            }
            _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
            _lastKnownHistoryClearedAt[roomId] = parsed;
            _roomHistoryClearedAt[roomId] = parsed;
            unawaited(
              LocalMessageDatabase.instance.saveRoomHistoryClearedMeta(
                roomId,
                parsed,
              ),
            );
            return (isKnown: true, historyClearedAt: parsed);
          }
        } catch (_) {}
      }
    }
    return (isKnown: false, historyClearedAt: null);
  }

  /// Registry stream controller, message pool, dan callback sync per room yang sedang aktif di layar.
  /// Memungkinkan eviksi optimistik 0ms dan injeksi pesan masuk 0ms.
  final Map<String, StreamController<List<Message>>> _activeRoomControllers =
      {};
  final Map<String, Map<String, Message>> _activeRoomMessagePools = {};
  final Map<String, Future<void> Function({bool forceResubscribe})>
      _activeRoomSyncCallbacks = {};
  final Map<String, Future<void>> _inFlightRoomSyncs = {};
  final Map<String, int> _inFlightRoomSyncGeneration = {};
  final Map<String, ({bool forceResubscribe, Completer<void> completer})>
      _pendingFollowUpRoomSyncs = {};
  final Map<String, bool> _roomHasMoreOlderMessages = {};
  final Map<String, bool> _roomLoadingOlderMessages = {};
  final Map<String, DateTime> _roomOldestCursor = {};
  final Map<String, DateTime?> _roomHistoryClearedAt = {};
  final Map<String, DateTime?> _lastKnownHistoryClearedAt = {};
  final Map<String, _RoomHistoryMetadataStatus> _roomMetadataStatus = {};
  final Map<String, List<Message>> _pendingIngestedByRoom = {};
  final Map<String, Set<String>> _roomHiddenMessageIds = {};

  /// Cache versi enkripsi room (0 = legacy TLS+RLS, 1 = Signal Sender Keys E2EE)
  final Map<String, int> _roomEncryptionVersions = {};
  final Map<String, DateTime> _roomEncryptionVersionFetchedAt = {};
  final Set<String> _knownV2OrHigherRoomIds = {};
  static const Duration _roomEncryptionVersionTtl = Duration(minutes: 5);

  /// Hook pengujian fetcher versi room: `null` = baris/kolom absen,
  /// throw = error fetch (C10).
  @visibleForTesting
  Future<int?> Function(String roomId)? roomEncryptionVersionFetcherForTest;

  /// Mencatat versi enkripsi room secara aman dan mengembalikan versi
  /// efektif. Lantai >=2 tidak pernah ditimpa cache 0 (C10/R4): versi 0
  /// untuk room yang pernah diketahui >=2 adalah data basi/anomali, bukan
  /// penurunan sah. Penurunan sah server ke 1 (migrasi 206 grup terdampar)
  /// boleh menurunkan lantai.
  int _recordRoomEncryptionVersion(String roomId, int version) {
    if (version < 2 &&
        version != 1 &&
        _knownV2OrHigherRoomIds.contains(roomId)) {
      final floor = _roomEncryptionVersions[roomId];
      final effective = (floor != null && floor >= 2) ? floor : 2;
      _roomEncryptionVersions[roomId] = effective;
      return effective;
    }
    _roomEncryptionVersions[roomId] = version;
    _roomEncryptionVersionFetchedAt[roomId] = DateTime.now().toUtc();
    if (version >= 2) {
      _knownV2OrHigherRoomIds.add(roomId);
    } else if (version == 1) {
      _knownV2OrHigherRoomIds.remove(roomId);
    }
    return version;
  }

  /// Menandai room diketahui >=2 (mis. dari status provider) agar lantai
  /// C10 berlaku walau cache versi belum terisi.
  @visibleForTesting
  void markRoomKnownV2OrHigherForTest(String roomId, {int version = 2}) {
    _recordRoomEncryptionVersion(roomId, version);
  }

  /// Menghapus cache versi enkripsi room agar pembacaan berikutnya selalu segar.
  @visibleForTesting
  void invalidateRoomEncryptionVersion(String roomId) {
    _roomEncryptionVersions.remove(roomId);
    _roomEncryptionVersionFetchedAt.remove(roomId);
  }

  /// Cache tipe room ('normal', 'group', 'guardian', dsb)
  final Map<String, String> _roomTypeCache = {};

  @visibleForTesting
  Map<String, String> get decryptedContentCache => _decryptedContentCache;

  @visibleForTesting
  Map<String, StreamController<List<Message>>> get activeRoomControllers =>
      _activeRoomControllers;

  @visibleForTesting
  Map<String, Map<String, Message>> get activeRoomMessagePools =>
      _activeRoomMessagePools;

  @visibleForTesting
  Map<String, Future<void> Function({bool forceResubscribe})>
      get activeRoomSyncCallbacks => _activeRoomSyncCallbacks;

  ChatRepository(
    this._supabaseService, {
    Future<void> Function(String url)? deleteMediaByUrl,
  }) : _deleteMediaByUrlOverride = deleteMediaByUrl {
    _liveInstances.removeWhere((ref) => ref.target == null);
    _liveInstances.add(WeakReference<ChatRepository>(this));
  }

  /// ID pengguna saat ini dari Supabase Auth
  String? get currentUserId => _supabaseService.currentUserId;

  /// Mengambil versi enkripsi untuk suatu room (kompatibel 1 argumen).
  Future<int> getRoomEncryptionVersion(String roomId) =>
      getRoomEncryptionVersionFresh(
        roomId,
        forceRefresh: false,
        failClosed: false,
      );

  /// Mengambil versi enkripsi untuk suatu room dengan TTL + lantai >=2 anti fail-open (C10 / R4).
  Future<int> getRoomEncryptionVersionFresh(
    String roomId, {
    bool forceRefresh = true,
    bool failClosed = false,
  }) async {
    final now = DateTime.now().toUtc();
    final fetchedAt = _roomEncryptionVersionFetchedAt[roomId];
    final isFresh =
        !forceRefresh &&
        _roomEncryptionVersions.containsKey(roomId) &&
        fetchedAt != null &&
        now.difference(fetchedAt) < _roomEncryptionVersionTtl;
    if (isFresh) {
      final cached = _roomEncryptionVersions[roomId]!;
      // Cache segar pun tidak boleh di bawah lantai v2 yang diketahui.
      if (cached < 2 &&
          cached != 1 &&
          _knownV2OrHigherRoomIds.contains(roomId)) {
        return 2;
      }
      return cached;
    }
    int floorOrCached() {
      final cached = _roomEncryptionVersions[roomId];
      if (_knownV2OrHigherRoomIds.contains(roomId)) {
        return (cached != null && cached >= 2) ? cached : 2;
      }
      return cached ?? 0;
    }

    try {
      final int? ver;
      final fetcher = roomEncryptionVersionFetcherForTest;
      if (fetcher != null) {
        ver = await fetcher(roomId);
      } else {
        final res = await _supabaseService.client
            .from('chat_rooms')
            .select('encryption_version')
            .eq('id', roomId)
            .maybeSingle();
        ver = (res?['encryption_version'] as num?)?.toInt();
      }
      if (ver == null) {
        // C10: baris/kolom absen bukan bukti versi 0. Jalur kirim
        // (failClosed) menahan; jalur tampil memakai lantai/cache.
        if (failClosed && !_knownV2OrHigherRoomIds.contains(roomId)) {
          final cached = _roomEncryptionVersions[roomId];
          if (cached == null) {
            throw StateError(
              'Versi enkripsi room $roomId tidak diketahui; pengiriman ditahan.',
            );
          }
          return cached;
        }
        return floorOrCached();
      }
      return _recordRoomEncryptionVersion(roomId, ver);
    } on StateError {
      rethrow;
    } catch (_) {
      if (_knownV2OrHigherRoomIds.contains(roomId)) {
        return floorOrCached();
      }
      if (failClosed) {
        final cached = _roomEncryptionVersions[roomId];
        if (cached != null) return cached;
        rethrow;
      }
      return _roomEncryptionVersions[roomId] ?? 0;
    }
  }

  /// Memeriksa apakah room merupakan obrolan grup.
  Future<bool> isGroupRoom(String roomId) async {
    if (_roomTypeCache.containsKey(roomId)) {
      return _roomTypeCache[roomId] == 'group';
    }
    try {
      final res = await _supabaseService.client
          .from('chat_rooms')
          .select('room_type')
          .eq('id', roomId)
          .maybeSingle();
      final type = res?['room_type'] as String? ?? 'normal';
      _roomTypeCache[roomId] = type;
      return type == 'group';
    } catch (_) {
      return false;
    }
  }

  /// Meningkatkan grup obrolan lama ke versi enkripsi 1 (Signal Sender Keys E2EE).
  Future<bool> upgradeGroupToE2ee(String roomId) async {
    try {
      final res = await _supabaseService.client.rpc(
        'upgrade_group_encryption_version',
        params: {'p_room_id': roomId},
      );
      if (res is Map && res['success'] == true) {
        _recordRoomEncryptionVersion(roomId, 1);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Memeriksa apakah room aktif menggunakan Protokol v2 (feature flag + versi >= 2).
  Future<bool> isRoomProtocolV2Active(String roomId) async {
    if (!ProtocolV2Service.instance.isEnabled) return false;
    return (await getRoomEncryptionVersion(roomId)) >= 2;
  }

  /// Meningkatkan room 1:1 ke Protokol v2 bila flag aktif dan lawan memiliki bundle v2.
  Future<bool> upgradeDirectRoomToV2IfCapable({
    required String roomId,
    required String peerUserId,
  }) async {
    if (!ProtocolV2Service.instance.isEnabled) return false;
    if (await isGroupRoom(roomId)) return false;
    final hasBundle = await ProtocolV2Service.instance.hasPeerV2Bundle(
      peerUserId,
    );
    if (!hasBundle) return false;
    final upgraded = await ProtocolV2Service.instance.upgradeRoomToV2(roomId);
    if (upgraded) {
      _recordRoomEncryptionVersion(roomId, 2);
    }
    return upgraded;
  }

  /// Menyelesaikan ID lawan bicara untuk room 1:1 menggunakan sesi aktif.
  Future<String?> resolveDirectPeerId(String roomId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null || userId.isEmpty) return null;
    final peerId = await _resolveDirectPeerId(roomId, userId);
    if (peerId == null || peerId == userId) return null;
    return peerId;
  }

  /// Menyelesaikan ID lawan bicara untuk room 1:1 (memfilter partisipan terhapus
  /// dan tidak pernah mengembalikan `currentUserId` kecuali room bertipe `self`).
  Future<String?> _resolveDirectPeerId(
    String roomId,
    String currentUserId,
  ) async {
    try {
      final rows = await _supabaseService.client
          .from('room_participants')
          .select('profile_id')
          .eq('room_id', roomId)
          .isFilter('deleted_at', null);
      final ids = (rows as List)
          .map((r) => r['profile_id']?.toString())
          .whereType<String>()
          .toList();
      for (final id in ids) {
        if (id != currentUserId) {
          registerDirectRoomForPeer(id, roomId);
          return id;
        }
      }
      if (ids.contains(currentUserId) && _roomTypeCache[roomId] == 'self') {
        return currentUserId;
      }
    } catch (_) {}
    return null;
  }

  /// Helper terpusat dekripsi dan penanganan pesan 1:1 (Protokol v2 / `v2-self` / v1).
  ///
  /// Jaminan:
  /// - **W-2 + A4:** Untuk pesan pengguna v2, `LocalMessageDatabase.saveMessage`
  ///   di-await SEBELUM `ackMessagePersisted` dipanggil oleh koordinator.
  /// - **A2 + A4:** Payload kontrol internal (SKDM / SK Request) TIDAK PERNAH
  ///   ditulis plaintext ke DB lokal; pemrosesan hanya dilakukan untuk pesan dari
  ///   peer (`senderId != currentUserId`), idempoten, dan tidak mencatat payload/ck.
  Future<DirectMessageDecryptResult> decryptAndHandleDirectMessage({
    required String roomId,
    required Message msg,
    String? currentUserId,
    bool triggerGroupRetry = true,
  }) async {
    final myId = currentUserId ?? _supabaseService.currentUserId;
    final content = msg.content;
    String plain;
    var handledInPersist = false;
    var shouldHidePermanently = false;
    var isControl = false;

    final encVer =
        (msg.encryptionVersion >= 2 ||
            ProtocolV2Service.isV2WireEnvelope(content) ||
            content.startsWith(ProtocolV2Service.selfMessagePrefix))
        ? 2
        : 1;
    final peerIdForDiag = (myId != null && msg.senderId != myId)
        ? msg.senderId
        : null;
    void recordDirectDecrypt({
      required bool success,
      bool isPermanentFailure = false,
    }) {
      if (msg.isControlEvent || isControl) return;
      OptInDiagnosticsService.instance.chatCollector.recordDecrypt(
        isGroup: false,
        encryptionVersion: encVer,
        success: success,
        isPermanentFailure: isPermanentFailure,
        isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(
          roomId,
          peerUserId: peerIdForDiag,
          isGroup: false,
          isGuardianRoom: _roomTypeCache[roomId] == 'guardian',
        ),
      );
    }

    if (decryptDirectOverrideForTest != null) {
      plain = await decryptDirectOverrideForTest!(roomId, content);
      isControl = SystemControlPayloadGuard.isSystemControlMessage(
        type: msg.type,
        content: plain,
        isControlEvent: msg.isControlEvent,
      );
      if (isControl) {
        final r = await _runControlOutcome(
          msg: msg,
          myId: myId,
          rawContent: plain,
        );
        handledInPersist = r.handled;
        shouldHidePermanently = r.shouldHide;
      }
    } else if (content.startsWith(ProtocolV2Service.selfMessagePrefix)) {
      final v2Service =
          protocolV2ServiceOverrideForTest ?? ProtocolV2Service.instance;
      if (!v2Service.isEngineReadyFor(myId)) {
        return DirectMessageDecryptResult(
          content: E2eeService.undecryptableSentinel,
          isUndecryptable: true,
          isPermanentDecryptFailure: false,
          isControl: msg.isControlEvent,
        );
      }
      final b64 = content.substring(ProtocolV2Service.selfMessagePrefix.length);
      final plainBytes = await v2Service.openSelfMessage(
        roomId: roomId,
        blob: base64Decode(b64),
      );
      plain = utf8.decode(plainBytes);
      isControl = SystemControlPayloadGuard.isSystemControlMessage(
        type: msg.type,
        content: plain,
        isControlEvent: msg.isControlEvent,
      );
      if (isControl) {
        shouldHidePermanently = true;
      }
    } else if (msg.encryptionVersion >= 2 ||
        ProtocolV2Service.isV2WireEnvelope(content)) {
      final v2Service =
          protocolV2ServiceOverrideForTest ?? ProtocolV2Service.instance;
      final v2Coordinator =
          protocolV2CoordinatorOverrideForTest ??
          ProtocolV2DecryptionCoordinator.instance;
      if (msg.roomId.isNotEmpty && msg.roomId != roomId) {
        recordDirectDecrypt(success: false, isPermanentFailure: true);
        return DirectMessageDecryptResult(
          content: E2eeService.undecryptableSentinel,
          isUndecryptable: true,
          isPermanentDecryptFailure: true,
          isControl: msg.isControlEvent,
        );
      }
      if (myId != null && msg.senderId == myId && msg.isControlEvent) {
        unawaited(
          GroupKeyDistributionService.instance.markControlMessagesTerminal([
            msg.id,
          ]),
        );
        if (hideMessageOverrideForTest != null) {
          unawaited(hideMessageOverrideForTest!(msg.id, roomId: roomId));
        } else {
          unawaited(hideMessageForMe(msg.id, roomId: roomId));
        }
        return DirectMessageDecryptResult(
          content: '',
          isControl: true,
          encryptionVersion: encVer,
          handledByControl: false,
          shouldHidePermanently: true,
        );
      }
      if (!v2Service.isEngineReadyFor(myId)) {
        return DirectMessageDecryptResult(
          content: E2eeService.undecryptableSentinel,
          isUndecryptable: true,
          isPermanentDecryptFailure: false,
          encryptionVersion: encVer,
          isControl: msg.isControlEvent,
        );
      }
      // Pesan keluar milik sendiri sudah disimpan plaintext di DB lokal (kecuali kontrol);
      // cek cache RAM/SQLite dulu agar echo Realtime tidak mengembalikan undecryptable.
      if (myId != null && msg.senderId == myId) {
        final cachedOwn = _decryptedContentCache[msg.id];
        if (isDecryptedCacheUsableForMessage(
          incoming: msg,
          cachedPlaintext: cachedOwn,
          cachedUpdatedAt: _decryptedUpdatedAtCache[msg.id],
          cachedCiphertext: _decryptedCiphertextCache[msg.id],
        )) {
          return DirectMessageDecryptResult(
            content: cachedOwn!,
            encryptionVersion: encVer,
          );
        }
        try {
          final localOwn = loadLocalMessageOverrideForTest != null
              ? await loadLocalMessageOverrideForTest!(msg.id)
              : await LocalMessageDatabase.instance.getMessage(msg.id);
          if (localOwn != null &&
              isDecryptedCacheUsableForMessage(
                incoming: msg,
                cachedPlaintext: localOwn.content,
                cachedUpdatedAt: localOwn.updatedAt.toUtc(),
              )) {
            _decryptedContentCache[msg.id] = localOwn.content;
            _decryptedUpdatedAtCache[msg.id] = msg.updatedAt.toUtc();
            _decryptedCiphertextCache[msg.id] = msg.content;
            return DirectMessageDecryptResult(
              content: localOwn.content,
              encryptionVersion: encVer,
            );
          }
        } catch (_) {}
        return DirectMessageDecryptResult(
          content: E2eeService.undecryptableSentinel,
          isUndecryptable: true,
          isPermanentDecryptFailure: false,
          encryptionVersion: encVer,
        );
      }
      try {
        late List<int> plainBytes;
        final handledEarly = await v2Coordinator.runPeerSerialized<DirectMessageDecryptResult?>(
          peerUserId: msg.senderId,
          action: () async {
            ({List<int> x25519, List<int> ed25519, String? bundleJson})?
                peerIdentity;
            try {
              peerIdentity = await v2Service.fetchPeerIdentityWithBundle(
                msg.senderId,
              );
            } catch (_) {
              return DirectMessageDecryptResult(
                content: E2eeService.undecryptableSentinel,
                isUndecryptable: true,
                isPermanentDecryptFailure: false,
                isControl: msg.isControlEvent,
              );
            }
            if (peerIdentity == null) {
              return DirectMessageDecryptResult(
                content: E2eeService.undecryptableSentinel,
                isUndecryptable: true,
                isPermanentDecryptFailure: false,
                isControl: msg.isControlEvent,
              );
            }
            Future<List<int>> runDecrypt(
              ({List<int> x25519, List<int> ed25519, String? bundleJson}) id,
            ) {
              return v2Coordinator.decryptAndPersistDirect(
                messageId: msg.id,
                peerUserId: msg.senderId,
                peerX25519: id.x25519,
                peerEd25519: id.ed25519,
                envelopeJson: content,
                expectedRoomId: roomId,
                expectedSenderId: msg.senderId,
                peerBundleJson: id.bundleJson,
                tryLoadCachedPlaintext: () async {
                  final cached = _decryptedContentCache[msg.id];
                  if (isDecryptedCacheUsableForMessage(
                    incoming: msg,
                    cachedPlaintext: cached,
                    cachedUpdatedAt: _decryptedUpdatedAtCache[msg.id],
                    cachedCiphertext: _decryptedCiphertextCache[msg.id],
                  )) {
                    return utf8.encode(cached!);
                  }
                  try {
                    final localMsg = loadLocalMessageOverrideForTest != null
                        ? await loadLocalMessageOverrideForTest!(msg.id)
                        : await LocalMessageDatabase.instance.getMessage(
                            msg.id,
                          );
                    if (localMsg != null &&
                        isDecryptedCacheUsableForMessage(
                          incoming: msg,
                          cachedPlaintext: localMsg.content,
                          cachedUpdatedAt: localMsg.updatedAt.toUtc(),
                        )) {
                      _decryptedContentCache[msg.id] = localMsg.content;
                      _decryptedUpdatedAtCache[msg.id] = msg.updatedAt.toUtc();
                      _decryptedCiphertextCache[msg.id] = msg.content;
                      return utf8.encode(localMsg.content);
                    }
                  } catch (_) {}
                  return null;
                },
                persistLocal: (decryptedBytes) async {
                  final decoded = utf8.decode(decryptedBytes);
                  if (SystemControlPayloadGuard.isV2AppendOnlyControlPayload(
                    decoded,
                  )) {
                    isControl = true;
                    handledInPersist = true;
                    // Jangan sembunyikan event konten append-only di server agar
                    // replay lintas sesi / pemuatan ulang tetap dapat merekonstruksi
                    // edit, reaksi, dan lokasi langsung.
                    shouldHidePermanently = false;
                    try {
                      await _applyIncomingV2AppendOnlyControlEvent(
                        roomId: roomId,
                        actorUserId: msg.senderId,
                        controlMessageId: msg.id,
                        rawJson: decoded,
                      );
                    } catch (_) {
                      // Tahan ack staging v2 & jangan pernah tandai terminal/hide di server
                      // bila penulisan durable lokal gagal sementara.
                      throw const _TransientV2ControlException();
                    }
                    return;
                  }
                  final detectedControl =
                      SystemControlPayloadGuard.isSystemControlMessage(
                    type: msg.type,
                    content: decoded,
                    isControlEvent: msg.isControlEvent,
                  );
                  if (detectedControl) {
                    isControl = true;
                    // A2 + A4 + T1: Jangan pernah menulis payload kontrol plaintext ke DB lokal.
                    // Proses idempoten sebelum ack hanya bila berasal dari peer.
                    final r = await _runControlOutcome(
                      msg: msg,
                      myId: myId,
                      rawContent: decoded,
                    );
                    handledInPersist = r.handled;
                    shouldHidePermanently = r.shouldHide;
                    if (!shouldHidePermanently) {
                      // T1: Tahan ack staging v2 agar kegagalan sementara bisa di-retry idempoten.
                      throw const _TransientV2ControlException();
                    }
                    return;
                  }
                  // W-2: Pesan pengguna v2 wajib tersimpan lokal SEBELUM ack dipanggil.
                  final savedMsg = msg.copyWith(content: decoded);
                  if (saveLocalMessageOverrideForTest != null) {
                    await saveLocalMessageOverrideForTest!(savedMsg);
                  } else {
                    await LocalMessageDatabase.instance.saveMessage(savedMsg);
                  }
                  await applyDurablePendingV2ControlEventsForMessage(savedMsg);
                },
              );
            }

            try {
              plainBytes = await runDecrypt(peerIdentity);
            } catch (firstErr) {
              final firstErrStr = firstErr.toString();
              final shouldRefreshIdentity =
                  firstErr is! ProtocolV2IdentityFreezeException &&
                  firstErr is! _TransientV2ControlException &&
                  (firstErrStr.contains('PEER_IDENTITY_CHANGED') ||
                      firstErrStr.contains('PEER_BUNDLE_REQUIRED') ||
                      firstErrStr.contains('PEER_IDENTITY_BUNDLE_MISMATCH') ||
                      firstErrStr.contains('PreKey') ||
                      firstErrStr.contains('PREKEY'));
              if (!shouldRefreshIdentity) rethrow;
              final refreshed = await v2Service.refreshPeerIdentityWithBundle(
                msg.senderId,
              );
              if (firstErrStr.contains('PEER_IDENTITY_CHANGED') &&
                  refreshed != null &&
                  !v2Service.isPeerFrozen(msg.senderId) &&
                  _isV2EnvelopePreKey(content)) {
                final resetOk = await v2Service
                    .resetUnverifiedPeerSessionOnIdentityChange(
                  peerUserId: msg.senderId,
                  newX25519: refreshed.x25519,
                  newEd25519: refreshed.ed25519,
                );
                if (resetOk) {
                  plainBytes = await runDecrypt(refreshed);
                } else {
                  rethrow;
                }
              } else {
                final unchanged =
                    refreshed == null ||
                    (listEquals(refreshed.x25519, peerIdentity.x25519) &&
                        listEquals(refreshed.ed25519, peerIdentity.ed25519) &&
                        refreshed.bundleJson == peerIdentity.bundleJson);
                if (unchanged || v2Service.isPeerFrozen(msg.senderId)) {
                  rethrow;
                }
                plainBytes = await runDecrypt(refreshed);
              }
            }
            return null;
          },
        );
        if (handledEarly != null) {
          return handledEarly;
        }
        plain = utf8.decode(plainBytes);
        if (!isControl) {
          if (SystemControlPayloadGuard.isV2AppendOnlyControlPayload(plain)) {
            isControl = true;
            handledInPersist = true;
            shouldHidePermanently = false;
          } else {
            isControl = SystemControlPayloadGuard.isSystemControlMessage(
              type: msg.type,
              content: plain,
              isControlEvent: msg.isControlEvent,
            );
            if (isControl) {
              shouldHidePermanently = true;
            }
          }
        }
      } on _TransientV2ControlException {
        evictMessageLocally(roomId, msg.id);
        return const DirectMessageDecryptResult(
          content: '',
          isControl: true,
          handledByControl: false,
          shouldHidePermanently: false,
          isPermanentDecryptFailure: false,
        );
      } catch (e) {
        final errStr = e.toString();
        final isIdentityMismatch =
            errStr.contains('PEER_IDENTITY_CHANGED') ||
            e is ProtocolV2IdentityFreezeException;
        final isEngineUnavailable = !v2Service.isEngineReadyFor(myId);
        final isNormalOrOldEpoch =
            errStr.contains(
              'Pesan pertama sesi v2 wajib berupa PreKey pada PQ epoch 1',
            ) ||
            (errStr.contains('Kunci PQ epoch ') &&
                errStr.contains('tidak tersedia')) ||
            errStr.contains('Dekripsi Olm gagal') ||
            errStr.contains('PREKEY_REJECTED') ||
            errStr.contains('PREKEY_REPLAY_REJECTED');
        final isContextBindingMismatch =
            errStr.contains('ROOM_ID_MISMATCH') ||
            errStr.contains('SENDER_ID_MISMATCH') ||
            errStr.contains('PEER_IDENTITY_BUNDLE_MISMATCH') ||
            errStr.contains('STAGING_ENVELOPE_MISMATCH');
        final isTransient =
            isIdentityMismatch ||
            isEngineUnavailable ||
            (!isNormalOrOldEpoch && !isContextBindingMismatch);
        final reason = isIdentityMismatch
            ? DirectDecryptFailureReason.v2IdentityMismatch
            : (isNormalOrOldEpoch
                  ? DirectDecryptFailureReason.v2NormalOrOldEpoch
                  : DirectDecryptFailureReason.transient);
        DirectDecryptDiagnosticsLog.record(
          protocol: 'v2',
          reason: reason,
          isPermanent: !isTransient,
        );
        if (msg.isControlEvent && !isTransient) {
          unawaited(
            GroupKeyDistributionService.instance.markControlMessagesTerminal([
              msg.id,
            ]),
          );
          if (hideMessageOverrideForTest != null) {
            unawaited(hideMessageOverrideForTest!(msg.id, roomId: roomId));
          } else {
            unawaited(hideMessageForMe(msg.id, roomId: roomId));
          }
        }
        recordDirectDecrypt(success: false, isPermanentFailure: !isTransient);
        return DirectMessageDecryptResult(
          content: E2eeService.undecryptableSentinel,
          isUndecryptable: true,
          isPermanentDecryptFailure: !isTransient,
          failureReason: reason,
          encryptionVersion: encVer,
          isControl: msg.isControlEvent,
        );
      }
    } else {
      if (myId != null && msg.senderId == myId && msg.isControlEvent) {
        unawaited(
          GroupKeyDistributionService.instance.markControlMessagesTerminal([
            msg.id,
          ]),
        );
        if (hideMessageOverrideForTest != null) {
          unawaited(hideMessageOverrideForTest!(msg.id, roomId: roomId));
        } else {
          unawaited(hideMessageForMe(msg.id, roomId: roomId));
        }
        return DirectMessageDecryptResult(
          content: '',
          isControl: true,
          encryptionVersion: encVer,
          handledByControl: false,
          shouldHidePermanently: true,
        );
      }
      final v1Outcome = await E2eeService.instance.decryptForRoomDetailed(
        roomId,
        content,
      );
      plain = v1Outcome.content;
      if (v1Outcome.isUndecryptable || E2eeService.isUndecryptable(plain)) {
        if (msg.isControlEvent && v1Outcome.isPermanentFailure) {
          unawaited(
            GroupKeyDistributionService.instance.markControlMessagesTerminal([
              msg.id,
            ]),
          );
          if (hideMessageOverrideForTest != null) {
            unawaited(hideMessageOverrideForTest!(msg.id, roomId: roomId));
          } else {
            unawaited(hideMessageForMe(msg.id, roomId: roomId));
          }
        }
        recordDirectDecrypt(
          success: false,
          isPermanentFailure: v1Outcome.isPermanentFailure,
        );
        return DirectMessageDecryptResult(
          content: E2eeService.undecryptableSentinel,
          isUndecryptable: true,
          isPermanentDecryptFailure: v1Outcome.isPermanentFailure,
          failureReason: v1Outcome.reason,
          encryptionVersion: encVer,
          isControl: msg.isControlEvent,
        );
      }
      isControl = SystemControlPayloadGuard.isSystemControlMessage(
        type: msg.type,
        content: plain,
        isControlEvent: msg.isControlEvent,
      );
      if (isControl) {
        final r = await _runControlOutcome(
          msg: msg,
          myId: myId,
          rawContent: plain,
        );
        handledInPersist = r.handled;
        shouldHidePermanently = r.shouldHide;
      }
    }

    if (E2eeService.isUndecryptable(plain)) {
      recordDirectDecrypt(success: false, isPermanentFailure: false);
      return DirectMessageDecryptResult(
        content: E2eeService.undecryptableSentinel,
        isUndecryptable: true,
        isPermanentDecryptFailure: false,
        encryptionVersion: encVer,
        isControl: msg.isControlEvent,
      );
    }

    if (isControl) {
      evictMessageLocally(roomId, msg.id);
      if (shouldHidePermanently) {
        unawaited(
          GroupKeyDistributionService.instance.markControlMessagesTerminal([
            msg.id,
          ]),
        );
        if (hideMessageOverrideForTest != null) {
          unawaited(hideMessageOverrideForTest!(msg.id, roomId: roomId));
        } else {
          unawaited(hideMessageForMe(msg.id, roomId: roomId));
        }
      }
      if (handledInPersist && triggerGroupRetry) {
        if (retryGroupTriggerOverrideForTest != null) {
          retryGroupTriggerOverrideForTest!(roomId);
        } else {
          for (final activeId in _activeRoomControllers.keys.toList()) {
            if (activeId != roomId) {
              unawaited(retryDecryptPendingGroupMessages(activeId));
            }
          }
        }
      }
      return DirectMessageDecryptResult(
        content: '',
        isControl: true,
        handledByControl: handledInPersist,
        shouldHidePermanently: shouldHidePermanently,
      );
    }

    if (!isControl && myId != null && msg.senderId != myId) {
      final resolvedReq = msg.copyWith(content: plain);
      if (GroupResendMarkerResolver.isResendRequestMessage(resolvedReq)) {
        unawaited(
          handleIncomingResendRequestIfOutboundControl(
            roomId: roomId,
            requestMsg: resolvedReq,
            currentUserId: myId,
          ).catchError((_) => false),
        );
      }
    }

    recordDirectDecrypt(success: true);
    return DirectMessageDecryptResult(content: plain);
  }

  Future<({bool handled, bool shouldHide})> _runControlOutcome({
    required Message msg,
    required String? myId,
    required String rawContent,
  }) async {
    if (myId != null && msg.senderId == myId) {
      return (handled: false, shouldHide: true);
    }
    if (myId == null) {
      return (handled: false, shouldHide: false);
    }
    if (_processedControlMessageIds.contains(msg.id)) {
      return (handled: false, shouldHide: true);
    }
    if (_inFlightControlMessageIds.contains(msg.id)) {
      return (handled: false, shouldHide: false);
    }

    _inFlightControlMessageIds.add(msg.id);
    SystemControlProcessOutcome outcome;
    try {
      if (controlOutcomeHandlerOverrideForTest != null) {
        outcome = await controlOutcomeHandlerOverrideForTest!(
          senderId: msg.senderId,
          currentUserId: myId,
          rawContent: rawContent,
        );
      } else if (controlHandlerOverrideForTest != null) {
        final ok = await controlHandlerOverrideForTest!(
          senderId: msg.senderId,
          currentUserId: myId,
          rawContent: rawContent,
        );
        outcome = ok
            ? SystemControlProcessOutcome.processed
            : SystemControlProcessOutcome.permanentReject;
      } else {
        outcome = await GroupKeyDistributionService.instance
            .handleIncomingSystemControlMessageWithOutcome(
          senderId: msg.senderId,
          currentUserId: myId,
          rawContent: rawContent,
        );
      }
    } catch (e) {
      debugPrint(
        '[ChatRepository] Gagal memproses kontrol (${msg.id}): ${e.runtimeType}',
      );
      outcome = SystemControlProcessOutcome.transientFailure;
    } finally {
      _inFlightControlMessageIds.remove(msg.id);
    }

    if (outcome == SystemControlProcessOutcome.processed) {
      _processedControlMessageIds.add(msg.id);
      return (handled: true, shouldHide: true);
    }
    if (outcome == SystemControlProcessOutcome.quarantinedConflict) {
      _processedControlMessageIds.add(msg.id);
      return (handled: false, shouldHide: true);
    }
    if (outcome == SystemControlProcessOutcome.permanentReject) {
      _processedControlMessageIds.add(msg.id);
      return (handled: false, shouldHide: true);
    }
    return (handled: false, shouldHide: false);
  }

  bool _isRoomCloakedNow(
    String roomId, {
    String? otherUserId,
    bool Function(String roomId, String? otherUserId)? isRoomCloaked,
  }) {
    if (isRoomCloaked != null && isRoomCloaked(roomId, otherUserId)) {
      return true;
    }
    if (guestCloakGuard?.call(roomId, otherUserId) ?? false) {
      return true;
    }
    return GroupKeyDistributionService.instance.guestCloakGuard?.call(
          roomId,
          otherUserId ?? '',
        ) ??
        false;
  }

  /// Hook untuk notifikasi reaksi in-app jalur v2 (dipanggil hanya saat
  /// event reaksi baru langsung diterapkan, bukan dari antrean pending).
  void Function(IncomingReactionNotificationEvent event)?
  onIncomingV2ReactionApplied;

  @visibleForTesting
  Future<void> applyIncomingV2AppendOnlyControlEventForTest({
    required String roomId,
    required String actorUserId,
    required String controlMessageId,
    required String rawJson,
  }) => _applyIncomingV2AppendOnlyControlEvent(
    roomId: roomId,
    actorUserId: actorUserId,
    controlMessageId: controlMessageId,
    rawJson: rawJson,
  );

  /// Menerapkan event kontrol *append-only* v2 (`edit`, `reaction`, `live_location_update`)
  /// secara idempoten dan durable ke SQLite lokal, baru memutasi cache RAM & pool stream.
  /// Bila pesan target belum ada, event **wajib** disimpan durable ke
  /// `pending_v2_control_events` SEBELUM fungsi kembali (sehingga bila gagal tulis,
  /// koordinator menahan `ackMessagePersisted`).
  Future<void> _applyIncomingV2AppendOnlyControlEvent({
    required String roomId,
    required String actorUserId,
    required String controlMessageId,
    required String rawJson,
  }) async {
    if (_appliedV2ControlEventIds.contains(controlMessageId)) return;
    final V2AppendOnlyEnvelope event;
    try {
      event = V2AppendOnlyEnvelope.decodeJson(rawJson);
    } catch (_) {
      return;
    }
    if (!event.isControlEvent) return;

    final String? targetId =
        event.type == V2AppendOnlyEventType.liveLocationUpdate
        ? event.payload['session_id'] as String?
        : event.payload['target_message_id'] as String?;
    if (targetId == null || targetId.isEmpty) return;

    final res = await _applySingleV2EventToTarget(
      roomId: roomId,
      targetId: targetId,
      actorUserId: actorUserId,
      event: event,
    );
    if (res.outcome == _V2ControlApplyOutcome.targetMissing) {
      if (savePendingV2ControlEventOverrideForTest != null) {
        await savePendingV2ControlEventOverrideForTest!(
          controlMessageId: controlMessageId,
          roomId: roomId,
          targetId: targetId,
          actorUserId: actorUserId,
          rawJson: rawJson,
        );
      } else {
        await LocalMessageDatabase.instance.savePendingV2ControlEvent(
          controlMessageId: controlMessageId,
          roomId: roomId,
          targetId: targetId,
          actorUserId: actorUserId,
          rawJson: rawJson,
        );
      }
      _pendingV2ControlEventsByTargetId.putIfAbsent(targetId, () => []).add((
        roomId: roomId,
        actorUserId: actorUserId,
        event: event,
      ));
    } else if (res.outcome == _V2ControlApplyOutcome.applied &&
        res.reactionNewlyAdded &&
        res.targetSenderId != null &&
        res.targetSenderId != actorUserId) {
      final emoji = event.payload['emoji'] as String?;
      if (emoji != null && emoji.isNotEmpty) {
        try {
          onIncomingV2ReactionApplied?.call(
            IncomingReactionNotificationEvent(
              roomId: roomId,
              messageId: targetId,
              targetOwnerId: res.targetSenderId!,
              reactorUserId: actorUserId,
              emoji: emoji,
              source: 'v2',
              occurredAtUtc: DateTime.now().toUtc(),
              targetCreatedAtUtc: res.updated?.createdAt.toUtc(),
            ),
          );
        } catch (_) {}
      }
    }
    _appliedV2ControlEventIds.add(controlMessageId);
  }

  Future<
      ({
        _V2ControlApplyOutcome outcome,
        Message? updated,
        bool reactionNewlyAdded,
        String? targetSenderId,
      })>
      _applySingleV2EventToTarget({
    required String roomId,
    required String targetId,
    required String actorUserId,
    required V2AppendOnlyEnvelope event,
    Message? targetHint,
  }) async {
    Message? target = targetHint ?? _activeRoomMessagePools[roomId]?[targetId];
    target ??= loadLocalMessageOverrideForTest != null
        ? await loadLocalMessageOverrideForTest!(targetId)
        : await LocalMessageDatabase.instance.getMessage(targetId);
    if (target == null) {
      return (
        outcome: _V2ControlApplyOutcome.targetMissing,
        updated: null,
        reactionNewlyAdded: false,
        targetSenderId: null,
      );
    }

    // Tolak keras redirect lintas ruang.
    if (target.roomId != roomId) {
      return (
        outcome: _V2ControlApplyOutcome.rejected,
        updated: null,
        reactionNewlyAdded: false,
        targetSenderId: target.senderId,
      );
    }

    // C29: mutasi reaksi ditahan SEBELUM gerbang cutoff, bukan hanya
    // notifikasinya. Metadata tak diketahui = tahan sebagai pending
    // durable (targetMissing) agar reaksi sah tidak hilang; target
    // terbukti pra-cutoff = tolak tanpa mutasi DB/pool/cache apa pun.
    // Gerbang berlaku semua sesi termasuk guest/decoy (C29): sesi
    // kedua tidak mengecualikan cutoff riwayat.
    if (event.type == V2AppendOnlyEventType.reaction) {
      final meta = await resolveHistoryClearedMeta(roomId);
      if (!meta.isKnown) {
        return (
          outcome: _V2ControlApplyOutcome.targetMissing,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      final cutoff = meta.historyClearedAt;
      if (cutoff != null && !target.createdAt.toUtc().isAfter(cutoff.toUtc())) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
    }

    var reactionNewlyAdded = false;
    final Message updated;
    if (event.type == V2AppendOnlyEventType.liveLocationUpdate) {
      // Live location hanya sah bila pengirim event sama dengan pemilik sesi
      // lokasi dan target memang pesan lokasi live.
      if (target.senderId != actorUserId ||
          target.type != MessageType.location) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      final prevLoc = LocationPayload.tryParse(
        target.content,
        messageCreatedAt: target.createdAt,
      );
      if (prevLoc == null || !prevLoc.isLive) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      final rawLat = (event.payload['lat'] as num?)?.toDouble();
      final rawLng = (event.payload['lng'] as num?)?.toDouble();
      final rawExpMs = (event.payload['expires_at_ms'] as num?)?.toInt();
      final rawUpdMs = (event.payload['updated_at_ms'] as num?)?.toInt();
      final isActive = event.payload['is_active'] as bool?;
      if (rawLat == null ||
          rawLng == null ||
          rawExpMs == null ||
          rawUpdMs == null ||
          rawUpdMs <= 0 ||
          isActive == null) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      final prevUpdMs =
          prevLoc.lastUpdatedAtUtc?.millisecondsSinceEpoch ??
          target.updatedAt.toUtc().millisecondsSinceEpoch;
      // Tolak event basi atau duplikat sebelum mutasi maupun fallback koordinat.
      if (rawUpdMs <= prevUpdMs) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      final effectiveExpMs = !isActive
          ? (rawExpMs <= rawUpdMs ? rawExpMs : rawUpdMs)
          : rawExpMs;
      final formatted = LocationPayload.formatLive(
        lat: rawLat,
        lng: rawLng,
        expiresAtUtc: DateTime.fromMillisecondsSinceEpoch(
          effectiveExpMs,
          isUtc: true,
        ),
        updatedAtUtc: DateTime.fromMillisecondsSinceEpoch(
          rawUpdMs,
          isUtc: true,
        ),
      );
      updated = target.copyWith(
        content: formatted,
        updatedAt: DateTime.fromMillisecondsSinceEpoch(rawUpdMs, isUtc: true),
      );
    } else if (event.type == V2AppendOnlyEventType.edit) {
      // Edit hanya sah bila pengirim event sama dengan pengirim pesan asli.
      if (target.senderId != actorUserId) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      final editedAtMs = (event.payload['edited_at_ms'] as num?)?.toInt();
      final newBody = event.payload['new_body'] as String?;
      if (editedAtMs == null || editedAtMs <= 0 || newBody == null) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      final existingMs = target.editedAt?.toUtc().millisecondsSinceEpoch ?? 0;
      if (editedAtMs <= existingMs) {
        return (
          outcome: _V2ControlApplyOutcome.rejected,
          updated: null,
          reactionNewlyAdded: false,
          targetSenderId: target.senderId,
        );
      }
      updated = applyAppendOnlyControlEventToMessage(
        target: target,
        event: event,
        actorUserId: actorUserId,
      );
    } else {
      if (event.type == V2AppendOnlyEventType.reaction && !target.isDeleted) {
        final remove = event.payload['remove'] as bool? ?? false;
        final emoji = event.payload['emoji'] as String? ?? '';
        if (!remove &&
            emoji.isNotEmpty &&
            !(target.reactions[emoji]?.contains(actorUserId) ?? false)) {
          reactionNewlyAdded = true;
        }
      }
      updated = applyAppendOnlyControlEventToMessage(
        target: target,
        event: event,
        actorUserId: actorUserId,
      );
    }

    // Durable sebelum mutasi RAM & sebelum `ackMessagePersisted` dipanggil:
    // kegagalan simpan lokal sengaja TIDAK ditelan.
    if (saveLocalMessageOverrideForTest != null) {
      await saveLocalMessageOverrideForTest!(updated);
    } else {
      await LocalMessageDatabase.instance.saveMessage(updated);
    }

    if (!_isRoomCloakedNow(roomId)) {
      _decryptedContentCache[targetId] = updated.content;
      _decryptedUpdatedAtCache[targetId] = updated.updatedAt.toUtc();
    }
    final pool = _activeRoomMessagePools[roomId];
    if (pool != null && pool.containsKey(targetId)) {
      pool[targetId] = updated;
      final ctrl = _activeRoomControllers[roomId];
      if (ctrl != null && !ctrl.isClosed) {
        final sorted = pool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        ctrl.add(sorted);
      }
    }
    return (
      outcome: _V2ControlApplyOutcome.applied,
      updated: updated,
      reactionNewlyAdded: reactionNewlyAdded,
      targetSenderId: target.senderId,
    );
  }

  /// Menerapkan event kontrol durable yang tiba sebelum [savedMsg] tersimpan
  /// (mis. sesudah crash sebelum target edit/live-location ada).
  @visibleForTesting
  Future<Message> applyDurablePendingV2ControlEventsForMessage(
    Message savedMsg,
  ) async {
    List<
        ({
          String controlMessageId,
          String roomId,
          String targetId,
          String actorUserId,
          String rawJson,
      })
    >
    durablePending;
    try {
      durablePending = loadPendingV2ControlEventsOverrideForTest != null
          ? await loadPendingV2ControlEventsOverrideForTest!(
              roomId: savedMsg.roomId,
              targetId: savedMsg.id,
            )
          : await LocalMessageDatabase.instance
              .getPendingV2ControlEventsForTarget(
              roomId: savedMsg.roomId,
              targetId: savedMsg.id,
            );
    } catch (_) {
      return savedMsg;
    }
    var current = savedMsg;
    for (final item in durablePending) {
      if (item.roomId != savedMsg.roomId) continue;
      V2AppendOnlyEnvelope event;
      try {
        event = V2AppendOnlyEnvelope.decodeJson(item.rawJson);
      } catch (_) {
        await _deleteDurablePendingV2ControlEvent(item.controlMessageId);
        continue;
      }
      final res = await _applySingleV2EventToTarget(
        roomId: item.roomId,
        targetId: item.targetId,
        actorUserId: item.actorUserId,
        event: event,
        targetHint: current,
      );
      if (res.outcome != _V2ControlApplyOutcome.targetMissing) {
        if (res.outcome == _V2ControlApplyOutcome.applied) {
          current = res.updated ?? current;
        }
        await _deleteDurablePendingV2ControlEvent(item.controlMessageId);
        _appliedV2ControlEventIds.add(item.controlMessageId);
      }
    }
    _pendingV2ControlEventsByTargetId.remove(savedMsg.id);
    return current;
  }

  Future<void> _deleteDurablePendingV2ControlEvent(
    String controlMessageId,
  ) async {
    if (deletePendingV2ControlEventOverrideForTest != null) {
      await deletePendingV2ControlEventOverrideForTest!(controlMessageId);
    } else {
      await LocalMessageDatabase.instance.deletePendingV2ControlEvent(
        controlMessageId,
      );
    }
  }

  /// Menerapkan buffer event kontrol *append-only* (RAM & durable SQLite) yang
  /// tiba sebelum pesan target termuat di pool.
  Future<bool> _applyPendingV2ControlEventsToPool({
    required String roomId,
    required Map<String, Message> pool,
  }) async {
    var changed = false;
    final targetIds = pool.keys.toList();
    for (final targetId in targetIds) {
      final base = pool[targetId];
      if (base == null) continue;
      final appliedDurable = await applyDurablePendingV2ControlEventsForMessage(
        base,
      );
      if (!identical(appliedDurable, base) &&
          (appliedDurable.content != base.content ||
              appliedDurable.editedAt != base.editedAt ||
              appliedDurable.updatedAt != base.updatedAt)) {
        pool[targetId] = appliedDurable;
        changed = true;
      }
      final queued = _pendingV2ControlEventsByTargetId.remove(targetId);
      if (queued == null || queued.isEmpty) continue;
      for (final item in queued) {
        if (item.roomId != roomId) continue;
        final res = await _applySingleV2EventToTarget(
          roomId: roomId,
          targetId: targetId,
          actorUserId: item.actorUserId,
          event: item.event,
        );
        if (res.outcome == _V2ControlApplyOutcome.applied) changed = true;
      }
    }
    return changed;
  }

  /// Bootstrap-dulu terbatas sebelum kirim v2 (R2): mengembalikan true
  /// bila batas waktu kirim habis selagi bootstrap masih berjalan,
  /// agar sebab penolakan jujur `timeout`, bukan engineNotReady.
  ProtocolV2Service get _v2ForSend =>
      protocolV2ServiceOverrideForTest ?? ProtocolV2Service.instance;

  Future<bool> _bootstrapV2BeforeSend(String userId) async {
    final v2 = _v2ForSend;
    if (!v2.isEnabled) return false;
    // Kirim cek PEMILIK engine, bukan keberadaannya (C7): engine
    // akun lama dikarantina sinkron oleh ikatan sesi sebelum
    // bootstrap user aktif, walau bootstrap belum selesai.
    v2.bindActiveSessionUser(userId);
    if (v2.isEngineReadyFor(userId)) return false;
    var timedOut = false;
    await v2.tryBootstrapForCurrentUser(userId).timeout(
      const Duration(seconds: 15),
      onTimeout: () => timedOut = true,
    );
    return timedOut && !v2.isEngineReadyFor(userId);
  }

  ProtocolV2SendBlockReason _v2SendBlockReason({bool timedOut = false}) {
    final v2 = _v2ForSend;
    if (!v2.isEnabled) return ProtocolV2SendBlockReason.flagDisabled;
    if (timedOut ||
        v2.bootstrapStateNotifier.value.failureCode ==
            ProtocolV2BootstrapFailureCode.timeout) {
      return ProtocolV2SendBlockReason.timeout;
    }
    if (v2.bootstrapStateNotifier.value.hasFailed) {
      return ProtocolV2SendBlockReason.bootstrapFailed;
    }
    return ProtocolV2SendBlockReason.engineNotReady;
  }

  /// Mengirim event kontrol *append-only* v2 (`edit`, `reaction`, `live_location_update`)
  /// sebagai baris `is_control_event = true` tanpa menimpa `messages.content` di server.
  Future<void> _sendV2AppendOnlyControlEvent({
    required String roomId,
    required V2AppendOnlyEnvelope envelope,
    required bool isGroup,
  }) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) {
      throw ProtocolV2DowngradeBlockedException(
        roomId: roomId,
        reason: ProtocolV2SendBlockReason.bootstrapFailed,
        message: 'Sesi pengguna tidak aktif untuk mengirim event v2.',
      );
    }
    if (isGroup) {
      throw ProtocolV2DowngradeBlockedException(
        roomId: roomId,
        reason: ProtocolV2SendBlockReason.groupV2Unsupported,
        message:
            'Event append-only grup v2 menunggu aktivasi jalur grup Protokol v2.',
      );
    }
    // Kontrol append-only ikut bootstrap-dulu seperti kirim teks (R2).
    final timedOut = await _bootstrapV2BeforeSend(userId);
    if (!_v2ForSend.isEnabled || !_v2ForSend.isEngineReadyFor(userId)) {
      throw ProtocolV2DowngradeBlockedException(
        roomId: roomId,
        reason: _v2SendBlockReason(timedOut: timedOut),
        message:
            'Protokol v2 belum siap; perubahan pada pesan v2 tidak boleh diturunkan ke v1.',
      );
    }

    final peerId = await _resolveDirectPeerId(roomId, userId);
    if (peerId == null) {
      throw ProtocolV2DowngradeBlockedException(
        roomId: roomId,
        reason: ProtocolV2SendBlockReason.peerNotFound,
        message: 'Identitas penerima tidak ditemukan untuk event v2.',
      );
    }

    final rawJson = envelope.encodeJson();
    final String finalContent;
    if (peerId == userId) {
      final blob = await _v2ForSend.sealSelfMessage(
        roomId: roomId,
        plaintext: utf8.encode(rawJson),
      );
      finalContent =
          '${ProtocolV2Service.selfMessagePrefix}${base64Encode(blob)}';
    } else {
      final coordinator =
          protocolV2CoordinatorOverrideForTest ??
          ProtocolV2DecryptionCoordinator.instance;
      finalContent = await coordinator.runPeerSerialized(
        peerUserId: peerId,
        action: () => encryptDirectV2OrRejectDowngrade(
          roomId: roomId,
          peerUserId: peerId,
          plaintext: utf8.encode(rawJson),
          knownRoomEncryptionVersion: 2,
        ),
      );
    }

    final inserted = await _supabaseService.client
        .from('messages')
        .insert({
          'room_id': roomId,
          'sender_id': userId,
          'content': finalContent,
          'msg_type': MessageType.system.name,
          'is_encrypted': true,
          'encryption_version': 2,
          'is_control_event': true,
        })
        .select('id')
        .maybeSingle();
    final insertedId = inserted?['id'] as String?;
    if (insertedId != null && insertedId.isNotEmpty) {
      _appliedV2ControlEventIds.add(insertedId);
      final targetId = envelope.type == V2AppendOnlyEventType.liveLocationUpdate
          ? (envelope.payload['session_id'] as String? ?? '')
          : (envelope.payload['target_message_id'] as String? ?? '');
      if (targetId.isNotEmpty) {
        try {
          await LocalMessageDatabase.instance.saveOutboundControlResendMeta(
            controlMsgId: insertedId,
            roomId: roomId,
            kind: 'v2_append_only',
            targetId: targetId,
            payloadJson: rawJson,
          );
        } catch (e) {
          debugPrint(
            '[ChatRepository] Gagal menyimpan meta kirim ulang kontrol v2: $e',
          );
        }
      }
    }
  }

  /// D-H4: Memulihkan pesan Protokol v2 yang tertahan di `v2_staging` Rust
  /// setelah crash/background secara sadar-namespace (`dm` vs `group`).
  /// Tidak pernah memanggil `ack` bila offline, bila room/sender tidak cocok,
  /// atau bila room termasuk brankas yang disembunyikan pada mode Guest.
  Future<int> recoverStagedV2Messages({
    required bool isGuestMode,
    Set<String> hiddenRoomIds = const {},
    Future<Map<String, dynamic>?> Function(PendingStagedEntry entry)?
        fetchRowOverride,
    @visibleForTesting
    Future<bool> Function(PendingStagedEntry entry, Map<String, dynamic>? row)?
        onGroupStagedOverride,
    @visibleForTesting String? currentUserIdOverride,
  }) async {
    final v2Service =
        protocolV2ServiceOverrideForTest ?? ProtocolV2Service.instance;
    final v2Coordinator =
        protocolV2CoordinatorOverrideForTest ??
        ProtocolV2DecryptionCoordinator.instance;
    final myId = currentUserIdOverride ?? _supabaseService.currentUserId;
    if (myId == null || myId.isEmpty) return 0;
    if (!v2Service.isEnabled ||
        !v2Service.isEngineReadyFor(myId) ||
        LocalMessageDatabase.instance.isDecoy) {
      return 0;
    }

    var recovered = 0;
    await v2Coordinator.drainPendingStaged(
      onPendingStaged: (entry) async {
        // Entri staged milik akun lain tidak disentuh/di-ack (C7).
        if (entry.accountId != myId) return;
        if (entry.namespace == V2StagedNamespace.group) {
          final isGroupCloaked =
              GroupKeyDistributionService.instance.guestCloakGuard?.call(
                entry.groupId,
                entry.senderId,
              ) ??
                  false;
          if (isGuestMode &&
              (hiddenRoomIds.contains(entry.groupId) || isGroupCloaked)) {
            return;
          }
          // Penyambungan jalur grup nyata adalah cakupan Gelombang 5:
          // tanpa handler grup eksplisit, jangan salah arahkan ke jalur DM
          // dan jangan ack agar entry grup tetap aman di staging Rust.
          if (onGroupStagedOverride == null) {
            return;
          }
          Map<String, dynamic>? row;
          try {
            row = fetchRowOverride != null
                ? await fetchRowOverride(entry)
                : await _supabaseService.client
                    .from('messages')
                    .select()
                    .eq('id', entry.messageId)
                    .eq('room_id', entry.groupId)
                    .maybeSingle();
          } catch (_) {
            return;
          }
          if (row != null) {
            final rowRoomId = row['room_id'] as String?;
            final rowSenderId = row['sender_id'] as String?;
            if (rowRoomId != entry.groupId || rowSenderId != entry.senderId) {
              return;
            }
          }
          final ok = await onGroupStagedOverride(entry, row);
          if (ok) recovered++;
          return;
        }

        final preFetchCloaked =
            GroupKeyDistributionService.instance.guestCloakGuard?.call(
              entry.roomId,
              entry.peerUserId,
            ) ??
                false;
        if (isGuestMode &&
            (hiddenRoomIds.contains(entry.roomId) || preFetchCloaked)) {
          return;
        }

        Map<String, dynamic>? row;
        try {
          row = fetchRowOverride != null
              ? await fetchRowOverride(entry)
              : await _supabaseService.client
                  .from('messages')
                  .select()
                  .eq('id', entry.messageId)
                  .maybeSingle();
        } catch (_) {
          // Offline / gagal jaringan sementara: JANGAN ack agar tetap aman di staging.
          return;
        }
        if (row == null) return;
        final roomId = row['room_id'] as String?;
        final senderId = row['sender_id'] as String?;
        if (roomId == null ||
            roomId.isEmpty ||
            roomId != entry.roomId ||
            senderId != entry.peerUserId) {
          return;
        }
        final isCloakedByGuard =
            GroupKeyDistributionService.instance.guestCloakGuard?.call(
              roomId,
              senderId ?? '',
            ) ??
                false;
        if (isGuestMode &&
            (hiddenRoomIds.contains(roomId) || isCloakedByGuard)) {
          return;
        }
        try {
          final msg = Message.fromJson(row);
          final res = await decryptAndHandleDirectMessage(
            roomId: roomId,
            msg: msg,
            currentUserId: myId,
            triggerGroupRetry: true,
          );
          if (!res.isUndecryptable) {
            recovered++;
          }
        } catch (_) {}
      },
    );
    return recovered;
  }

  /// Mengenkripsi pesan 1:1 dengan Protokol v2 dan menolak *downgrade* diam-diam (D-8 A).
  Future<String> encryptDirectV2OrRejectDowngrade({
    required String roomId,
    required String peerUserId,
    required List<int> plaintext,
    int? knownRoomEncryptionVersion,
  }) async {
    final roomVer = knownRoomEncryptionVersion ??
        await getRoomEncryptionVersionFresh(
          roomId,
          forceRefresh: true,
          failClosed: true,
        );
    var timedOut = false;
    final sendUserId = _supabaseService.currentUserId ??
        // ignore: invalid_use_of_visible_for_testing_member
        _v2ForSend.currentUserIdResolverForTest?.call();
    if (roomVer >= 2 &&
        (sendUserId == null || !_v2ForSend.isEngineReadyFor(sendUserId))) {
      if (sendUserId != null && sendUserId.isNotEmpty) {
        timedOut = await _bootstrapV2BeforeSend(sendUserId);
      }
    }
    if (roomVer >= 2 &&
        (!_v2ForSend.isEnabled ||
            sendUserId == null ||
            !_v2ForSend.isEngineReadyFor(sendUserId))) {
      throw ProtocolV2DowngradeBlockedException(
        roomId: roomId,
        peerUserId: peerUserId,
        reason: _v2SendBlockReason(timedOut: timedOut),
        message: 'Room sudah Protokol v2; downgrade diam-diam ke v1 diblokir.',
      );
    }
    try {
      return await _v2ForSend.encryptDirectMessage(
        peerUserId: peerUserId,
        roomId: roomId,
        plaintext: plaintext,
      );
    } on ProtocolV2IdentityFreezeException {
      rethrow;
    } on ProtocolV2PendingApprovalException {
      rethrow;
    } on ProtocolV2SessionMissingException {
      // W-3: Biarkan exception sesi hilang diteruskan agar pemanggil dapat
      // melakukan retry `ensurePeerSession` tepat satu kali.
      rethrow;
    } catch (e) {
      if (roomVer >= 2) {
        throw ProtocolV2DowngradeBlockedException(
          roomId: roomId,
          peerUserId: peerUserId,
          reason: ProtocolV2SendBlockReason.encryptFailed,
          message: 'Enkripsi Protokol v2 gagal; downgrade ke v1 diblokir.',
        );
      }
      rethrow;
    }
  }

  /// Fast-path nol network untuk memastikan sender key aktif telah terdistribusi
  /// sebelum enkripsi pesan grup.
  ///
  /// Closure produksi report→throw untuk distribusi SKDM pra-enkripsi grup (R1b/R4b/R5/C13).
  @visibleForTesting
  static Future<void> distributeOrThrowForGroupSend({
    required GroupKeyDistributionService distributionService,
    required String roomId,
    required String currentUserId,
    required List<String> memberIds,
    Map<String, String> memberDisplayNames = const {},
  }) async {
    final report = await distributionService
        .distributeSenderKeyToGroupMembersDetailed(
      groupId: roomId,
      currentUserId: currentUserId,
      memberUserIds: memberIds,
    );
    if (!report.identityPublished) {
      final blockingIds = report.failedMemberIds.isNotEmpty
          ? report.failedMemberIds
          : memberIds;
      throw GroupSenderKeyDistributionException(
        roomId: roomId,
        report: report,
        blockingMemberIds: blockingIds,
        blockingMemberNames:
            blockingIds.map((id) => memberDisplayNames[id] ?? id).toList(),
        causesByMember: {
          for (final id in blockingIds)
            id: 'identitas enkripsi grup belum terbit di server',
        },
        identityUnpublished: true,
        staleEpoch: report.staleEpoch,
      );
    }
    if (report.v2DowngradeBlockedMemberIds.isNotEmpty) {
      final names = report.v2DowngradeBlockedMemberIds
          .map((id) => memberDisplayNames[id] ?? id)
          .join(', ');
      throw ProtocolV2DowngradeBlockedException(
        roomId: roomId,
        reason: ProtocolV2Service.instance.isEnabled
            ? ProtocolV2SendBlockReason.engineNotReady
            : ProtocolV2SendBlockReason.flagDisabled,
        message:
            'Gagal mengirim ke grup karena $names (ruang 1:1 sudah Protokol v2). Coba lagi.',
      );
    }
    if (report.hasAnyFailure) {
      final blockingIds = <String>{
        ...report.frozenMemberIds,
        ...report.failedMemberIds,
      }.toList();
      final blockingNames = blockingIds
          .map((id) => memberDisplayNames[id] ?? id)
          .toList();
      // C13: sebab spesifik dari titik sumber distribusi, bukan generik.
      String causeText(SkdmFailureReason? reason) => switch (reason) {
            SkdmFailureReason.identityKeyMissing =>
              'identitas enkripsi grup belum terbit di server',
            SkdmFailureReason.peerIdentityFrozen =>
              'identitas anggota perlu diverifikasi',
            SkdmFailureReason.v2DowngradeBlocked =>
              'ruang 1:1 sudah Protokol v2',
            SkdmFailureReason.membershipDenied =>
              'anggota tidak lagi aktif di grup',
            SkdmFailureReason.membershipCheckTransient =>
              'keanggotaan grup belum dapat diverifikasi (jaringan)',
            SkdmFailureReason.staleEpoch => 'kunci grup berubah bersamaan',
            SkdmFailureReason.ledgerPersistFailed =>
              'gagal menyimpan catatan distribusi kunci',
            SkdmFailureReason.keyIdUnavailable =>
              'kunci grup yang diminta tidak lagi tersedia',
            SkdmFailureReason.sendFailed =>
              'kendala jaringan saat mengirim kunci',
            _ => 'kendala pengiriman kunci',
          };
      final causesByMember = <String, String>{
        for (final id in blockingIds)
          id: causeText(report.failureCausesByMember[id]),
      };
      throw GroupSenderKeyDistributionException(
        roomId: roomId,
        report: report,
        blockingMemberIds: blockingIds,
        blockingMemberNames: blockingNames,
        causesByMember: causesByMember,
        ledgerPersistFailed: report.ledgerPersistFailed,
        staleEpoch: report.staleEpoch,
      );
    }
  }

  /// M2: Selalu mengambil daftar anggota aktif segar dan menjalankan
  /// distribusi (tanpa penanda terpisah). Fetch kosong atau tanpa pengirim =
  /// throw transient sebelum distribusi/enkripsi.
  @visibleForTesting
  static Future<bool> ensureSenderKeyDistributedBeforeEncrypt({
    required String roomId,
    required String currentUserId,
    required SenderKeyStore store,
    required Future<List<String>> Function() fetchActiveMemberIds,
    required Future<void> Function(List<String> memberIds) distributeToMembers,
  }) async {
    final memberIds = await fetchActiveMemberIds();
    if (memberIds.isEmpty || !memberIds.contains(currentUserId)) {
      throw StateError(
        'Daftar anggota grup aktif kosong atau tidak memuat pengirim; '
        'distribusi dan enkripsi ditunda.',
      );
    }
    final peers = memberIds.where((id) => id != currentUserId).toList();
    await distributeToMembers(peers);
    return true;
  }

  Future<Map<String, String>> _resolveMemberDisplayNames(
    List<String> memberIds,
  ) async {
    if (memberIds.isEmpty) return const {};
    final names = <String, String>{};
    try {
      final rows = await _supabaseService.client
          .from('public_profiles')
          .select('id, display_name, full_name, username')
          .inFilter('id', memberIds);
      for (final row in (rows as List)) {
        if (row is! Map) continue;
        final id = row['id'] as String?;
        if (id == null || id.isEmpty) continue;
        final display = (row['display_name'] as String?)?.trim();
        final full = (row['full_name'] as String?)?.trim();
        final username = (row['username'] as String?)?.trim();
        final label = (display != null && display.isNotEmpty)
            ? display
            : (full != null && full.isNotEmpty)
                ? full
                : (username != null && username.isNotEmpty)
                    ? username
                    : id;
        names[id] = label;
      }
    } catch (_) {}
    return names;
  }

  /// Memastikan sender key kita telah didistribusikan ke anggota grup aktif
  Future<void> _ensureSenderKeyDistributedToGroupMembers(
    String roomId,
    String currentUserId,
  ) async {
    await ensureSenderKeyDistributedBeforeEncrypt(
      roomId: roomId,
      currentUserId: currentUserId,
      store: SqlCipherSenderKeyStore.instance,
      fetchActiveMemberIds: () async {
        final membersResp = await _supabaseService.client
            .from('room_participants')
            .select('profile_id')
            .eq('room_id', roomId)
            .isFilter('deleted_at', null);
        final ids = (membersResp as List)
            .map((r) => r['profile_id'] as String)
            .toList();
        if (ids.isNotEmpty && ids.contains(currentUserId)) {
          _roomActiveMemberIds[roomId] = ids.toSet();
        }
        return ids;
      },
      distributeToMembers: (memberIds) async {
        final names = await _resolveMemberDisplayNames(memberIds);
        await distributeOrThrowForGroupSend(
          distributionService: GroupKeyDistributionService.instance,
          roomId: roomId,
          currentUserId: currentUserId,
          memberIds: memberIds,
          memberDisplayNames: names,
        );
      },
    );
  }

  void _handleGroupSignatureFailure({
    required String roomId,
    required String? currentUserId,
    required String senderId,
    required String rawEnvelopeJson,
  }) {
    if (currentUserId == null ||
        currentUserId.isEmpty ||
        senderId == currentUserId ||
        LocalMessageDatabase.instance.isDecoy) {
      return;
    }
    // C22/R8: cache anggota basi tidak boleh menekan request; layanan
    // distribusi memverifikasi keanggotaan segar (tri-state) di titik kirim.
    final env = GroupMessageEnvelope.tryParse(rawEnvelopeJson);
    if (env == null || env.keyId <= 0) return;
    // C22: pending durabel selalu ada sebelum request — keanggotaan null/
    // cooldown/gagal kirim tidak meninggalkan pesan tanpa jalur pemulihan.
    unawaited(
      GroupKeyDistributionService.instance.registerPendingKeyRequest(
        groupId: roomId,
        senderId: senderId,
        keyId: env.keyId,
      ),
    );
    unawaited(
      GroupKeyDistributionService.instance.requestSenderKeyOnSignatureFailure(
        groupId: roomId,
        currentUserId: currentUserId,
        targetSenderId: senderId,
        keyId: env.keyId,
      ),
    );
  }

  /// Mendaftarkan pool & controller pesan ruang aktif untuk pengujian retry terarah.
  @visibleForTesting
  void registerActiveRoomPoolForTest(
    String roomId,
    Map<String, Message> pool, {
    StreamController<List<Message>>? controller,
  }) {
    _activeRoomMessagePools[roomId] = pool;
    if (controller != null) {
      _activeRoomControllers[roomId] = controller;
    }
  }

  /// Filter PostgREST `or` untuk kursor keyset `(created_at, id)`:
  /// baris sesudah kursor adalah `created_at > ts` atau timestamp sama
  /// dengan `id > cursorId` (tie-breaker). Id di luar charset aman
  /// di-quote agar koma/kurung tidak memecah sintaks filter.
  static String targetedStubCursorOrFilter(
    DateTime afterCreatedAtUtc,
    String afterId,
  ) {
    final ts = afterCreatedAtUtc.toUtc().toIso8601String();
    final safeId = RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(afterId)
        ? afterId
        : '"${afterId.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
    return 'created_at.gt.$ts,and(created_at.eq.$ts,id.gt.$safeId)';
  }

  /// Paginasi keyset stub retry terarah (C21 slice B): kursor
  /// `(created_at, id)` baris terakhir halaman sebelumnya, BUKAN offset
  /// range — hapus/sisip baris yang sudah terbaca di tengah pemindaian
  /// tidak menggeser jendela dan tidak melompati pending berikutnya.
  /// Berhenti pada halaman pendek/kosong (kelipatan persis pageSize
  /// membuktikan habis lewat satu halaman kosong). Halaman penuh yang
  /// kursornya tidak maju adalah error jujur [StateError] berbatas,
  /// bukan loop selamanya atau sukses sebagian.
  static Future<List<Message>> fetchTargetedGroupStubsKeyset({
    required int pageSize,
    required Future<List<Message>> Function({
      DateTime? afterCreatedAtUtc,
      String? afterId,
      required int limit,
    })
    fetchPage,
  }) async {
    if (pageSize <= 0) {
      throw ArgumentError.value(pageSize, 'pageSize', 'harus positif');
    }
    final all = <Message>[];
    final seenIds = <String>{};
    DateTime? cursorAt;
    String? cursorId;
    while (true) {
      final page = List<Message>.of(
        await fetchPage(
          afterCreatedAtUtc: cursorAt,
          afterId: cursorId,
          limit: pageSize,
        ),
      )..sort((a, b) {
          final ts = a.createdAt.compareTo(b.createdAt);
          return ts != 0 ? ts : a.id.compareTo(b.id);
        });
      if (page.isEmpty) break;
      final last = page.last;
      if (cursorAt != null && cursorId != null) {
        final tsCmp = last.createdAt.compareTo(cursorAt);
        if (tsCmp < 0 || (tsCmp == 0 && last.id.compareTo(cursorId) <= 0)) {
          throw StateError(
            'Paginasi keyset stub tidak maju sesudah '
            '(${cursorAt.toIso8601String()}, $cursorId)',
          );
        }
      }
      for (final msg in page) {
        if (seenIds.add(msg.id)) all.add(msg);
      }
      if (page.length < pageSize) break;
      cursorAt = last.createdAt.toUtc();
      cursorId = last.id;
    }
    return all;
  }

  /// Retry pemulihan terarah untuk pesan `undecryptable` & `pending` milik
  /// [senderId] di grup [roomId] (opsional disaring [keyId]).
  /// Mendukung pool aktif maupun di luar pool aktif (C21 / R7).
  /// Fetch envelope gagal dilaporkan jujur melalui `fetchFailed: true`.
  Future<
      ({
        int recoveredCount,
        int unrecoverableCounterCount,
        int remainingFailedCount,
        bool fetchFailed,
    })
  >
  retryTargetedGroupMessages({
    required String roomId,
    required String senderId,
    int? keyId,
    Future<Map<String, String>> Function(List<String> messageIds)?
        rawEnvelopeFetcherForTest,
    Future<List<Message>> Function({
      required String roomId,
      required String senderId,
    })?
    offPoolMessageFetcherForTest,
  }) async {
    final pool = _activeRoomMessagePools[roomId];
    final ctrl = _activeRoomControllers[roomId];

    final Map<String, Message> targetById = {};
    final Map<String, String> rawById = {};
    // C21 penutup: id target yang berasal dari halaman stub server (tanpa
    // content/metadata penuh); baris penuhnya diambil batch sebelum
    // dekripsi agar pesan hasil pemulihan tidak kehilangan metadata.
    final Set<String> remoteStubTargetIds = {};
    bool fetchFailed = false;

    if (pool != null) {
      for (final e in pool.entries) {
        if (e.value.senderId == senderId &&
            (e.value.content == GroupE2eeService.undecryptableSentinel ||
                GroupE2eeService.isPendingKey(e.value.content))) {
          targetById[e.key] = e.value;
        }
      }
    }

    // C21/R7: SELALU gabungkan kandidat luar pool — pool hadir/kosong bukan
    // bukti tidak ada pending di luar pool, dan pool absen bukan sukses 0/0/0.
    // C21 slice B: paginasi KEYSET (created_at, id) TANPA cap total —
    // pending di luar 1000 pesan terenkripsi pertama pengirim tetap
    // terjangkau, dan hapus/sisip baris terbaca di tengah pemindaian
    // tidak melompati pending berikutnya (offset range melompatinya).
    // Halaman server hanya memuat stub (id/room/sender/created_at/
    // updated_at) agar pemindaian riwayat panjang tidak menarik seluruh
    // envelope; baris penuh hanya diambil batch untuk kandidat target.
    // Kegagalan fetch halaman mana pun = fetchFailed jujur (transient),
    // bukan sukses sebagian yang menyembunyikan sisa.
    try {
      final List<Message> remoteMsgs;
      var remoteAreStubs = false;
      if (targetedStubPageFetcherForTest == null &&
          offPoolMessageFetcherForTest == null &&
          rawEnvelopeFetcherForTest != null) {
        // Harness uji pool-only: jangan sentuh jaringan.
        remoteMsgs = const [];
      } else if (targetedStubPageFetcherForTest == null &&
          offPoolMessageFetcherForTest != null) {
        remoteMsgs = await offPoolMessageFetcherForTest(
          roomId: roomId,
          senderId: senderId,
        );
      } else {
        remoteAreStubs = true;
        final pageFetcher = targetedStubPageFetcherForTest;
        remoteMsgs = await fetchTargetedGroupStubsKeyset(
          pageSize: 100,
          fetchPage: ({afterCreatedAtUtc, afterId, required limit}) async {
            if (pageFetcher != null) {
              return pageFetcher(
                roomId: roomId,
                senderId: senderId,
                afterCreatedAtUtc: afterCreatedAtUtc,
                afterId: afterId,
                limit: limit,
              );
            }
            var query = _supabaseService.client
                .from('messages')
                .select('id, room_id, sender_id, created_at, updated_at')
                .eq('room_id', roomId)
                .eq('sender_id', senderId)
                .eq('is_encrypted', true)
                .eq('is_deleted', false)
                .eq('is_silent_deleted', false);
            if (afterCreatedAtUtc != null && afterId != null) {
              query = query.or(
                targetedStubCursorOrFilter(afterCreatedAtUtc, afterId),
              );
            }
            final rows = await query
                // Tie-breaker id sesudah created_at: urutan total yang
                // sama dengan kursor keyset di atas.
                .order('created_at', ascending: true)
                .order('id', ascending: true)
                .limit(limit);
            return (rows as List)
                .whereType<Map<String, dynamic>>()
                .map(Message.fromJson)
                .toList();
          },
        );
      }
      // C21: urutan deterministik (created_at, id) + dedup id.
      final sortedRemote = List<Message>.of(remoteMsgs)
        ..sort((a, b) {
          final ts = a.createdAt.compareTo(b.createdAt);
          return ts != 0 ? ts : a.id.compareTo(b.id);
        });
      final seenRemoteIds = <String>{};
      sortedRemote.retainWhere((msg) => seenRemoteIds.add(msg.id));
      // C21: lookup lokal batch per 100 id, bukan sekuensial per pesan.
      final localById = <String, Message>{};
      var localLookupFailed = false;
      final candidateIds = <String>[
        for (final msg in sortedRemote)
          if (!targetById.containsKey(msg.id) &&
              !(_decryptedContentCache[msg.id]?.isNotEmpty == true &&
                  !GroupE2eeService.isUndecryptable(
                    _decryptedContentCache[msg.id],
                  )))
            msg.id,
      ];
      for (var i = 0; i < candidateIds.length; i += 100) {
        final chunk = candidateIds.sublist(
          i,
          i + 100 > candidateIds.length ? candidateIds.length : i + 100,
        );
        try {
          if (loadLocalMessageOverrideForTest != null) {
            final loaded = await Future.wait(
              chunk.map(loadLocalMessageOverrideForTest!),
            );
            for (var j = 0; j < chunk.length; j++) {
              final m = loaded[j];
              if (m != null) localById[chunk[j]] = m;
            }
          } else {
            localById.addAll(
              await LocalMessageDatabase.instance.getMessagesByIds(chunk),
            );
          }
        } catch (_) {
          // Error baca lokal transient: tetap jadikan target retry.
          localLookupFailed = true;
        }
      }
      for (final msg in sortedRemote) {
        if (msg.content.isNotEmpty &&
            GroupMessageEnvelope.tryParse(msg.content) != null) {
          rawById[msg.id] = msg.content;
        }
        if (targetById.containsKey(msg.id)) continue;
        final cached = _decryptedContentCache[msg.id];
        if (cached != null &&
            cached.isNotEmpty &&
            !GroupE2eeService.isUndecryptable(cached)) {
          continue;
        }
        final localMsg = localById[msg.id];
        if (!localLookupFailed &&
            localMsg != null &&
            localMsg.content.isNotEmpty &&
            !GroupE2eeService.isUndecryptable(localMsg.content) &&
            !E2eeService.isUndecryptable(localMsg.content)) {
          continue;
        }
        targetById[msg.id] = msg;
        if (remoteAreStubs) remoteStubTargetIds.add(msg.id);
      }
    } catch (_) {
      fetchFailed = true;
    }

    final targetEntries = targetById.entries.toList()
      ..sort((a, b) {
        final ts = a.value.createdAt.compareTo(b.value.createdAt);
        return ts != 0 ? ts : a.key.compareTo(b.key);
      });

    if (targetEntries.isEmpty) {
      return (
        recoveredCount: 0,
        unrecoverableCounterCount: 0,
        remainingFailedCount: 0,
        fetchFailed: fetchFailed,
      );
    }

    final missingRawIds = targetEntries
        .map((e) => e.key)
        .where((id) => !rawById.containsKey(id))
        .toList();
    if (missingRawIds.isNotEmpty) {
      if (rawEnvelopeFetcherForTest != null) {
        try {
          rawById.addAll(await rawEnvelopeFetcherForTest(missingRawIds));
        } catch (_) {
          fetchFailed = true;
        }
      } else {
        // C21: lookup envelope batch per 100 id. Target stub halaman
        // server diambil baris penuhnya sekalian agar metadata pesan
        // (tipe/media/reply/reaksi) tidak hilang saat hasil pemulihan
        // dipersist; target pool tetap memakai pesan pool-nya.
        for (var i = 0; i < missingRawIds.length; i += 100) {
          final chunk = missingRawIds.sublist(
            i,
            i + 100 > missingRawIds.length ? missingRawIds.length : i + 100,
          );
          try {
            final rawRows = await _supabaseService.client
                .from('messages')
                .select()
                .inFilter('id', chunk);
            for (final row in rawRows) {
              final id = row['id'] as String?;
              final content = row['content'] as String?;
              if (id != null && content != null) {
                rawById[id] = content;
                if (remoteStubTargetIds.contains(id)) {
                  targetById[id] = Message.fromJson(row);
                }
              }
            }
          } catch (_) {
            fetchFailed = true;
          }
        }
      }
    }

    final filtered =
        <({Message msg, String rawEnvelope, GroupMessageEnvelope env})>[];
    var skippedFailedCount = 0;
    for (final entry in targetEntries) {
      final raw = rawById[entry.key];
      if (raw == null || raw.isEmpty) {
        // Envelope tak terambil: sisa gagal jujur, bukan hilang dari hitungan.
        skippedFailedCount++;
        continue;
      }
      final env = GroupMessageEnvelope.tryParse(raw);
      if (env == null) {
        skippedFailedCount++;
        continue;
      }
      if (keyId != null && env.keyId != keyId) continue;
      // Baris penuh stub (bila baru diambil) menggantikan stub halaman.
      filtered.add((
        msg: targetById[entry.key] ?? entry.value,
        rawEnvelope: raw,
        env: env,
      ));
    }

    filtered.sort((a, b) {
      final tsCmp = a.msg.createdAt.compareTo(b.msg.createdAt);
      if (tsCmp != 0) return tsCmp;
      final counterCmp = a.env.counter.compareTo(b.env.counter);
      return counterCmp != 0 ? counterCmp : a.msg.id.compareTo(b.msg.id);
    });

    int recoveredCount = 0;
    int unrecoverableCounterCount = 0;
    int remainingFailedCount = skippedFailedCount;
    final List<Message> updatedMsgs = [];
    final recoveredKeyIds = <int>{};
    bool hasUpdated = false;

    for (final item in filtered) {
      try {
        final decrypted = await _decryptGroupMessageOnceDetailed(
          roomId: roomId,
          msg: item.msg,
          rawEnvelopeJson: item.rawEnvelope,
        );
        final plain = decrypted.plain;
        if (plain.isNotEmpty && !GroupE2eeService.isUndecryptable(plain)) {
          final updatedMsg = item.msg.copyWith(content: plain);
          if (pool != null) {
            pool[item.msg.id] = updatedMsg;
          }
          // Sudah persist di jalur dekripsi: jangan simpan dua kali.
          if (!decrypted.persisted) updatedMsgs.add(updatedMsg);
          recoveredCount++;
          recoveredKeyIds.add(item.env.keyId);
          hasUpdated = true;
        } else {
          remainingFailedCount++;
        }
      } on GroupE2eeReplayOrMissingKeyException {
        if (item.msg.content !=
            GroupE2eeService.unrecoverableCounterSentinel) {
          final terminalMsg = item.msg.copyWith(
            content: GroupE2eeService.unrecoverableCounterSentinel,
          );
          if (pool != null) {
            pool[item.msg.id] = terminalMsg;
          }
          // Terminal durabel (C17): persist, bukan pool saja.
          updatedMsgs.add(terminalMsg);
          hasUpdated = true;
        }
        unrecoverableCounterCount++;
      } catch (_) {
        remainingFailedCount++;
      }
    }

    if (updatedMsgs.isNotEmpty) {
      if (saveLocalMessageOverrideForTest != null) {
        for (final msg in updatedMsgs) {
          await saveLocalMessageOverrideForTest!(msg);
        }
      } else {
        await LocalMessageDatabase.instance.saveMessagesBatch(updatedMsgs);
      }
    }
    // C15: pending hanya dihapus sesudah plaintext terbukti per keyId.
    for (final recoveredKeyId in recoveredKeyIds) {
      await GroupKeyDistributionService.instance.resolvePendingKeyRequest(
        groupId: roomId,
        senderId: senderId,
        keyId: recoveredKeyId,
        plaintextProven: true,
      );
    }

    if (hasUpdated && pool != null && ctrl != null && !ctrl.isClosed) {
      final sorted = pool.values.toList()
        ..sort((a, b) {
          final ts = a.createdAt.compareTo(b.createdAt);
          return ts != 0 ? ts : a.id.compareTo(b.id);
        });
      ctrl.add(sorted);
    }

    return (
      recoveredCount: recoveredCount,
      unrecoverableCounterCount: unrecoverableCounterCount,
      remainingFailedCount: remainingFailedCount,
      fetchFailed: fetchFailed,
    );
  }

  /// Menandai pesan pending untuk tuple `(groupId, senderId, keyId)` sebagai
  /// terminal jujur ketika pengirim menyatakan keyId tidak lagi dimiliki
  /// (C17/R6). Durabel: bekerja tanpa pool terbuka (DB lokal), persist
  /// di-await ke SQLite, dan melempar pada kegagalan fetch agar pemanggil
  /// memperlakukannya transient (kontrol dicoba ulang), bukan processed.
  ///
  /// Classifier bersama (C17): tanpa kandidat lokal yang cocok, envelope
  /// mentah absen, atau envelope tak ter-parse BUKAN bukti penandaan
  /// selesai — fungsi melempar [PendingTerminalMarkingUnprovenException]
  /// agar pending dipertahankan dan kontrol tidak processed (mencegah
  /// loop registrasi ulang saat pesan tuple tiba belakangan). Kandidat
  /// yang sudah terminal dengan keyId cocok adalah bukti selesai.
  Future<void> markGroupMessagesKeyUnavailable({
    required String roomId,
    required String senderId,
    required int keyId,
  }) async {
    final pool = _activeRoomMessagePools[roomId];
    final ctrl = _activeRoomControllers[roomId];

    bool isCandidate(Message msg) =>
        msg.senderId == senderId &&
        (GroupE2eeService.isPendingKey(msg.content) ||
            GroupE2eeService.isUnrecoverableCounter(msg.content));

    final candidatesById = <String, Message>{};
    if (pool != null) {
      for (final e in pool.entries) {
        if (isCandidate(e.value)) {
          candidatesById[e.key] = e.value;
        }
      }
    }
    // Pool tertutup/absen: kandidat dari DB lokal agar terminal tidak hilang
    // dan label pending tidak hidup lagi saat room dibuka ulang.
    final localMsgs = loadRoomMessagesOverrideForTest != null
        ? await loadRoomMessagesOverrideForTest!(roomId)
        : await LocalMessageDatabase.instance.getMessagesForRoom(roomId);
    for (final msg in localMsgs) {
      if (isCandidate(msg)) {
        candidatesById.putIfAbsent(msg.id, () => msg);
      }
    }
    if (candidatesById.isEmpty) {
      throw const PendingTerminalMarkingUnprovenException(
        PendingKeyEvidence.noLocalCandidate,
      );
    }

    final ids = candidatesById.keys.toList();
    final Map<String, String> rawById;
    if (fetchRawMessageContentsOverrideForTest != null) {
      rawById = await fetchRawMessageContentsOverrideForTest!(ids);
    } else {
      final rows = await _supabaseService.client
          .from('messages')
          .select('id, content')
          .inFilter('id', ids);
      rawById = {};
      for (final row in rows) {
        final id = row['id'] as String?;
        final content = row['content'] as String?;
        if (id != null && content != null) {
          rawById[id] = content;
        }
      }
    }

    final terminalMsgs = <Message>[];
    var provenTerminalCount = 0;
    PendingKeyEvidence? unprovenEvidence;
    for (final entry in candidatesById.entries) {
      final raw = rawById[entry.key];
      if (raw == null || raw.isEmpty) {
        unprovenEvidence ??= PendingKeyEvidence.rawEnvelopeMissing;
        continue;
      }
      final env = GroupMessageEnvelope.tryParse(raw);
      if (env == null) {
        unprovenEvidence ??= PendingKeyEvidence.rawEnvelopeUnparseable;
        continue;
      }
      if (env.keyId != keyId) continue;
      if (GroupE2eeService.isUnrecoverableCounter(entry.value.content)) {
        // Sudah terminal durabel untuk tuple ini: bukti selesai.
        provenTerminalCount++;
      } else {
        terminalMsgs.add(
          entry.value.copyWith(
            content: GroupE2eeService.unrecoverableCounterSentinel,
          ),
        );
      }
    }

    if (terminalMsgs.isNotEmpty) {
      // Persist durabel DULU (awaited), baru pool/stream.
      if (saveLocalMessageOverrideForTest != null) {
        for (final msg in terminalMsgs) {
          await saveLocalMessageOverrideForTest!(msg);
        }
      } else {
        await LocalMessageDatabase.instance.saveMessagesBatch(terminalMsgs);
      }
      if (pool != null) {
        for (final msg in terminalMsgs) {
          if (pool.containsKey(msg.id)) {
            pool[msg.id] = msg;
          }
        }
        if (ctrl != null && !ctrl.isClosed) {
          final sorted = pool.values.toList()
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
          ctrl.add(sorted);
        }
      }
      provenTerminalCount += terminalMsgs.length;
    }

    if (unprovenEvidence != null &&
        !PendingKeyOutcomeClassifier.decide(unprovenEvidence)
            .mayDeletePending) {
      // Sebagian kandidat belum terbukti tuple-nya: jangan klaim sukses.
      throw PendingTerminalMarkingUnprovenException(unprovenEvidence);
    }
    if (provenTerminalCount == 0) {
      // Semua kandidat terbukti keyId lain: tidak ada kandidat lokal untuk
      // tuple ini, penandaan belum terbukti (pesan tuple bisa tiba
      // belakangan dan akan registrasi ulang bila pending dihapus).
      throw const PendingTerminalMarkingUnprovenException(
        PendingKeyEvidence.noLocalCandidate,
      );
    }
  }

  /// Mencoba mendekripsi ulang pesan grup yang sebelumnya tertunda (pending key)
  Future<void> retryDecryptPendingGroupMessages(String roomId) async {
    final pool = _activeRoomMessagePools[roomId];
    final ctrl = _activeRoomControllers[roomId];
    if (pool == null) return;

    // Terminal jujur tidak di-retry lagi (C17): hanya pending yang hidup.
    final pendingEntries = pool.entries
        .where((e) => GroupE2eeService.isPendingKey(e.value.content))
        .toList()
      ..sort((a, b) => a.value.createdAt.compareTo(b.value.createdAt));

    if (pendingEntries.isEmpty) return;

    final pendingIds = pendingEntries.map((e) => e.key).toList();
    final Map<String, String> rawById = {};
    try {
      final rawRows = await _supabaseService.client
          .from('messages')
          .select('id, content')
          .inFilter('id', pendingIds);
      for (final row in rawRows) {
        final id = row['id'] as String?;
        final content = row['content'] as String?;
        if (id != null && content != null) {
          rawById[id] = content;
        }
      }
    } catch (_) {}

    bool hasUpdated = false;
    final List<Message> updatedMsgs = [];
    for (final entry in pendingEntries) {
      final msg = entry.value;
      final rawEnvelope = rawById[msg.id];
      if (rawEnvelope == null) continue;
      try {
        final decrypted = await _decryptGroupMessageOnceDetailed(
          roomId: roomId,
          msg: msg,
          rawEnvelopeJson: rawEnvelope,
        );
        final plain = decrypted.plain;
        if (plain.isEmpty || GroupE2eeService.isUndecryptable(plain)) {
          continue;
        }
        final updatedMsg = msg.copyWith(content: plain);
        pool[msg.id] = updatedMsg;
        if (!decrypted.persisted) updatedMsgs.add(updatedMsg);
        hasUpdated = true;
        // C15: plaintext terbukti -> pending tuple ini boleh dihapus.
        final env = GroupMessageEnvelope.tryParse(rawEnvelope);
        if (env != null && env.keyId > 0) {
          await GroupKeyDistributionService.instance
              .resolvePendingKeyRequest(
            groupId: roomId,
            senderId: msg.senderId,
            keyId: env.keyId,
            plaintextProven: true,
          );
        }
      } on GroupE2eeReplayOrMissingKeyException {
        // Counter sudah dilewati oleh rantai pengirim; tandai jujur sebagai
        // tidak dapat dipulihkan (jangan terjebak pending tanpa akhir).
        if (msg.content != GroupE2eeService.unrecoverableCounterSentinel) {
          final terminalMsg = msg.copyWith(
            content: GroupE2eeService.unrecoverableCounterSentinel,
          );
          pool[msg.id] = terminalMsg;
          updatedMsgs.add(terminalMsg);
          hasUpdated = true;
        }
      } catch (_) {}
    }

    if (updatedMsgs.isNotEmpty) {
      if (saveLocalMessageOverrideForTest != null) {
        for (final msg in updatedMsgs) {
          await saveLocalMessageOverrideForTest!(msg);
        }
      } else {
        await LocalMessageDatabase.instance.saveMessagesBatch(updatedMsgs);
      }
    }

    if (hasUpdated && ctrl != null && !ctrl.isClosed) {
      final sorted = pool.values.toList()
        ..sort((a, b) {
          final ts = a.createdAt.compareTo(b.createdAt);
          return ts != 0 ? ts : a.id.compareTo(b.id);
        });
      ctrl.add(sorted);
    }
  }

  /// Eviksi lokal seketika (0ms optimistic deletion) dari memori RAM, database lokal, dan UI stream.
  void evictMessageLocally(String roomId, String messageId) {
    _decryptedContentCache.remove(messageId);
    _decryptedUpdatedAtCache.remove(messageId);
    unawaited(LocalMessageDatabase.instance.deleteMessage(messageId));
    unawaited(BubbleMediaHelper.shredDecryptedCacheForMessage(messageId));

    final pool = _activeRoomMessagePools[roomId];
    final controller = _activeRoomControllers[roomId];

    if (pool != null && pool.containsKey(messageId)) {
      pool.remove(messageId);
      if (controller != null && !controller.isClosed) {
        final sorted = pool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        controller.add(sorted);
      }
    }
  }

  /// Menyuntikkan pesan baru/terbaru yang sudah didekripsi dari channel global
  /// ke memory pool & stream `ChatScreen` yang aktif secara 0ms.
  @visibleForTesting
  void markRoomHistoryMetadataKnownForTest(
    String roomId, {
    DateTime? historyClearedAt,
  }) {
    _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
    _lastKnownHistoryClearedAt[roomId] = historyClearedAt;
    if (historyClearedAt != null) {
      _roomHistoryClearedAt[roomId] = historyClearedAt;
    }
  }

  void ingestIncomingMessage(Message message) {
    if (message.isSilentDeleted ||
        SystemControlPayloadGuard.isSystemControlMessage(
          type: message.type,
          content: message.content,
          isControlEvent: message.isControlEvent,
        )) {
      evictMessageLocally(message.roomId, message.id);
      return;
    }

    if (_activeRoomControllers.containsKey(message.roomId) &&
        _roomMetadataStatus[message.roomId] !=
            _RoomHistoryMetadataStatus.known) {
      final buffer = _pendingIngestedByRoom.putIfAbsent(
        message.roomId,
        () => <Message>[],
      );
      final existingIdx = buffer.indexWhere((m) => m.id == message.id);
      if (existingIdx != -1) {
        buffer[existingIdx] = message;
      } else {
        if (buffer.length >= 200) {
          buffer.removeAt(0);
        }
        buffer.add(message);
      }
      return;
    }

    final cleared =
        _roomHistoryClearedAt[message.roomId] ??
        _lastKnownHistoryClearedAt[message.roomId];
    if (!isAllowedByHistoryClearedAt(message.createdAt, cleared)) {
      return;
    }

    final isPlainValid =
        message.content.isNotEmpty &&
        !E2eeService.isUndecryptable(message.content) &&
        !GroupE2eeService.isUndecryptable(message.content) &&
        !GroupE2eeService.isPendingKey(message.content);

    if (isPlainValid && !message.isDeleted) {
      final cachedAt = _decryptedUpdatedAtCache[message.id];
      final incomingAt = message.updatedAt.toUtc();
      if (cachedAt == null || !incomingAt.isBefore(cachedAt)) {
        _decryptedContentCache[message.id] = message.content;
        _decryptedUpdatedAtCache[message.id] = incomingAt;
      }
    }

    _recentlyIngestedAtByRoom.putIfAbsent(
      message.roomId,
      () => {},
    )[message.id] = DateTime.now()
        .toUtc();

    final pool = _activeRoomMessagePools[message.roomId];
    final controller = _activeRoomControllers[message.roomId];
    if (pool != null && controller != null && !controller.isClosed) {
      final existing = pool[message.id];
      if (existing != null &&
          existing.updatedAt.toUtc().isAfter(message.updatedAt.toUtc()) &&
          !message.isDeleted) {
        return;
      }
      final resolution = resolvePoolMessageUpdate(
        incoming: message,
        existing: existing,
        cachedPlaintext: _decryptedContentCache[message.id],
      );
      if (resolution.shouldRemove) {
        if (pool.remove(message.id) != null) {
          final sorted = pool.values.toList()
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
          controller.add(sorted);
        }
        return;
      }
      final next = resolution.messageToStore;
      if (next == null) return;
      pool[message.id] = next;
      final sorted = pool.values.toList()
        ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
      controller.add(sorted);
    }
  }

  /// Menangani pembaruan pesan (edit, soft-delete, silent-delete) dari channel global.
  void handleExternalMessageUpdate(Map<String, dynamic> newRow) {
    final roomId = newRow['room_id'] as String?;
    final msgId = newRow['id'] as String?;
    if (roomId == null || msgId == null) return;
    if (!_activeRoomControllers.containsKey(roomId)) return;

    if (newRow['is_silent_deleted'] == true) {
      evictMessageLocally(roomId, msgId);
      return;
    }

    unawaited(syncRoomMessagesNow(roomId));
  }

  /// Menarik pesan terbaru & menyembuhkan socket per-room jika sedang stale/retry.
  /// Bila sync sebelumnya sedang in-flight namun generasi invalidasi sudah naik
  /// (atau [scheduleFollowUpIfInFlight] = true), jadwalkan satu replacement sync
  /// sesudah sync lama selesai dan tunggu replacement sync itu tuntas.
  Future<void> syncRoomMessagesNow(
    String roomId, {
    bool forceResubscribe = false,
    bool scheduleFollowUpIfInFlight = false,
  }) async {
    if (LocalMessageDatabase.instance.isDecoy) return;
    final cb = _activeRoomSyncCallbacks[roomId];
    if (cb == null) return;

    final currentGen = _roomDecryptGeneration[roomId] ?? 0;
    if (_inFlightRoomSyncs.containsKey(roomId)) {
      final inFlightGen = _inFlightRoomSyncGeneration[roomId] ?? 0;
      final needsReplacement =
          forceResubscribe ||
          scheduleFollowUpIfInFlight ||
          inFlightGen != currentGen;
      if (!needsReplacement) {
        return _inFlightRoomSyncs[roomId]!;
      }
      final existingFollow = _pendingFollowUpRoomSyncs[roomId];
      if (existingFollow != null) {
        if (forceResubscribe && !existingFollow.forceResubscribe) {
          _pendingFollowUpRoomSyncs[roomId] = (
            forceResubscribe: true,
            completer: existingFollow.completer,
          );
        }
        return existingFollow.completer.future;
      }
      final completer = Completer<void>();
      _pendingFollowUpRoomSyncs[roomId] = (
        forceResubscribe: forceResubscribe,
        completer: completer,
      );
      return completer.future;
    }

    _inFlightRoomSyncGeneration[roomId] = currentGen;
    final future = cb(forceResubscribe: forceResubscribe).whenComplete(() {
      _inFlightRoomSyncs.remove(roomId);
      _inFlightRoomSyncGeneration.remove(roomId);
      final follow = _pendingFollowUpRoomSyncs.remove(roomId);
      if (follow != null) {
        unawaited(
          syncRoomMessagesNow(
            roomId,
            forceResubscribe: follow.forceResubscribe,
          ).then(
            (_) {
              if (!follow.completer.isCompleted) follow.completer.complete();
            },
            onError: (Object e, StackTrace st) {
              if (!follow.completer.isCompleted) {
                follow.completer.completeError(e, st);
              }
            },
          ),
        );
      }
    });
    _inFlightRoomSyncs[roomId] = future;
    return future;
  }

  /// Memulihkan & menyinkronkan ulang seluruh stream room aktif (pasca background/resume).
  Future<void> reconnectActiveRoomStreams() async {
    if (LocalMessageDatabase.instance.isDecoy) return;
    final roomIds = _activeRoomSyncCallbacks.keys.toList();
    if (roomIds.isNotEmpty) {
      await Future.wait(
        roomIds.map(
          (id) => syncRoomMessagesNow(
            id,
            forceResubscribe: true,
          ).catchError((_) {}),
        ),
      );
    }
    if (_pendingNonActiveDirectRetryPeers.isNotEmpty) {
      await retryPendingNonActiveDirectRooms();
    }
    if (_pendingRetryOutboundControlResends.isNotEmpty) {
      await retryPendingOutboundControlResends();
    }
  }

  Future<Set<String>> _getHiddenMessageIds(String userId) async {
    try {
      final hiddenData = await _supabaseService.client
          .from('hidden_messages')
          .select('message_id')
          .eq('profile_id', userId)
          .timeout(const Duration(seconds: 4));

      return (hiddenData as List)
          .map((row) => row['message_id'] as String)
          .toSet();
    } catch (_) {
      return {};
    }
  }

  /// Mengambil snapshot obrolan lokal dari SQLCipher untuk transisi instan 0ms
  Future<List<Map<String, dynamic>>> getCachedRooms() async {
    return LocalMessageDatabase.instance.getCachedRooms();
  }

  /// Menentukan apakah kegagalan RPC `get_user_inbox` harus fallback ke `_getRoomsLegacy`.
  /// Error jaringan/timeout (`ErrorResolver.isNetworkError`) dan `AuthException` TIDAK boleh
  /// fallback ke N+1 query, sedangkan seluruh `PostgrestException` (error SQL/skema/izin RPC di server)
  /// WAJIB fallback ke `_getRoomsLegacy` agar daftar chat pengguna tetap termuat.
  /// Filter PostgREST `.or(...)` untuk menyaring paket kontrol E2EE internal
  /// (`msg_type = 'system' AND is_encrypted = TRUE`) di sisi server, selaras
  /// dengan RPC `get_user_inbox` (migrasi 122).
  @visibleForTesting
  static const String legacyInboxNonControlOrFilter =
      'msg_type.neq.system,is_encrypted.eq.false';

  /// Mengembalikan `true` jika baris pesan dari Supabase/cache layak dihitung
  /// sebagai unread atau ditampilkan sebagai preview pesan terakhir inbox.
  @visibleForTesting
  static bool isInboxCountableRow(
    Map<String, dynamic> row, {
    Set<String> hiddenMsgIds = const {},
  }) {
    final id = (row['id'] ?? row['message_id']) as String?;
    if (id != null && hiddenMsgIds.contains(id)) return false;

    if (row['is_deleted'] == true || row['is_deleted'] == 1) return false;
    if (row['is_silent_deleted'] == true || row['is_silent_deleted'] == 1) {
      return false;
    }
    if (row['is_control_event'] == true || row['is_control_event'] == 1) {
      return false;
    }

    final msgType =
        (row['msg_type'] ?? row['msgType'] ?? row['type'] ?? 'text') as String;
    final isEncrypted =
        row['is_encrypted'] == true ||
        row['is_encrypted'] == 1 ||
        row['isEncrypted'] == true;
    if (msgType == 'system' && isEncrypted) return false;

    final content = (row['content'] as String?) ?? '';
    if (SystemControlPayloadGuard.isSystemControlRaw(
      msgType: msgType,
      content: content,
    )) {
      return false;
    }

    return true;
  }

  /// Mencoba memanggil RPC `get_user_inbox()`; bila gagal dengan `42501`/`PGRST301`
  /// (JWT kedaluwarsa), menyegarkan sesi lalu mencoba ulang RPC tepat 1× sebelum
  /// membolehkan fallback ke `_getRoomsLegacy`.
  @visibleForTesting
  static Future<List<dynamic>?> fetchInboxRpcWithAuthRetry({
    required Future<dynamic> Function() callRpc,
    required Future<void> Function() refreshSession,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final rpcResult = await callRpc();
        if (rpcResult is List) return rpcResult;
        return null;
      } catch (e) {
        if (!shouldFallbackToLegacyGetRooms(e)) {
          rethrow;
        }
        final isAuthPostgrest =
            e is PostgrestException &&
            (e.code == '42501' || e.code == 'PGRST301');
        if (isAuthPostgrest && attempt == 0) {
          try {
            await refreshSession();
          } catch (_) {}
          continue;
        }
        return null;
      }
    }
    return null;
  }

  @visibleForTesting
  static bool shouldFallbackToLegacyGetRooms(Object error) {
    if (error is AuthException) return false;
    if (ErrorResolver.isNetworkError(error)) return false;
    return true;
  }

  /// Penjaga pra-dekripsi Guest opsional untuk menyembunyikan preview brankas
  /// tanpa mengubah tanda tangan [getRooms] (menjaga kompatibilitas mock/test).
  bool Function(String roomId, String? otherUserId)? guestCloakGuard;

  // Get active chat rooms for current user
  Future<List<Map<String, dynamic>>> getRooms({
    void Function(List<Map<String, dynamic>> fastRooms)? onInitialInboxReady,
  }) async {
    // Zero-Leak Decoy: Jangan sentuh Supabase jika dalam mode Decoy/Duress
    if (LocalMessageDatabase.instance.isDecoy) {
      return LocalMessageDatabase.instance.getDecoyRooms();
    }

    final userId = _supabaseService.currentUserId;
    if (userId == null) {
      throw const AuthException(
        'Sesi autentikasi belum siap. Memuat ulang sesi...',
      );
    }

    final inboxSw = Stopwatch()..start();

    // T2b: Tangkap generasi cache room SEBELUM fetch jaringan dimulai.
    final snapshotGeneration =
        LocalMessageDatabase.instance.currentRoomsCacheGeneration;

    // Jika JWT baru saja kedaluwarsa (misal pasca-background), coba segarkan sesi
    // sebelum memanggil RPC agar get_user_inbox() tidak menerima auth.uid() == NULL.
    final session = _supabaseService.client.auth.currentSession;
    if (session != null && session.isExpired) {
      try {
        await _supabaseService.client.auth.refreshSession().timeout(
          const Duration(seconds: 5),
        );
      } catch (_) {}
    }

    // Panen pesan kontrol E2EE 1:1 (SKDM / SK Request) yang tiba saat offline
    unawaited(
      GroupKeyDistributionService.instance.syncPendingControlMessages(),
    );

    // Jalankan fetch hidden_messages secara paralel bersama RPC get_user_inbox
    final hiddenFuture = _getHiddenMessageIds(userId);

    // 1. Coba panggil RPC Postgres get_user_inbox() (1 round-trip HTTP ~150-250ms)
    //    dengan 1× retry pasca refreshSession bila menerima 42501/PGRST301.
    final rpcSw = Stopwatch()..start();
    final List<dynamic>? rpcResult;
    try {
      rpcResult = await fetchInboxRpcWithAuthRetry(
        callRpc: () => _supabaseService.client
            .rpc('get_user_inbox')
            .timeout(const Duration(seconds: 8)),
        refreshSession: () => _supabaseService.client.auth
            .refreshSession()
            .timeout(const Duration(seconds: 5)),
      );
    } catch (_) {
      unawaited(hiddenFuture.catchError((_) => <String>{}));
      if (OptInDiagnosticsService.instance.isVaultScopeKnown) {
        OptInDiagnosticsService.instance.chatCollector.recordInboxTiming(
          success: false,
          totalMs: inboxSw.elapsedMilliseconds,
          visibleRoomCount: -1,
          nonVaultDecryptJobs: null,
        );
      }
      rethrow;
    } finally {
      rpcSw.stop();
    }

    if (rpcResult != null) {
      final hiddenMsgIds = await hiddenFuture;
      final parsedRooms = await _parseInboxRpcResult(
        rpcResult,
        userId,
        hiddenMsgIds,
        onInitialInboxReady: onInitialInboxReady,
        rpcElapsedMs: rpcSw.elapsedMilliseconds,
        totalSw: inboxSw,
        isRoomCloaked: guestCloakGuard,
      );
      unawaited(
        LocalMessageDatabase.instance
            .saveRoomsCache(parsedRooms, snapshotGeneration: snapshotGeneration)
            .then(purgeOrphanedBilateralRoomsLocalData),
      );
      return parsedRooms;
    }

    final hiddenMsgIds = await hiddenFuture;
    return _getRoomsLegacy(
      userId,
      hiddenMsgIds,
      snapshotGeneration: snapshotGeneration,
      isRoomCloaked: guestCloakGuard,
    );
  }

  /// Menghitung badge belum dibaca jalur RPC `get_user_inbox` dengan menghormati
  /// penanda baca lokal `local_last_read_at` (T2).
  ///
  /// - Saat Bukti Baca nonaktif, `mark_room_read` di server tidak memajukan `last_read_at`.
  /// - Mencegah race condition refresh inbox yang fetch-nya dimulai sebelum `markRoomRead`.
  @visibleForTesting
  Future<int> resolveRpcUnreadCount({
    required String roomId,
    required String userId,
    required int serverUnreadCount,
    required DateTime? lastMessageTime,
    required Set<String> hiddenMsgIds,
    DateTime? localLastReadOverride,
    Future<int> Function(DateTime sinceUtc)? countAfterLocalReadOverride,
  }) async {
    if (serverUnreadCount <= 0) return 0;

    final localLastRead =
        localLastReadOverride ??
        await LocalMessageDatabase.instance.getRoomLocalLastReadAt(roomId);
    if (localLastRead == null) return serverUnreadCount;

    final localUtc = localLastRead.toUtc();
    // Fast path (0 network query): bila pesan terakhir sudah sebelum/pada penanda baca lokal.
    if (lastMessageTime != null && !lastMessageTime.toUtc().isAfter(localUtc)) {
      return 0;
    }

    try {
      final int counted;
      if (countAfterLocalReadOverride != null) {
        counted = await countAfterLocalReadOverride(localUtc);
      } else {
        var unreadQuery = _supabaseService.client
            .from('messages')
            .select('id')
            .eq('room_id', roomId)
            .neq('sender_id', userId)
            .eq('is_deleted', false)
            .eq('is_silent_deleted', false)
            .neq('msg_type', 'system')
            .gt('created_at', localUtc.toIso8601String());
        if (hiddenMsgIds.isNotEmpty && hiddenMsgIds.length <= 50) {
          final excludedIds = hiddenMsgIds.map((id) => '"$id"').join(',');
          unreadQuery = unreadQuery.not('id', 'in', '($excludedIds)');
        }
        final resp = await unreadQuery.count(CountOption.exact);
        counted = resp.count;
      }
      if (counted <= 0) return 0;
      return counted < serverUnreadCount ? counted : serverUnreadCount;
    } catch (_) {
      return serverUnreadCount;
    }
  }

  @visibleForTesting
  Future<List<Map<String, dynamic>>> parseInboxRpcResultForTest({
    required List<dynamic> rpcList,
    required String userId,
    Set<String> hiddenMsgIds = const {},
    void Function(List<Map<String, dynamic>> fastRooms)? onInitialInboxReady,
    Future<int> Function({
      required String roomId,
      required int serverUnreadCount,
      required DateTime? lastMessageTime,
    })?
    resolveUnreadOverride,
    Future<Message?> Function(String roomId)? loadLastLocalOverride,
    Future<String> Function({
      required String roomId,
      required bool isGroup,
      required Message contentSource,
      required Message? localMsg,
      required bool isUnreadFromOther,
    })?
    resolveLastMessageOverride,
    Future<bool> Function()? waitForV2BootstrapOverride,
    Future<Map<String, ({bool isKnown, DateTime? historyClearedAt})>> Function(
      List<String> roomIds,
    )?
    fetchHistoryClearedMetaOverride,
  }) => _parseInboxRpcResult(
        rpcList,
        userId,
        hiddenMsgIds,
        onInitialInboxReady: onInitialInboxReady,
        resolveUnreadOverride: resolveUnreadOverride,
        loadLastLocalOverride: loadLastLocalOverride,
        resolveLastMessageOverride: resolveLastMessageOverride,
        waitForV2BootstrapOverride: waitForV2BootstrapOverride,
    fetchHistoryClearedMetaOverride:
        fetchHistoryClearedMetaOverride ??
        (roomIds) async => {
          for (final id in roomIds) id: (isKnown: true, historyClearedAt: null),
        },
      );

  /// Batch metadata cutoff inbox (1 query) + fallback meta lokal.
  Future<Map<String, ({bool isKnown, DateTime? historyClearedAt})>>
  _fetchHistoryMetaBatch(
    List<String> roomIds,
    String userId,
    Future<Map<String, ({bool isKnown, DateTime? historyClearedAt})>> Function(
      List<String> roomIds,
    )?
    override,
  ) async {
    final result = <String, ({bool isKnown, DateTime? historyClearedAt})>{};
    if (override != null) {
      try {
        result.addAll(await override(roomIds));
      } catch (_) {}
    } else if (!LocalMessageDatabase.instance.isDecoy && roomIds.isNotEmpty) {
      try {
        final rows = await _supabaseService.client
            .from('room_participants')
            .select('room_id, history_cleared_at')
            .eq('profile_id', userId)
            .inFilter('room_id', roomIds)
            .timeout(const Duration(seconds: 4));
        for (final row in (rows as List)) {
          if (row is! Map) continue;
          final rid = row['room_id']?.toString() ?? '';
          if (rid.isEmpty) continue;
          final raw = row['history_cleared_at'];
          final parsed = parseHistoryClearedAt(raw);
          if (raw != null && parsed == null) continue;
          result[rid] = (isKnown: true, historyClearedAt: parsed);
          _roomMetadataStatus[rid] = _RoomHistoryMetadataStatus.known;
          _lastKnownHistoryClearedAt[rid] = parsed;
          _roomHistoryClearedAt[rid] = parsed;
          unawaited(
            LocalMessageDatabase.instance.saveRoomHistoryClearedMeta(
              rid,
              parsed,
            ),
          );
        }
      } catch (_) {}
    }
    for (final rid in roomIds) {
      if (!result.containsKey(rid)) {
        final local = await LocalMessageDatabase.instance
            .getRoomHistoryClearedMeta(rid);
        if (local.isKnown) result[rid] = local;
      }
    }
    return result;
  }

  Future<List<Map<String, dynamic>>> _parseInboxRpcResult(
    List<dynamic> rpcList,
    String userId,
    Set<String> hiddenMsgIds, {
    void Function(List<Map<String, dynamic>> fastRooms)? onInitialInboxReady,
    int rpcElapsedMs = 0,
    Stopwatch? totalSw,
    Future<int> Function({
      required String roomId,
      required int serverUnreadCount,
      required DateTime? lastMessageTime,
    })?
    resolveUnreadOverride,
    Future<Message?> Function(String roomId)? loadLastLocalOverride,
    Future<String> Function({
      required String roomId,
      required bool isGroup,
      required Message contentSource,
      required Message? localMsg,
      required bool isUnreadFromOther,
    })?
    resolveLastMessageOverride,
    Future<bool> Function()? waitForV2BootstrapOverride,
    bool Function(String roomId, String? otherUserId)? isRoomCloaked,
    Future<Map<String, ({bool isKnown, DateTime? historyClearedAt})>> Function(
      List<String> roomIds,
    )?
    fetchHistoryClearedMetaOverride,
  }) async {
    final stage1Sw = Stopwatch()..start();
    final validItems = <Map<String, dynamic>>[];
    for (final item in rpcList) {
      if (item is Map<String, dynamic>) {
        final roomId = item['id'] as String? ?? '';
        if (roomId.isNotEmpty) {
          validItems.add(item);
        }
      }
    }

    // C29 / R10: metadata cutoff diambil paralel dengan tahap 1 dan
    // diterapkan sebelum emisi pertama; tak diketahui = fail-closed.
    final historyMetaFuture = _fetchHistoryMetaBatch(
      validItems.map((e) => e['id'] as String).toList(growable: false),
      userId,
      fetchHistoryClearedMetaOverride,
    );

    final List<Map<String, dynamic>> roomsList = List.filled(
      validItems.length,
      const <String, dynamic>{},
    );
    final List<String> directRoomIdsNeedingLastRead = [];
    final List<
        ({
          int index,
          String roomId,
          bool isGroup,
          int encVer,
          String? otherUserId,
          Message contentSource,
          Message? localMsg,
          bool isUnreadFromOther,
      })
    >
    pendingDecryptJobs = [];

    const stage1ChunkSize = 6;
    for (var start = 0; start < validItems.length; start += stage1ChunkSize) {
      final end = (start + stage1ChunkSize < validItems.length)
          ? start + stage1ChunkSize
          : validItems.length;
      final chunkResults = await Future.wait(
        List.generate(end - start, (offset) async {
          final index = start + offset;
          final item = validItems[index];
          final roomId = item['id'] as String;
          final isGroup = item['isGroup'] as bool? ?? false;
          final serverUnreadCount = item['unreadCount'] as int? ?? 0;
          final lastMsgRaw = item['lastMessage'] as Map<String, dynamic>?;

          String lastMessageText = 'Mulai percakapan...';
          DateTime? lastMessageTime;
          if (item['timestamp'] != null) {
            lastMessageTime = DateTime.tryParse(
              item['timestamp'].toString(),
            )?.toLocal();
          }

          final unreadCount = resolveUnreadOverride != null
              ? await resolveUnreadOverride(
                  roomId: roomId,
                  serverUnreadCount: serverUnreadCount,
                  lastMessageTime: lastMessageTime,
                )
              : await resolveRpcUnreadCount(
                  roomId: roomId,
                  userId: userId,
                  serverUnreadCount: serverUnreadCount,
                  lastMessageTime: lastMessageTime,
                  hiddenMsgIds: hiddenMsgIds,
                );

          String? lastMsgSenderId;
          bool lastMsgIsSending = false;
          ({
            int index,
            String roomId,
            bool isGroup,
            int encVer,
            String? otherUserId,
            Message contentSource,
            Message? localMsg,
            bool isUnreadFromOther,
          })?
          decryptJob;

          final encVer =
              item['encryptionVersion'] as int? ??
              item['encryption_version'] as int? ??
              0;

          if (lastMsgRaw != null) {
            final msgId =
                (lastMsgRaw['id'] ?? lastMsgRaw['message_id']) as String?;
            if (msgId != null && !hiddenMsgIds.contains(msgId)) {
              final rawSenderId =
                  (lastMsgRaw['senderId'] ?? lastMsgRaw['sender_id'])
                      as String?;
              final itemOtherUserId = item['otherUserId'] as String?;
              final bool isUnreadFromOther =
                  unreadCount > 0 && rawSenderId != userId;
              final cloakedInGuest = _isRoomCloakedNow(
                roomId,
                otherUserId: isGroup ? null : (itemOtherUserId ?? rawSenderId),
                isRoomCloaked: isRoomCloaked,
              );
              if (cloakedInGuest) {
                lastMsgSenderId = rawSenderId;
                lastMessageText = isUnreadFromOther
                    ? '🔒 Pesan baru'
                    : '🔒 Pesan terenkripsi';
              } else {
                Message? localMsg;
                try {
                  localMsg = loadLastLocalOverride != null
                      ? await loadLastLocalOverride(roomId)
                      : await LocalMessageDatabase.instance
                          .getLastActiveMessageForRoom(
                          roomId,
                          hiddenIds: hiddenMsgIds,
                        );
                } catch (_) {}

                final contentSource = (localMsg != null && localMsg.id == msgId)
                    ? localMsg
                    : Message(
                        id: msgId,
                        roomId: roomId,
                        senderId: rawSenderId ?? '',
                        content: (lastMsgRaw['content'] ?? '') as String,
                        type: MessageType.values.firstWhere(
                          (e) =>
                              e.name ==
                              (lastMsgRaw['msgType'] ??
                                  lastMsgRaw['msg_type'] ??
                                  'text'),
                          orElse: () => MessageType.text,
                        ),
                        createdAt: lastMessageTime ?? DateTime.now(),
                        updatedAt: lastMessageTime ?? DateTime.now(),
                        isEncrypted:
                            (lastMsgRaw['isEncrypted'] == true ||
                            lastMsgRaw['is_encrypted'] == 1),
                      );

                lastMsgSenderId = contentSource.senderId.isNotEmpty
                    ? contentSource.senderId
                    : rawSenderId;
                lastMsgIsSending = localMsg?.isSending ?? false;

                final isControlRaw =
                    SystemControlPayloadGuard.isSystemControlMessage(
                      type: contentSource.type,
                      content: contentSource.content,
                      isControlEvent: contentSource.isControlEvent,
                    ) ||
                    (localMsg != null &&
                        SystemControlPayloadGuard.isSystemControlMessage(
                          type: localMsg.type,
                          content: localMsg.content,
                          isControlEvent: localMsg.isControlEvent,
                        ));

                if (isControlRaw) {
                  evictMessageLocally(roomId, contentSource.id);
                  lastMessageText = 'Mulai percakapan...';
                } else if (contentSource.isEncrypted &&
                    contentSource.content.isNotEmpty &&
                    contentSource != localMsg) {
                  final cached = _decryptedContentCache[contentSource.id];
                  if (cached != null &&
                      !E2eeService.isUndecryptable(cached) &&
                      !GroupE2eeService.isUndecryptable(cached)) {
                    if (SystemControlPayloadGuard.isSystemControlMessage(
                      type: contentSource.type,
                      content: cached,
                      isControlEvent: contentSource.isControlEvent,
                    )) {
                      evictMessageLocally(roomId, contentSource.id);
                      lastMessageText = 'Mulai percakapan...';
                    } else {
                      lastMessageText =
                          MessagePreviewResolver.formatChatListPreview(
                            type: contentSource.type,
                            content: cached,
                            isUnreadFromOther: isUnreadFromOther,
                            createdAt: contentSource.createdAt,
                          );
                    }
                  } else {
                    lastMessageText = isUnreadFromOther
                        ? '🔒 Pesan baru'
                        : '🔒 Pesan terenkripsi';
                    decryptJob = (
                      index: index,
                      roomId: roomId,
                      isGroup: isGroup,
                      encVer: encVer,
                      otherUserId: itemOtherUserId,
                      contentSource: contentSource,
                      localMsg: localMsg,
                      isUnreadFromOther: isUnreadFromOther,
                    );
                  }
                } else if (!E2eeService.isUndecryptable(
                      contentSource.content,
                    ) &&
                    !GroupE2eeService.isUndecryptable(contentSource.content) &&
                    (contentSource.content.isNotEmpty ||
                        contentSource.type != MessageType.text)) {
                  lastMessageText =
                      MessagePreviewResolver.formatChatListPreview(
                    type: contentSource.type,
                    content: contentSource.content,
                    isUnreadFromOther: isUnreadFromOther,
                    createdAt: contentSource.createdAt,
                  );
                } else {
                  lastMessageText = isUnreadFromOther
                      ? '🔒 Pesan baru'
                      : '🔒 Pesan terenkripsi';
                }
              }
            }
          }

          final hasOtherLastReadKey =
              item.containsKey('otherLastReadAt') ||
              item.containsKey('other_last_read_at');
          final otherLastReadRaw =
              item['otherLastReadAt'] ?? item['other_last_read_at'];
          final DateTime? otherLastReadAt = otherLastReadRaw != null
              ? DateTime.tryParse(otherLastReadRaw.toString())?.toUtc()
              : null;

          _recordRoomEncryptionVersion(roomId, encVer);
          _roomTypeCache[roomId] = isGroup ? 'group' : 'normal';

          return (
            index: index,
            needsOtherLastRead: !isGroup && !hasOtherLastReadKey,
            roomId: roomId,
            decryptJob: decryptJob,
            room: <String, dynamic>{
              'id': roomId,
              'name': item['name'] as String? ?? 'User',
              'avatar': item['avatar'] as String? ?? 'U',
              'avatarUrl': item['avatarUrl'] as String?,
              'lastMessage': lastMessageText,
              'timestamp': lastMessageTime,
              'unreadCount': unreadCount,
              'isGuardian': item['isGuardian'] as bool? ?? false,
              'isGroup': isGroup,
              'encryptionVersion': encVer,
              'memberCount': item['memberCount'] as int? ?? 0,
              'otherUserId': item['otherUserId'] as String? ?? userId,
              'otherUsername': '',
              'otherEmail': '',
              'isMuted': item['isMuted'] as bool? ?? false,
              'mutedUntil': item['mutedUntil'] ?? item['muted_until'],
              'isArchived': item['isArchived'] as bool? ?? false,
              'lastMessageSenderId': lastMsgSenderId,
              'lastMessageIsSending': lastMsgIsSending,
              'otherLastReadAt': otherLastReadAt,
            },
          );
        }),
      );

      for (final res in chunkResults) {
        roomsList[res.index] = res.room;
        if (res.room['isGroup'] != true) {
          registerDirectRoomForPeer(
            res.room['otherUserId']?.toString(),
            res.roomId,
          );
        }
        if (res.needsOtherLastRead) {
          directRoomIdsNeedingLastRead.add(res.roomId);
        }
        if (res.decryptJob != null) {
          pendingDecryptJobs.add(res.decryptJob!);
        }
      }
    }
    stage1Sw.stop();

    // C29: terapkan gerbang cutoff sebelum permukaan apa pun diterbitkan.
    final historyMetaByRoom = await historyMetaFuture;
    final suppressedRoomIds = <String>{};
    for (final room in roomsList) {
      final rid = room['id'] as String? ?? '';
      final meta = historyMetaByRoom[rid];
      final ts = room['timestamp'];
      final cutoff = meta?.historyClearedAt;
      final suppress =
          meta == null ||
          !meta.isKnown ||
          (cutoff != null &&
              (ts is! DateTime || !ts.toUtc().isAfter(cutoff.toUtc())));
      if (suppress) {
        suppressedRoomIds.add(rid);
        room['lastMessage'] = 'Mulai percakapan...';
        room['timestamp'] = null;
        room['unreadCount'] = 0;
        room['lastMessageSenderId'] = null;
        room['lastMessageIsSending'] = false;
      }
    }
    if (suppressedRoomIds.isNotEmpty) {
      pendingDecryptJobs.removeWhere(
        (j) => suppressedRoomIds.contains(j.roomId),
      );
    }

    // Emit Tahap 1 seketika: badge unread & urutan room tampil tanpa menunggu dekripsi preview.
    if (onInitialInboxReady != null) {
      onInitialInboxReady(
        roomsList.map((r) => Map<String, dynamic>.from(r)).toList(),
      );
    }

    // Tahap 2: dekripsi paralel terbatas hanya untuk room yang belum memiliki plaintext lokal/RAM.
    final stage2Sw = Stopwatch()..start();
    if (pendingDecryptJobs.isNotEmpty) {
      final hasPendingDirectV2 = pendingDecryptJobs.any(
        (j) =>
            !j.isGroup &&
            (j.encVer >= 2 ||
                ProtocolV2Service.isV2WireEnvelope(j.contentSource.content)),
      );
      if (hasPendingDirectV2 &&
          (waitForV2BootstrapOverride != null ||
              (ProtocolV2Service.instance.isEnabled &&
                  !ProtocolV2Service.instance.isEngineReady))) {
        await (waitForV2BootstrapOverride?.call() ??
            ProtocolV2Service.instance.waitForInFlightBootstrap(
              timeout: const Duration(milliseconds: 1500),
            ));
      }

      const stage2ChunkSize = 4;
      for (
        var start = 0;
          start < pendingDecryptJobs.length;
        start += stage2ChunkSize
      ) {
        final end = (start + stage2ChunkSize < pendingDecryptJobs.length)
            ? start + stage2ChunkSize
            : pendingDecryptJobs.length;
        final decryptedChunk = await Future.wait(
          List.generate(end - start, (offset) async {
            final job = pendingDecryptJobs[start + offset];
            final text = resolveLastMessageOverride != null
                ? await resolveLastMessageOverride(
                    roomId: job.roomId,
                    isGroup: job.isGroup,
                    contentSource: job.contentSource,
                    localMsg: job.localMsg,
                    isUnreadFromOther: job.isUnreadFromOther,
                  )
                : await resolveLastMessageText(
                    roomId: job.roomId,
                    isGroup: job.isGroup,
                    contentSource: job.contentSource,
                    localMsg: job.localMsg,
                    isUnreadFromOther: job.isUnreadFromOther,
                    otherUserId: job.otherUserId,
                    isRoomCloaked: isRoomCloaked,
                  );
            return (index: job.index, text: text);
          }),
        );
        for (final entry in decryptedChunk) {
          roomsList[entry.index]['lastMessage'] = entry.text;
        }
      }
    }
    stage2Sw.stop();

    if (totalSw != null) {
      totalSw.stop();
      if (OptInDiagnosticsService.instance.isVaultScopeKnown) {
        final nonVaultRoomCount = roomsList
            .where(
              (r) => !OptInDiagnosticsService.instance.isRoomExcluded(
                r['id'] as String?,
                peerUserId: r['otherUserId'] as String?,
                isGroup: r['isGroup'] == true,
                isGuardianRoom: r['isGuardian'] == true,
              ),
            )
            .length;
        final nonVaultDecryptJobsCount = pendingDecryptJobs.where((job) {
          final r = roomsList[job.index];
          return !OptInDiagnosticsService.instance.isRoomExcluded(
            r['id'] as String?,
            peerUserId: r['otherUserId'] as String?,
            isGroup: r['isGroup'] == true,
            isGuardianRoom: r['isGuardian'] == true,
          );
        }).length;
        OptInDiagnosticsService.instance.chatCollector.recordInboxTiming(
          success: true,
          totalMs: totalSw.elapsedMilliseconds,
          visibleRoomCount: nonVaultRoomCount,
          nonVaultDecryptJobs: nonVaultDecryptJobsCount,
        );
      }
      if (totalSw.elapsedMilliseconds >= 250) {
        debugPrint(
          '[InboxTiming] rpc=${rpcElapsedMs}ms '
          'stage1=${stage1Sw.elapsedMilliseconds}ms '
          'stage2=${stage2Sw.elapsedMilliseconds}ms '
          'total=${totalSw.elapsedMilliseconds}ms '
          'rooms=${roomsList.length} decrypted=${pendingDecryptJobs.length}',
        );
      }
    }

    // Fallback 1 query batch jika RPC get_user_inbox di server belum mengembalikan otherLastReadAt (pra-migrasi 121)
    if (directRoomIdsNeedingLastRead.isNotEmpty) {
      try {
        final rows = await _supabaseService.client
            .from('room_participants')
            .select('room_id, last_read_at')
            .inFilter('room_id', directRoomIdsNeedingLastRead)
            .neq('profile_id', userId)
            .timeout(const Duration(seconds: 4));

        final Map<String, DateTime> lastReadByRoom = {};
        for (final row in (rows as List)) {
          final rId = row['room_id'] as String?;
          final rawReadAt = row['last_read_at'] as String?;
          if (rId == null || rawReadAt == null) continue;
          final parsed = DateTime.tryParse(rawReadAt)?.toUtc();
          if (parsed == null) continue;
          final existing = lastReadByRoom[rId];
          if (existing == null || parsed.isAfter(existing)) {
            lastReadByRoom[rId] = parsed;
          }
        }

        if (lastReadByRoom.isNotEmpty) {
          for (final room in roomsList) {
            if (room['isGroup'] == true) continue;
            final rId = room['id'] as String?;
            if (rId != null && lastReadByRoom.containsKey(rId)) {
              room['otherLastReadAt'] = lastReadByRoom[rId];
            }
          }
        }
      } catch (_) {}
    }

    await _overlayLatestCallPreviews(roomsList, userId);

    roomsList.sort((a, b) {
      final aTime = a['timestamp'] as DateTime?;
      final bTime = b['timestamp'] as DateTime?;
      if (aTime == null && bTime == null) return 0;
      if (aTime == null) return 1;
      if (bTime == null) return -1;
      return bTime.compareTo(aTime);
    });

    return roomsList;
  }

  Future<List<Map<String, dynamic>>> _getRoomsLegacy(
    String userId,
    Set<String> hiddenMsgIds, {
    int? snapshotGeneration,
    bool Function(String roomId, String? otherUserId)? isRoomCloaked,
  }) async {
    // Get rooms the current user participates in, filtering out deleted rooms
    dynamic roomsResponse;
    try {
      roomsResponse = await _supabaseService.client
          .from('room_participants')
          .select(
            'room_id, is_muted, muted_until, is_archived, chat_rooms(id, room_type, name, avatar_url, description, encryption_version)',
          )
          .eq('profile_id', userId)
          .isFilter('deleted_at', null)
          .timeout(const Duration(seconds: 8));
    } on PostgrestException {
      roomsResponse = await _supabaseService.client
          .from('room_participants')
          .select(
            'room_id, is_muted, muted_until, is_archived, chat_rooms(id, room_type, name, avatar_url, description)',
          )
          .eq('profile_id', userId)
          .isFilter('deleted_at', null)
          .timeout(const Duration(seconds: 8));
    }

    final roomFutures = (roomsResponse as List).map((row) async {
      final roomId = row['room_id'] as String;
      final roomData = row['chat_rooms'] as Map<String, dynamic>?;
      if (roomData == null) return null;
      final roomType = roomData['room_type'] as String;
      final bool isGroup = (roomType == 'group');
      final encVer = roomData['encryption_version'] as int?;
      if (encVer != null) {
        _recordRoomEncryptionVersion(roomId, encVer);
      }
      _roomTypeCache[roomId] = roomType;

      String chatName = 'User';
      String chatAvatar = 'U';
      String? avatarUrl;
      String otherUserId = userId;
      bool isGuardian = (roomType == 'guardian');
      Map<String, dynamic>? profile;
      int memberCount = 0;
      DateTime? otherLastReadAt;

      if (isGroup) {
        chatName = (roomData['name'] as String?)?.isNotEmpty == true
            ? roomData['name'] as String
            : 'Grup';
        avatarUrl = roomData['avatar_url'] as String?;
        chatAvatar = chatName.isNotEmpty ? chatName[0].toUpperCase() : 'G';

        try {
          final membersResp = await _supabaseService.client
              .from('room_participants')
              .select('profile_id')
              .eq('room_id', roomId)
              .isFilter('deleted_at', null);
          memberCount = (membersResp as List).length;
        } catch (_) {}
      } else {
        // Get other participant profile_id & last_read_at (jika null berarti room mandiri)
        final otherParticipant = await _supabaseService.client
            .from('room_participants')
            .select('profile_id, last_read_at')
            .eq('room_id', roomId)
            .neq('profile_id', userId)
            .maybeSingle();

        if (otherParticipant != null) {
          otherUserId = otherParticipant['profile_id'] as String;
          registerDirectRoomForPeer(otherUserId, roomId);
          if (otherParticipant['last_read_at'] != null) {
            otherLastReadAt = DateTime.tryParse(
              otherParticipant['last_read_at'].toString(),
            )?.toUtc();
          }
        }

        try {
          final profileResponse = await _supabaseService.client
              .from('public_profiles')
              .select('id, username, full_name, display_name, avatar_url')
              .eq('id', otherUserId)
              .maybeSingle();
          if (profileResponse != null) {
            profile = profileResponse;
            final displayName = (profile['display_name'] as String?)?.trim();
            final fullName = (profile['full_name'] as String?)?.trim();
            final username = (profile['username'] as String?)?.trim();
            chatName = (displayName != null && displayName.isNotEmpty)
                ? displayName
                : (fullName != null && fullName.isNotEmpty)
                    ? fullName
                    : (username != null && username.isNotEmpty)
                        ? username
                        : 'User';
            chatAvatar = chatName.isNotEmpty ? chatName[0].toUpperCase() : 'U';
            avatarUrl = profile['avatar_url'] as String?;
          }
        } catch (_) {}
      }

      // Ambil history_cleared_at dan last_read_at dalam 1 query room_participants
      DateTime? historyClearedAt;
      var historyMetaKnown = false;
      int unreadCount = 0;
      DateTime? myLastReadTime;
      try {
        final myParticipant = await _supabaseService.client
            .from('room_participants')
            .select('last_read_at, history_cleared_at')
            .eq('room_id', roomId)
            .eq('profile_id', userId)
            .maybeSingle();

        if (myParticipant != null) {
          final rawCleared = myParticipant['history_cleared_at'];
          historyClearedAt = parseHistoryClearedAt(rawCleared);
          historyMetaKnown = rawCleared == null || historyClearedAt != null;
          if (historyMetaKnown) {
            _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
            _lastKnownHistoryClearedAt[roomId] = historyClearedAt;
            _roomHistoryClearedAt[roomId] = historyClearedAt;
            unawaited(
              LocalMessageDatabase.instance.saveRoomHistoryClearedMeta(
                roomId,
                historyClearedAt,
              ),
        );
          }
        }

        final myLastRead = myParticipant?['last_read_at'] as String?;
        final serverLastReadTime = myLastRead != null
            ? DateTime.tryParse(myLastRead)?.toUtc()
            : null;
        final localLastReadTime = await LocalMessageDatabase.instance
            .getRoomLocalLastReadAt(roomId);
        final effectiveLastRead = resolveEffectiveLastReadAt(
          serverLastReadAt: serverLastReadTime,
          localLastReadAt: localLastReadTime,
        );
        myLastReadTime = effectiveLastRead ?? serverLastReadTime;

        if (effectiveLastRead != null) {
          var unreadQuery = _supabaseService.client
              .from('messages')
              .select('id')
              .eq('room_id', roomId)
              .neq('sender_id', userId)
              .gt('created_at', effectiveLastRead.toIso8601String())
              .eq('is_deleted', false)
              .eq('is_silent_deleted', false)
              .or(legacyInboxNonControlOrFilter);

          if (historyClearedAt != null) {
            unreadQuery = unreadQuery.gt(
              'created_at',
              historyClearedAt.toIso8601String(),
            );
          }

          if (hiddenMsgIds.isNotEmpty && hiddenMsgIds.length <= 50) {
            final excludedIds = hiddenMsgIds.map((id) => '"$id"').join(',');
            unreadQuery = unreadQuery.not('id', 'in', '($excludedIds)');
          }

          final unreadResp = await unreadQuery.count(CountOption.exact);
          unreadCount = unreadResp.count;
        }
      } catch (_) {}

      if (!historyMetaKnown) {
        // C29: metadata cutoff tak diketahui -> fail-closed.
        unreadCount = 0;
        return {
          'id': roomId,
          'name': chatName,
          'avatar': chatAvatar,
          'avatarUrl': avatarUrl,
          'lastMessage': 'Mulai percakapan...',
          'timestamp': null,
          'unreadCount': 0,
          'isGuardian': isGuardian,
          'isGroup': isGroup,
          'encryptionVersion': encVer,
          'memberCount': memberCount,
          'otherUserId': otherUserId,
          'otherUsername': profile?['username'] ?? '',
          'otherEmail': profile?['email'] ?? '',
          'isMuted': row['is_muted'] as bool? ?? false,
          'mutedUntil': row['muted_until'],
          'isArchived': row['is_archived'] as bool? ?? false,
          'lastReadAt': myLastReadTime,
          'otherLastReadAt': otherLastReadAt,
          'lastMessageSenderId': null,
          'lastMessageIsSending': false,
        };
      }

      // Ambil pesan aktif (belum dihapus & bukan paket kontrol) terakhir setelah history_cleared_at
      // Filter PostgREST wajib SEBELUM .limit(10) agar puluhan paket kontrol tidak menenggelamkan pesan teks.
      var lastMsgQuery = _supabaseService.client
          .from('messages')
          .select()
          .eq('room_id', roomId)
          .eq('is_deleted', false)
          .eq('is_silent_deleted', false)
          .or(legacyInboxNonControlOrFilter);

      if (historyClearedAt != null) {
        lastMsgQuery = lastMsgQuery.gt(
          'created_at',
          historyClearedAt.toIso8601String(),
        );
      }

      final lastMsgResponseList = await lastMsgQuery
          .order('created_at', ascending: false)
          .limit(10);

      Map<String, dynamic>? activeRemoteMsgJson;
      for (final row in lastMsgResponseList) {
        if (isInboxCountableRow(row, hiddenMsgIds: hiddenMsgIds)) {
          activeRemoteMsgJson = row;
          break;
        }
      }

      String lastMessageText = 'Mulai percakapan...';
      DateTime? lastMessageTime;

      final cloakedInGuest = _isRoomCloakedNow(
        roomId,
        otherUserId: isGroup ? null : otherUserId,
        isRoomCloaked: isRoomCloaked,
      );

      Message? localLastMsg;
      if (!cloakedInGuest) {
        try {
          localLastMsg = await LocalMessageDatabase.instance
              .getLastActiveMessageForRoom(
                roomId,
                hiddenIds: hiddenMsgIds,
                historyClearedAt: historyClearedAt,
              );
        } catch (_) {}
      }

      // Tentukan pesan aktif paling mutakhir antara lokal dan remote
      Message? chosenMsg;
      if (localLastMsg != null && activeRemoteMsgJson != null) {
        final remoteTime = DateTime.tryParse(
          activeRemoteMsgJson['created_at'] as String? ?? '',
        );
        if (remoteTime != null && remoteTime.isAfter(localLastMsg.createdAt)) {
          chosenMsg = Message.fromJson(activeRemoteMsgJson);
        } else {
          chosenMsg = localLastMsg;
        }
      } else if (localLastMsg != null) {
        chosenMsg = localLastMsg;
      } else if (activeRemoteMsgJson != null) {
        chosenMsg = Message.fromJson(activeRemoteMsgJson);
      }

      if (chosenMsg != null &&
          !SystemControlPayloadGuard.isSystemControlMessage(
            type: chosenMsg.type,
            content: chosenMsg.content,
          )) {
        final bool isUnreadFromOther =
            unreadCount > 0 && chosenMsg.senderId != userId;
        lastMessageTime = chosenMsg.createdAt;

        if (cloakedInGuest) {
          lastMessageText = isUnreadFromOther
              ? '🔒 Pesan baru'
              : '🔒 Pesan terenkripsi';
        } else {
          // Gunakan pesan lokal yang sudah terdekripsi jika ID-nya cocok dan bukan sentinel gagal dekripsi
          final hasValidLocal =
              localLastMsg != null &&
              localLastMsg.id == chosenMsg.id &&
              !E2eeService.isUndecryptable(localLastMsg.content) &&
              !GroupE2eeService.isUndecryptable(localLastMsg.content);
          final contentSource = hasValidLocal ? localLastMsg : chosenMsg;
          lastMessageText = await resolveLastMessageText(
            roomId: roomId,
            isGroup: isGroup,
            contentSource: contentSource,
            localMsg: hasValidLocal ? localLastMsg : null,
            isUnreadFromOther: isUnreadFromOther,
            otherUserId: isGroup ? null : otherUserId,
            isRoomCloaked: isRoomCloaked,
          );
        }
      }

      return {
        'id': roomId,
        'name': chatName,
        'avatar': chatAvatar,
        'avatarUrl': avatarUrl,
        'lastMessage': lastMessageText,
        'timestamp': lastMessageTime,
        'unreadCount': unreadCount,
        'isGuardian': isGuardian,
        'isGroup': isGroup,
        'encryptionVersion': encVer,
        'memberCount': memberCount,
        'otherUserId': otherUserId,
        'otherUsername': profile?['username'] ?? '',
        'otherEmail': profile?['email'] ?? '',
        'isMuted': row['is_muted'] as bool? ?? false,
        'mutedUntil': row['muted_until'],
        'isArchived': row['is_archived'] as bool? ?? false,
        'lastReadAt': myLastReadTime,
        'otherLastReadAt': otherLastReadAt,
        'lastMessageSenderId':
            chosenMsg?.senderId ??
            localLastMsg?.senderId ??
            (activeRemoteMsgJson?['sender_id'] as String?),
        'lastMessageIsSending': chosenMsg?.isSending ?? false,
      };
    });

    final results = await Future.wait(roomFutures);
    final roomsList = results.whereType<Map<String, dynamic>>().toList();

    await _overlayLatestCallPreviews(roomsList, userId);

    // Sort by last message time, placing rooms with no messages at the bottom
    roomsList.sort((a, b) {
      final aTime = a['timestamp'] as DateTime?;
      final bTime = b['timestamp'] as DateTime?;
      if (aTime == null && bTime == null) return 0;
      if (aTime == null) return 1;
      if (bTime == null) return -1;
      return bTime.compareTo(aTime);
    });
    unawaited(
      LocalMessageDatabase.instance
          .saveRoomsCache(roomsList, snapshotGeneration: snapshotGeneration)
          .then(purgeOrphanedBilateralRoomsLocalData),
    );
    return roomsList;
  }

  /// Menggabungkan preview riwayat panggilan terbaru ke dalam daftar room non-grup
  /// jika panggilan lebih mutakhir daripada pesan terakhir (atau room belum punya pesan).
  @visibleForTesting
  static void applyLatestCallsToRooms({
    required List<Map<String, dynamic>> rooms,
    required Map<String, CallModel> latestCallsByRoom,
    required String currentUserId,
    Map<String, Set<String>> hiddenCallIdsByRoom = const {},
  }) {
    if (rooms.isEmpty || latestCallsByRoom.isEmpty) return;

    for (final room in rooms) {
      if (room['isGroup'] == true) continue;
      final roomId = room['id'] as String? ?? '';
      if (roomId.isEmpty) continue;

      final call = latestCallsByRoom[roomId];
      if (call == null) continue;
      if (hiddenCallIdsByRoom[roomId]?.contains(call.id) == true) continue;

      final rawTs = room['timestamp'];
      final DateTime? existingTime = rawTs is DateTime
          ? rawTs
          : (rawTs is String ? DateTime.tryParse(rawTs) : null);

      if (existingTime == null ||
          call.createdAt.toUtc().isAfter(existingTime.toUtc())) {
        final isOutgoing = call.callerId == currentUserId;
        final presentation = CallHistoryPresenter.resolve(
          call,
          isOutgoing: isOutgoing,
        );
        room['lastMessage'] = CallHistoryPresenter.formatChatListPreview(
          call,
          isOutgoing: isOutgoing,
        );
        room['timestamp'] = call.createdAt.toLocal();
        room['lastMessageIsCall'] = true;
        room['lastMessageCallDirection'] = presentation.direction.name;
        room['lastMessageCallIsVideo'] = call.isVideo;
        room['lastMessageSenderId'] = null;
        room['lastMessageIsSending'] = false;
      }
    }

    rooms.sort((a, b) {
      final aTime = a['timestamp'] as DateTime?;
      final bTime = b['timestamp'] as DateTime?;
      if (aTime == null && bTime == null) return 0;
      if (aTime == null) return 1;
      if (bTime == null) return -1;
      return bTime.compareTo(aTime);
    });
  }

  Future<void> _overlayLatestCallPreviews(
    List<Map<String, dynamic>> roomsList,
    String userId,
  ) async {
    final directRoomIds = <String>[];
    final Map<String, Set<String>> hiddenByRoom = {};
    for (final room in roomsList) {
      if (room['isGroup'] == true) continue;
      final roomId = room['id'] as String? ?? '';
      if (roomId.isEmpty) continue;
      directRoomIds.add(roomId);
      final hidden = CallRepository.getCachedHiddenCallIds(roomId);
      if (hidden.isNotEmpty) {
        hiddenByRoom[roomId] = hidden;
      }
    }
    if (directRoomIds.isEmpty) return;

    final Map<String, DateTime?> clearedByRoom = {};
    final knownMetaRooms = <String>{};
    for (final roomId in directRoomIds) {
      if (_roomMetadataStatus[roomId] == _RoomHistoryMetadataStatus.known) {
        knownMetaRooms.add(roomId);
        clearedByRoom[roomId] =
          _roomHistoryClearedAt[roomId] ?? _lastKnownHistoryClearedAt[roomId];
      } else if (!LocalMessageDatabase.instance.isDecoy) {
        try {
          final meta = await LocalMessageDatabase.instance
              .getRoomHistoryClearedMeta(roomId);
          if (meta.isKnown) {
            knownMetaRooms.add(roomId);
            clearedByRoom[roomId] = meta.historyClearedAt;
          }
        } catch (_) {}
      }
    }

    final Map<String, CallModel> merged = {};
    try {
      final localCalls = await LocalMessageDatabase.instance
          .getLatestCallsForRooms(
            directRoomIds,
            hiddenCallIdsByRoom: hiddenByRoom,
          );
      for (final entry in localCalls.entries) {
        if (!knownMetaRooms.contains(entry.key)) continue;
        if (!isAllowedByHistoryClearedAt(
          entry.value.createdAt,
          clearedByRoom[entry.key],
        )) {
          continue;
        }
        merged[entry.key] = entry.value;
      }
    } catch (_) {}

    try {
      final rows = await _supabaseService.client
          .from('calls')
          .select(
            'id, room_id, caller_id, receiver_id, call_type, status, started_at, ended_at, duration_seconds, created_at, updated_at',
          )
          .inFilter('room_id', directRoomIds)
          .order('created_at', ascending: false)
          .limit(directRoomIds.length * 3)
          .timeout(const Duration(seconds: 4));

      for (final row in (rows as List)) {
        if (row is! Map<String, dynamic>) continue;
        final call = CallModel.fromJson(row);
        if (call.roomId.isEmpty || call.id.isEmpty) continue;
        if (hiddenByRoom[call.roomId]?.contains(call.id) == true) continue;
        if (!knownMetaRooms.contains(call.roomId)) continue;
        if (!isAllowedByHistoryClearedAt(
          call.createdAt,
          clearedByRoom[call.roomId],
        )) {
          continue;
        }

        final existing = merged[call.roomId];
        if (existing == null ||
            existing.id == call.id ||
            call.createdAt.toUtc().isAfter(existing.createdAt.toUtc())) {
          merged[call.roomId] = call;
        }
      }
    } catch (_) {
      // Best-effort: tetap gunakan cache panggilan lokal bila offline/timeout
    }

    if (merged.isEmpty) return;
    applyLatestCallsToRooms(
      rooms: roomsList,
      latestCallsByRoom: merged,
      currentUserId: userId,
      hiddenCallIdsByRoom: hiddenByRoom,
    );
  }

  /// Menyelesaikan cuplikan pesan terakhir untuk ditampilkan di daftar chat.
  ///
  /// Mencoba membaca dari [localMsg] atau `_decryptedContentCache` terlebih dahulu,
  /// dan jika cache miss (misal pesan baru masuk sebelum room dibuka), mendekripsi
  /// secara langsung untuk 1-on-1 maupun grup sebelum fallback.
  @visibleForTesting
  Future<String> resolveLastMessageText({
    required String roomId,
    required bool isGroup,
    required Message contentSource,
    required Message? localMsg,
    required bool isUnreadFromOther,
    String? otherUserId,
    bool Function(String roomId, String? otherUserId)? isRoomCloaked,
  }) async {
    String? resolveCloakUserId() {
      if (isGroup) return null;
      if (otherUserId != null) return otherUserId;
      String? myUid;
      try {
        myUid = currentUserId;
      } catch (_) {
        myUid = null;
      }
      return contentSource.senderId != myUid ? contentSource.senderId : null;
    }

    bool isCloakedRightNow() {
      final hasCloakGuard =
          isRoomCloaked != null ||
          guestCloakGuard != null ||
          GroupKeyDistributionService.instance.guestCloakGuard != null;
      if (!hasCloakGuard) return false;
      return _isRoomCloakedNow(
        roomId,
        otherUserId: resolveCloakUserId(),
        isRoomCloaked: isRoomCloaked,
      );
    }

    if (isCloakedRightNow()) {
      return isUnreadFromOther ? '🔒 Pesan baru' : '🔒 Pesan terenkripsi';
    }
    if (SystemControlPayloadGuard.isSystemControlMessage(
      type: contentSource.type,
      content: contentSource.content,
      isControlEvent: contentSource.isControlEvent,
    )) {
      evictMessageLocally(roomId, contentSource.id);
      return 'Mulai percakapan...';
    }
    if (localMsg != null &&
        SystemControlPayloadGuard.isSystemControlMessage(
          type: localMsg.type,
          content: localMsg.content,
          isControlEvent: localMsg.isControlEvent,
        )) {
      evictMessageLocally(roomId, contentSource.id);
      return 'Mulai percakapan...';
    }

    String? resolvedPlain;

    if (contentSource.isEncrypted &&
        contentSource.content.isNotEmpty &&
        contentSource != localMsg) {
      final cached = _decryptedContentCache[contentSource.id];
      if (cached != null &&
          !E2eeService.isUndecryptable(cached) &&
          !GroupE2eeService.isUndecryptable(cached)) {
        if (SystemControlPayloadGuard.isSystemControlMessage(
          type: contentSource.type,
          content: cached,
          isControlEvent: contentSource.isControlEvent,
        )) {
          evictMessageLocally(roomId, contentSource.id);
          return 'Mulai percakapan...';
        }
        resolvedPlain = cached;
      } else {
        try {
          String plain;
          if (isGroup ||
              GroupMessageEnvelope.tryParse(contentSource.content) != null) {
            plain = await decryptGroupMessageOnce(
              roomId: roomId,
              msg: contentSource,
            );
          } else {
            final res = await decryptAndHandleDirectMessage(
              roomId: roomId,
              msg: contentSource,
            );
            if (res.isControl) {
              return 'Mulai percakapan...';
            }
            plain = res.content;
          }

          if (SystemControlPayloadGuard.isSystemControlMessage(
            type: contentSource.type,
            content: plain,
            isControlEvent: contentSource.isControlEvent,
          )) {
            evictMessageLocally(roomId, contentSource.id);
            return 'Mulai percakapan...';
          }

          if (plain != contentSource.content &&
              !E2eeService.isUndecryptable(plain) &&
              !GroupE2eeService.isUndecryptable(plain) &&
              plain.isNotEmpty) {
            if (isCloakedRightNow()) {
              return isUnreadFromOther
                  ? '🔒 Pesan baru'
                  : '🔒 Pesan terenkripsi';
            }
            _decryptedContentCache[contentSource.id] = plain;
            _decryptedUpdatedAtCache[contentSource.id] = contentSource.updatedAt
                .toUtc();
            resolvedPlain = plain;
          }
        } on GroupE2eeSignatureException {
          _handleGroupSignatureFailure(
            roomId: roomId,
            currentUserId: currentUserId,
            senderId: contentSource.senderId,
            rawEnvelopeJson: contentSource.content,
          );
        } catch (_) {
          // Biarkan resolvedPlain null untuk fallback aman di bawah
        }
      }
    } else if (!E2eeService.isUndecryptable(contentSource.content) &&
        !GroupE2eeService.isUndecryptable(contentSource.content)) {
      resolvedPlain = contentSource.content;
    }

    if (resolvedPlain != null) {
      if (SystemControlPayloadGuard.isSystemControlMessage(
        type: contentSource.type,
        content: resolvedPlain,
        isControlEvent: contentSource.isControlEvent,
      )) {
        evictMessageLocally(roomId, contentSource.id);
        return 'Mulai percakapan...';
      }
      return MessagePreviewResolver.formatChatListPreview(
        type: contentSource.type,
        content: resolvedPlain,
        isUnreadFromOther: isUnreadFromOther,
        createdAt: contentSource.createdAt,
      );
    }

    if (contentSource.type != MessageType.text) {
      return MessagePreviewResolver.formatChatListPreview(
        type: contentSource.type,
        content: null,
        isUnreadFromOther: isUnreadFromOther,
      );
    }

    if (isUnreadFromOther && contentSource.isEncrypted) {
      return '🔒 Pesan baru';
    }

    return 'Mulai percakapan...';
  }

  // Create normal or guardian chat room atomically via RPC.
  Future<String> createRoom(
    String otherUserId,
    String type, {
    bool screenshotProtectionEnabled = true,
  }) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client.rpc(
      'get_or_create_direct_room',
      params: {
        'other_user_id': otherUserId,
        'requested_room_type': type,
        'p_screenshot_protection': screenshotProtectionEnabled,
      },
    );
    if (response is String && response.isNotEmpty) {
      registerDirectRoomForPeer(otherUserId, response);
      return response;
    }
    throw StateError(
      'get_or_create_direct_room mengembalikan respons tidak valid: ${response.runtimeType}',
    );
  }

  static bool _isV2EnvelopePreKey(String content) {
    final trimmed = content.trim();
    if (!trimmed.startsWith('{') || !trimmed.contains('"olm_is_prekey"')) {
      return false;
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map && decoded['header'] is Map) {
        return decoded['header']['v'] == 2 &&
            decoded['header']['olm_is_prekey'] == true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Mendekripsi batch pesan 1:1 secara berurutan per peer dan melakukan 1 kali
  /// retry pasca-batch bila sebuah `PreKey` di batch yang sama berhasil membuka
  /// sesi (menangani `[Normal, PreKey]` urutan terbalik dalam satu batch, §7).
  @visibleForTesting
  Future<List<Message?>> decryptDirectBatchWithPostRetryForTest({
    required String roomId,
    required List<Message> messages,
    required String currentUserId,
    required Future<Message?> Function(Message msg) processSingle,
  }) async {
    final results = List<Message?>.filled(messages.length, null);
    final failedRetryIndices = <int>[];
    var anyPreKeyOpened = false;

    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      final res = await processSingle(m);
      results[i] = res;
      if (res != null &&
          m.isEncrypted &&
          !m.isDeleted &&
          E2eeService.isUndecryptable(res.content)) {
        failedRetryIndices.add(i);
      } else if (res != null &&
          !E2eeService.isUndecryptable(res.content) &&
          _isV2EnvelopePreKey(m.content)) {
        anyPreKeyOpened = true;
      }
    }

    if (failedRetryIndices.isNotEmpty && anyPreKeyOpened) {
      for (final idx in failedRetryIndices) {
        final retryRes = await processSingle(messages[idx]);
        if (retryRes != null &&
            !E2eeService.isUndecryptable(retryRes.content)) {
          results[idx] = retryRes;
        }
      }
    }
    return results;
  }

  Stream<List<Message>> streamMessages(
    String roomId, {
    void Function(bool reconnecting)? onReconnectChange,
  }) {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return const Stream.empty();

    final controller = StreamController<List<Message>>();
    StreamSubscription? streamSubscription;
    Timer? retryTimer;
    Timer? reconnectDebounceTimer;
    Timer? adaptivePollTimer;
    var retryAttempt = 0;
    bool hasEmittedData = false;
    final Map<String, Message> messagePool = {};

    _activeRoomControllers[roomId] = controller;
    _activeRoomMessagePools[roomId] = messagePool;
    _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.loading;

    const reconnectPolicy = ReconnectPolicy();

    // Helper untuk memancarkan cache dari SQLite lokal seketika (maks 300 terbaru)
    Future<void> emitLocalCache({
      DateTime? historyCleared,
      Set<String>? hiddenIds,
    }) async {
      try {
        _roomHistoryClearedAt[roomId] = historyCleared;
        if (hiddenIds != null) {
          _roomHiddenMessageIds[roomId] = hiddenIds;
        }
        final localMsgs = await LocalMessageDatabase.instance
            .getMessagesForRoom(roomId, limit: defaultRoomPageSize);
        if (localMsgs.isNotEmpty) {
          final oldestFetched = localMsgs.first.createdAt.toUtc();
          final existingCursor = _roomOldestCursor[roomId];
          if (existingCursor == null ||
              oldestFetched.isBefore(existingCursor)) {
            _roomOldestCursor[roomId] = oldestFetched;
          }
          final reachedClearBoundary =
              historyCleared != null &&
              !isAllowedByHistoryClearedAt(oldestFetched, historyCleared);
          _roomHasMoreOlderMessages[roomId] =
              !reachedClearBoundary && localMsgs.length >= defaultRoomPageSize;
        } else {
          _roomHasMoreOlderMessages[roomId] = false;
        }
        if (localMsgs.isNotEmpty && !controller.isClosed) {
          final now = DateTime.now().toUtc();
          final validLocal = localMsgs.where((m) {
            if (!isAllowedByHistoryClearedAt(m.createdAt, historyCleared)) {
              unawaited(LocalMessageDatabase.instance.deleteMessage(m.id));
              return false;
            }
            if (m.isSilentDeleted ||
                (hiddenIds != null && hiddenIds.contains(m.id))) {
              return false;
            }
            if (m.autoDeleteAt != null && m.autoDeleteAt!.isBefore(now)) {
              return false;
            }
            return true;
          }).toList();

          var sawLegacySentinel = false;
          for (final lm in validLocal) {
            if (E2eeService.isUndecryptable(lm.content) ||
                GroupE2eeService.isUndecryptable(lm.content)) {
              // Jangan hapus sentinel lokal sebelum retry server; tampilkan sebagai
              // sentinel sementara (tanpa masuk cache plaintext) dan picu sync room.
              sawLegacySentinel = true;
              messagePool[lm.id] = lm.copyWith(
                isPermanentDecryptFailure: false,
              );
              continue;
            }
            if (!_isRoomCloakedNow(roomId)) {
              _decryptedContentCache[lm.id] = lm.content;
              _decryptedUpdatedAtCache[lm.id] = lm.updatedAt.toUtc();
            }
            messagePool[lm.id] = lm;
          }
          if (sawLegacySentinel && !LocalMessageDatabase.instance.isDecoy) {
            unawaited(syncRoomMessagesNow(roomId));
          }
          if (validLocal.isNotEmpty && !controller.isClosed) {
            hasEmittedData = true;
            final sorted = messagePool.values.toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            controller.add(sorted);
          }
        }
      } catch (_) {}
    }

    Future<void> initStream() async {
      // Zero-Leak Decoy: Render hanya SQLite lokal decoy dan jangan sentuh jaringan
      if (LocalMessageDatabase.instance.isDecoy) {
        await emitLocalCache();
        return;
      }

      // Guard: jangan lanjutkan jika stream sudah di-cancel
      if (controller.isClosed) return;

      DateTime? historyClearedAt = _lastKnownHistoryClearedAt[roomId];
      Set<String> hiddenMsgIds = {};
      List<Map<String, dynamic>>? pendingBatch;
      bool isProcessing = false;

      Future<void> processBatch(List<Map<String, dynamic>> maps) async {
        final batchSw = Stopwatch()..start();
        final decryptSw = Stopwatch();
        final batchGen = _roomDecryptGeneration[roomId] ?? 0;
        try {
          final now = DateTime.now().toUtc();
          final rawMsgs = maps.map((map) => Message.fromJson(map)).toList();
          final serverMsgIds = rawMsgs.map((m) => m.id).toSet();

          // 1. Rekonsiliasi pesan yang terhapus di backend (misal scheduled wipe atau remote delete):
          // Jika backend mengirim daftar pesan (terutama jika kosong atau kurang dari batas window 100),
          // eviksi pesan di messagePool yang tidak ada di server (kecuali pesan pending lokal temp_
          // atau pesan baru yang disuntik via ingestIncomingMessage/sendMessage).
          DateTime? oldestServerCreatedAt;
          DateTime? newestServerCreatedAt;
          if (rawMsgs.isNotEmpty) {
            oldestServerCreatedAt = rawMsgs
                .map((m) => m.createdAt)
                .reduce((a, b) => a.isBefore(b) ? a : b);
            newestServerCreatedAt = rawMsgs
                .map((m) => m.createdAt)
                .reduce((a, b) => a.isAfter(b) ? a : b);
          }

          final recentlyIngested = _recentlyIngestedAtByRoom[roomId];
          final poolIds = messagePool.keys.toList();
          for (final pId in poolIds) {
            if (!serverMsgIds.contains(pId) && !pId.startsWith('temp_')) {
              final poolMsg = messagePool[pId];
              if (poolMsg != null && !poolMsg.isSending) {
                final ingestedAt = recentlyIngested?[pId];
                final isFreshlyIngested =
                    ingestedAt != null &&
                    now.difference(ingestedAt) < const Duration(seconds: 15);
                final isNewerThanSnapshot =
                    newestServerCreatedAt != null &&
                    poolMsg.createdAt.isAfter(newestServerCreatedAt);
                if (isFreshlyIngested || isNewerThanSnapshot) {
                  continue;
                }
                if (rawMsgs.isEmpty ||
                    rawMsgs.length < 100 ||
                    (oldestServerCreatedAt != null &&
                        !poolMsg.createdAt.isBefore(oldestServerCreatedAt))) {
                  messagePool.remove(pId);
                  _decryptedContentCache.remove(pId);
                  unawaited(LocalMessageDatabase.instance.deleteMessage(pId));
                }
              }
            }
          }

          final clearedAt = historyClearedAt;

          // 2. Eviksi pesan yang di-silent delete, disembunyikan, atau kedaluwarsa dari messagePool
          for (final m in rawMsgs) {
            final isExpired =
                m.autoDeleteAt != null && m.autoDeleteAt!.isBefore(now);
            final isHidden = hiddenMsgIds.contains(m.id);
            final isHistoryCleared = !isAllowedByHistoryClearedAt(
              m.createdAt,
              clearedAt,
            );

            if (m.isSilentDeleted ||
                isHidden ||
                isExpired ||
                isHistoryCleared) {
              messagePool.remove(m.id);
              _decryptedContentCache.remove(m.id);
              unawaited(LocalMessageDatabase.instance.deleteMessage(m.id));
            }
          }

          var msgs = rawMsgs.where((m) {
            if (!isAllowedByHistoryClearedAt(m.createdAt, clearedAt)) {
              return false;
            }
            if (m.isSilentDeleted || hiddenMsgIds.contains(m.id)) return false;
            if (m.autoDeleteAt != null && m.autoDeleteAt!.isBefore(now)) {
              return false;
            }
            return true;
          }).toList();

          final isGroup = await isGroupRoom(roomId);
          if (isGroup && msgs.isNotEmpty) {
            unawaited(_checkGroupShrinkIfDue(roomId, userId));
            unawaited(
              GroupKeyDistributionService.instance.syncPendingControlMessages(),
            );
          } else if (!isGroup &&
              ProtocolV2Service.instance.isEnabled &&
              !ProtocolV2Service.instance.isEngineReady) {
            final hasV2Msgs = msgs.any(
              (m) =>
                  m.isEncrypted &&
                  !m.isDeleted &&
                  (m.encryptionVersion >= 2 ||
                      ProtocolV2Service.isV2WireEnvelope(m.content)),
            );
            if (hasV2Msgs) {
              await ProtocolV2Service.instance.waitForInFlightBootstrap(
                timeout: const Duration(milliseconds: 1500),
              );
            }
          }
          // Urutkan kronologis agar dekripsi berantai (Sender Keys) memproses counter secara berurutan
          msgs.sort((a, b) => a.createdAt.compareTo(b.createdAt));

          // Batch-lookup SQLite lokal untuk semua pesan terenkripsi yang miss/stale di RAM cache
          final List<String> idsNeedingLocalLookup = [];
          for (final m in msgs) {
            if (m.isEncrypted && m.content.isNotEmpty && !m.isDeleted) {
              final isCacheFresh = isDecryptedCacheUsableForMessage(
                incoming: m,
                cachedPlaintext: _decryptedContentCache[m.id],
                cachedUpdatedAt: _decryptedUpdatedAtCache[m.id],
                cachedCiphertext: _decryptedCiphertextCache[m.id],
              );
              if (!isCacheFresh) {
                idsNeedingLocalLookup.add(m.id);
              }
            }
          }
          final Map<String, Message> localMsgsById =
              idsNeedingLocalLookup.isEmpty
                  ? const {}
                  : await LocalMessageDatabase.instance.getMessagesByIds(
                      idsNeedingLocalLookup,
                    );

          // A5: Bersihkan permanen payload kontrol legacy yang terlanjur tersimpan plaintext lokal.
          unawaited(LocalMessageDatabase.instance.purgeLegacyControlMessages());

          decryptSw.start();
          Future<Message?> processSingleBatchMessage(Message m) async {
              if (m.isControlEvent &&
                (isGroup ||
                    !m.isEncrypted ||
                    m.content.isEmpty ||
                    m.isDeleted)) {
                unawaited(
                  GroupKeyDistributionService.instance
                      .markControlMessagesTerminal([m.id]),
                );
                unawaited(hideMessageForMe(m.id, roomId: roomId));
                return null;
              }
              Message resolvedMsg = m;

              if (m.isEncrypted && m.content.isNotEmpty && !m.isDeleted) {
                final isCloakedRoom = _isRoomCloakedNow(roomId);
                // 1. Cek cache in-memory RAM (pertahankan plaintext pada update reaksi/metadata)
              final cached = isCloakedRoom
                  ? null
                  : _decryptedContentCache[m.id];
              final isCacheFresh =
                  !isCloakedRoom &&
                    isDecryptedCacheUsableForMessage(
                      incoming: m,
                      cachedPlaintext: cached,
                      cachedUpdatedAt: _decryptedUpdatedAtCache[m.id],
                      cachedCiphertext: _decryptedCiphertextCache[m.id],
                    );

                if (isCacheFresh && cached != null) {
                  if (SystemControlPayloadGuard.isSystemControlMessage(
                    type: m.type,
                    content: cached,
                    isControlEvent: m.isControlEvent,
                  )) {
                    evictMessageLocally(roomId, m.id);
                    return null;
                  }
                  if (E2eeService.isUndecryptable(cached)) {
                    return m.copyWith(content: E2eeService.undecryptableSentinel);
                  }
                  if (!_isRoomCloakedNow(roomId)) {
                    _decryptedUpdatedAtCache[m.id] = m.updatedAt.toUtc();
                    _decryptedCiphertextCache[m.id] = m.content;
                  }
                  resolvedMsg = m.copyWith(content: cached);
                } else {
                  // 2. Cek hasil batch SQLite lokal (pertahankan plaintext pada update reaksi/metadata)
                  final localMsg = localMsgsById[m.id];
                final isLocalFresh =
                    localMsg != null &&
                      isDecryptedCacheUsableForMessage(
                        incoming: m,
                        cachedPlaintext: localMsg.content,
                        cachedUpdatedAt: localMsg.updatedAt.toUtc(),
                      );

                  if (isLocalFresh) {
                    if (SystemControlPayloadGuard.isSystemControlMessage(
                      type: localMsg.type,
                      content: localMsg.content,
                      isControlEvent: localMsg.isControlEvent,
                    )) {
                      evictMessageLocally(roomId, m.id);
                      return null;
                    }
                    if (E2eeService.isUndecryptable(localMsg.content)) {
                      return m.copyWith(
                        content: E2eeService.undecryptableSentinel,
                        isPermanentDecryptFailure: false,
                      );
                    }
                    if (!_isRoomCloakedNow(roomId)) {
                      _decryptedContentCache[m.id] = localMsg.content;
                      _decryptedUpdatedAtCache[m.id] = m.updatedAt.toUtc();
                      _decryptedCiphertextCache[m.id] = m.content;
                    }
                    resolvedMsg = m.copyWith(content: localMsg.content);
                  } else {
                    // 3. Dekripsi kriptografis (pertama kali pesan diterima atau ada pembaruan konten)
                    try {
                      String plain;
                      if (isGroup) {
                        try {
                          plain = await decryptGroupMessageOnce(
                            roomId: roomId,
                            msg: m,
                          );
                        } on GroupE2eeMissingSenderStateException {
                          if (m.senderId != userId) {
                            // C22/R8: cache anggota basi bukan bukti
                            // bukan-anggota; tetap pending + request SKDM.
                            final env = GroupMessageEnvelope.tryParse(m.content);
                            final keyId = env?.keyId ?? 1;
                            final syncKey = '$roomId:${m.senderId}:$keyId';
                            final nowUtc = DateTime.now().toUtc();
                            final lastAttempt =
                                _lastPendingKeySyncAttempt[syncKey];
                            final canSyncNow =
                                lastAttempt == null ||
                                nowUtc.difference(lastAttempt) >=
                                    const Duration(seconds: 60);
                            if (canSyncNow) {
                              _lastPendingKeySyncAttempt[syncKey] = nowUtc;
                              await GroupKeyDistributionService.instance
                                  .syncPendingControlMessages()
                                  .timeout(
                                    const Duration(milliseconds: 1200),
                                    onTimeout: () => 0,
                                  );
                            }
                            try {
                              plain = await decryptGroupMessageOnce(
                                roomId: roomId,
                                msg: m,
                              );
                            } on GroupE2eeMissingSenderStateException {
                              if (canSyncNow) {
                                unawaited(
                                  GroupKeyDistributionService.instance
                                      .registerPendingKeyRequest(
                                    groupId: roomId,
                                    senderId: m.senderId,
                                    keyId: keyId,
                                  ),
                                );
                                unawaited(
                                  GroupKeyDistributionService.instance
                                      .requestSenderKeyFromMember(
                                    groupId: roomId,
                                    currentUserId: userId,
                                    targetSenderId: m.senderId,
                                    keyId: keyId,
                                  ),
                                );
                              }
                              // Jangan simpan sentinel tertunda ke SQLite agar selalu dicoba ulang saat room dibuka
                              return m.copyWith(
                                content: GroupE2eeService.pendingKeySentinel,
                              );
                            } on SenderKeyStorageException {
                              // C22 / R8: Error storage bersifat transient, jangan ubah ke undecryptable.
                              return m.copyWith(
                                content: GroupE2eeService.pendingKeySentinel,
                              );
                            } on TimeoutException {
                              return m.copyWith(
                                content: GroupE2eeService.pendingKeySentinel,
                              );
                            } on GroupE2eeSignatureException {
                          _handleGroupSignatureFailure(
                            roomId: roomId,
                            currentUserId: userId,
                            senderId: m.senderId,
                            rawEnvelopeJson: m.content,
                          );
                          // C22: signature failure = pending + request,
                          // bukan undecryptable permanen.
                          return m.copyWith(
                            content: GroupE2eeService.pendingKeySentinel,
                          );
                        } on GroupE2eeReplayOrMissingKeyException {
                              return m.copyWith(
                              content:
                                  GroupE2eeService.unrecoverableCounterSentinel,
                              );
                            }
                          } else {
                            return m.copyWith(
                              content: GroupE2eeService.pendingKeySentinel,
                            );
                          }
                        } on GroupE2eeSignatureException {
                          _handleGroupSignatureFailure(
                            roomId: roomId,
                            currentUserId: userId,
                            senderId: m.senderId,
                            rawEnvelopeJson: m.content,
                          );
                          // C22: signature failure = pending + request,
                          // bukan undecryptable permanen.
                          return m.copyWith(
                            content: GroupE2eeService.pendingKeySentinel,
                          );
                        } on GroupE2eeReplayOrMissingKeyException {
                          return m.copyWith(
                            content:
                                GroupE2eeService.unrecoverableCounterSentinel,
                          );
                        } on SenderKeyStorageException {
                          // C22/R8: error storage percobaan pertama pun
                          // transient (pending), bukan undecryptable.
                          return m.copyWith(
                            content: GroupE2eeService.pendingKeySentinel,
                          );
                        } on TimeoutException {
                          return m.copyWith(
                            content: GroupE2eeService.pendingKeySentinel,
                          );
                        } catch (e) {
                          // C22 classifier bersama: error tak dikenal
                          // tidak pernah undecryptable.
                          return m.copyWith(
                            content: DecryptFailureClassifier.sentinelFor(
                              DecryptFailureClassifier.classify(e),
                            ),
                          );
                        }
                      } else {
                        registerDirectRoomForPeer(m.senderId, roomId);
                        final res = await decryptAndHandleDirectMessage(
                          roomId: roomId,
                          msg: m,
                          currentUserId: userId,
                        );
                        if (res.isControl) {
                          return null;
                        }
                        if (res.isUndecryptable ||
                            E2eeService.isUndecryptable(res.content)) {
                          return m.copyWith(
                            content: E2eeService.undecryptableSentinel,
                            isPermanentDecryptFailure:
                                res.isPermanentDecryptFailure,
                          );
                        }
                        plain = res.content;
                      }

                      if (E2eeService.isUndecryptable(plain) ||
                          GroupE2eeService.isUndecryptable(plain)) {
                        return m.copyWith(
                          content: isGroup
                              ? GroupE2eeService.undecryptableSentinel
                              : E2eeService.undecryptableSentinel,
                          isPermanentDecryptFailure: false,
                        );
                      }

                      if (!_isRoomCloakedNow(roomId)) {
                        // Batasi kapasitas cache dengan safe pruning (hapus 500 entri terlama)
                        if (_decryptedContentCache.length > 2000) {
                          final keysToRemove = _decryptedContentCache.keys
                              .take(500)
                              .toList();
                          for (final k in keysToRemove) {
                            _decryptedContentCache.remove(k);
                            _decryptedUpdatedAtCache.remove(k);
                            _decryptedCiphertextCache.remove(k);
                          }
                        }
                        _decryptedContentCache[m.id] = plain;
                        _decryptedUpdatedAtCache[m.id] = m.updatedAt.toUtc();
                        _decryptedCiphertextCache[m.id] = m.content;
                      }
                      resolvedMsg = m.copyWith(content: plain);
                    } catch (e) {
                      // C22: catch luar room — error transient/lolos
                      // classifier tidak menjadi sentinel permanen.
                      return m.copyWith(
                        content:
                            DecryptFailureClassifier.sentinelForError(e),
                        isPermanentDecryptFailure:
                            DecryptFailureClassifier.isPermanentError(e),
                      );
                    }
                  }
                }
              }

              // Deteksi pesan sistem kontrol internal (SKDM atau Key Request) SETELAH dekripsi E2EE 1:1.
              // Payload kontrol internal TIDAK BOLEH pernah ditampilkan meskipun handler gagal/false (A2).
              if (SystemControlPayloadGuard.isSystemControlMessage(
                type: resolvedMsg.type,
                content: resolvedMsg.content,
                isControlEvent: resolvedMsg.isControlEvent,
              )) {
                var handled = false;
              var shouldHide =
                  resolvedMsg.senderId == userId ||
                    _processedControlMessageIds.contains(resolvedMsg.id);
                if (resolvedMsg.senderId != userId &&
                    !_processedControlMessageIds.contains(resolvedMsg.id)) {
                  try {
                    final outcome = await GroupKeyDistributionService.instance
                        .handleIncomingSystemControlMessageWithOutcome(
                      senderId: resolvedMsg.senderId,
                      currentUserId: userId,
                      rawContent: resolvedMsg.content,
                    );
                    if (outcome == SystemControlProcessOutcome.processed) {
                      handled = true;
                      shouldHide = true;
                      _processedControlMessageIds.add(resolvedMsg.id);
                    } else if (outcome ==
                        SystemControlProcessOutcome.permanentReject) {
                      shouldHide = true;
                      _processedControlMessageIds.add(resolvedMsg.id);
                    }
                  } catch (e) {
                    debugPrint(
                      '[ChatRepository] Gagal memproses kontrol (${resolvedMsg.id}): ${e.runtimeType}',
                    );
                  }
                }
                evictMessageLocally(roomId, resolvedMsg.id);
                if (shouldHide) {
                  unawaited(hideMessageForMe(resolvedMsg.id, roomId: roomId));
                }
                if (handled) {
                  for (final activeId in _activeRoomControllers.keys.toList()) {
                    if (activeId != roomId) {
                      unawaited(retryDecryptPendingGroupMessages(activeId));
                    }
                  }
                }
                return null;
              }

              return resolvedMsg;
          }

          final decryptedMsgs = isGroup
              ? await Future.wait(msgs.map(processSingleBatchMessage))
              : await decryptDirectBatchWithPostRetryForTest(
                  roomId: roomId,
                  messages: msgs,
                  currentUserId: userId,
                  processSingle: processSingleBatchMessage,
                );

          decryptSw.stop();
          final isStaleBatch =
              (_roomDecryptGeneration[roomId] ?? 0) != batchGen;
          final List<Message> toPersist = [];
          var poolChanged = false;
          for (final dm in decryptedMsgs) {
            if (dm == null) continue;
            final prev = messagePool[dm.id];
            if (isStaleBatch && prev != null) {
              // Batch pra-invalidasi tidak boleh menimpa plaintext valid atau
              // sentinel hasil generasi retry yang lebih baru.
              continue;
            }
            final resolution = resolvePoolMessageUpdate(
              incoming: dm,
              existing: prev,
              cachedPlaintext: _decryptedContentCache[dm.id],
            );
            if (resolution.shouldRemove) {
              if (messagePool.remove(dm.id) != null) {
                poolChanged = true;
              }
              continue;
            }
            final next = resolution.messageToStore;
            if (next != null) {
              if (resolution.shouldPersist && !isStaleBatch) {
                toPersist.add(next);
              }
              if (prev == null ||
                  !isMessagePersistenceEqual(prev, next) ||
                  prev.isSending != next.isSending ||
                  prev.isPermanentDecryptFailure !=
                      next.isPermanentDecryptFailure) {
                poolChanged = true;
              }
              messagePool[dm.id] = next;
            }
          }

          if (toPersist.isNotEmpty) {
            unawaited(
              LocalMessageDatabase.instance.saveMessagesBatch(toPersist),
            );
          }

          if (await _applyPendingV2ControlEventsToPool(
            roomId: roomId,
            pool: messagePool,
          )) {
            poolChanged = true;
          }

          if (!controller.isClosed && (!hasEmittedData || poolChanged)) {
            hasEmittedData = true;
            final sorted = messagePool.values.toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            controller.add(sorted);
          }
          batchSw.stop();
          if (batchSw.elapsedMilliseconds >= 250) {
            debugPrint(
              '[ChatTiming] room=$roomId count=${rawMsgs.length} '
              'decrypt=${decryptSw.elapsedMilliseconds}ms '
              'total=${batchSw.elapsedMilliseconds}ms',
            );
          }
        } finally {
          isProcessing = false;
          if (pendingBatch != null) {
            final nextBatch = pendingBatch!;
            pendingBatch = null;
            isProcessing = true;
            unawaited(processBatch(nextBatch));
          }
        }
      }

      late Future<void> Function() subscribe;
      late Future<bool> Function() fetchLatestViaRest;

      void handleStreamError(dynamic err) {
        if (controller.isClosed) return;

        // Debounce status reconnecting / offline (2.5s) agar fluktuasi mikro socket
        // tidak langsung memunculkan banner "Mode Offline" di layar obrolan pengguna.
        if (reconnectDebounceTimer == null ||
            !reconnectDebounceTimer!.isActive) {
          reconnectDebounceTimer = Timer(
            const Duration(milliseconds: 2500),
            () {
              if (!controller.isClosed) {
                onReconnectChange?.call(true);
              }
            },
          );
        }

        // Coba subscribe ulang dengan backoff + jaring pengaman HTTP REST
        if (retryAttempt < reconnectPolicy.maxAttempts) {
          retryAttempt++;
          if (!OptInDiagnosticsService.instance.isRoomExcluded(
            roomId,
            isGroup: _roomTypeCache[roomId] == 'group',
            isGuardianRoom: _roomTypeCache[roomId] == 'guardian',
          )) {
            final errStr = err.toString().toLowerCase();
            final event =
                (errStr.contains('timedout') || errStr.contains('timeout'))
                ? 'timeout'
                : 'error';
            OptInDiagnosticsService.instance.chatCollector.recordRealtimeEvent(
              channelType: 'room',
              event: event,
            );
          }
          unawaited(fetchLatestViaRest());
          final delay = reconnectPolicy.delayForAttempt(retryAttempt);
          retryTimer?.cancel();
          retryTimer = Timer(delay, () {
            if (!controller.isClosed) {
              if (!OptInDiagnosticsService.instance.isRoomExcluded(
                roomId,
                isGroup: _roomTypeCache[roomId] == 'group',
                isGuardianRoom: _roomTypeCache[roomId] == 'guardian',
              )) {
                OptInDiagnosticsService.instance.chatCollector
                    .recordRealtimeEvent(
                  channelType: 'room',
                  event: 'reconnect',
                );
              }
              subscribe();
            }
          });
        } else {
          // Jika data lokal sudah pernah dipancarkan ke controller,
          // JANGAN lemparkan controller.addError(err) karena akan merusak
          // tampilan obrolan lokal pengguna dan menggantinya dengan error screen.
          // Cukup pertahankan mode reconnecting/offline dan coba lagi berkala.
          if (hasEmittedData) {
            unawaited(fetchLatestViaRest());
            retryTimer?.cancel();
            retryTimer = Timer(const Duration(seconds: 15), () {
              if (!controller.isClosed) {
                subscribe();
              }
            });
          } else {
            // Penyelamatan REST terakhir sebelum menyerah melempar error ke UI:
            // sering kali WebSocket Realtime timeout sementara HTTP REST tetap bisa jalan.
            unawaited(() async {
              final ok = await fetchLatestViaRest();
              if (controller.isClosed) return;
              if (ok || hasEmittedData) {
                retryTimer?.cancel();
                retryTimer = Timer(const Duration(seconds: 15), () {
                  if (!controller.isClosed) {
                    subscribe();
                  }
                });
              } else {
                reconnectDebounceTimer?.cancel();
                onReconnectChange?.call(false);
                controller.addError(err);
              }
            }());
          }
        }
      }

      subscribe = () async {
        // Cancel subscription lama sebelum subscribe ulang
        await streamSubscription?.cancel();
        streamSubscription = null;

        try {
          // P1: Local-First Active Window — batasi stream ke 100 pesan terbaru
          // agar Supabase Realtime tidak mengirim ribuan baris data pada setiap mutasi
          streamSubscription = _supabaseService.client
              .from('messages')
              .stream(primaryKey: ['id'])
              .eq('room_id', roomId)
              .order('created_at', ascending: false)
              .limit(100)
              .listen(
                (maps) {
                  reconnectDebounceTimer?.cancel();
                  if (retryAttempt > 0) {
                    retryAttempt = 0;
                  }
                  onReconnectChange?.call(false);
                  if (isProcessing) {
                    pendingBatch = maps;
                    return;
                  }
                  isProcessing = true;
                  processBatch(maps);
                },
                onError: (err) {
                  handleStreamError(err);
                },
              );
        } catch (e) {
          handleStreamError(e);
        }
      };

      Future<List<Map<String, dynamic>>?> fetchRawLatestRows() async {
        if (controller.isClosed || LocalMessageDatabase.instance.isDecoy) {
          return null;
        }
        try {
          final rows = await _supabaseService.client
              .from('messages')
              .select()
              .eq('room_id', roomId)
              .order('created_at', ascending: false)
              .limit(100)
              .timeout(const Duration(seconds: 8));
          if (controller.isClosed) return null;
          return List<Map<String, dynamic>>.from(rows);
        } catch (_) {
          return null;
        }
      }

      fetchLatestViaRest = () async {
        final maps = await fetchRawLatestRows();
        if (maps == null || controller.isClosed) return false;
        if (isProcessing) {
          pendingBatch = maps;
          return true;
        }
        isProcessing = true;
        await processBatch(maps);
        return true;
      };

      Future<bool> loadMetadataAndApplyFilters() async {
        bool participantQueryOk = false;
        bool hiddenQueryOk = false;
        Map<String, dynamic>? participantRow;
        List<dynamic>? hiddenRows;

        await Future.wait([
          () async {
            try {
              participantRow = await _supabaseService.client
                  .from('room_participants')
                  .select('history_cleared_at')
                  .eq('room_id', roomId)
                  .eq('profile_id', userId)
                  .maybeSingle()
                  .timeout(const Duration(milliseconds: 2500));
              participantQueryOk = true;
            } catch (_) {}
          }(),
          () async {
            try {
              hiddenRows = await _supabaseService.client
                  .from('hidden_messages')
                  .select('message_id')
                  .eq('profile_id', userId)
                  .timeout(const Duration(milliseconds: 2500));
              hiddenQueryOk = true;
            } catch (_) {}
          }(),
        ]);

        if (controller.isClosed) return false;

        if (participantQueryOk) {
          final parsed = parseHistoryClearedAt(
            participantRow?['history_cleared_at'],
          );
          historyClearedAt = parsed;
          _lastKnownHistoryClearedAt[roomId] = parsed;
          unawaited(
            LocalMessageDatabase.instance.saveRoomHistoryClearedMeta(
              roomId,
              parsed,
            ),
          );
          _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
        } else if (_lastKnownHistoryClearedAt.containsKey(roomId)) {
          historyClearedAt = _lastKnownHistoryClearedAt[roomId];
          _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
        } else {
          // Fail-closed: bedakan "metadata gagal/belum diketahui" dari "tanpa batas".
          _roomMetadataStatus[roomId] =
              _RoomHistoryMetadataStatus.failedUnknown;
          return false;
        }

        if (hiddenQueryOk && hiddenRows != null) {
          final nextHidden = <String>{};
          for (final row in hiddenRows!) {
            if (row is Map<String, dynamic> && row['message_id'] is String) {
              nextHidden.add(row['message_id'] as String);
            }
          }
          hiddenMsgIds = nextHidden;
        }

        _roomHistoryClearedAt[roomId] = historyClearedAt;
        _roomHiddenMessageIds[roomId] = hiddenMsgIds;

        if (historyClearedAt != null || hiddenMsgIds.isNotEmpty) {
          final ids = messagePool.keys.toList();
          bool mutated = false;
          for (final id in ids) {
            final m = messagePool[id];
            if (m == null) continue;
            final isCleared = !isAllowedByHistoryClearedAt(
              m.createdAt,
              historyClearedAt,
            );
            final isHidden = hiddenMsgIds.contains(id);
            if (isCleared || isHidden) {
              messagePool.remove(id);
              _decryptedContentCache.remove(id);
              mutated = true;
            }
          }
          if (mutated && !controller.isClosed) {
            final sorted = messagePool.values.toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            controller.add(sorted);
          }
        }

        final buffered = _pendingIngestedByRoom.remove(roomId);
        if (buffered != null && buffered.isNotEmpty && !controller.isClosed) {
          for (final msg in buffered) {
            if (hiddenMsgIds.contains(msg.id)) continue;
            ingestIncomingMessage(msg);
          }
        }

        return true;
      }

      bool metadataInitialComplete = false;
      bool pendingSyncRequested = false;
      bool pendingSyncForceResubscribe = false;

      Future<void> runSync({bool forceResubscribe = false}) async {
        if (controller.isClosed || LocalMessageDatabase.instance.isDecoy)
          return;
        if (!metadataInitialComplete) {
          pendingSyncRequested = true;
          if (forceResubscribe) {
            pendingSyncForceResubscribe = true;
          }
          return;
        }
        if (_roomMetadataStatus[roomId] != _RoomHistoryMetadataStatus.known) {
          final metaOk = await loadMetadataAndApplyFilters();
          if (!metaOk || controller.isClosed) return;
        }
        await emitLocalCache(
          historyCleared: historyClearedAt,
          hiddenIds: hiddenMsgIds,
        );
        await fetchLatestViaRest();
        if (forceResubscribe ||
            streamSubscription == null ||
            (retryTimer?.isActive ?? false)) {
          retryTimer?.cancel();
          retryAttempt = 0;
          if (!controller.isClosed) {
            await subscribe();
          }
        }
      }

      _activeRoomSyncCallbacks[roomId] = runSync;

      // 1. Jika metadata filter room sudah pernah diketahui di RAM/SQLite (termasuk
      //    nilai known-null "tanpa batas"), pancarkan cache lokal tersaring seketika.
      //    Room yang belum pernah diketahui tetap 100% fail-closed (menunggu server).
      bool hasKnownPersistedMeta = _lastKnownHistoryClearedAt.containsKey(
        roomId,
      );
      if (!hasKnownPersistedMeta) {
        final persisted = await LocalMessageDatabase.instance
            .getRoomHistoryClearedMeta(roomId);
        if (persisted.isKnown) {
          hasKnownPersistedMeta = true;
          historyClearedAt = persisted.historyClearedAt;
          _lastKnownHistoryClearedAt[roomId] = persisted.historyClearedAt;
        }
      } else {
        historyClearedAt = _lastKnownHistoryClearedAt[roomId];
      }
      if (controller.isClosed) return;

      if (hasKnownPersistedMeta) {
        await emitLocalCache(
          historyCleared: historyClearedAt,
          hiddenIds: hiddenMsgIds,
        );
        if (controller.isClosed) return;
      }

      // 2. Untuk room yang metadata-nya sudah diketahui (termasuk known-null),
      //    jalankan fetch metadata filter dan fetch REST mentah secara PARALEL
      //    (memotong 1 round-trip jaringan) sambil tetap menahan processBatch
      //    sampai gerbang metadata selesai.
      //    Untuk room yang belum pernah diketahui (hasKnownPersistedMeta == false),
      //    pertahankan kontrak fail-closed ketat: jangan fetch/emit sebelum
      //    metadata server terkonfirmasi.
      final metaFuture = loadMetadataAndApplyFilters();
      final Future<List<Map<String, dynamic>>?>? restRowsFuture =
          hasKnownPersistedMeta ? fetchRawLatestRows() : null;
      final metaOk = await metaFuture;
      metadataInitialComplete = true;
      if (controller.isClosed) return;

      if (metaOk) {
        if (!hasKnownPersistedMeta) {
          await emitLocalCache(
            historyCleared: historyClearedAt,
            hiddenIds: hiddenMsgIds,
          );
          if (controller.isClosed) return;
        }

        // 3. Proses hasil REST paralel (atau mulai REST baru untuk room yang baru known)
        //    & pasang Realtime stream.
        if (restRowsFuture != null) {
          unawaited(() async {
            final initialRows = await restRowsFuture;
            if (controller.isClosed) return;
            if (initialRows != null) {
              if (isProcessing) {
                pendingBatch = initialRows;
                return;
              }
              isProcessing = true;
              await processBatch(initialRows);
            } else {
              await fetchLatestViaRest();
            }
          }());
        } else {
          unawaited(fetchLatestViaRest());
        }
        await subscribe();
      } else if (restRowsFuture != null) {
        unawaited(restRowsFuture.catchError((_) => null));
      }

      if (pendingSyncRequested && !controller.isClosed) {
        final force = pendingSyncForceResubscribe;
        pendingSyncRequested = false;
        pendingSyncForceResubscribe = false;
        unawaited(runSync(forceResubscribe: force));
      }

      // Jaring pengaman silent WebSocket untuk ruang aktif yang sedang terbuka.
      adaptivePollTimer = Timer.periodic(const Duration(seconds: 12), (_) {
        if (controller.isClosed ||
            isProcessing ||
            LocalMessageDatabase.instance.isDecoy) {
          return;
        }
        if (_roomMetadataStatus[roomId] != _RoomHistoryMetadataStatus.known) {
          unawaited(runSync(forceResubscribe: true));
          return;
        }
        unawaited(fetchLatestViaRest());
      });
    }

    controller.onCancel = () {
      adaptivePollTimer?.cancel();
      reconnectDebounceTimer?.cancel();
      retryTimer?.cancel();
      streamSubscription?.cancel();
      if (_activeRoomControllers[roomId] == controller) {
        _activeRoomControllers.remove(roomId);
        _activeRoomMessagePools.remove(roomId);
        _recentlyIngestedAtByRoom.remove(roomId);
        _activeRoomSyncCallbacks.remove(roomId);
        _inFlightRoomSyncs.remove(roomId);
        _roomHasMoreOlderMessages.remove(roomId);
        _roomLoadingOlderMessages.remove(roomId);
        _roomOldestCursor.remove(roomId);
        _roomHistoryClearedAt.remove(roomId);
        _roomMetadataStatus.remove(roomId);
        _pendingIngestedByRoom.remove(roomId);
        _roomHiddenMessageIds.remove(roomId);
      }
    };

    initStream();
    return controller.stream;
  }

  /// Memastikan satu pesan tertentu (misalnya pesan yang dibalas atau hasil pencarian)
  /// termuat ke dalam memory pool obrolan aktif dan dipancarkan ke ListView.
  Future<Message?> ensureMessageLoaded(String roomId, String messageId) async {
    DateTime? historyCleared =
        _roomHistoryClearedAt[roomId] ?? _lastKnownHistoryClearedAt[roomId];
    var historyMetaKnown =
        _roomMetadataStatus[roomId] == _RoomHistoryMetadataStatus.known;
    final hiddenIds = _roomHiddenMessageIds[roomId];
    if (hiddenIds != null && hiddenIds.contains(messageId)) {
      return null;
    }

    if (!_roomHistoryClearedAt.containsKey(roomId) &&
        !LocalMessageDatabase.instance.isDecoy) {
      final userId = _supabaseService.currentUserId;
      if (userId != null) {
        try {
          final participantRow = await _supabaseService.client
              .from('room_participants')
              .select('history_cleared_at')
              .eq('room_id', roomId)
              .eq('profile_id', userId)
              .maybeSingle()
              .timeout(const Duration(milliseconds: 2500));
          final parsed = parseHistoryClearedAt(
            participantRow?['history_cleared_at'],
          );
          if (participantRow == null ||
              (participantRow['history_cleared_at'] != null &&
                  parsed == null)) {
            throw StateError('Metadata cutoff tidak diketahui');
          }
          historyMetaKnown = true;
          _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
          historyCleared = parsed;
          _roomHistoryClearedAt[roomId] = parsed;
          _lastKnownHistoryClearedAt[roomId] = parsed;
          unawaited(
            LocalMessageDatabase.instance.saveRoomHistoryClearedMeta(
              roomId,
              parsed,
            ),
          );
        } catch (_) {
          // C29: Fallback ke metadata cutoff lokal bila server tidak terjangkau.
          try {
            final meta = await LocalMessageDatabase.instance
                .getRoomHistoryClearedMeta(roomId);
            if (meta.isKnown) {
              historyMetaKnown = true;
              historyCleared = meta.historyClearedAt;
              _lastKnownHistoryClearedAt[roomId] = meta.historyClearedAt;
            }
          } catch (_) {}
        }
      }
    }

    if (!historyMetaKnown && !LocalMessageDatabase.instance.isDecoy) {
      // C29: metadata cutoff tak diketahui -> jangan muat pesan apa pun.
      return null;
    }

    final activePool = _activeRoomMessagePools[roomId];
    if (activePool != null && activePool.containsKey(messageId)) {
      final existing = activePool[messageId]!;
      if (existing.isSilentDeleted ||
          !isAllowedByHistoryClearedAt(existing.createdAt, historyCleared)) {
        activePool.remove(messageId);
        return null;
      }
      return existing;
    }

    // 0. Jika pesan lama berada di halaman pagination sebelumnya, muat halaman-halaman antara
    if (activePool != null) {
      while (!activePool.containsKey(messageId) &&
          hasMoreOlderMessages(roomId)) {
        final fetchedOrAdded = await loadOlderMessages(
          roomId,
          pageSize: ChatRepository.defaultRoomPageSize,
        );
        if (fetchedOrAdded <= 0) break;
      }
      if (activePool.containsKey(messageId)) {
        final existing = activePool[messageId]!;
        if (existing.isSilentDeleted ||
            !isAllowedByHistoryClearedAt(existing.createdAt, historyCleared)) {
          activePool.remove(messageId);
          return null;
        }
        return existing;
      }
    }

    // 1. Coba baca dari database SQLite lokal
    Message? resolvedMsg = await LocalMessageDatabase.instance.getMessage(
      messageId,
    );
    if (resolvedMsg != null &&
        (resolvedMsg.isSilentDeleted ||
            !isAllowedByHistoryClearedAt(
              resolvedMsg.createdAt,
              historyCleared,
            ))) {
      return null;
    }
    if (resolvedMsg != null &&
        SystemControlPayloadGuard.isSystemControlMessage(
          type: resolvedMsg.type,
          content: resolvedMsg.content,
          isControlEvent: resolvedMsg.isControlEvent,
        )) {
      evictMessageLocally(roomId, resolvedMsg.id);
      return null;
    }

    // 2. Jika tidak ada di lokal dan bukan mode Decoy, coba ambil dari Supabase
    if (resolvedMsg == null && !LocalMessageDatabase.instance.isDecoy) {
      try {
        final row = await _supabaseService.client
            .from('messages')
            .select()
            .eq('id', messageId)
            .maybeSingle();
        if (row != null) {
          final raw = Message.fromJson(row);
          if (raw.isSilentDeleted ||
              !isAllowedByHistoryClearedAt(raw.createdAt, historyCleared) ||
              (hiddenIds != null && hiddenIds.contains(raw.id))) {
            return null;
          }
          if (raw.isControlEvent &&
              (!raw.isEncrypted || raw.content.isEmpty || raw.isDeleted)) {
            unawaited(
              GroupKeyDistributionService.instance.markControlMessagesTerminal([
                raw.id,
              ]),
            );
            unawaited(hideMessageForMe(raw.id, roomId: roomId));
            return null;
          }
          if (raw.isEncrypted && raw.content.isNotEmpty && !raw.isDeleted) {
            try {
              final isGroup = await isGroupRoom(roomId);
              if (isGroup && raw.isControlEvent) {
                unawaited(
                  GroupKeyDistributionService.instance
                      .markControlMessagesTerminal([raw.id]),
                );
                unawaited(hideMessageForMe(raw.id, roomId: roomId));
                return null;
              }
              String plain;
              bool isPermanentFailure = false;
              if (isGroup) {
                plain = await decryptGroupMessageOnce(roomId: roomId, msg: raw);
              } else {
                final res = await decryptAndHandleDirectMessage(
                  roomId: roomId,
                  msg: raw,
                );
                if (res.isControl || raw.isControlEvent) {
                  return null;
                }
                plain = res.content;
                isPermanentFailure = res.isPermanentDecryptFailure;
              }
              if (SystemControlPayloadGuard.isSystemControlMessage(
                type: raw.type,
                content: plain,
                isControlEvent: raw.isControlEvent,
              )) {
                evictMessageLocally(roomId, raw.id);
                return null;
              }
              if (E2eeService.isUndecryptable(plain) ||
                  GroupE2eeService.isUndecryptable(plain)) {
                resolvedMsg = raw.copyWith(
                  content: isGroup
                      ? GroupE2eeService.undecryptableSentinel
                      : E2eeService.undecryptableSentinel,
                  isPermanentDecryptFailure: isPermanentFailure,
                );
              } else {
                _decryptedContentCache[raw.id] = plain;
                resolvedMsg = raw.copyWith(
                  content: plain,
                  isPermanentDecryptFailure: false,
                );
              }
            } on GroupE2eeSignatureException {
              _handleGroupSignatureFailure(
                roomId: roomId,
                currentUserId: currentUserId,
                senderId: raw.senderId,
                rawEnvelopeJson: raw.content,
              );
              resolvedMsg = raw.copyWith(
                content: GroupE2eeService.pendingKeySentinel,
                isPermanentDecryptFailure: false,
              );
            } on SenderKeyStorageException {
              // C22/R8: transient storage = pending grup, bukan undecryptable.
              resolvedMsg = raw.copyWith(
                content: GroupE2eeService.pendingKeySentinel,
                isPermanentDecryptFailure: false,
              );
            } on TimeoutException {
              resolvedMsg = raw.copyWith(
                content: GroupMessageEnvelope.tryParse(raw.content) != null
                    ? GroupE2eeService.pendingKeySentinel
                    : E2eeService.undecryptableSentinel,
                isPermanentDecryptFailure: false,
              );
            } on GroupE2eeMissingSenderStateException {
              resolvedMsg = raw.copyWith(
                content: GroupE2eeService.pendingKeySentinel,
                isPermanentDecryptFailure: false,
              );
            } catch (e) {
              // C22 classifier bersama: error generik = pending transient,
              // bukan undecryptable (grup maupun 1:1).
              resolvedMsg = raw.copyWith(
                content: DecryptFailureClassifier.sentinelFor(
                  DecryptFailureClassifier.classify(e),
                ),
                isPermanentDecryptFailure: false,
              );
            }
          } else {
            if (SystemControlPayloadGuard.isSystemControlMessage(
              type: raw.type,
              content: raw.content,
              isControlEvent: raw.isControlEvent,
            )) {
              evictMessageLocally(roomId, raw.id);
              return null;
            }
            resolvedMsg = raw;
          }
          if (!E2eeService.isUndecryptable(resolvedMsg.content) &&
              !GroupE2eeService.isUndecryptable(resolvedMsg.content)) {
            unawaited(LocalMessageDatabase.instance.saveMessage(resolvedMsg));
          } else if (!resolvedMsg.isPermanentDecryptFailure) {
            unawaited(syncRoomMessagesNow(roomId));
          }
        }
      } catch (_) {}
    }

    // 3. Masukkan ke pool aktif dan pancarkan pembaruan ke stream controller
    // (sentinel 1:1 / grup tetap dikembalikan & masuk pool tanpa menimpa plaintext valid).
    if (resolvedMsg != null) {
      if (resolvedMsg.isSilentDeleted ||
          !isAllowedByHistoryClearedAt(resolvedMsg.createdAt, historyCleared) ||
          (hiddenIds != null && hiddenIds.contains(resolvedMsg.id))) {
        activePool?.remove(resolvedMsg.id);
        return null;
      }
      if (activePool != null) {
        final resolution = resolvePoolMessageUpdate(
          incoming: resolvedMsg,
          existing: activePool[resolvedMsg.id],
          cachedPlaintext: _decryptedContentCache[resolvedMsg.id],
        );
        final next = resolution.messageToStore ?? activePool[resolvedMsg.id];
        if (next != null) {
          activePool[resolvedMsg.id] = next;
          resolvedMsg = next;
          final activeCtrl = _activeRoomControllers[roomId];
          if (activeCtrl != null && !activeCtrl.isClosed) {
            final sorted = activePool.values.toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            activeCtrl.add(sorted);
          }
        }
      }
    }

    return resolvedMsg;
  }

  // Send message
  Future<Message> sendMessage(
    String roomId,
    String content, {
    String? mediaUrl,
    MessageType type = MessageType.text,
    bool isViewOnce = false,
    String? replyToId,
    DateTime? autoDeleteAt,
    bool isGroup = false,
    bool isForwarded = false,
  }) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final isInternalControlPayload =
        SystemControlPayloadGuard.isSystemControlMessage(
      type: type,
      content: content,
    );

    // Zero-Leak Decoy: Simpan pesan hanya di database lokal decoy tanpa kirim ke Supabase
    if (LocalMessageDatabase.instance.isDecoy) {
      final now = DateTime.now();
      final decoyMsg = Message(
        id: 'msg_decoy_${now.millisecondsSinceEpoch}',
        roomId: roomId,
        senderId: userId,
        content: content,
        mediaUrl: mediaUrl,
        type: type,
        isViewOnce: isViewOnce,
        isForwarded: isForwarded,
        isControlEvent: isInternalControlPayload,
        createdAt: now,
        updatedAt: now,
      );
      // A6: Payload kontrol internal tidak boleh disimpan atau dipancarkan ke UI decoy.
      if (isInternalControlPayload) {
        return decoyMsg;
      }
      unawaited(LocalMessageDatabase.instance.saveMessage(decoyMsg));

      final activePool = _activeRoomMessagePools[roomId];
      final activeCtrl = _activeRoomControllers[roomId];
      if (activePool != null) {
        activePool[decoyMsg.id] = decoyMsg;
        if (activeCtrl != null && !activeCtrl.isClosed) {
          final sorted = activePool.values.toList()
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
          activeCtrl.add(sorted);
        }
      }
      return decoyMsg;
    }

    // Enkripsi E2EE wajib untuk seluruh obrolan 1:1 (Fail-Closed Murni) dan Grup E2EE v1.
    // Resolusi otomatis isGroup dari room_type agar pemanggil tidak mungkin salah jalur.
    final sendSw = Stopwatch()..start();
    var activeStage = 'encrypt';
    String? resolvedPeerId;
    final effectiveIsGroup = isGroup || await isGroupRoom(roomId);
    final isInternalControl = !effectiveIsGroup && isInternalControlPayload;
    final isGuardianRoom = _roomTypeCache[roomId] == 'guardian';
    var finalContent = content;
    var isEncrypted = false;
    var messageEncryptionVersion = 0;
    final Message sentMsg;
    try {
    if (content.isNotEmpty && !effectiveIsGroup) {
      var usedV2 = false;
      // W-1 + C10: Revalidasi versi room sebelum kirim (fail-closed);
      // cache basi/error tidak boleh menurunkan room v2 ke jalur v1.
      var roomVer = await getRoomEncryptionVersionFresh(
        roomId,
        forceRefresh: true,
        failClosed: true,
      );
      final peerId = await _resolveDirectPeerId(roomId, userId);
      resolvedPeerId = peerId;

      // A1: Auto-upgrade room 1:1 ke v2 HANYA untuk pesan pengguna non-kontrol.
      if (!isInternalControl &&
          ProtocolV2Service.instance.isEnabled &&
          ProtocolV2Service.instance.isEngineReadyFor(userId) &&
          roomVer < 2 &&
          peerId != null &&
          peerId != userId) {
        final upgraded = await upgradeDirectRoomToV2IfCapable(
          roomId: roomId,
          peerUserId: peerId,
        );
        if (upgraded) roomVer = 2;
      }

      if (roomVer >= 2) {
        // C7 / R2: Jika flag aktif dan engine belum siap, coba bootstrap single-flight
        // terbatas sebelum menolak (tetap 0 INSERT, tanpa downgrade v1).
        var bootstrapTimedOut = false;
        if (peerId != null) {
          bootstrapTimedOut = await _bootstrapV2BeforeSend(userId);
        }
        // W-1: Room sudah v2 — blokir fallback diam-diam ke v1 (0 INSERT).
        if (!ProtocolV2Service.instance.isEnabled ||
            !ProtocolV2Service.instance.isEngineReadyFor(userId) ||
            peerId == null) {
          final blockReason = peerId == null &&
                  ProtocolV2Service.instance.isEnabled
              ? ProtocolV2SendBlockReason.peerNotFound
              : _v2SendBlockReason(timedOut: bootstrapTimedOut);
          throw ProtocolV2DowngradeBlockedException(
            roomId: roomId,
            peerUserId: peerId,
            reason: blockReason,
            message:
                'Room sudah Protokol v2; downgrade diam-diam ke v1 diblokir.',
          );
        }
        if (peerId == userId) {
          final blob = await ProtocolV2Service.instance.sealSelfMessage(
            roomId: roomId,
            plaintext: utf8.encode(content),
          );
          finalContent =
              '${ProtocolV2Service.selfMessagePrefix}${base64Encode(blob)}';
          isEncrypted = true;
          messageEncryptionVersion = 2;
          usedV2 = true;
        } else {
            final coordinator =
                protocolV2CoordinatorOverrideForTest ??
              ProtocolV2DecryptionCoordinator.instance;
          finalContent = await coordinator.runPeerSerialized(
            peerUserId: peerId,
            action: () async {
              try {
                return await encryptDirectV2OrRejectDowngrade(
                  roomId: roomId,
                  peerUserId: peerId,
                  plaintext: utf8.encode(content),
                  knownRoomEncryptionVersion: roomVer,
                );
              } on ProtocolV2IdentityFreezeException {
                rethrow;
              } on ProtocolV2PendingApprovalException {
                rethrow;
              } on ProtocolV2SessionMissingException {
                // W-3: Retry ensurePeerSession maksimal 1x HANYA untuk sesi belum ada.
                await ProtocolV2Service.instance.ensurePeerSession(
                  peerUserId: peerId,
                );
                try {
                  return await encryptDirectV2OrRejectDowngrade(
                    roomId: roomId,
                    peerUserId: peerId,
                    plaintext: utf8.encode(content),
                    knownRoomEncryptionVersion: roomVer,
                  );
                } on ProtocolV2IdentityFreezeException {
                  rethrow;
                } on ProtocolV2PendingApprovalException {
                  rethrow;
                } catch (retryErr) {
                  throw ProtocolV2DowngradeBlockedException(
                    roomId: roomId,
                    peerUserId: peerId,
                    reason: ProtocolV2SendBlockReason.encryptFailed,
                    message:
                        'Enkripsi Protokol v2 gagal setelah inisialisasi sesi; downgrade ke v1 diblokir.',
                  );
                }
              }
            },
          );
          isEncrypted = true;
          messageEncryptionVersion = 2;
          usedV2 = true;
        }
      }

      if (!usedV2) {
        String? envelope;
        try {
            envelope = await E2eeService.instance.encryptForRoom(
              roomId,
              content,
            );
        } on E2eeUnavailableException catch (e) {
          throw Exception(
            'Gagal mengenkripsi pesan, pesan tidak dikirim. Coba lagi. ($e)',
          );
        }
        if (envelope == null) {
            throw Exception('Kunci penerima belum aktif. Pesan ditahan.');
        }
        finalContent = envelope;
        isEncrypted = true;
      }
    } else if (effectiveIsGroup) {
      // C11 / R4: Revalidasi versi grup (termasuk media-only) sebelum enkripsi/INSERT.
      final encVersion = await getRoomEncryptionVersionFresh(
        roomId,
        forceRefresh: true,
        failClosed: true,
      );
      if (encVersion >= 2) {
        throw ProtocolV2DowngradeBlockedException(
          roomId: roomId,
          reason: ProtocolV2SendBlockReason.groupV2Unsupported,
          message:
              'Grup ini masih berstatus Protokol v2 yang belum didukung. Pengiriman ditahan.',
        );
      }
      if (content.isNotEmpty && encVersion >= 1) {
        try {
          // C4: Ikat shrink-check, rotasi berkala, ensure-distribusi, dan enkripsi
          // dalam satu serialisasi grup agar rotasi/shrink konkuren tidak menyela.
          final groupEnvelope = await GroupKeyDistributionService.instance
              .runSenderKeyGroupSerialized(roomId, () async {
            // KG-02: Pastikan penyusutan keanggotaan grup terdeteksi sebelum enkripsi pesan
            await _checkGroupShrinkIfDue(roomId, userId);

            // Pemicu rotasi berkala (Temuan 3, Brief §4.4, D3: 5.000 pesan atau 30 hari)
            final ourRecord = await GroupE2eeService.instance
                .getOrGenerateOurSenderKey(roomId);
            if (GroupE2eeService.needsKeyRotation(ourRecord)) {
              final membersResp = await _supabaseService.client
                  .from('room_participants')
                  .select('profile_id')
                  .eq('room_id', roomId)
                  .isFilter('deleted_at', null);
              final memberIds = (membersResp as List)
                  .map((r) => r['profile_id'] as String)
                  .toList();
              await GroupKeyDistributionService.instance
                  .rotateAndDistributeSenderKey(
                groupId: roomId,
                currentUserId: userId,
                memberUserIds: memberIds,
              );
            }

            // Wajib distribusikan sender key SEBELUM enkripsi pesan grup pertama
            // untuk keyId aktif agar SKDM membawa counter sebelum pesan dienkripsi.
                  await _ensureSenderKeyDistributedToGroupMembers(
                    roomId,
                    userId,
                  );

            return GroupE2eeService.instance.encryptGroupMessage(
              groupId: roomId,
              senderId: userId,
              plaintext: content,
            );
          });
          finalContent = groupEnvelope.toJsonString();
          isEncrypted = true;
        } on GroupSenderKeyDistributionException {
          rethrow;
        } on ProtocolV2DowngradeBlockedException {
          rethrow;
        } catch (e) {
            throw Exception('Gagal mengenkripsi pesan grup (Sender Keys): $e');
        }
      }
    }

    final data = {
      'room_id': roomId,
      'sender_id': userId,
      'content': finalContent,
      'media_url': mediaUrl,
      'msg_type': type.name,
      'is_view_once': isViewOnce,
      'reply_to_id': replyToId,
      'auto_delete_at': autoDeleteAt?.toUtc().toIso8601String(),
      'is_encrypted': isEncrypted,
      if (messageEncryptionVersion >= 2)
        'encryption_version': messageEncryptionVersion,
      if (isInternalControl) 'is_control_event': true,
      'is_forwarded': isForwarded,
    };

    activeStage = 'insert';
    final response = await _supabaseService.client
        .from('messages')
        .insert(data)
        .select()
        .single();

    sentMsg = Message.fromJson(response);
    OptInDiagnosticsService.instance.chatCollector.recordSend(
      isGroup: effectiveIsGroup,
      encryptionVersion: messageEncryptionVersion > 0
          ? messageEncryptionVersion
          : (isEncrypted ? 1 : 0),
      type: type,
      success: true,
      isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(
        roomId,
        peerUserId: resolvedPeerId,
        isGroup: effectiveIsGroup,
        isGuardianRoom: isGuardianRoom,
      ),
      isViewOnce: isViewOnce,
      isControlEvent: isInternalControl || isInternalControlPayload,
      latencyMs: sendSw.elapsedMilliseconds,
    );
    } catch (e) {
      OptInDiagnosticsService.instance.chatCollector.recordSend(
        isGroup: effectiveIsGroup,
        encryptionVersion: messageEncryptionVersion > 0
            ? messageEncryptionVersion
            : (isEncrypted ? 1 : 0),
        type: type,
        success: false,
        isExcludedRoom: OptInDiagnosticsService.instance.isRoomExcluded(
          roomId,
          peerUserId: resolvedPeerId,
          isGroup: effectiveIsGroup,
          isGuardianRoom: isGuardianRoom,
        ),
        isViewOnce: isViewOnce,
        isControlEvent: isInternalControl || isInternalControlPayload,
        failStage: OptInDiagnosticsService.classifySendFailureStage(
          e,
          activeStage: activeStage,
        ),
        latencyMs: sendSw.elapsedMilliseconds,
      );
      rethrow;
    }
    final plaintextMsg = sentMsg.copyWith(
      content: content,
      isControlEvent: sentMsg.isControlEvent || isInternalControl,
    );
    if (isInternalControl) {
      if (SystemControlPayloadGuard.isInternalControlPayload(content)) {
        try {
          final decoded = jsonDecode(content);
          if (decoded is Map && decoded['type'] == 'group_skdm') {
            final payload = decoded['payload'];
            final gid = payload is Map ? payload['group_id']?.toString() : null;
            if (gid != null && gid.isNotEmpty) {
              try {
                await LocalMessageDatabase.instance
                    .saveOutboundControlResendMeta(
                      controlMsgId: sentMsg.id,
                      roomId: roomId,
                      kind: 'skdm',
                      targetId: gid,
                      payloadJson: null,
                    );
              } catch (e) {
                debugPrint(
                  '[ChatRepository] Gagal menyimpan meta kirim ulang SKDM: $e',
                );
              }
            }
          }
        } catch (_) {}
      }
      unawaited(hideMessageForMe(sentMsg.id, roomId: roomId));
      return plaintextMsg;
    }

    _decryptedContentCache[sentMsg.id] = content;
    _decryptedUpdatedAtCache[sentMsg.id] = sentMsg.updatedAt.toUtc();
    _decryptedCiphertextCache[sentMsg.id] = sentMsg.content;
    _recentlyIngestedAtByRoom.putIfAbsent(roomId, () => {})[sentMsg.id] =
        DateTime.now().toUtc();
    unawaited(LocalMessageDatabase.instance.saveMessage(plaintextMsg));

    // 0ms Instant Local Emit: mutasi RAM dan pancarkan ke UI stream seketika
    final activePool = _activeRoomMessagePools[roomId];
    final activeCtrl = _activeRoomControllers[roomId];
    if (activePool != null) {
      activePool[sentMsg.id] = plaintextMsg;
      if (activeCtrl != null && !activeCtrl.isClosed) {
        final sorted = activePool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        activeCtrl.add(sorted);
      }
    }

    return plaintextMsg;
  }

  /// Menandai pesan media sekali lihat (View Once) sebagai sudah dibuka di database Supabase
  Future<void> markViewOnceOpened(String messageId) async {
    unawaited(BubbleMediaHelper.shredDecryptedCacheForMessage(messageId));
    try {
      await _supabaseService.client.rpc(
        'mark_view_once_opened',
        params: {'target_message_id': messageId},
      );
    } catch (e) {
      // Log error — jika gagal, pesan view-once mungkin bisa dibuka berkali-kali
      debugPrint('[ChatRepository] markViewOnceOpened gagal: $e');
    }
  }

  bool _isDeleteGuardRejection(Object error) {
    final msg = error.toString();
    return msg.contains('LEGAL_HOLD_BLOCKED') ||
        msg.contains('Not authorized') ||
        msg.contains('Only sender can delete') ||
        msg.contains('Not authenticated');
  }

  void _evictDeletedMessageLocally(String messageId, String? roomId) {
    if (roomId != null) {
      evictMessageLocally(roomId, messageId);
    } else {
      _decryptedContentCache.remove(messageId);
      unawaited(LocalMessageDatabase.instance.deleteMessage(messageId));
      unawaited(BubbleMediaHelper.shredDecryptedCacheForMessage(messageId));
    }
  }

  Future<void> _deleteStorageMediaByUrl(String publicUrl) async {
    final trimmed = publicUrl.trim();
    if (trimmed.isEmpty) return;
    try {
      final override = _deleteMediaByUrlOverride;
      if (override != null) {
        await override(trimmed);
        return;
      }
      await MediaUploadService(
        _supabaseService.client,
      ).deleteMediaByUrl(trimmed);
    } catch (_) {
      // Fail-safe: kolom media_url sudah di-NULL-kan oleh RPC sehingga
      // pembersih orphan di storage tetap akan menyapu berkas bila jaringan gagal.
    }
  }

  // Penghapusan lanjutan: silent delete jika belum dibaca di chat umum, atau tombstone.
  // Pada room non-Guardian, mengembalikan media_url aman-hapus agar berkas Storage
  // langsung dihapus tanpa menunggu retensi TTL 7 hari.
  Future<void> deleteMessageForEveryone(
    String messageId, {
    String? roomId,
  }) async {
    try {
      final purgeableMediaUrl = await _supabaseService.client.rpc(
        'delete_message_for_everyone_with_media',
        params: {'msg_uuid': messageId},
      );
      _evictDeletedMessageLocally(messageId, roomId);
      if (purgeableMediaUrl is String && purgeableMediaUrl.trim().isNotEmpty) {
        await _deleteStorageMediaByUrl(purgeableMediaUrl);
      }
      return;
    } catch (e) {
      if (_isDeleteGuardRejection(e)) rethrow;
    }

    try {
      // Fallback jika migrasi 124 belum dijalankan, coba RPC delete_message_for_everyone
      await _supabaseService.client.rpc(
        'delete_message_for_everyone',
        params: {'msg_uuid': messageId},
      );
      _evictDeletedMessageLocally(messageId, roomId);
      return;
    } catch (e) {
      if (_isDeleteGuardRejection(e)) rethrow;
    }

    // Fallback jika migrasi 31 belum dijalankan, coba soft_delete_message lama
    try {
      await _supabaseService.client.rpc(
        'soft_delete_message',
        params: {'message_uuid': messageId},
      );
      _evictDeletedMessageLocally(messageId, roomId);
      return;
    } catch (e) {
      if (_isDeleteGuardRejection(e)) rethrow;
    }

    // Legacy fallback
    await _supabaseService.client
        .from('messages')
        .update({
          'is_deleted': true,
          'deleted_at': DateTime.now().toUtc().toIso8601String(),
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        })
        .eq('id', messageId);
    _evictDeletedMessageLocally(messageId, roomId);
  }

  /// Varian ketat untuk manual cleanup C29: kegagalan server diteruskan,
  /// lokal hanya dieviksi sesudah server mengakui penyembunyian.
  Future<void> hideMessageForMeStrict(
    String messageId, {
    required String roomId,
  }) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw StateError('Pengguna belum masuk.');
    try {
      final raw = await _supabaseService.client.rpc(
        'hide_message_for_me',
        params: {'msg_uuid': messageId},
      );
      if (raw == false) {
        throw StateError('Server menolak menyembunyikan pesan.');
      }
    } catch (e) {
      if (e is StateError) rethrow;
      await _supabaseService.client.from('hidden_messages').upsert({
        'profile_id': userId,
        'message_id': messageId,
      }, onConflict: 'profile_id,message_id');
    }
    evictMessageLocally(roomId, messageId);
  }

  // Local delete: hides message for the current user only (like WhatsApp)
  Future<void> hideMessageForMe(String messageId, {String? roomId}) async {
    if (roomId != null) {
      evictMessageLocally(roomId, messageId);
    } else {
      _decryptedContentCache.remove(messageId);
      unawaited(LocalMessageDatabase.instance.deleteMessage(messageId));
    }
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;
    try {
      await _supabaseService.client.rpc(
        'hide_message_for_me',
        params: {'msg_uuid': messageId},
      );
    } catch (_) {
      try {
        await _supabaseService.client.from('hidden_messages').upsert({
          'profile_id': userId,
          'message_id': messageId,
        }, onConflict: 'profile_id,message_id');
      } catch (_) {}
    }
  }

  /// Menentukan secara konservatif apakah sebuah baris pesan merupakan bagian
  /// dari Protokol v2 (berlaku bahkan saat `ENABLE_PROTOCOL_V2 == false`).
  @visibleForTesting
  static bool isV2ProtectedRow({
    required int roomEncryptionVersion,
    required int rowEncryptionVersion,
    required String rawContent,
  }) =>
      roomEncryptionVersion >= 2 ||
      rowEncryptionVersion >= 2 ||
      ProtocolV2Service.isV2WireEnvelope(rawContent);

  Future<
    ({
      String roomId,
      bool isEncrypted,
      int rowEncVer,
      String content,
      bool isGroup,
      int roomVer,
    })?
  >
      _fetchMessageEncryptionMeta(String messageId) async {
    final row = await _supabaseService.client
        .from('messages')
        .select('room_id, is_encrypted, encryption_version, content')
        .eq('id', messageId)
        .maybeSingle();
    if (row == null) return null;
    final roomId = row['room_id'] as String;
    final isGroup = await isGroupRoom(roomId);
    final roomVer = await getRoomEncryptionVersion(roomId);
    final rowEncVer = (row['encryption_version'] as num?)?.toInt() ?? 0;
    final content = (row['content'] as String?) ?? '';
    return (
      roomId: roomId,
      isEncrypted: row['is_encrypted'] == true,
      rowEncVer: rowEncVer,
      content: content,
      isGroup: isGroup,
      roomVer: roomVer,
    );
  }

  void _applyLocalMessageMutation({
    required String messageId,
    required String newContent,
    required DateTime now,
    DateTime? editedAt,
  }) {
    _decryptedContentCache[messageId] = newContent;
    _decryptedUpdatedAtCache[messageId] = now;
    for (final entry in _activeRoomControllers.entries) {
      final pool = _activeRoomMessagePools[entry.key];
      final existing = pool?[messageId];
      if (pool == null || existing == null) continue;
      final updated = existing.copyWith(
        content: newContent,
        updatedAt: now,
        editedAt: editedAt ?? existing.editedAt,
      );
      pool[messageId] = updated;
      unawaited(LocalMessageDatabase.instance.saveMessage(updated));
      if (!entry.value.isClosed) {
        final sorted = pool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        entry.value.add(sorted);
      }
    }
  }

  // Perbarui konten pesan lokasi live (berbagi lokasi sukarela, bukan SOS).
  // Pada room/baris Protokol v2, dikirim sebagai event append-only (D-C1)
  // tanpa menimpa `messages.content` secara in-place.
  Future<void> updateMessageContent(String messageId, String content) async {
    final meta = await _fetchMessageEncryptionMeta(messageId);
    if (meta != null &&
        isV2ProtectedRow(
          roomEncryptionVersion: meta.roomVer,
          rowEncryptionVersion: meta.rowEncVer,
          rawContent: meta.content,
        )) {
      final parsedLoc = LocationPayload.tryParse(content);
      if (parsedLoc == null || !parsedLoc.isLive) {
        throw ProtocolV2DowngradeBlockedException(
          roomId: meta.roomId,
          message:
              'Pesan Protokol v2 tidak boleh ditimpa secara in-place dengan ciphertext v1.',
        );
      }
      final nowUtc = DateTime.now().toUtc();
      final updatedAtUtc = parsedLoc.lastUpdatedAtUtc ?? nowUtc;
      final expiresAtUtc = parsedLoc.expiresAtUtc ?? nowUtc;
      final isActive = !parsedLoc.isExpiredAt(nowUtc);
      await _sendV2AppendOnlyControlEvent(
        roomId: meta.roomId,
        isGroup: meta.isGroup,
        envelope: V2AppendOnlyEnvelope.liveLocationUpdate(
          sessionId: messageId,
          lat: parsedLoc.latitude,
          lng: parsedLoc.longitude,
          accuracyM: 0,
          expiresAtMs: expiresAtUtc.millisecondsSinceEpoch,
          updatedAtMs: updatedAtUtc.millisecondsSinceEpoch,
          isActive: isActive,
        ),
      );
      _applyLocalMessageMutation(
        messageId: messageId,
        newContent: content,
        now: updatedAtUtc,
      );
      return;
    }

    final contentToStore = await _reencryptIfNeeded(
      messageId,
      content,
      preloadedMeta: meta,
    );
    await _supabaseService.client
        .from('messages')
        .update({
          'content': contentToStore,
          'updated_at': DateTime.now().toUtc().toIso8601String(),
        })
        .eq('id', messageId);
  }

  // Bila pesan asal terenkripsi, konten baru harus dienkripsi ulang
  // dengan kunci room yang sama sebelum ditulis ke server. Fail-closed:
  // bila room/baris adalah Protokol v2 (bahkan saat flag mati), tolak
  // penimpaan in-place dengan ciphertext v1 (D-C1).
  Future<String> _reencryptIfNeeded(
    String messageId,
    String newContent, {
    ({
      String roomId,
      bool isEncrypted,
      int rowEncVer,
      String content,
      bool isGroup,
      int roomVer,
    })?
        preloadedMeta,
  }) async {
    ({
      String roomId,
      bool isEncrypted,
      int rowEncVer,
      String content,
      bool isGroup,
      int roomVer,
    })?
        meta = preloadedMeta;
    if (meta == null) {
      try {
        meta = await _fetchMessageEncryptionMeta(messageId);
      } catch (e) {
        throw Exception('Gagal memeriksa status enkripsi pesan: $e');
      }
    }

    if (meta == null) return newContent;
    if (isV2ProtectedRow(
      roomEncryptionVersion: meta.roomVer,
      rowEncryptionVersion: meta.rowEncVer,
      rawContent: meta.content,
    )) {
      throw ProtocolV2DowngradeBlockedException(
        roomId: meta.roomId,
        message:
            'Pesan Protokol v2 tidak boleh ditimpa secara in-place dengan ciphertext v1.',
      );
    }
    if (!meta.isEncrypted) return newContent;

    final msgRoomId = meta.roomId;
    if (meta.isGroup) {
      if (meta.roomVer >= 1) {
        final userId = _supabaseService.currentUserId;
        if (userId == null) {
          throw Exception(
            'Sesi pengguna tidak aktif untuk enkripsi ulang grup.',
          );
        }
        // M4/C4: Ikat ensure-distribusi dan enkripsi ulang edit dalam serialisasi grup.
        final groupEnvelope = await GroupKeyDistributionService.instance
            .runSenderKeyGroupSerialized(msgRoomId, () async {
              await _ensureSenderKeyDistributedToGroupMembers(
                msgRoomId,
                userId,
              );
          return GroupE2eeService.instance.encryptGroupMessage(
            groupId: msgRoomId,
            senderId: userId,
            plaintext: newContent,
          );
        });
        return groupEnvelope.toJsonString();
      }
      return newContent;
    }

    try {
      final envelope = await E2eeService.instance.encryptForRoom(
        msgRoomId,
        newContent,
      );
      if (envelope == null) {
        throw Exception('Kunci penerima belum aktif. Pesan ditahan.');
      }
      return envelope;
    } on E2eeUnavailableException catch (e) {
      throw Exception('Gagal mengenkripsi ulang pesan, coba lagi. ($e)');
    }
  }

  Future<void> markRoomRead(String roomId, {bool publishReceipt = true}) async {
    final userId = _supabaseService.currentUserId;
    if (userId != null) {
      try {
        // Clear deleted_at marker when entering/interacting with room again
        await _supabaseService.client
            .from('room_participants')
            .update({'deleted_at': null})
            .eq('room_id', roomId)
            .eq('profile_id', userId);
      } catch (_) {}
    }

    if (!publishReceipt) {
      return;
    }

    try {
      await _supabaseService.client.rpc(
        'mark_room_read',
        params: {'room_uuid': roomId},
      );
    } catch (_) {
      if (userId == null) return;
      await _supabaseService.client
          .from('room_participants')
          .update({'last_read_at': DateTime.now().toUtc().toIso8601String()})
          .eq('room_id', roomId)
          .eq('profile_id', userId);
    }
  }

  // Search user profile by username through a limited public RPC.
  Future<Map<String, dynamic>?> searchProfile(String query) async {
    final cleanQuery = MekaarValidators.normalizeUsernameQuery(query);
    if (cleanQuery.length < 2) return null;

    try {
      final response = await _supabaseService.client.rpc(
        'search_public_profiles',
        params: {'search_query': cleanQuery},
      );
      if (response is List && response.isNotEmpty) {
        return Map<String, dynamic>.from(response.first as Map);
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  bool canForwardMessage(
    Message message, {
    bool forwardingProtectionActive = false,
  }) {
    if (message.type == MessageType.location ||
        message.type == MessageType.system) {
      return false;
    }
    if (E2eeSentinelPresenter.isSentinel(message.content)) {
      return false;
    }
    if (forwardingProtectionActive) return false;
    return true;
  }

  /// Batas waktu maksimum untuk mengedit pesan (30 menit setelah dikirim).
  static const Duration maxEditWindow = Duration(minutes: 30);

  /// Guard: pesan di chat guardian TIDAK BOLEH diedit untuk menjaga integritas bukti hukum.
  /// Pesan yang melebihi batas waktu [maxEditWindow] juga tidak dapat diedit.
  /// Gunakan ini sebelum menampilkan opsi edit di UI.
  bool canEditMessage(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) {
    if (isGuardianRoom) return false;
    if (message.isDeleted) return false;
    if (message.type != MessageType.text) return false;
    if (E2eeSentinelPresenter.isSentinel(message.content)) return false;
    final currentTime = now ?? DateTime.now().toUtc();
    if (currentTime.difference(message.createdAt.toUtc()) > maxEditWindow) {
      return false;
    }
    return true;
  }

  /// Kembalikan alasan pembatasan edit yang dapat dibaca manusia, atau null jika diizinkan.
  /// Digunakan oleh UI untuk menampilkan pesan edukasi yang transparan kepada pengguna.
  String? getEditRestrictionReason(
    Message message, {
    required bool isGuardianRoom,
    DateTime? now,
  }) {
    if (isGuardianRoom) {
      return 'Pesan di ruang Guardian tidak bisa diedit.';
    }
    if (message.isDeleted) {
      return 'Pesan yang sudah dihapus tidak dapat diedit.';
    }
    if (message.type != MessageType.text) {
      return 'Hanya pesan teks yang dapat diedit.';
    }
    if (E2eeSentinelPresenter.isSentinel(message.content)) {
      return 'Pesan terenkripsi yang belum pulih tidak dapat diedit.';
    }
    final currentTime = now ?? DateTime.now().toUtc();
    if (currentTime.difference(message.createdAt.toUtc()) > maxEditWindow) {
      return 'Batas waktu edit pesan (30 menit) telah berakhir.';
    }
    return null;
  }

  /// Edit isi teks pesan. Hanya pengirim di chat non-guardian yang boleh.
  /// Pada room/baris Protokol v2, dikirim sebagai event *append-only* (D-C1)
  /// tanpa menimpa `messages.content` di server.
  Future<void> editMessage(String messageId, String newContent) async {
    final now = DateTime.now().toUtc();
    final nowIso = now.toIso8601String();

    final meta = await _fetchMessageEncryptionMeta(messageId);
    if (meta != null &&
        isV2ProtectedRow(
          roomEncryptionVersion: meta.roomVer,
          rowEncryptionVersion: meta.rowEncVer,
          rawContent: meta.content,
        )) {
      await _sendV2AppendOnlyControlEvent(
        roomId: meta.roomId,
        isGroup: meta.isGroup,
        envelope: V2AppendOnlyEnvelope.edit(
          targetMessageId: messageId,
          newBody: newContent,
          editedAtMs: now.millisecondsSinceEpoch,
        ),
      );
      _applyLocalMessageMutation(
        messageId: messageId,
        newContent: newContent,
        now: now,
        editedAt: now,
      );
      return;
    }

    // Simpan snapshot sebelumnya agar cache/UI bisa di-rollback bila re-enkripsi gagal.
    final prevCachedContent = _decryptedContentCache[messageId];
    final prevCachedUpdatedAt = _decryptedUpdatedAtCache[messageId];
    final prevPoolMessages = <String, Message>{};
    for (final entry in _activeRoomMessagePools.entries) {
      final existing = entry.value[messageId];
      if (existing != null) {
        prevPoolMessages[entry.key] = existing;
      }
    }

    // 1. Pembaruan optimistik instan ke cache memori & message pool aktif (jalur v1/v0)
    _applyLocalMessageMutation(
      messageId: messageId,
      newContent: newContent,
      now: now,
      editedAt: now,
    );

    // 2. Re-enkripsi & kirim ke Supabase
    try {
      final contentToStore = await _reencryptIfNeeded(
        messageId,
        newContent,
        preloadedMeta: meta,
      );
      await _supabaseService.client
          .from('messages')
          .update({
            'content': contentToStore,
            'edited_at': nowIso,
            'updated_at': nowIso,
          })
          .eq('id', messageId);
    } catch (_) {
      if (prevCachedContent != null) {
        _decryptedContentCache[messageId] = prevCachedContent;
      } else {
        _decryptedContentCache.remove(messageId);
      }
      if (prevCachedUpdatedAt != null) {
        _decryptedUpdatedAtCache[messageId] = prevCachedUpdatedAt;
      } else {
        _decryptedUpdatedAtCache.remove(messageId);
      }
      for (final entry in prevPoolMessages.entries) {
        final pool = _activeRoomMessagePools[entry.key];
        if (pool != null) {
          pool[messageId] = entry.value;
          unawaited(LocalMessageDatabase.instance.saveMessage(entry.value));
          final ctrl = _activeRoomControllers[entry.key];
          if (ctrl != null && !ctrl.isClosed) {
            final sorted = pool.values.toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            ctrl.add(sorted);
          }
        }
      }
      rethrow;
    }
  }

  /// Toggle emoji reaction. Uses RPC for atomic add/remove, then updates
  /// the active room pool immediately (0ms) without forcing re-decryption.
  Future<void> reactToMessage(String messageId, String emoji) async {
    try {
      final res = await _supabaseService.client.rpc(
        'toggle_reaction',
        params: {'message_uuid': messageId, 'emoji_key': emoji},
      );
      if (res is Map) {
        final parsed = <String, List<String>>{};
        res.forEach((k, v) {
          if (v is List) {
            parsed[k.toString()] = v.map((e) => e.toString()).toList();
          }
        });
        for (final entry in _activeRoomMessagePools.entries) {
          final existing = entry.value[messageId];
          if (existing == null) continue;
          final updated = existing.copyWith(
            reactions: parsed,
            updatedAt: DateTime.now().toUtc(),
          );
          entry.value[messageId] = updated;
          final isPlainValid =
              existing.content.isNotEmpty &&
              !E2eeService.isUndecryptable(existing.content) &&
              !GroupE2eeService.isUndecryptable(existing.content);
          if (isPlainValid) {
            _decryptedUpdatedAtCache[messageId] = updated.updatedAt.toUtc();
          }
          final ctrl = _activeRoomControllers[entry.key];
          if (ctrl != null && !ctrl.isClosed) {
            final sorted = entry.value.values.toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            ctrl.add(sorted);
          }
          if (isPlainValid) {
            unawaited(LocalMessageDatabase.instance.saveMessage(updated));
          }
          break;
        }
      }
    } catch (e) {
      debugPrint(
        '[ChatRepository] toggle_reaction gagal ($messageId): ${e.runtimeType}',
      );
    }
  }

  /// Returns the last_read_at of the OTHER participant in a 1-on-1 room.
  /// Used to compute read receipt status for sent messages.
  Future<DateTime?> getOtherParticipantLastRead(String roomId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return null;
    try {
      final response = await _supabaseService.client
          .from('room_participants')
          .select('last_read_at')
          .eq('room_id', roomId)
          .neq('profile_id', userId)
          .order('last_read_at', ascending: false)
          .limit(1)
          .maybeSingle();
      if (response != null && response['last_read_at'] != null) {
        return DateTime.parse(response['last_read_at'] as String).toUtc();
      }
    } catch (_) {}
    return null;
  }

  /// Returns the last_read_at of the CURRENT user in a room before marking it read.
  /// Used to display the unread messages divider ("N pesan belum dibaca").
  Future<DateTime?> getMyLastRead(String roomId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return null;
    DateTime? serverLastRead;
    try {
      final response = await _supabaseService.client
          .from('room_participants')
          .select('last_read_at')
          .eq('room_id', roomId)
          .eq('profile_id', userId)
          .limit(1)
          .maybeSingle();
      if (response != null && response['last_read_at'] != null) {
        serverLastRead = DateTime.parse(
          response['last_read_at'] as String,
        ).toUtc();
      }
    } catch (_) {}
    DateTime? localLastRead;
    try {
      localLastRead = await LocalMessageDatabase.instance
          .getRoomLocalLastReadAt(roomId);
    } catch (_) {}
    return resolveEffectiveLastReadAt(
      serverLastReadAt: serverLastRead,
      localLastReadAt: localLastRead,
    );
  }

  /// Count unread messages in a room for the current user.
  Future<int> getUnreadCount(String roomId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return 0;
    try {
      final participantData = await _supabaseService.client
          .from('room_participants')
          .select('last_read_at')
          .eq('room_id', roomId)
          .eq('profile_id', userId)
          .maybeSingle();
      if (participantData == null) return 0;
      final lastReadAt = participantData['last_read_at'] as String?;
      if (lastReadAt == null) return 0;

      final response = await _supabaseService.client
          .from('messages')
          .select('id')
          .eq('room_id', roomId)
          .neq('sender_id', userId)
          .gt('created_at', lastReadAt)
          .eq('is_deleted', false)
          .count(CountOption.exact);
      return response.count;
    } catch (_) {
      return 0;
    }
  }

  /// Update the current user's last_seen_at via RPC.
  Future<void> updateLastSeen() async {
    // Zero-Network Decoy: Jangan sentuh Supabase jika dalam mode Decoy/Duress
    if (LocalMessageDatabase.instance.isDecoy) return;
    try {
      await _supabaseService.client.rpc('update_last_seen');
    } catch (_) {}
  }

  /// Hard-delete messages that have passed their auto_delete_at timestamp.
  /// Memvalidasi database lokal, backend Supabase, dan memori RAM _activeRoomMessagePools
  /// secara sinkron sehingga pesan yang kedaluwarsa langsung lenyap dari layar (0ms).
  Future<int> purgeExpiredMessages({String? targetRoomId}) async {
    final now = DateTime.now().toUtc();
    final roomsToCheck = targetRoomId != null
        ? [targetRoomId]
        : _activeRoomMessagePools.keys.toList();
    var localExpiredCount = 0;

    for (final rId in roomsToCheck) {
      final pool = _activeRoomMessagePools[rId];
      final controller = _activeRoomControllers[rId];
      if (pool != null && pool.isNotEmpty) {
        final expiredIds = pool.values
            .where(
              (m) => m.autoDeleteAt != null && m.autoDeleteAt!.isBefore(now),
            )
            .map((m) => m.id)
            .toList();

        if (expiredIds.isNotEmpty) {
          localExpiredCount += expiredIds.length;
          for (final id in expiredIds) {
            pool.remove(id);
            _decryptedContentCache.remove(id);
            unawaited(LocalMessageDatabase.instance.deleteMessage(id));
            unawaited(BubbleMediaHelper.shredDecryptedCacheForMessage(id));
          }
          if (controller != null && !controller.isClosed) {
            final sorted = pool.values.toList()
              ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
            controller.add(sorted);
          }
        }
      }
    }

    final serverWipedRoomIds = <String>{};
    if (!LocalMessageDatabase.instance.isDecoy &&
        SupabaseService.isInitialized) {
      final dueRooms = await LocalMessageDatabase.instance
          .getDueScheduledWipeRooms(now);
      for (final due in dueRooms) {
        if (targetRoomId != null && due.roomId != targetRoomId) continue;
        final res = await executeRoomScheduledWipe(
          due.roomId,
          mode: due.mode,
          timeString: due.timeString,
          targetAtUtc: due.targetAtUtc,
        );
        if (res.outcome == RoomDeletionOutcome.completed) {
          serverWipedRoomIds.add(due.roomId);
        }
      }
    }

    final wipedRoomIds = await LocalMessageDatabase.instance
        .purgeExpiredMessages(
      executeScheduledWipesLocally: !SupabaseService.isInitialized,
    );
    final allWipedRoomIds = <String>{...serverWipedRoomIds, ...wipedRoomIds};
    for (final wipedRoomId in allWipedRoomIds) {
      final pool = _activeRoomMessagePools[wipedRoomId];
      final controller = _activeRoomControllers[wipedRoomId];
      if (pool != null && pool.isNotEmpty) {
        for (final msgId in pool.keys) {
          _decryptedContentCache.remove(msgId);
          unawaited(BubbleMediaHelper.shredDecryptedCacheForMessage(msgId));
        }
        pool.clear();
        if (controller != null && !controller.isClosed) {
          controller.add(const []);
        }
      }
    }

    return allWipedRoomIds.length > localExpiredCount
        ? allWipedRoomIds.length
        : localExpiredCount;
  }

  /// Fetch a public profile by id (for display in block list, etc).
  Future<Map<String, dynamic>?> searchProfileById(String profileId) async {
    try {
      final response = await _supabaseService.client
          .from('public_profiles')
          .select('id, username, full_name, display_name, avatar_url')
          .eq('id', profileId)
          .maybeSingle();
      return response;
    } catch (_) {
      return null;
    }
  }

  /// Get the last_seen_at of another user, honoring their last_seen_privacy
  /// setting via the `get_last_seen_for` RPC. Returns null when hidden.
  Future<DateTime?> getLastSeen(String profileId) async {
    // Zero-Network Decoy: Jangan sentuh Supabase jika dalam mode Decoy/Duress
    if (LocalMessageDatabase.instance.isDecoy ||
        profileId == 'mekaar_official') {
      return null;
    }
    try {
      final response = await _supabaseService.client.rpc(
        'get_last_seen_for',
        params: {'target_id': profileId},
      );
      if (response != null) {
        return DateTime.parse(response as String);
      }
    } catch (_) {}
    return null;
  }

  /// Clear Chat History for current user in a room
  Future<void> clearChatHistory(String roomId) async {
    unawaited(LocalMessageDatabase.instance.deleteRoomMessages(roomId));
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;

    final nowIso = DateTime.now().toUtc().toIso8601String();

    try {
      await _supabaseService.client
          .from('room_participants')
          .update({'history_cleared_at': nowIso})
          .eq('room_id', roomId)
          .eq('profile_id', userId);
    } catch (_) {}

    // Double-Lock Protection: Eksekusi batch hide di sisi server via RPC
    try {
      await _supabaseService.client.rpc(
        'hide_all_room_messages',
        params: {'p_room_id': roomId},
      );
    } catch (_) {}

    try {
      await _supabaseService.client.rpc(
        'hide_all_room_calls',
        params: {'p_room_id': roomId},
      );
    } catch (_) {}
  }

  /// Varian ketat `clearChatHistory` untuk Reset Sesi Pilihan A (kosongkan-untuk-diri):
  /// Menunggu `history_cleared_at`, `hide_all_room_messages`, dan `hide_all_room_calls`
  /// serta meneruskan kegagalan tanpa menelan error (`catch (_) {}`).
  /// Menandai riwayat room sebagai kosong-untuk-diri secara transaksional di server
  /// melalui RPC `mark_room_history_cleared_for_reset`.
  /// Server memeriksa legal hold (diri sendiri & peserta lain) dan mengembalikan
  /// `isHeld: true` tanpa menulis penanda jika room ber-hold, atau `isHeld: false`
  /// beserta `clearedAtUtc` dari waktu server.
  Future<({bool isHeld, DateTime? clearedAtUtc})>
      markRoomHistoryClearedForReset(
    String roomId,
    DateTime resetStartedAtUtc,
  ) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) {
      throw StateError('Pengguna belum masuk.');
    }

    final raw = await _supabaseService.client.rpc(
      'mark_room_history_cleared_for_reset',
      params: {
        'p_room_id': roomId,
        'p_reset_started_at': resetStartedAtUtc.toUtc().toIso8601String(),
      },
    );
    if (raw is! Map) {
      throw StateError('Respons RPC penanda reset tidak valid.');
    }
    final status = raw['status']?.toString();
    if (status == 'held') {
      return (isHeld: true, clearedAtUtc: null);
    }
    if (status != 'cleared') {
      throw StateError('Status RPC penanda reset tidak dikenal: $status');
    }
    final clearedAtStr = raw['cleared_at']?.toString();
    final clearedAt = clearedAtStr != null
        ? DateTime.tryParse(clearedAtStr)?.toUtc()
        : null;
    if (clearedAt == null) {
      throw StateError('Waktu penanda reset dari server tidak valid.');
    }
    return (isHeld: false, clearedAtUtc: clearedAt);
  }

  /// Varian retroaktif cutoff (C27 / R10 / Adendum 1):
  /// Menandai riwayat room `<= cutoffUtc` sebagai kosong-untuk-diri melalui
  /// RPC `mark_room_history_cleared_at_cutoff` tanpa menyembunyikan pesan baru
  /// pasca-cutoff dan tetap menghormati `legal_hold_active`.
  Future<({bool isHeld, DateTime? clearedAtUtc})>
  markRoomHistoryClearedAtCutoff(String roomId, DateTime cutoffUtc) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) {
      throw StateError('Pengguna belum masuk.');
    }

    final raw = await _supabaseService.client.rpc(
      'mark_room_history_cleared_at_cutoff',
      params: {
        'p_room_id': roomId,
        'p_cutoff_at': cutoffUtc.toUtc().toIso8601String(),
      },
    );
    if (raw is! Map) {
      throw StateError('Respons RPC penanda cutoff tidak valid.');
    }
    final status = raw['status']?.toString();
    if (status == 'held') {
      return (isHeld: true, clearedAtUtc: null);
    }
    if (status != 'cleared') {
      throw StateError('Status RPC penanda cutoff tidak dikenal: $status');
    }
    final clearedAtStr = raw['cleared_at']?.toString();
    final clearedAt = clearedAtStr != null
        ? DateTime.tryParse(clearedAtStr)?.toUtc()
        : null;
    if (clearedAt == null) {
      throw StateError('Waktu penanda cutoff dari server tidak valid.');
    }
    _roomHistoryClearedAt[roomId] = clearedAt;
    _lastKnownHistoryClearedAt[roomId] = clearedAt;
    _roomMetadataStatus[roomId] = _RoomHistoryMetadataStatus.known;
    unawaited(
      LocalMessageDatabase.instance.saveRoomHistoryClearedMeta(
        roomId,
        clearedAt,
      ),
    );
    return (isHeld: false, clearedAtUtc: clearedAt);
  }

  /// Mengambil SELURUH baris lewat paginasi `range` sampai halaman
  /// KOSONG membuktikan habis (C27). Halaman pendek TIDAK membuktikan
  /// habis: batas baris server (PostgREST max-rows) bisa lebih kecil
  /// dari [pageSize] yang diminta, dan membaca halaman pendek sebagai
  /// "seluruhnya / bersih" menandai selesai permanen atas baris yang
  /// terlewat. Offset maju sebesar baris yang benar-benar kembali.
  /// Halaman melebihi [pageSize] atau kunci dobel antar-halaman
  /// (range diabaikan server / urutan tak stabil) melempar — hasil
  /// sebagian tidak pernah dikembalikan sebagai lengkap. Error halaman
  /// mana pun diteruskan ke pemanggil (fail-closed).
  @visibleForTesting
  static Future<List<T>> fetchPaginatedRows<T>({
    required int pageSize,
    required Future<List<T>> Function(int from, int to) fetchPage,
    String Function(T row)? keyOf,
  }) async {
    if (pageSize <= 0) {
      throw ArgumentError.value(pageSize, 'pageSize', 'harus positif');
    }
    final all = <T>[];
    final seenKeys = <String>{};
    var from = 0;
    while (true) {
      final page = await fetchPage(from, from + pageSize - 1);
      if (page.isEmpty) return all;
      if (page.length > pageSize) {
        throw StateError(
          'Halaman paginasi melebihi ukuran yang diminta '
          '(${page.length} > $pageSize); kelengkapan tidak terbukti.',
        );
      }
      if (keyOf != null) {
        for (final row in page) {
          if (!seenKeys.add(keyOf(row))) {
            throw StateError(
              'Baris dobel antar-halaman paginasi; urutan tidak stabil '
              'dan kelengkapan tidak terbukti.',
            );
          }
        }
      }
      all.addAll(page);
      from += page.length;
    }
  }

  static const int _participantPageSize = 500;

  /// Mengambil seluruh daftar room milik user dari `room_participants` (tidak bergantung
  /// pada apa yang termuat di `chatRoomsProvider`) tanpa membaca status legal hold peserta lain.
  /// Terpaginasi penuh (C27): daftar terpotong tidak boleh membuat
  /// clean slate/retroaktif ditandai selesai atas room yang terlewat.
  Future<List<({String roomId, bool isGroup, String? otherUserId})>>
      fetchAllUserRoomScopes() async {
    final userId = _supabaseService.currentUserId;
    // Tanpa sesi BUKAN daftar kosong (C27): kosong palsu mengalir jadi
    // clean slate/retroaktif selesai permanen atas room yang tidak
    // pernah diperiksa. Pemanggil wajib gagal jujur dan mencoba lagi.
    if (userId == null || userId.isEmpty) {
      throw StateError('Pengguna belum masuk; daftar ruang tidak terbukti.');
    }

    final myRows = await fetchPaginatedRows<dynamic>(
      pageSize: _participantPageSize,
      keyOf: (row) => (row['room_id'] ?? '').toString(),
      fetchPage: (from, to) async {
        final rows = await _supabaseService.client
            .from('room_participants')
            .select('room_id, chat_rooms!inner(id, room_type)')
            .eq('profile_id', userId)
            .order('room_id')
            .range(from, to);
        return rows as List;
      },
    );

    final roomIds = <String>[];
    final isGroupByRoom = <String, bool>{};
    for (final row in myRows) {
      final rid = (row['room_id'] ?? '').toString();
      // Baris malformed tidak boleh diam-diam menghilangkan room dari
      // sapuan lalu ditandai selesai permanen (C27).
      if (rid.isEmpty) {
        throw StateError('Baris peserta tanpa room_id; daftar ruang '
            'tidak terbukti lengkap.');
      }
      final roomObj = row['chat_rooms'];
      if (roomObj is! Map || roomObj['room_type'] == null) {
        throw StateError('Tipe ruang tidak terbukti untuk room $rid.');
      }
      final isGroup = roomObj['room_type'] == 'group';
      if (!isGroupByRoom.containsKey(rid)) {
        roomIds.add(rid);
      }
      isGroupByRoom[rid] = isGroup;
    }
    if (roomIds.isEmpty) return const [];

    // Peserta per potongan room, tiap potongan terpaginasi penuh agar
    // grup besar tidak terpotong batas baris server.
    final participants = <dynamic>[];
    for (var i = 0; i < roomIds.length; i += 200) {
      final chunk = roomIds.sublist(
        i,
        i + 200 > roomIds.length ? roomIds.length : i + 200,
      );
      participants.addAll(
        await fetchPaginatedRows<dynamic>(
          pageSize: _participantPageSize,
          keyOf: (row) =>
              '${row['room_id'] ?? ''}|${row['profile_id'] ?? ''}',
          fetchPage: (from, to) async {
            final rows = await _supabaseService.client
                .from('room_participants')
                .select('room_id, profile_id')
                .inFilter('room_id', chunk)
                .order('room_id')
                .order('profile_id')
                .range(from, to);
            return rows as List;
          },
        ),
      );
    }

    final otherUserByRoom = <String, String>{};
    for (final p in participants) {
      final rid = (p['room_id'] ?? '').toString();
      final pid = (p['profile_id'] ?? '').toString();
      if (rid.isEmpty || pid.isEmpty) {
        throw StateError('Baris peserta malformed; daftar ruang tidak '
            'terbukti lengkap.');
      }
      if (pid != userId && !otherUserByRoom.containsKey(rid)) {
        otherUserByRoom[rid] = pid;
      }
    }

    return roomIds
        .map(
          (rid) => (
            roomId: rid,
            isGroup: isGroupByRoom[rid] ?? false,
            otherUserId: (isGroupByRoom[rid] ?? false)
                ? null
                : otherUserByRoom[rid],
          ),
        )
        .toList(growable: false);
  }

  /// Daftar sentinel server pra-cutoff (C27/C29): pesan terenkripsi
  /// `<= cutoffUtc` di room pengguna yang belum disembunyikan dan
  /// room-nya belum ditandai `history_cleared_at >= cutoff`. Seluruh
  /// tahap terpaginasi sampai halaman kosong membuktikan habis —
  /// batas kandidat/halaman pendek tidak pernah dibaca sebagai bersih.
  /// Melempar bila pemeriksaan belum tuntas (tanpa sesi, baris
  /// malformed, error server): pemanggil dilarang menandai evaluasi
  /// retroaktif/manual selesai permanen atas hasil yang belum terbukti.
  Future<List<({String id, String roomId, DateTime? createdAt})>>
      listServerPreCutoffEncryptedMessageRefs(DateTime cutoffUtc) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null || userId.isEmpty) {
      throw StateError('Pengguna belum masuk; sentinel server tidak '
          'terbukti.');
    }
    final participantRows = await fetchPaginatedRows<dynamic>(
      pageSize: _participantPageSize,
      keyOf: (row) => (row['room_id'] ?? '').toString(),
      fetchPage: (from, to) async {
        final rows = await _supabaseService.client
            .from('room_participants')
            .select('room_id, history_cleared_at')
            .eq('profile_id', userId)
            .order('room_id')
            .range(from, to)
            .timeout(const Duration(seconds: 4));
        return rows as List;
      },
    );
    final openRoomIds = <String>[];
    for (final row in participantRows) {
      final rid = (row['room_id'] ?? '').toString();
      if (rid.isEmpty) {
        throw StateError('Baris peserta tanpa room_id; sentinel server '
            'tidak terbukti.');
      }
      final cleared = parseHistoryClearedAt(row['history_cleared_at']);
      if (row['history_cleared_at'] != null && cleared == null) {
        throw StateError('history_cleared_at tidak terparse untuk $rid.');
      }
      if (cleared != null && !cleared.isBefore(cutoffUtc.toUtc())) {
        continue;
      }
      openRoomIds.add(rid);
    }
    if (openRoomIds.isEmpty) return const [];

    final candidates = <({String id, String roomId, DateTime? createdAt})>[];
    for (var i = 0; i < openRoomIds.length; i += 200) {
      final chunk = openRoomIds.sublist(
        i,
        i + 200 > openRoomIds.length ? openRoomIds.length : i + 200,
      );
      final rows = await fetchPaginatedRows<dynamic>(
        pageSize: _participantPageSize,
        keyOf: (row) => (row['id'] ?? '').toString(),
        fetchPage: (from, to) async {
          final page = await _supabaseService.client
              .from('messages')
              .select('id, room_id, created_at')
              .inFilter('room_id', chunk)
              .eq('is_encrypted', true)
              .eq('is_deleted', false)
              .lte('created_at', cutoffUtc.toUtc().toIso8601String())
              .order('id')
              .range(from, to)
              .timeout(const Duration(seconds: 4));
          return page as List;
        },
      );
      for (final row in rows) {
        final id = (row['id'] ?? '').toString();
        final rid = (row['room_id'] ?? '').toString();
        final created = DateTime.tryParse(
          (row['created_at'] ?? '').toString(),
        )?.toUtc();
        if (id.isEmpty || rid.isEmpty || created == null) {
          throw StateError('Baris pesan pra-cutoff malformed; sentinel '
              'server tidak terbukti.');
        }
        candidates.add((id: id, roomId: rid, createdAt: created));
      }
    }
    if (candidates.isEmpty) return const [];

    final hiddenIds = <String>{};
    for (var i = 0; i < candidates.length; i += 200) {
      final chunkIds = candidates
          .sublist(
            i,
            i + 200 > candidates.length ? candidates.length : i + 200,
          )
          .map((c) => c.id)
          .toList(growable: false);
      final hiddenRows = await fetchPaginatedRows<dynamic>(
        pageSize: _participantPageSize,
        keyOf: (row) => (row['message_id'] ?? '').toString(),
        fetchPage: (from, to) async {
          final page = await _supabaseService.client
              .from('hidden_messages')
              .select('message_id')
              .eq('profile_id', userId)
              .inFilter('message_id', chunkIds)
              .order('message_id')
              .range(from, to)
              .timeout(const Duration(seconds: 4));
          return page as List;
        },
      );
      for (final row in hiddenRows) {
        final mid = (row['message_id'] ?? '').toString();
        if (mid.isNotEmpty) hiddenIds.add(mid);
      }
    }
    return candidates
        .where((c) => !hiddenIds.contains(c.id))
        .toList(growable: false);
  }

  /// Probe sentinel server-saja pra-cutoff (C27): true bila ada,
  /// false hanya bila terbukti tidak ada, null bila pemeriksaan belum
  /// tuntas — pemanggil dilarang menandai selesai permanen pada null.
  Future<bool?> probeServerPreCutoffEncryptedHistory(
    DateTime cutoffUtc,
  ) async {
    try {
      final refs = await listServerPreCutoffEncryptedMessageRefs(cutoffUtc);
      return refs.isNotEmpty;
    } catch (_) {
      return null;
    }
  }

  /// Soft delete Chat Room for current user (hides from list)
  Future<void> deleteChat(String roomId) async {
    await LocalMessageDatabase.instance.deleteCachedRoom(roomId);
    unawaited(LocalMessageDatabase.instance.deleteRoomMessages(roomId));
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;

    final nowIso = DateTime.now().toUtc().toIso8601String();

    try {
      await _supabaseService.client
          .from('room_participants')
          .update({'deleted_at': nowIso, 'history_cleared_at': nowIso})
          .eq('room_id', roomId)
          .eq('profile_id', userId);
    } catch (_) {}

    // Double-Lock Protection: Eksekusi batch hide di sisi server via RPC
    try {
      await _supabaseService.client.rpc(
        'hide_all_room_messages',
        params: {'p_room_id': roomId},
      );
    } catch (_) {}

    try {
      await _supabaseService.client.rpc(
        'hide_all_room_calls',
        params: {'p_room_id': roomId},
      );
    } catch (_) {}
  }

  /// Membersihkan seluruh jejak lokal sebuah room secara sinkron & terukur:
  /// pool RAM, `_decryptedContentCache`, media terdekripsi, SQLite pesan/panggilan,
  /// entri `local_rooms_cache` (opsional), dan prefs `hidden_call_ids_<roomId>`.
  Future<void> purgeRoomLocalState(
    String roomId, {
    bool deleteCachedRoomEntry = true,
  }) async {
    if (roomId.isEmpty) return;

    final messageIds = <String>{};
    final pool = _activeRoomMessagePools[roomId];
    if (pool != null) {
      messageIds.addAll(pool.keys);
    }
    try {
      final persisted = await LocalMessageDatabase.instance.getMessagesForRoom(
        roomId,
        limit: 10000,
      );
      for (final msg in persisted) {
        if (msg.id.isNotEmpty) {
          messageIds.add(msg.id);
        }
      }
    } catch (_) {}

    for (final msgId in messageIds) {
      _decryptedContentCache.remove(msgId);
      try {
        await BubbleMediaHelper.shredDecryptedCacheForMessage(msgId);
      } catch (_) {}
    }

    if (pool != null) {
      pool.clear();
    }
    final controller = _activeRoomControllers[roomId];
    if (controller != null && !controller.isClosed) {
      controller.add(const []);
    }

    await LocalMessageDatabase.instance.deleteRoomMessages(roomId);
    await LocalMessageDatabase.instance.deleteRoomCalls(roomId);
    if (deleteCachedRoomEntry) {
      await LocalMessageDatabase.instance.deleteCachedRoom(roomId);
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('hidden_call_ids_$roomId');
    } catch (_) {}
  }

  /// Membersihkan pesan, panggilan, pool RAM, media terdekripsi, dan prefs untuk
  /// room bilateral yatim yang baris `local_rooms_cache`-nya sudah di-prune oleh
  /// `saveRoomsCache` tanpa menambahkan tombstone `deleteCachedRoom`.
  Future<void> purgeOrphanedBilateralRoomsLocalData(
    List<String> roomIds,
  ) async {
    for (final roomId in roomIds) {
      if (roomId.isEmpty) continue;
      await purgeRoomLocalState(roomId, deleteCachedRoomEntry: false);
    }
  }

  /// Ambil pengaturan privasi per-room untuk current user.
  Future<RoomParticipantPreferences?> getRoomPreferences(String roomId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return null;
    try {
      final row = await _supabaseService.client
          .from('room_participants')
          .select(
            'room_id, is_muted, muted_until, disappearing_override_hours, is_archived',
          )
          .eq('room_id', roomId)
          .eq('profile_id', userId)
          .maybeSingle();
      if (row == null) return null;
      return RoomParticipantPreferences.fromJson(row);
    } catch (_) {
      return null;
    }
  }

  /// Toggle mute notifikasi untuk room.
  ///
  /// SENGAJA tidak menelan error di sini (beda dari beberapa method lain
  /// di file ini yang best-effort) -- kegagalan RPC pengaturan seperti ini
  /// HARUS terlihat oleh pengguna/UI, bukan tampak "berhasil" padahal
  /// diam-diam tidak tersimpan ke database. Ini persis pola yang membuat
  /// bug RPC search_path (lihat migrations/40_fix_room_participant_rpcs_
  /// search_path.sql) tidak terdeteksi sekian lama.
  Future<void> updateRoomMute(String roomId, bool muted) async {
    await _supabaseService.client.rpc(
      'toggle_room_mute',
      params: {'p_room_id': roomId, 'p_muted': muted},
    );
    unawaited(
      PushNotificationService.updateSingleRoomMuteCache(
        roomId: roomId,
        isMuted: muted,
      ),
    );
  }

  /// Menjalankan RPC durasi pesan menghilang dengan 1x retry transien dan fail-loud
  /// (tidak pernah fallback diam-diam ke satuan jam).
  static Future<void> runDisappearingDurationWithRetry(
    Future<void> Function() call, {
    Duration retryDelay = const Duration(milliseconds: 300),
  }) async {
    try {
      await call();
      return;
    } catch (firstError) {
      debugPrint(
        '⚠️ [DisappearingDuration] Percobaan 1 gagal ($firstError), mencoba ulang...',
      );
      await Future<void>.delayed(retryDelay);
      try {
        await call();
      } catch (secondError) {
        debugPrint(
          '❌ [DisappearingDuration] Gagal menyimpan durasi setelah retry: $secondError',
        );
        rethrow;
      }
    }
  }

  /// Set pesan menghilang level ruangan (tersinkronisasi untuk semua peserta).
  /// Update durasi pesan menghilang level ruangan (dalam menit).
  /// Memanggil RPC `set_room_disappearing_duration` dengan 1x retry transien dan fail-loud
  /// agar durasi custom tidak pernah tersimpan diam-diam sebagai jam.
  Future<void> updateRoomDisappearingDuration(
    String roomId,
    int minutes,
  ) async {
    await runDisappearingDurationWithRetry(
      () => _supabaseService.client.rpc(
        'set_room_disappearing_duration',
        params: {'p_room_id': roomId, 'p_minutes': minutes},
      ),
    );

    final activeWipeTargetUtc = await LocalMessageDatabase.instance
        .updateRoomMessagesDisappearingDuration(roomId, minutes);

    final pool = _activeRoomMessagePools[roomId];
    final controller = _activeRoomControllers[roomId];
    if (pool != null && pool.isNotEmpty) {
      for (final msg in pool.values.toList()) {
        if (minutes > 0) {
          final disappearingAt = msg.createdAt.toUtc().add(
            Duration(minutes: minutes),
          );
          final effective =
              (activeWipeTargetUtc != null &&
                  activeWipeTargetUtc.isBefore(disappearingAt))
              ? activeWipeTargetUtc
              : disappearingAt;
          pool[msg.id] = msg.copyWith(autoDeleteAt: effective);
        } else if (activeWipeTargetUtc != null) {
          pool[msg.id] = msg.copyWith(autoDeleteAt: activeWipeTargetUtc);
        } else {
          pool[msg.id] = msg.copyWith(clearAutoDeleteAt: true);
        }
      }
      if (controller != null && !controller.isClosed) {
        final sorted = pool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        controller.add(sorted);
      }
    }
  }

  /// Ambil seluruh setelan privasi level ruangan dalam 1 query `chat_rooms`
  /// (menggantikan 3 query terpisah saat membuka layar obrolan).
  Future<
    ({
      int disappearingMinutes,
      bool burnOnExit,
      Map<String, dynamic>? scheduledWipe,
    })
  >
  getRoomPrivacySettings(String roomId) async {
    try {
      final room = await _supabaseService.client
          .from('chat_rooms')
          .select(
            'disappearing_minutes, disappearing_hours, burn_on_exit, scheduled_wipe_mode, scheduled_wipe_time, scheduled_wipe_target_at',
          )
          .eq('id', roomId)
          .maybeSingle()
          .timeout(const Duration(seconds: 4));

      if (room != null) {
        final mins = (room['disappearing_minutes'] as int?) ?? 0;
        final hours = (room['disappearing_hours'] as int?) ?? 0;
        final disappearingMinutes = mins > 0 ? mins : hours * 60;
        final burnOnExit = (room['burn_on_exit'] as bool?) ?? false;

        final mode = room['scheduled_wipe_mode'] as String? ?? 'off';
        final timeStr = room['scheduled_wipe_time'] as String?;
        final targetStr = room['scheduled_wipe_target_at'] as String?;
        final targetUtc = targetStr != null
            ? DateTime.tryParse(targetStr)?.toUtc()
            : null;
        unawaited(
          LocalMessageDatabase.instance.saveRoomScheduledWipe(
            roomId: roomId,
            mode: mode,
            timeString: timeStr,
            targetAtUtc: targetUtc,
          ),
        );

        return (
          disappearingMinutes: disappearingMinutes,
          burnOnExit: burnOnExit,
          scheduledWipe: room,
        );
      }
    } catch (_) {}

    Map<String, dynamic>? cachedWipe;
    try {
      cachedWipe = await LocalMessageDatabase.instance.getRoomScheduledWipe(
        roomId,
      );
    } catch (_) {}
    return (
      disappearingMinutes: 0,
      burnOnExit: false,
      scheduledWipe: cachedWipe,
    );
  }

  /// Ambil setelan pesan menghilang level ruangan (dalam menit).
  Future<int> getRoomDisappearingMinutes(String roomId) async {
    try {
      final room = await _supabaseService.client
          .from('chat_rooms')
          .select('disappearing_minutes, disappearing_hours')
          .eq('id', roomId)
          .maybeSingle();
      if (room == null) return 0;
      final mins = (room['disappearing_minutes'] as int?) ?? 0;
      if (mins > 0) return mins;
      final hours = (room['disappearing_hours'] as int?) ?? 0;
      return hours * 60;
    } catch (_) {
      return 0;
    }
  }

  /// Memanggil RPC `set_room_disappearing_hours`.
  Future<void> updateRoomDisappearingHours(String roomId, int hours) async {
    await _supabaseService.client.rpc(
      'set_room_disappearing_hours',
      params: {'p_room_id': roomId, 'p_hours': hours},
    );
  }

  /// Ambil setelan pesan menghilang level ruangan (dalam jam).
  Future<int> getRoomDisappearingHours(String roomId) async {
    try {
      final mins = await getRoomDisappearingMinutes(roomId);
      return (mins / 60).ceil();
    } catch (_) {
      return 0;
    }
  }

  /// Mengembalikan tenggat [autoDeleteAt] berbasis [effectiveDisappearingMinutes]
  /// saat pembersihan terjadwal (scheduled wipe) dimatikan di level ruangan.
  static DateTime? resolveAutoDeleteAfterWipeOff({
    required DateTime createdAtUtc,
    required int effectiveDisappearingMinutes,
  }) {
    if (effectiveDisappearingMinutes <= 0) return null;
    return createdAtUtc.toUtc().add(
      Duration(minutes: effectiveDisappearingMinutes),
    );
  }

  /// Set pembersihan terjadwal level ruangan (One-Shot atau Daily).
  /// Memanggil RPC `set_room_scheduled_wipe`.
  Future<void> setRoomScheduledWipe({
    required String roomId,
    required String mode, // 'off' | 'one_shot' | 'daily'
    String? timeString, // e.g. '14:00:00'
    DateTime? targetAtUtc,
  }) async {
    final effectiveTargetUtc = mode == 'off' ? null : targetAtUtc?.toUtc();

    if (mode == 'off') {
      // 1. Simpan metadata wipe off terlebih dahulu agar
      //    updateRoomMessagesDisappearingDuration membaca status nonaktif.
      await LocalMessageDatabase.instance.saveRoomScheduledWipe(
        roomId: roomId,
        mode: mode,
        timeString: timeString,
        targetAtUtc: null,
      );

      var effectiveMinutes = 0;
      if (SupabaseService.isInitialized) {
        await _supabaseService.client.rpc(
          'set_room_scheduled_wipe',
          params: {
            'p_room_id': roomId,
            'p_time': timeString,
            'p_mode': mode,
            'p_target_at': null,
          },
        );
        effectiveMinutes = await getRoomDisappearingMinutes(roomId);
      }

      // 2. Pulihkan auto_delete_at pesan lokal ke aturan disappearing ruangan.
      await LocalMessageDatabase.instance
          .updateRoomMessagesDisappearingDuration(roomId, effectiveMinutes);

      // 3. Perbarui pool in-memory RAM secara aman dan pancarkan ke stream aktif.
      final pool = _activeRoomMessagePools[roomId];
      final controller = _activeRoomControllers[roomId];
      if (pool != null && pool.isNotEmpty) {
        for (final msg in pool.values.toList()) {
          final nextAutoDelete = resolveAutoDeleteAfterWipeOff(
            createdAtUtc: msg.createdAt.toUtc(),
            effectiveDisappearingMinutes: effectiveMinutes,
          );
          if (nextAutoDelete != null) {
            pool[msg.id] = msg.copyWith(autoDeleteAt: nextAutoDelete);
          } else {
            pool[msg.id] = msg.copyWith(clearAutoDeleteAt: true);
          }
        }
        if (controller != null && !controller.isClosed) {
          final sorted = pool.values.toList()
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
          controller.add(sorted);
        }
      }
      return;
    }

    // 1. Sinkronkan ke database lokal SQLite seketika agar konsisten secara offline & online
    await LocalMessageDatabase.instance.updateRoomMessagesAutoDelete(
      roomId,
      effectiveTargetUtc,
    );
    unawaited(
      LocalMessageDatabase.instance.saveRoomScheduledWipe(
        roomId: roomId,
        mode: mode,
        timeString: timeString,
        targetAtUtc: effectiveTargetUtc,
      ),
    );

    // 2. Perbarui pool in-memory RAM jika room sedang aktif dibuka
    final pool = _activeRoomMessagePools[roomId];
    final controller = _activeRoomControllers[roomId];
    if (pool != null && pool.isNotEmpty) {
      for (final msg in pool.values.toList()) {
        if (effectiveTargetUtc != null) {
          if (msg.autoDeleteAt == null ||
              msg.autoDeleteAt!.isAfter(effectiveTargetUtc)) {
            pool[msg.id] = msg.copyWith(autoDeleteAt: effectiveTargetUtc);
          }
        } else {
          pool[msg.id] = msg.copyWith(clearAutoDeleteAt: true);
        }
      }
      if (controller != null && !controller.isClosed) {
        final sorted = pool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        controller.add(sorted);
      }
    }

    // 3. Panggil RPC di Supabase backend jika Supabase telah terinisialisasi
    if (SupabaseService.isInitialized) {
      await _supabaseService.client.rpc(
        'set_room_scheduled_wipe',
        params: {
          'p_room_id': roomId,
          'p_time': timeString,
          'p_mode': mode,
          'p_target_at': effectiveTargetUtc?.toIso8601String(),
        },
      );
    }
  }

  /// Ambil setelan pembersihan terjadwal level ruangan.
  Future<Map<String, dynamic>?> getRoomScheduledWipe(String roomId) async {
    try {
      final room = await _supabaseService.client
          .from('chat_rooms')
          .select(
            'scheduled_wipe_time, scheduled_wipe_mode, scheduled_wipe_target_at, disappearing_hours',
          )
          .eq('id', roomId)
          .maybeSingle()
          .timeout(const Duration(seconds: 4));
      if (room != null) {
        final mode = room['scheduled_wipe_mode'] as String? ?? 'off';
        final timeStr = room['scheduled_wipe_time'] as String?;
        final targetStr = room['scheduled_wipe_target_at'] as String?;
        final targetUtc = targetStr != null
            ? DateTime.tryParse(targetStr)?.toUtc()
            : null;
        unawaited(
          LocalMessageDatabase.instance.saveRoomScheduledWipe(
            roomId: roomId,
            mode: mode,
            timeString: timeStr,
            targetAtUtc: targetUtc,
          ),
        );
        return room;
      }
    } catch (_) {}

    // Fallback: baca dari cache lokal jika offline / network gagal
    try {
      return await LocalMessageDatabase.instance.getRoomScheduledWipe(roomId);
    } catch (_) {
      return null;
    }
  }

  /// Eksekusi pembersihan riwayat chat sekarang (manual / timer terpicu).
  /// Memanggil RPC `execute_room_scheduled_wipe` terlebih dahulu (P2-2).
  /// Jika ditahan oleh Legal Hold server (`LEGAL_HOLD_BLOCKED`), data lokal tetap
  /// dipertahankan dan mengembalikan status [RoomDeletionOutcome.heldByLegalHold].
  Future<({RoomDeletionOutcome outcome, int deletedCount})>
      executeRoomScheduledWipe(
    String roomId, {
    String? mode,
    String? timeString,
    DateTime? targetAtUtc,
    @visibleForTesting Future<int> Function(String roomId)? rpcOverride,
  }) async {
    String effectiveMode = mode ?? 'off';
    String? effectiveTimeString = timeString;
    DateTime? effectiveTargetAtUtc = targetAtUtc?.toUtc();
    if (mode == null) {
      try {
        final cachedWipe = await LocalMessageDatabase.instance
            .getRoomScheduledWipe(roomId);
        if (cachedWipe != null) {
          effectiveMode = cachedWipe['scheduled_wipe_mode'] as String? ?? 'off';
          effectiveTimeString ??= cachedWipe['scheduled_wipe_time'] as String?;
          final targetStr = cachedWipe['scheduled_wipe_target_at'] as String?;
          if (effectiveTargetAtUtc == null && targetStr != null) {
            effectiveTargetAtUtc = DateTime.tryParse(targetStr)?.toUtc();
          }
        }
      } catch (_) {}
    }

    final int deletedCount;
    try {
      if (rpcOverride != null) {
        deletedCount = await rpcOverride(roomId);
      } else {
        final result = await _supabaseService.client.rpc(
          'execute_room_scheduled_wipe',
          params: {'p_room_id': roomId},
        );
        deletedCount = (result as int?) ?? 0;
      }
    } catch (e) {
      if (isLegalHoldBlockedError(e)) {
        return (outcome: RoomDeletionOutcome.heldByLegalHold, deletedCount: 0);
      }
      return (outcome: RoomDeletionOutcome.failed, deletedCount: 0);
    }

    // Server sukses menghapus: bersihkan pool RAM & SQLCipher hanya sampai cutoff target
    final cutoffUtc = effectiveTargetAtUtc ?? DateTime.now().toUtc();
    final pool = _activeRoomMessagePools[roomId];
    final controller = _activeRoomControllers[roomId];
    if (pool != null) {
      final expiredIds = pool.entries
          .where((e) => !e.value.createdAt.toUtc().isAfter(cutoffUtc))
          .map((e) => e.key)
          .toList();
      for (final msgId in expiredIds) {
        pool.remove(msgId);
        _decryptedContentCache.remove(msgId);
      }
      if (expiredIds.isNotEmpty && controller != null && !controller.isClosed) {
        final sorted = pool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        controller.add(sorted);
      }
    }

    await LocalMessageDatabase.instance.executeRoomScheduledWipeLocal(
      roomId,
      cutoffUtc,
    );
    if (effectiveMode == 'daily') {
      final nowUtc = DateTime.now().toUtc();
      var nextTarget = (effectiveTargetAtUtc ?? nowUtc).add(
        const Duration(days: 1),
      );
      while (!nextTarget.isAfter(nowUtc)) {
        nextTarget = nextTarget.add(const Duration(days: 1));
      }
      await LocalMessageDatabase.instance.saveRoomScheduledWipe(
        roomId: roomId,
        mode: 'daily',
        timeString: effectiveTimeString,
        targetAtUtc: nextTarget,
      );
    } else {
      await LocalMessageDatabase.instance.saveRoomScheduledWipe(
        roomId: roomId,
        mode: 'off',
        timeString: null,
        targetAtUtc: null,
      );
    }
    return (outcome: RoomDeletionOutcome.completed, deletedCount: deletedCount);
  }

  /// Set status Burn on Exit (Hapus pesan saat keluar layar obrolan).
  Future<void> setRoomBurnOnExit(String roomId, bool enabled) async {
    await _supabaseService.client.rpc(
      'set_room_burn_on_exit',
      params: {'p_room_id': roomId, 'p_enabled': enabled},
    );
  }

  /// Dapatkan status Burn on Exit untuk sebuah room.
  Future<bool> getRoomBurnOnExit(String roomId) async {
    try {
      final room = await _supabaseService.client
          .from('chat_rooms')
          .select('burn_on_exit')
          .eq('id', roomId)
          .maybeSingle();
      return (room?['burn_on_exit'] as bool?) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Eksekusi penghapusan pesan saat keluar room (Burn on Exit) (P2-2).
  /// Memanggil RPC `execute_room_burn_on_exit` terlebih dahulu sebelum menghapus
  /// jejak lokal (memori, SQLite, cache OS). Jika ditahan Legal Hold server,
  /// data lokal tidak dihapus dan mengembalikan [RoomDeletionOutcome.heldByLegalHold].
  Future<RoomDeletionOutcome> executeRoomBurnOnExit(
    String roomId, {
    @visibleForTesting Future<void> Function(String roomId)? rpcOverride,
  }) async {
    try {
      if (rpcOverride != null) {
        await rpcOverride(roomId);
      } else {
        await _supabaseService.client.rpc(
          'execute_room_burn_on_exit',
          params: {'p_room_id': roomId},
        );
      }
    } catch (e) {
      if (isLegalHoldBlockedError(e)) {
        return RoomDeletionOutcome.heldByLegalHold;
      }
      return RoomDeletionOutcome.failed;
    }

    // Server sukses membakar: bersihkan cache RAM, SQLCipher, & file cache temporer
    _decryptedContentCache.clear();
    _decryptedUpdatedAtCache.clear();
    final pool = _activeRoomMessagePools[roomId];
    final controller = _activeRoomControllers[roomId];
    if (pool != null) {
      pool.clear();
      if (controller != null && !controller.isClosed) {
        controller.add(const []);
      }
    }

    await LocalMessageDatabase.instance.deleteRoomMessages(roomId);
    await LocalMessageDatabase.instance.deleteRoomCalls(roomId);
    unawaited(_cleanupTemporaryCache());
    return RoomDeletionOutcome.completed;
  }

  /// Membersihkan file temporer gambar dan audio rekaman agar tidak meninggalkan jejak forensik.
  Future<void> _cleanupTemporaryCache() async {
    try {
      final tempDir = await getTemporaryDirectory();
      if (await tempDir.exists()) {
        await AegisShredderService.instance.shredDirectoryContents(
          tempDir.path,
        );
      }
    } catch (_) {}
  }

  /// Set pesan menghilang override untuk satu room (backward compatibility).
  Future<void> updateRoomDisappearingOverride(String roomId, int? hours) async {
    await updateRoomDisappearingHours(roomId, hours ?? 0);
  }

  /// Arsipkan room (sembunyikan dari daftar utama).
  Future<void> archiveRoom(String roomId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;
    await _supabaseService.client
        .from('room_participants')
        .update({'is_archived': true})
        .eq('room_id', roomId)
        .eq('profile_id', userId);
  }

  /// Batalkan arsip room.
  Future<void> unarchiveRoom(String roomId) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) return;
    await _supabaseService.client
        .from('room_participants')
        .update({'is_archived': false})
        .eq('room_id', roomId)
        .eq('profile_id', userId);
  }

  /// Membuat room obrolan grup baru.
  Future<String> createGroupRoom({
    required String name,
    String? avatarUrl,
    String? description,
    required List<String> participantIds,
    int? defaultDisappearingHours,
  }) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null) throw Exception('Not authenticated');

    final response = await _supabaseService.client.rpc(
      'create_group_room',
      params: {
        'p_name': name,
        'p_avatar_url': avatarUrl,
        'p_description': description,
        'p_participant_ids': participantIds,
      },
    );
    if (response is! String || response.isEmpty) {
      throw Exception('Gagal membuat ruang grup.');
    }

    // Grup baru otomatis terdaftar sebagai enkripsi v1 (Signal Sender Keys)
    _recordRoomEncryptionVersion(response, 1);
    _roomTypeCache[response] = 'group';

    // Distribusikan Sender Key HANYA ke partisipan yang benar-benar aktif
    // (menghormati undangan pending bagi penerima mode approved_only).
    try {
      final activeRows = await _supabaseService.client
          .from('room_participants')
          .select('profile_id')
          .eq('room_id', response)
          .isFilter('deleted_at', null);
      final activeMemberIds = (activeRows as List)
          .map((e) => (e as Map)['profile_id'] as String?)
          .whereType<String>()
          .where((id) => id != userId)
          .toList(growable: false);

      if (activeMemberIds.isNotEmpty) {
        unawaited(
          distributeAfterCreateGroup(
            distributionService: GroupKeyDistributionService.instance,
            groupId: response,
            currentUserId: userId,
            activeMemberIds: activeMemberIds,
          ),
        );
      }
    } catch (_) {}

    if (defaultDisappearingHours != null && defaultDisappearingHours > 0) {
      try {
        await updateRoomDisappearingDuration(
          response,
          defaultDisappearingHours * 60,
        );
      } catch (_) {}
    }
    return response;
  }

  /// Menyematkan atau melepas sematan pesan grup (khusus owner & admin via RPC).
  Future<Map<String, dynamic>> pinGroupMessage(
    String roomId,
    String? messageId,
  ) async {
    final res = await _supabaseService.client.rpc(
      'pin_group_message',
      params: {'p_room_id': roomId, 'p_message_id': messageId},
    );
    return Map<String, dynamic>.from((res as Map?) ?? const {});
  }

  /// Mendapatkan detail informasi & peserta grup.
  Future<Map<String, dynamic>?> getGroupDetails(String roomId) async {
    try {
      Map<String, dynamic>? roomResp;
      try {
        roomResp = await _supabaseService.client
            .from('chat_rooms')
            .select(
              'id, name, avatar_url, description, created_by, created_at, is_announcement_only, members_can_edit_info, members_can_invite, encryption_version, pinned_message_id, pinned_message_created_at, pinned_at, pinned_by',
            )
            .eq('id', roomId)
            .maybeSingle()
            .timeout(const Duration(seconds: 8));
      } catch (_) {
        // Fallback jika kolom migration 115/117 belum dieksekusi di database
        roomResp = await _supabaseService.client
            .from('chat_rooms')
            .select('id, name, avatar_url, description, created_by, created_at')
            .eq('id', roomId)
            .maybeSingle()
            .timeout(const Duration(seconds: 8));
      }

      if (roomResp == null) return null;
      final encVer = roomResp['encryption_version'] as int?;
      if (encVer != null) {
        _recordRoomEncryptionVersion(roomId, encVer);
      }
      _roomTypeCache[roomId] = 'group';

      // Ambil daftar peserta dari room_participants
      final participantsRaw = await _supabaseService.client
          .from('room_participants')
          .select('profile_id, role, joined_at, history_cleared_at')
          .eq('room_id', roomId)
          .isFilter('deleted_at', null)
          .timeout(const Duration(seconds: 8));

      final participantsList = List<Map<String, dynamic>>.from(
        (participantsRaw as List).map(
          (e) => Map<String, dynamic>.from(e as Map),
        ),
      );

      final profileIds = participantsList
          .map((p) => p['profile_id'] as String?)
          .whereType<String>()
          .toSet()
          .toList();

      final Map<String, Map<String, dynamic>> profilesMap = {};
      if (profileIds.isNotEmpty) {
        try {
          final profilesResp = await _supabaseService.client
              .from('public_profiles')
              .select('id, username, full_name, display_name, avatar_url')
              .inFilter('id', profileIds)
              .timeout(const Duration(seconds: 8));

          for (final row in (profilesResp as List)) {
            final m = Map<String, dynamic>.from(row as Map);
            final id = m['id'] as String?;
            if (id != null) {
              profilesMap[id] = m;
            }
          }
        } catch (_) {}
      }

      // Gabungkan profil ke masing-masing item peserta
      for (final p in participantsList) {
        final pid = p['profile_id'] as String;
        p['public_profiles'] =
            profilesMap[pid] ??
            {
          'id': pid,
          'display_name': 'Anggota',
          'username': '',
          'avatar_url': null,
        };
      }

      // Deteksi penyusutan maupun penambahan anggota untuk pengamat pasif
      // (Temuan 2, Brief §4.2 & distribusi SKDM semua anggota aktif).
      final currentUserId = _supabaseService.currentUserId;
      if (currentUserId != null &&
          encVer != null &&
          encVer >= 1 &&
          profileIds.isNotEmpty) {
        unawaited(
          GroupKeyDistributionService.instance.checkAndRekeyIfMembershipShrunk(
            groupId: roomId,
            currentUserId: currentUserId,
            currentMemberIds: profileIds,
          ),
        );
      }

      return {'room': roomResp, 'participants': participantsList};
    } catch (_) {
      return null;
    }
  }

  /// R4c: Distribusi SKDM sesudah pembuatan grup tanpa menelan laporan gagal.
  /// Penerima yang berhasil tercatat oleh jalur detailed untuk deteksi shrink.
  @visibleForTesting
  static Future<SkdmDistributionReport> distributeAfterCreateGroup({
    required GroupKeyDistributionService distributionService,
    required String groupId,
    required String currentUserId,
    required List<String> activeMemberIds,
  }) async {
    try {
      final report = await distributionService
          .distributeSenderKeyToGroupMembers(
        groupId: groupId,
        currentUserId: currentUserId,
        memberUserIds: activeMemberIds,
      );
      if (report.hasAnyFailure) {
        debugPrint(
          '[ChatRepository] Distribusi SKDM awal grup belum tuntas '
          '(room=$groupId, identityPublished=${report.identityPublished}, '
          'succeeded=${report.succeeded}, failed=${report.failed}, '
          'ledgerPersistFailed=${report.ledgerPersistFailed})',
        );
      }
      return report;
    } catch (e) {
      debugPrint(
        '[ChatRepository] Gagal distribusi SKDM awal grup '
        '(room=$groupId): ${e.runtimeType}',
      );
      return const SkdmDistributionReport(
        attempted: 0,
        succeeded: 0,
        failed: 0,
        identityPublished: false,
      );
    }
  }

  /// R2a: Distribusi SKDM ke anggota yang baru ditambahkan tanpa memajukan
  /// penanda sebelum distribusi berhasil.
  @visibleForTesting
  static Future<SkdmDistributionReport> distributeToAddedGroupParticipants({
    required GroupKeyDistributionService distributionService,
    required String roomId,
    required String currentUserId,
    required List<String> addedIds,
  }) async {
    try {
      final report = await distributionService
          .distributeSenderKeyToGroupMembers(
        groupId: roomId,
        currentUserId: currentUserId,
        memberUserIds: addedIds,
        forceResend: true,
      );
      if (report.hasAnyFailure) {
        debugPrint(
          '[ChatRepository] Distribusi SKDM ke anggota baru belum tuntas '
          '(room=$roomId, identityPublished=${report.identityPublished}, '
          'succeeded=${report.succeeded}, failed=${report.failed}, '
          'ledgerPersistFailed=${report.ledgerPersistFailed})',
        );
      }
      return report;
    } catch (e) {
      debugPrint(
        '[ChatRepository] Gagal distribusi SKDM ke anggota baru '
        '(room=$roomId): ${e.runtimeType}',
      );
      return const SkdmDistributionReport(
        attempted: 0,
        succeeded: 0,
        failed: 0,
        identityPublished: false,
      );
    }
  }

  /// Menambahkan anggota baru (atau menghidupkan kembali mantan anggota) ke
  /// grup yang sudah ada via RPC `add_group_members` SECURITY DEFINER.
  ///
  /// Mengembalikan daftar `profile_id` yang benar-benar menjadi aktif
  /// (kompatibel dengan alur undangan grup pending / T3 di masa depan).
  Future<List<String>> addGroupParticipants(
    String roomId,
    List<String> profileIds,
  ) async {
    final userId = _supabaseService.currentUserId;
    if (userId == null || profileIds.isEmpty) return const <String>[];

    final response = await _supabaseService.client.rpc(
      'add_group_members',
      params: {'p_room_id': roomId, 'p_profile_ids': profileIds},
    );

    final addedIds = response is List
        ? response.whereType<String>().toList(growable: false)
        : const <String>[];

    if (addedIds.isEmpty) return addedIds;

    // Distribusikan Sender Key pengundang ke anggota yang benar-benar aktif jika grup E2EE (v1+)
    // R2a: Jangan memajukan penanda sebelum distribusi; detailed mencatat penerima yang berhasil.
    final encVersion = await getRoomEncryptionVersion(roomId);
    if (encVersion >= 1) {
      unawaited(
        distributeToAddedGroupParticipants(
          distributionService: GroupKeyDistributionService.instance,
          roomId: roomId,
          currentUserId: userId,
          addedIds: addedIds,
        ),
      );
    }

    return addedIds;
  }

  /// Mengeluarkan anggota dari grup via RPC (Owner/Admin).
  Future<void> removeGroupParticipant(String roomId, String profileId) async {
    await _supabaseService.client.rpc(
      'remove_group_member',
      params: {'p_room_id': roomId, 'p_target_profile_id': profileId},
    );

    // Rekeying otomatis untuk grup E2EE (v1+) sesuai Bab §4.2
    final userId = _supabaseService.currentUserId;
    if (userId != null) {
      final encVersion = await getRoomEncryptionVersion(roomId);
      if (encVersion >= 1) {
        try {
          final membersResp = await _supabaseService.client
              .from('room_participants')
              .select('profile_id')
              .eq('room_id', roomId)
              .isFilter('deleted_at', null);
          final remainingIds = (membersResp as List)
              .map((r) => r['profile_id'] as String)
              .where((id) => id != userId && id != profileId)
              .toList();
          unawaited(
            GroupKeyDistributionService.instance
                .rekeyGroupOnMembershipChange(
                  groupId: roomId,
                  currentUserId: userId,
                  remainingMemberIds: remainingIds,
                  excludedMemberId: profileId,
                )
                .then((report) {
                  if (report.hasAnyFailure) {
                    debugPrint(
                      'Rekeying grup $roomId pasca-hapus anggota belum tuntas '
                      '(identityPublished=${report.identityPublished}, '
                      'failed=${report.failed}).',
                    );
                  }
                }),
          );
        } catch (_) {}
      }
    }
  }

  /// Keluar dari grup via RPC (dengan proteksi transfer kepemilikan jika Owner).
  Future<void> leaveGroup(String roomId) async {
    await _supabaseService.client.rpc(
      'leave_group',
      params: {'p_room_id': roomId},
    );
    await LocalMessageDatabase.instance.deleteCachedRoom(roomId);
    unawaited(SqlCipherSenderKeyStore.instance.clearGroup(roomId));
  }

  /// Mengangkat anggota menjadi Admin grup (Khusus Owner).
  Future<void> promoteGroupAdmin(String roomId, String targetProfileId) async {
    await _supabaseService.client.rpc(
      'promote_group_admin',
      params: {'p_room_id': roomId, 'p_target_profile_id': targetProfileId},
    );
  }

  /// Mencabut hak Admin anggota menjadi Member biasa (Khusus Owner).
  Future<void> demoteGroupAdmin(String roomId, String targetProfileId) async {
    await _supabaseService.client.rpc(
      'demote_group_admin',
      params: {'p_room_id': roomId, 'p_target_profile_id': targetProfileId},
    );
  }

  /// Mengalihkan kepemilikan grup ke anggota lain (Khusus Owner).
  Future<void> transferGroupOwnership(String roomId, String newOwnerId) async {
    await _supabaseService.client.rpc(
      'transfer_group_ownership',
      params: {'p_room_id': roomId, 'p_new_owner_id': newOwnerId},
    );
  }

  /// Memperbarui metadata grup (Nama, Deskripsi, Foto).
  Future<void> updateGroupInfo({
    required String roomId,
    String? name,
    String? description,
    String? avatarUrl,
  }) async {
    try {
      await _supabaseService.client.rpc(
        'update_group_info',
        params: {
          'p_room_id': roomId,
          'p_name': name,
          'p_description': description,
          'p_avatar_url': avatarUrl,
        },
      );
    } catch (_) {
      // Fallback langsung update tabel chat_rooms jika RPC belum tersedia
      final updates = <String, dynamic>{};
      if (name != null && name.trim().isNotEmpty) {
        updates['name'] = name.trim();
      }
      if (description != null) {
        updates['description'] = description;
      }
      if (avatarUrl != null) {
        updates['avatar_url'] = avatarUrl;
      }
      if (updates.isNotEmpty) {
        await _supabaseService.client
            .from('chat_rooms')
            .update(updates)
            .eq('id', roomId);
      }
    }
  }

  /// Memperbarui izin grup (Mode Siaran, Edit Info, Undang Anggota).
  Future<void> updateGroupPermissions({
    required String roomId,
    required bool isAnnouncementOnly,
    required bool membersCanEditInfo,
    required bool membersCanInvite,
  }) async {
    await _supabaseService.client.rpc(
      'update_group_permissions',
      params: {
        'p_room_id': roomId,
        'p_is_announcement_only': isAnnouncementOnly,
        'p_members_can_edit_info': membersCanEditInfo,
        'p_members_can_invite': membersCanInvite,
      },
    );
  }

  /// Membubarkan grup secara permanen (Khusus Owner).
  Future<void> disbandGroup(String roomId) async {
    await _supabaseService.client.rpc(
      'disband_group',
      params: {'p_room_id': roomId},
    );
    await LocalMessageDatabase.instance.deleteCachedRoom(roomId);
  }

  /// Mengunggah foto avatar grup ke storage bucket 'avatars' setelah
  /// selalu melakukan re-encode 512/q82 fail-closed (EX-04).
  Future<String?> uploadGroupAvatar(File imageFile, String roomId) async {
    File? sanitizedFile;
    try {
      final userId = _supabaseService.currentUserId;
      if (userId == null) return null;

      final fileToUpload = await MediaCompressor.compressImage(
        imageFile,
        shredOriginal: false,
        maxDimension: 512,
        qualityOverride: 82,
      );
      if (fileToUpload.absolute.path != imageFile.absolute.path) {
        sanitizedFile = fileToUpload;
      }

      final bytes = await fileToUpload.readAsBytes();
      final filename = 'group_${const Uuid().v4()}.jpg';
      final path = '$userId/$filename';

      await _supabaseService.client.storage
          .from('avatars')
          .uploadBinary(
            path,
            bytes,
            fileOptions: const FileOptions(
              upsert: true,
              contentType: 'image/jpeg',
            ),
          );

      return _supabaseService.client.storage.from('avatars').getPublicUrl(path);
    } catch (_) {
      return null;
    } finally {
      if (sanitizedFile != null) {
        await AegisShredderService.instance.shredFile(sanitizedFile.path);
      }
    }
  }
}

/// Ekstensi pagination jendela pesan untuk [ChatRepository] (A3).
/// Didefinisikan sebagai extension agar implementasi mock/fake `implements ChatRepository`
/// pada test suite tidak wajib meng-override metode pagination ini.
extension ChatRepositoryPagination on ChatRepository {
  /// Menandakan apakah masih tersedia pesan lebih lama di SQLite lokal untuk [roomId].
  bool hasMoreOlderMessages(String roomId) =>
      _roomHasMoreOlderMessages[roomId] ?? false;

  /// Memuat satu halaman pesan yang lebih lama ke dalam [_activeRoomMessagePools]
  /// untuk [roomId] dan memancarkannya ke stream aktif. Mengembalikan jumlah pesan
  /// baru yang berhasil ditambahkan ke pool.
  Future<int> loadOlderMessages(
    String roomId, {
    int pageSize = ChatRepository.defaultRoomPageSize,
  }) async {
    final activePool = _activeRoomMessagePools[roomId];
    if (activePool == null) return 0;
    if (_roomLoadingOlderMessages[roomId] == true) return 0;

    _roomLoadingOlderMessages[roomId] = true;
    try {
      DateTime? cursor = _roomOldestCursor[roomId];
      if (cursor == null && activePool.isNotEmpty) {
        cursor = activePool.values
            .map((m) => m.createdAt.toUtc())
            .reduce((a, b) => a.isBefore(b) ? a : b);
      }
      if (cursor == null) {
        _roomHasMoreOlderMessages[roomId] = false;
        return 0;
      }

      final fetched = await LocalMessageDatabase.instance.getMessagesForRoom(
        roomId,
        limit: pageSize,
        beforeCreatedAt: cursor,
      );
      if (fetched.isEmpty) {
        _roomHasMoreOlderMessages[roomId] = false;
        return 0;
      }

      final oldestFetched = fetched.first.createdAt.toUtc();
      _roomOldestCursor[roomId] = oldestFetched;

      final historyCleared =
          _roomHistoryClearedAt[roomId] ?? _lastKnownHistoryClearedAt[roomId];
      final hiddenIds = _roomHiddenMessageIds[roomId];
      final reachedClearBoundary =
          historyCleared != null &&
          !ChatRepository.isAllowedByHistoryClearedAt(
            oldestFetched,
            historyCleared,
          );
      _roomHasMoreOlderMessages[roomId] =
          !reachedClearBoundary && fetched.length >= pageSize;

      final now = DateTime.now().toUtc();
      var addedCount = 0;
      var sawLegacySentinel = false;
      for (final lm in fetched) {
        if (!ChatRepository.isAllowedByHistoryClearedAt(
          lm.createdAt,
          historyCleared,
        )) {
          continue;
        }
        if (lm.isSilentDeleted ||
            (hiddenIds != null && hiddenIds.contains(lm.id))) {
          continue;
        }
        if (lm.autoDeleteAt != null && lm.autoDeleteAt!.isBefore(now)) {
          continue;
        }
        final isSentinel =
            E2eeService.isUndecryptable(lm.content) ||
            GroupE2eeService.isUndecryptable(lm.content);
        if (isSentinel) {
          // Jangan hapus sentinel lama sebelum retry server; tampilkan di pool
          // tanpa memasukkannya ke cache plaintext dan picu sync room.
          sawLegacySentinel = true;
          final resolution = ChatRepository.resolvePoolMessageUpdate(
            incoming: lm.copyWith(isPermanentDecryptFailure: false),
            existing: activePool[lm.id],
            cachedPlaintext: _decryptedContentCache[lm.id],
          );
          final next = resolution.messageToStore;
          if (next != null) {
            if (!activePool.containsKey(lm.id)) addedCount++;
            activePool[lm.id] = next;
          }
          continue;
        }
        _decryptedContentCache[lm.id] = lm.content;
        _decryptedUpdatedAtCache[lm.id] = lm.updatedAt.toUtc();
        if (!activePool.containsKey(lm.id)) {
          addedCount++;
        }
        activePool[lm.id] = lm;
      }

      if (sawLegacySentinel && !LocalMessageDatabase.instance.isDecoy) {
        unawaited(syncRoomMessagesNow(roomId));
      }

      final activeCtrl = _activeRoomControllers[roomId];
      if (addedCount > 0 && activeCtrl != null && !activeCtrl.isClosed) {
        final sorted = activePool.values.toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
        activeCtrl.add(sorted);
      }

      return addedCount;
    } finally {
      _roomLoadingOlderMessages[roomId] = false;
    }
  }

  /// Memuat halaman-halaman antara jika [query] cocok dengan pesan di luar
  /// jendela pagination yang saat ini termuat di memori.
  Future<int> loadOlderMessagesForSearch(
    String roomId,
    String query, {
    int pageSize = ChatRepository.defaultRoomPageSize,
  }) async {
    if (!hasMoreOlderMessages(roomId)) return 0;
    final targetCreatedAt = await LocalMessageDatabase.instance
        .findOldestMatchingMessageCreatedAt(roomId, query);
    if (targetCreatedAt == null) return 0;

    var totalAdded = 0;
    while (hasMoreOlderMessages(roomId)) {
      final oldestCursor = _roomOldestCursor[roomId];
      if (oldestCursor != null && !targetCreatedAt.isBefore(oldestCursor)) {
        break;
      }
      final prevCursor = oldestCursor;
      final added = await loadOlderMessages(roomId, pageSize: pageSize);
      totalAdded += added;
      if (_roomOldestCursor[roomId] == prevCursor) break;
    }
    return totalAdded;
  }
}
