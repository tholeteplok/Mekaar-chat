import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthState;
import '../../../core/utils/profile_name_resolver.dart';

import '../../../core/constants/strings.dart';
import '../../../core/services/locked_notification_policy.dart';
import '../../../core/utils/emoji_shortcode_parser.dart';
import '../../../core/utils/message_preview_resolver.dart';
import '../../../data/models/group_sender_key_models.dart';
import '../../../data/models/message_model.dart';
import '../../../data/repositories/chat_repository.dart'
    show IncomingReactionNotificationEvent;
import '../../../data/services/decrypt_failure_classifier.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/group_e2ee_service.dart';
import '../../../data/services/group_key_distribution_service.dart';
import '../../../data/services/group_sender_key_store.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/notification_dedup_service.dart';
import '../../../data/services/opaque_notification_queue_service.dart';
import '../../../data/services/push_notification_service.dart';
import '../../../data/services/system_control_payload_guard.dart';
import '../../settings/providers/notification_preferences_provider.dart';
import '../../settings/providers/trip_monitor_scheduler.dart';
import 'chat_provider.dart';
import 'emoji_pack_provider.dart';
import 'private_vault_provider.dart';
import '../../settings/providers/privacy_provider.dart';
import '../../../features/auth/providers/auth_provider.dart';
import '../../../features/auth/providers/auto_lock_provider.dart';
import 'app_realtime_listener.dart';
import 'call_invitation_listener.dart';
import 'call_state_provider.dart';
import 'sos_alert_listener.dart';

/// Predikat gerbang T29-1: saat ada sesi panggilan aktif, presentasi notifikasi
/// pesan foreground (banner / notifikasi lokal) diredam seluruhnya; pesan tetap
/// masuk daftar chat dan lencana unread.
bool shouldSuppressMessagePresentationDuringCall({
  required bool hasActiveCallSession,
  String? activeCallId,
}) =>
    hasActiveCallSession ||
    (activeCallId != null && activeCallId.trim().isNotEmpty);

/// Gerbang cutoff titik emisi notifikasi (C29): metadata tak diketahui
/// atau timestamp tak terbukti sesudah cutoff = jangan emisi/mutasi
/// apa pun. Cutoff kosong yang diketahui = tanpa batas.
bool cutoffAllowsNotificationEmission({
  required bool metaKnown,
  required DateTime? historyClearedAt,
  required DateTime? createdAtUtc,
}) {
  if (!metaKnown) return false;
  if (historyClearedAt == null) return true;
  if (createdAtUtc == null) return false;
  return createdAtUtc.toUtc().isAfter(historyClearedAt.toUtc());
}

/// Listener terpusat untuk notifikasi pesan masuk (Opsi A dari Implementation Plan).
///
/// Handler untuk Realtime `postgres_changes` pada tabel `messages` dengan
/// `eventType: INSERT` — channel dikelola bersama oleh [AppRealtimeListener]
/// (satu channel global terpadu, bukan per-listener). Untuk tiap baris:
///   1. Abaikan jika pengirim adalah user sendiri (broadcast echo).
///   2. Abaikan jika user sedang membuka room tersebut (activeRoomIdProvider)
///      — UX: tidak perlu notif saat sedang melihat percakapan.
///   3. Tampilkan notifikasi lokal + suara + haptik ringan via NotificationService.
///
/// Safety: blast radius dibatasi — hanya trigger saat app dalam foreground
/// (listener digerakkan oleh app lifecycle, bukan push server).
class MessageNotificationListener {
  final Ref _ref;
  bool _disposed = false;

  @visibleForTesting
  Future<void>? lastPendingInsertForTest;

  @visibleForTesting
  Future<void>? lastPendingReactionForTest;

  @visibleForTesting
  Duration reactionCoalesceWindow = const Duration(milliseconds: 350);

  @visibleForTesting
  DateTime Function() nowProvider = () => DateTime.now().toUtc();

  @visibleForTesting
  Future<bool> Function(String roomId)? isRoomMutedOverrideForTest;

  @visibleForTesting
  Future<String?> Function(String userId)? resolveProfileNameOverrideForTest;

  @visibleForTesting
  bool Function({required String roomId, required String otherUserId})?
  isRoomCloakedOverrideForTest;

  @visibleForTesting
  Future<({bool isKnown, DateTime? historyClearedAt})> Function(String roomId)?
  resolveHistoryClearedMetaOverrideForTest;

  @visibleForTesting
  static OpaqueNotificationQueueService? debugOpaqueQueueOverride;

  final Map<String, DateTime> _recentReactionKeys = {};
  final Map<
      String,
      ({
        Timer? timer,
        Completer<void> completer,
        IncomingReactionNotificationEvent event,
        String? sessionUserId,
        bool isGuestActive,
        AuthUnlockMode unlockMode,
      })>
  _pendingReactionCoalesce = {};

  MessageNotificationListener(this._ref) {
    _ref.listen<String?>(activeRoomIdProvider, (previous, next) {
      if (next != null && next.isNotEmpty) {
        unawaited(NotificationService.cancelMessageNotification(next));
        _cancelPendingReactionsForRoom(next);
      }
    });
    _ref.listen<AuthState>(authProvider, (previous, next) {
      if (previous?.user?.id != next.user?.id ||
          previous?.isGuestActive != next.isGuestActive ||
          previous?.unlockMode != next.unlockMode) {
        _resetReactionBuffers();
      }
    });
    try {
      _ref.read(chatRepositoryProvider).onIncomingV2ReactionApplied =
          handleV2ReactionEvent;
    } catch (_) {}
  }

  /// Dipanggil oleh [AppRealtimeListener] (channel global terpadu) saat ada
  /// INSERT di tabel messages.
  void handleInsert(PostgresChangePayload payload) {
    if (_disposed) return;
    final pending = _handleInsertGated(payload);
    lastPendingInsertForTest = pending;
    unawaited(pending);
  }

  Future<void> _handleInsertGated(PostgresChangePayload payload) async {
    if (_disposed) return;

    final newRow = payload.newRecord;
    final roomId = newRow['room_id'] as String?;
    final senderId = newRow['sender_id'] as String?;
    final content = newRow['content'] as String? ?? '';
    final isDeleted = newRow['is_deleted'] as bool? ?? false;
    final isEncrypted = newRow['is_encrypted'] as bool? ?? false;
    final isControlEvent = newRow['is_control_event'] as bool? ?? false;
    final msgType = newRow['msg_type'] as String? ?? 'text';

    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (roomId == null || senderId == null || currentUserId == null) return;
    if (isDeleted) return;

    // Gerbang Guest & Kunci Layar Pra-Dekripsi (D-C3):
    // 1. Saat mode Guest aktif dan pesan berasal dari kontak/room tersembunyi (vault),
    //    termasuk gema pesan sendiri (otherUserId: null bila senderId == currentUserId),
    //    hentikan seketika SEBELUM mutasi inbox, dekripsi, atau tulis ke LocalMessageDatabase.
    // 2. Saat layar terkunci (PIN aktif), JANGAN pernah mendekripsi pesan atau memajukan
    //    ratchet v2/Sender Keys; cukup tampilkan notifikasi generik sesuai kebijakan.
    final isGuestActive = _ref.read(authProvider).isGuestActive;
    final cloakCheckUserId = senderId == currentUserId ? null : senderId;
    final isCloakedInGuest =
        isGuestActive &&
        VaultIsolationHelper.isRoomCloaked(
          _ref,
          roomId: roomId,
          otherUserId: cloakCheckUserId,
        );
    if (isCloakedInGuest) {
      return;
    }

    // C29 / R10: Gerbang cutoff di TITIK EMISI, sebelum mutasi inbox
    // 0ms dan sebelum notifikasi generik terkunci. Pesan pra-cutoff /
    // metadata tak diketahui tidak pernah bocor ke inbox, pratinjau,
    // unread, atau generik terkunci. Paket kontrol dikecualikan dari
    // gerbang ini (tidak memutasi inbox; gerbang proses tetap berlaku).
    final isPotentialControlEarly =
        isControlEvent || (msgType == 'system' && isEncrypted);
    if (!isPotentialControlEarly && !LocalMessageDatabase.instance.isDecoy) {
      final createdAtRaw =
          DateTime.tryParse(newRow['created_at'] as String? ?? '')?.toUtc();
      try {
        final meta = resolveHistoryClearedMetaOverrideForTest != null
            ? await resolveHistoryClearedMetaOverrideForTest!(roomId)
            : await _ref
                  .read(chatRepositoryProvider)
                  .resolveHistoryClearedMeta(roomId);
        if (_disposed ||
            !cutoffAllowsNotificationEmission(
              metaKnown: meta.isKnown,
              historyClearedAt: meta.historyClearedAt,
              createdAtUtc: createdAtRaw,
            )) {
          return;
        }
      } catch (_) {
        return;
      }
    }

    final isLockScreenActive = _ref
        .read(autoLockControllerProvider)
        .isLockScreenActive;
    if (isLockScreenActive) {
      final isPotentialControlWhileLocked =
          isControlEvent || (msgType == 'system' && isEncrypted);
      if (senderId != currentUserId && !isPotentialControlWhileLocked) {
        final isVaultRestricted = VaultIsolationHelper.isRoomOrContactVaulted(
          _ref,
          roomId: roomId,
          otherUserId: senderId,
        );
        final lockedEnabled = _ref
            .read(notificationPreferencesProvider)
            .valueOrNull
            ?.lockedNotificationsEnabled;
        final policyAction = LockedNotificationPolicy.evaluate(
          isLocked: true,
          lockedNotificationsEnabled: lockedEnabled,
          kind: LockedNotificationKind.message,
          isVaultRestricted: isVaultRestricted,
          sessionMode: isGuestActive ? 'decoy' : 'master',
        );
        if (policyAction == LockedNotificationAction.showGeneric) {
          final isGroupRoom =
              (_ref.read(chatRoomsProvider).valueOrNull ?? const []).any(
                (r) => r['id'] == roomId && r['isGroup'] == true,
              );
          unawaited(
            NotificationService.showMessageNotification(
              title: 'Mekaar',
              body: 'Pesan baru',
              roomId: roomId,
              isGroup: isGroupRoom,
              isVaultLocked: true,
              allowInAppBanner: false,
            ),
          );
        }
      }
      return;
    }

    final activeRoomId = _ref.read(activeRoomIdProvider);
    final isCurrentlyInRoom = activeRoomId == roomId;
    final isFromOtherUser = senderId != currentUserId;
    final createdAt =
        DateTime.tryParse(newRow['created_at'] as String? ?? '')?.toUtc() ??
            DateTime.now().toUtc();

    if (isCurrentlyInRoom) {
      unawaited(NotificationService.cancelMessageNotification(roomId));
    }

    // 0ms Instant Inbox Mutation:
    // Jangan mutasi inbox jika pesan adalah event kontrol append-only v2 atau paket kontrol internal E2EE.
    final isPotentialControl =
        isControlEvent || (msgType == 'system' && isEncrypted);

    if (!isPotentialControl) {
      final instantPreview = formatPreviewText(
        msgType: msgType,
        content: content,
        isEncrypted: isEncrypted,
        isFromOtherUser: isFromOtherUser,
        createdAt: createdAt,
      );

      _ref
          .read(chatRoomsProvider.notifier)
          .updateLastMessageLocally(
        roomId: roomId,
        previewText: instantPreview,
        timestamp: createdAt,
        isFromOtherUser: isFromOtherUser,
        isCurrentlyInRoom: isCurrentlyInRoom,
      );
    }

    // Pembaruan Background Local-First:
    // Dekripsi background, simpan ke database SQLite lokal, dan kirim notifikasi sistem.
    final pending = _processLocalFirstUpdate(
      newRow: newRow,
      roomId: roomId,
      senderId: senderId,
      rawContent: content,
      isEncrypted: isEncrypted,
      msgType: msgType,
      isFromOtherUser: isFromOtherUser,
      isCurrentlyInRoom: isCurrentlyInRoom,
      currentUserId: currentUserId,
      createdAt: createdAt,
    );
    lastPendingInsertForTest = pending;
    unawaited(pending);
  }

  Future<void> _processLocalFirstUpdate({
    required Map<String, dynamic> newRow,
    required String roomId,
    required String senderId,
    required String rawContent,
    required bool isEncrypted,
    required String msgType,
    required bool isFromOtherUser,
    required bool isCurrentlyInRoom,
    required String currentUserId,
    required DateTime createdAt,
  }) async {
    String decryptedContent = rawContent;
    bool isPermanentDirectFailure = false;
    bool isGroupEnvelope = false;
    Message? messageObj;

    try {
      messageObj = Message.fromJson(newRow);
    } catch (_) {}

    final msgId = newRow['id'] as String?;
    final rowIsControlEvent = newRow['is_control_event'] == true;
    // Hanya short-circuit pra-dekripsi bila payload kosong/plaintext.
    // Paket kontrol terenkripsi WAJIB melewati decryptAndHandleDirectMessage agar
    // SKDM / group_sk_request terproses dan ratchet v2 tetap utuh.
    if ((!isEncrypted || rawContent.isEmpty) &&
        SystemControlPayloadGuard.isSystemControlRaw(
          msgType: msgType,
          content: rawContent,
          isControlEvent: rowIsControlEvent,
        )) {
      if (msgId != null) {
        unawaited(
          GroupKeyDistributionService.instance.markControlMessagesTerminal([
            msgId,
          ]),
        );
        unawaited(
          _ref
              .read(chatRepositoryProvider)
              .hideMessageForMe(msgId, roomId: roomId),
        );
      }
      return;
    }

    // C29 / R10: Hormati cutoff `history_cleared_at` agar pesan tertunda
    // pra-cutoff tidak pernah bocor ke cache, inbox, atau notifikasi.
    if (!LocalMessageDatabase.instance.isDecoy) {
      try {
        final meta = await _ref
            .read(chatRepositoryProvider)
            .resolveHistoryClearedMeta(roomId);
        if (!meta.isKnown) {
          // C29: metadata cutoff tak diketahui -> fail-closed, jangan
          // tampilkan/simpan notifikasi yang mungkin pra-cutoff.
          return;
        }
        if (meta.historyClearedAt != null &&
            !createdAt.toUtc().isAfter(meta.historyClearedAt!.toUtc())) {
          return;
        }
      } catch (_) {
        return;
      }
    }

    if (isEncrypted && rawContent.isNotEmpty) {
      try {
        if (GroupMessageEnvelope.tryParse(rawContent) != null) {
          isGroupEnvelope = true;
          try {
            final groupMsg =
                messageObj ??
                Message(
                  id: msgId ?? '',
                  roomId: roomId,
                  senderId: senderId,
                  content: rawContent,
                  type: MessageType.text,
                  createdAt: createdAt,
                  updatedAt: createdAt,
                  isEncrypted: true,
                );
            decryptedContent = await _ref
                .read(chatRepositoryProvider)
                .decryptGroupMessageOnce(
                  roomId: roomId,
                  msg: groupMsg,
                  rawEnvelopeJson: rawContent,
                );
          } on GroupE2eeSignatureException {
            final isGuestCloaked =
                GroupKeyDistributionService.instance.guestCloakGuard?.call(
                  roomId,
                  senderId,
                ) ??
                    false;
            final env = GroupMessageEnvelope.tryParse(rawContent);
            if (!LocalMessageDatabase.instance.isDecoy &&
                senderId != currentUserId &&
                !isGuestCloaked &&
                env != null &&
                env.keyId > 0) {
              unawaited(
                GroupKeyDistributionService.instance
                    .requestSenderKeyOnSignatureFailure(
                  groupId: roomId,
                  currentUserId: currentUserId,
                  targetSenderId: senderId,
                  keyId: env.keyId,
                ),
              );
            }
            // C22: signature failure = pending + pending durabel, bukan
            // undecryptable; keanggotaan null ditangani request di atas.
            if (!LocalMessageDatabase.instance.isDecoy &&
                senderId != currentUserId &&
                !isGuestCloaked &&
                env != null &&
                env.keyId > 0) {
              unawaited(
                GroupKeyDistributionService.instance.registerPendingKeyRequest(
                  groupId: roomId,
                  senderId: senderId,
                  keyId: env.keyId,
                ),
              );
            }
            decryptedContent = GroupE2eeService.pendingKeySentinel;
          } on GroupE2eeMissingSenderStateException catch (e) {
            final isGuestCloaked =
                GroupKeyDistributionService.instance.guestCloakGuard?.call(
                  roomId,
                  senderId,
                ) ??
                    false;
            if (!LocalMessageDatabase.instance.isDecoy &&
                senderId != currentUserId &&
                !isGuestCloaked) {
              // C16 / R6: Daftarkan pending durabel, tunggu syncPendingControlMessages,
              // coba dekripsi ulang dulu sebelum mengirim request SKDM.
              await GroupKeyDistributionService.instance
                  .registerPendingKeyRequest(
                groupId: roomId,
                senderId: senderId,
                keyId: e.keyId,
              );
              await GroupKeyDistributionService.instance
                  .syncPendingControlMessages()
                  .timeout(
                    const Duration(milliseconds: 1200),
                    onTimeout: () => 0,
                  );
              try {
                final retryMsg =
                    messageObj ??
                    Message(
                      id: msgId ?? '',
                      roomId: roomId,
                      senderId: senderId,
                      content: rawContent,
                      type: MessageType.text,
                      createdAt: createdAt,
                      updatedAt: createdAt,
                      isEncrypted: true,
                    );
                decryptedContent = await _ref
                    .read(chatRepositoryProvider)
                    .decryptGroupMessageOnce(
                      roomId: roomId,
                      msg: retryMsg,
                      rawEnvelopeJson: rawContent,
                    );
                // C15: hapus pending hanya bila plaintext terbukti, bukan
                // sentinel pending/undecryptable yang kembali tanpa throw.
                await GroupKeyDistributionService.instance
                    .resolvePendingKeyRequest(
                  groupId: roomId,
                  senderId: senderId,
                  keyId: e.keyId,
                  plaintextProven: decryptedContent.isNotEmpty &&
                      !GroupE2eeService.isUndecryptable(decryptedContent),
                );
              } on GroupE2eeMissingSenderStateException {
                unawaited(
                  GroupKeyDistributionService.instance
                      .requestSenderKeyFromMember(
                    groupId: roomId,
                    currentUserId: currentUserId,
                    targetSenderId: senderId,
                    keyId: e.keyId,
                  ),
                );
                decryptedContent = GroupE2eeService.pendingKeySentinel;
              }
            } else {
              decryptedContent = GroupE2eeService.pendingKeySentinel;
            }
          } on SenderKeyStorageException {
            // C22 / R8: Error storage transient — tetap pending, jangan jadi undecryptable.
            decryptedContent = GroupE2eeService.pendingKeySentinel;
          }
        } else if (messageObj != null) {
          final res = await _ref
              .read(chatRepositoryProvider)
              .decryptAndHandleDirectMessage(
                roomId: roomId,
                msg: messageObj,
                currentUserId: currentUserId,
              );
          if (res.isControl) {
            return;
          }
          decryptedContent = res.content;
          isPermanentDirectFailure = res.isPermanentDecryptFailure;
        } else {
          final outcome = await E2eeService.instance.decryptForRoomDetailed(
            roomId,
            rawContent,
          );
          decryptedContent = outcome.content;
          isPermanentDirectFailure = outcome.isPermanentFailure;
        }
        if (messageObj != null) {
          messageObj = messageObj.copyWith(content: decryptedContent);
        }
      } catch (e) {
        // C22 classifier bersama: error generik notifikasi tidak pernah
        // undecryptable — pending transient agar dicoba lagi.
        decryptedContent = DecryptFailureClassifier.sentinelFor(
          DecryptFailureClassifier.classify(e),
        );
      }
    }

    // Intersepsi paket kontrol sistem E2EE (SKDM / SK Request) sebelum menyimpan ke lokal atau mengirim notifikasi.
    // Payload kontrol internal TIDAK BOLEH pernah lolos ke DB lokal, preview, atau notifikasi (A2, A4).
    if (SystemControlPayloadGuard.isSystemControlRaw(
      msgType: msgType,
      content: decryptedContent,
      isControlEvent: rowIsControlEvent,
    )) {
      var shouldHide = senderId == currentUserId;
      if (senderId != currentUserId &&
          decryptedContent != rawContent &&
          !E2eeService.isUndecryptable(decryptedContent)) {
        try {
          final outcome = await GroupKeyDistributionService.instance
              .handleIncomingSystemControlMessageWithOutcome(
            senderId: senderId,
            currentUserId: currentUserId,
            rawContent: decryptedContent,
          );
          shouldHide = outcome != SystemControlProcessOutcome.transientFailure;
        } catch (e) {
          debugPrint(
            '[MessageNotificationListener] Gagal memproses kontrol ($msgId): ${e.runtimeType}',
          );
          shouldHide = false;
        }
      }
      if (shouldHide && msgId != null) {
        unawaited(
          _ref
              .read(chatRepositoryProvider)
              .hideMessageForMe(msgId, roomId: roomId),
        );
      }
      return;
    }

    // Re-cek gerbang lock & Guest/vault sesudah await dekripsi agar hasil
    // dekripsi lama tidak pernah bocor ke cache, pool, atau notifikasi sesi berikutnya.
    if (_disposed) return;
    if (_ref.read(autoLockControllerProvider).isLockScreenActive) {
      return;
    }
    final isGuestNow = _ref.read(authProvider).isGuestActive;
    final cloakCheckNow = senderId == currentUserId ? null : senderId;
    if (isGuestNow &&
        VaultIsolationHelper.isRoomCloaked(
          _ref,
          roomId: roomId,
          otherUserId: cloakCheckNow,
        )) {
      return;
    }

    final isDecryptionFailed =
        isEncrypted &&
        (decryptedContent == rawContent ||
            E2eeService.isUndecryptable(decryptedContent) ||
            GroupE2eeService.isUndecryptable(decryptedContent));

    if (rowIsControlEvent && isDecryptionFailed && !isPermanentDirectFailure) {
      return;
    }

    if (messageObj != null && !isDecryptionFailed) {
      final isMasterVaultLocked = VaultIsolationHelper.isRoomCloaked(
        _ref,
        roomId: roomId,
        otherUserId: cloakCheckNow,
      );
      if (!isMasterVaultLocked) {
        unawaited(LocalMessageDatabase.instance.saveMessage(messageObj));
      }
      try {
        _ref.read(chatRepositoryProvider).ingestIncomingMessage(messageObj);
      } catch (_) {}
    } else if (messageObj != null && isDecryptionFailed) {
      // Jangan tulis sentinel ke SQLite; masukkan placeholder sentinel ke pool aktif
      // dan picu sync room agar pesan 1:1/grup yang gagal tetap terlihat & dicoba ulang.
      final sentinelMsg = messageObj.copyWith(
        content: isGroupEnvelope ||
                decryptedContent == GroupE2eeService.pendingKeySentinel
            ? decryptedContent
            : E2eeService.undecryptableSentinel,
        isPermanentDecryptFailure: isGroupEnvelope
            ? false
            : isPermanentDirectFailure,
      );
      try {
        _ref.read(chatRepositoryProvider).ingestIncomingMessage(sentinelMsg);
        unawaited(
          _ref.read(chatRepositoryProvider).syncRoomMessagesNow(roomId),
        );
      } catch (_) {}
    }

    final previewText = formatPreviewText(
      msgType: msgType,
      content: decryptedContent,
      isEncrypted: isDecryptionFailed,
      isFromOtherUser: isFromOtherUser,
      createdAt: createdAt,
    );

    // Perbarui preview teks jika berhasil didekripsi atau pesan non-encrypted.
    // Hanya naikkan unread bila panggilan awal 0ms dilewati (paket sistem terenkripsi non-kontrol).
    final isPotentialControl = msgType == 'system' && isEncrypted;
    if (!isDecryptionFailed) {
      ChatRoomsNotifier.updateLastMessage(
        _ref.read(chatRoomsProvider.notifier),
        roomId: roomId,
        previewText: previewText,
        timestamp: createdAt,
        isFromOtherUser: isFromOtherUser,
        isCurrentlyInRoom: isCurrentlyInRoom,
        incrementUnread: isPotentialControl,
      );
    }

    // Filter notifikasi sistem (suara, banner, dsb)
    if (!shouldNotify(
      currentUserId: currentUserId,
      senderId: senderId,
      roomId: roomId,
      activeRoomId: _ref.read(activeRoomIdProvider),
      isDeleted: false,
    )) {
      return;
    }

    // Dedup: cek apakah sudah dinotifikasi dari jalur FCM
    final messageId = newRow['id'] as String?;
    if (messageId != null &&
        NotificationDedupService.isDuplicate('msg_$messageId')) {
      return;
    }
    if (messageId != null) {
      NotificationDedupService.markNotified('msg_$messageId');
    }

    await _notify(
      roomId,
      senderId,
      decryptedContent,
      isDecryptionFailed,
      msgType: msgType,
      messageId: messageId,
    );
  }

  /// Format cuplikan teks untuk preview daftar chat
  static String formatPreviewText({
    required String msgType,
    required String content,
    required bool isEncrypted,
    required bool isFromOtherUser,
    DateTime? createdAt,
  }) {
    if (isEncrypted) {
      return isFromOtherUser ? 'Pesan baru' : '••••••••';
    }
    return MessagePreviewResolver.formatChatListPreview(
      rawMsgType: msgType,
      content: content,
      isUnreadFromOther: isFromOtherUser,
      createdAt: createdAt,
    );
  }

  /// Dipanggil oleh [AppRealtimeListener] (channel global terpadu) saat ada
  /// UPDATE di tabel messages (edit/soft-delete/reaksi v1).
  void handleMessageChange(PostgresChangePayload payload) {
    if (_disposed) return;
    _ref.read(chatRoomsProvider.notifier).refreshRooms();
    try {
      _ref
          .read(chatRepositoryProvider)
          .handleExternalMessageUpdate(payload.newRecord);
    } catch (_) {}

    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (currentUserId == null || currentUserId.isEmpty) return;
    final roomId = payload.newRecord['room_id'] as String?;
    final messageId = payload.newRecord['id'] as String?;
    if (roomId == null || messageId == null) return;

    final added = detectAddedReactions(
      oldRecord: payload.oldRecord,
      newRecord: payload.newRecord,
      currentUserId: currentUserId,
    );
    if (added.isEmpty) return;
    final targetCreatedAtUtc = DateTime.tryParse(
      payload.newRecord['created_at'] as String? ?? '',
    )?.toUtc();
    final now = nowProvider();
    for (final item in added) {
      _enqueueIncomingReaction(
        IncomingReactionNotificationEvent(
          roomId: roomId,
          messageId: messageId,
          targetOwnerId: currentUserId,
          reactorUserId: item.reactorUserId,
          emoji: item.emoji,
          source: 'v1',
          occurredAtUtc: now,
          targetCreatedAtUtc: targetCreatedAtUtc,
        ),
      );
    }
  }

  /// Dipanggil oleh [ChatRepository] saat event reaksi v2 (`remove == false`)
  /// langsung diterapkan (bukan dari antrean pending target-missing).
  void handleV2ReactionEvent(IncomingReactionNotificationEvent event) {
    if (_disposed) return;
    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (currentUserId == null || currentUserId.isEmpty) return;
    if (event.targetOwnerId != currentUserId) return;
    if (event.reactorUserId == currentUserId) return;
    _enqueueIncomingReaction(event);
  }

  /// Parser murni peta `reactions` JSONB menjadi `Map<emoji, List<userId>>`.
  static Map<String, List<String>> parseReactionsMap(dynamic raw) {
    if (raw is! Map) return const {};
    final parsed = <String, List<String>>{};
    raw.forEach((key, value) {
      if (value is List) {
        final users = value
            .map((e) => e.toString())
            .where((id) => id.isNotEmpty)
            .toList();
        if (users.isNotEmpty) {
          parsed[key.toString()] = users;
        }
      }
    });
    return parsed;
  }

  /// Deteksi murni reaksi baru pada pesan milik [currentUserId] dari diff
  /// `oldRecord` -> `newRecord` (jalur v1).
  static List<({String emoji, String reactorUserId})> detectAddedReactions({
    required Map<String, dynamic> oldRecord,
    required Map<String, dynamic> newRecord,
    required String currentUserId,
  }) {
    if (oldRecord.isEmpty) return const [];
    if (newRecord['is_deleted'] == true ||
        newRecord['is_silent_deleted'] == true ||
        newRecord['is_control_event'] == true) {
      return const [];
    }
    if ((newRecord['sender_id'] as String?) != currentUserId) {
      return const [];
    }

    final oldReactions = parseReactionsMap(oldRecord['reactions']);
    final newReactions = parseReactionsMap(newRecord['reactions']);
    final added = <({String emoji, String reactorUserId})>[];
    newReactions.forEach((emoji, newUsers) {
      final oldUsers = oldReactions[emoji]?.toSet() ?? const <String>{};
      for (final uid in newUsers) {
        if (uid == currentUserId) continue;
        if (!oldUsers.contains(uid)) {
          added.add((emoji: emoji, reactorUserId: uid));
        }
      }
    });
    return added;
  }

  /// Format isi banner in-app untuk reaksi baru dengan penghormatan stealth mode.
  static String formatReactionNotificationBody({
    required String emoji,
    required String reactorName,
    required bool isGroup,
    required bool isStealthPreview,
  }) {
    if (isStealthPreview) {
      return isGroup ? '$reactorName: ••••••••' : '••••••••';
    }
    if (isGroup) {
      return '$reactorName bereaksi $emoji pada pesan Anda';
    }
    return 'Bereaksi $emoji pada pesan Anda';
  }

  void _pruneRecentReactionKeys(DateTime now) {
    _recentReactionKeys.removeWhere(
      (_, seenAt) => now.difference(seenAt) > const Duration(seconds: 15),
    );
  }

  void _cancelPendingReactionsForRoom(String roomId) {
    final keysToRemove = <String>[];
    _pendingReactionCoalesce.forEach((key, entry) {
      if (entry.event.roomId == roomId) {
        entry.timer?.cancel();
        if (!entry.completer.isCompleted) {
          entry.completer.complete();
        }
        keysToRemove.add(key);
      }
    });
    for (final k in keysToRemove) {
      _pendingReactionCoalesce.remove(k);
    }
  }

  void _resetReactionBuffers() {
    _recentReactionKeys.clear();
    _pendingReactionCoalesce.forEach((_, entry) {
      entry.timer?.cancel();
      if (!entry.completer.isCompleted) {
        entry.completer.complete();
      }
    });
    _pendingReactionCoalesce.clear();
  }

  /// Gerbang cutoff SEBELUM mutasi apa pun (C29): reaksi pra-cutoff /
  /// metadata tak diketahui tidak boleh meracuni dedup, membatalkan
  /// coalesce sah yang sedang menunggu, atau masuk antrean — gerbang
  /// di titik emisi saja tidak cukup karena mutasi itu sudah terjadi.
  /// Gerbang emisi di [_deliverCoalescedReaction] tetap dipertahankan
  /// untuk cutoff yang berubah selama jendela coalesce.
  void _enqueueIncomingReaction(IncomingReactionNotificationEvent event) {
    final authState = _ref.read(authProvider);
    final sessionUserId = _ref.read(supabaseServiceProvider).currentUserId;
    final completer = Completer<void>();
    lastPendingReactionForTest = completer.future;
    unawaited(
      _enqueueReactionAfterCutoffGate(
        event: event,
        sessionUserId: sessionUserId,
        isGuestActive: authState.isGuestActive,
        unlockMode: authState.unlockMode,
      ).whenComplete(() {
        if (!completer.isCompleted) completer.complete();
      }),
    );
  }

  Future<void> _enqueueReactionAfterCutoffGate({
    required IncomingReactionNotificationEvent event,
    required String? sessionUserId,
    required bool isGuestActive,
    required AuthUnlockMode unlockMode,
  }) async {
    if (!LocalMessageDatabase.instance.isDecoy) {
      try {
        final meta = resolveHistoryClearedMetaOverrideForTest != null
            ? await resolveHistoryClearedMetaOverrideForTest!(event.roomId)
            : await _ref
                  .read(chatRepositoryProvider)
                  .resolveHistoryClearedMeta(event.roomId);
        if (!cutoffAllowsNotificationEmission(
          metaKnown: meta.isKnown,
          historyClearedAt: meta.historyClearedAt,
          createdAtUtc: event.targetCreatedAtUtc,
        )) {
          return;
        }
      } catch (_) {
        return;
      }
    }
    // Sesi berubah selama gerbang: jangan mutasi buffer sesi baru.
    if (_disposed) return;
    final currentAuth = _ref.read(authProvider);
    if (_ref.read(supabaseServiceProvider).currentUserId != sessionUserId ||
        currentAuth.isGuestActive != isGuestActive ||
        currentAuth.unlockMode != unlockMode) {
      return;
    }
    if (_ref.read(activeRoomIdProvider) == event.roomId) {
      return;
    }

    final now = nowProvider();
    _pruneRecentReactionKeys(now);
    final dedupKey =
        '${event.roomId}|${event.messageId}|${event.reactorUserId}|${event.emoji}';
    if (_recentReactionKeys.containsKey(dedupKey)) {
      return;
    }
    _recentReactionKeys[dedupKey] = now;

    final coalesceKey = '${event.roomId}|${event.messageId}';
    final existing = _pendingReactionCoalesce.remove(coalesceKey);
    existing?.timer?.cancel();
    final completer = existing?.completer ?? Completer<void>();

    if (reactionCoalesceWindow <= Duration.zero) {
      await _deliverCoalescedReaction(
        event: event,
        sessionUserId: sessionUserId,
        isGuestActive: isGuestActive,
        unlockMode: unlockMode,
      ).whenComplete(() {
        if (!completer.isCompleted) completer.complete();
      });
      return;
    }

    final timer = Timer(reactionCoalesceWindow, () {
      _pendingReactionCoalesce.remove(coalesceKey);
      unawaited(
        _deliverCoalescedReaction(
          event: event,
          sessionUserId: sessionUserId,
          isGuestActive: isGuestActive,
          unlockMode: unlockMode,
        ).whenComplete(() {
          if (!completer.isCompleted) completer.complete();
        }),
      );
    });
    _pendingReactionCoalesce[coalesceKey] = (
      timer: timer,
      completer: completer,
      event: event,
      sessionUserId: sessionUserId,
      isGuestActive: isGuestActive,
      unlockMode: unlockMode,
    );
    await completer.future;
  }

  Future<void> _deliverCoalescedReaction({
    required IncomingReactionNotificationEvent event,
    required String? sessionUserId,
    required bool isGuestActive,
    required AuthUnlockMode unlockMode,
  }) async {
    bool isSessionStillValid() {
      if (_disposed) return false;
      final currentAuth = _ref.read(authProvider);
      final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
      if (currentUserId != sessionUserId) return false;
      if (currentAuth.isGuestActive != isGuestActive) return false;
      if (currentAuth.unlockMode != unlockMode) return false;
      if (_ref.read(activeRoomIdProvider) == event.roomId) return false;
      return true;
    }

    if (!isSessionStillValid()) return;

    final hasActiveCallSession = _ref
        .read(activeCallOverlayProvider)
        .hasActiveSession;
    final activeCallId = _ref.read(activeCallIdProvider);
    if (shouldSuppressMessagePresentationDuringCall(
      hasActiveCallSession: hasActiveCallSession,
      activeCallId: activeCallId,
    )) {
      return;
    }

    final isMuted = isRoomMutedOverrideForTest != null
        ? await isRoomMutedOverrideForTest!(event.roomId)
        : await _isRoomMuted(event.roomId);
    if (isMuted || !isSessionStillValid()) return;

    // C29 / R10: Gerbang cutoff titik emisi untuk notifikasi reaksi in-app
    if (!LocalMessageDatabase.instance.isDecoy) {
      try {
        final meta = resolveHistoryClearedMetaOverrideForTest != null
            ? await resolveHistoryClearedMetaOverrideForTest!(event.roomId)
            : await _ref
                  .read(chatRepositoryProvider)
                  .resolveHistoryClearedMeta(event.roomId);
        if (!isSessionStillValid() ||
            !cutoffAllowsNotificationEmission(
              metaKnown: meta.isKnown,
              historyClearedAt: meta.historyClearedAt,
              createdAtUtc: event.targetCreatedAtUtc,
            )) {
          return;
        }
      } catch (_) {
        return;
      }
    }

    final cachedRooms = _ref.read(chatRoomsProvider).valueOrNull ?? [];
    final room = cachedRooms.cast<Map<String, dynamic>?>().firstWhere(
      (r) => r?['id'] == event.roomId,
      orElse: () => null,
    );
    final isGroup = room?['isGroup'] == true;
    final groupName = isGroup ? (room?['name'] as String?) : null;
    final groupAvatar = isGroup ? (room?['avatar'] as String?) : null;
    final roomAvatarUrl = room?['avatarUrl'] as String?;

    final notifPrefs = _ref.read(notificationPreferencesProvider).valueOrNull;
    if (isGroup && notifPrefs != null && !notifPrefs.groupNotificationsEnabled) {
      return;
    }

    final isCloaked = isRoomCloakedOverrideForTest != null
        ? isRoomCloakedOverrideForTest!(
            roomId: event.roomId,
            otherUserId: event.reactorUserId,
          )
        : VaultIsolationHelper.isRoomCloaked(
            _ref,
            roomId: event.roomId,
            otherUserId: event.reactorUserId,
          );
    final isLocked = _ref.read(autoLockControllerProvider).isLockScreenActive;
    final policyAction = LockedNotificationPolicy.evaluate(
      isLocked: isLocked,
      lockedNotificationsEnabled: notifPrefs?.lockedNotificationsEnabled,
      kind: LockedNotificationKind.message,
      isActiveCall: shouldSuppressMessagePresentationDuringCall(
        hasActiveCallSession: hasActiveCallSession,
        activeCallId: activeCallId,
      ),
      isVaultRestricted: isCloaked,
      sessionMode: isGuestActive ? 'decoy' : 'master',
    );
    if (policyAction == LockedNotificationAction.suppressSilent) {
      return;
    }

    final isMasked =
        isCloaked || policyAction == LockedNotificationAction.showGeneric;
    String reactorName = _senderNameCache[event.reactorUserId] ?? 'Seseorang';
    if (!isMasked && !_senderNameCache.containsKey(event.reactorUserId)) {
      try {
        if (resolveProfileNameOverrideForTest != null) {
          final resolved = await resolveProfileNameOverrideForTest!(
            event.reactorUserId,
          );
          if (resolved != null && resolved.isNotEmpty) {
            reactorName = resolved;
            _senderNameCache[event.reactorUserId] = resolved;
          }
        } else {
          final profile = await _ref
              .read(chatRepositoryProvider)
              .searchProfileById(event.reactorUserId);
          if (profile != null) {
            reactorName = ProfileNameResolver.fromMap(
              profile,
              fallback: 'Seseorang',
            );
            _senderNameCache[event.reactorUserId] = reactorName;
          }
        }
      } catch (_) {}
    }

    // Re-check interleaving sesudah seluruh await async selesai
    if (!isSessionStillValid()) return;
    if (shouldSuppressMessagePresentationDuringCall(
      hasActiveCallSession: _ref.read(activeCallOverlayProvider).hasActiveSession,
      activeCallId: _ref.read(activeCallIdProvider),
    )) {
      return;
    }

    final isStealthPreview = _ref.read(stealthChatPreviewProvider);
    final String finalTitle;
    final String finalBody;
    if (isMasked) {
      finalTitle = 'Mekaar';
      finalBody = 'Pesan baru masuk';
    } else if (isGroup) {
      finalTitle = (groupName != null && groupName.isNotEmpty)
          ? groupName
          : 'Grup Mekaar';
      finalBody = formatReactionNotificationBody(
        emoji: event.emoji,
        reactorName: reactorName,
        isGroup: true,
        isStealthPreview: isStealthPreview,
      );
    } else {
      finalTitle = reactorName;
      finalBody = formatReactionNotificationBody(
        emoji: event.emoji,
        reactorName: reactorName,
        isGroup: false,
        isStealthPreview: isStealthPreview,
      );
    }

    final avatarInitial = isMasked
        ? null
        : (isGroup
            ? (groupAvatar ??
                (groupName != null && groupName.isNotEmpty
                    ? groupName[0].toUpperCase()
                    : 'G'))
            : (reactorName.isNotEmpty ? reactorName[0].toUpperCase() : 'U'));

    await NotificationService.showMessageNotification(
      title: finalTitle,
      body: finalBody,
      roomId: event.roomId,
      isGroup: isGroup,
      groupName: isMasked ? null : groupName,
      senderName: isMasked ? null : reactorName,
      isVaultLocked: isMasked,
      allowInAppBanner: true,
      inAppOnly: true,
      route: NotificationRoute(
        type: NotificationRouteType.message,
        roomId: event.roomId,
        chatName: isMasked ? null : (isGroup ? groupName : reactorName),
        chatAvatar: avatarInitial,
        chatAvatarUrl: isMasked ? null : roomAvatarUrl,
        otherUserId: isMasked ? null : event.reactorUserId,
        isGroup: isGroup,
        groupName: isMasked ? null : groupName,
      ),
    );
  }

  /// Filter murni (tanpa side-effect) untuk menentukan apakah sebuah pesan
  /// masuk layak memicu notifikasi. Diekstrak sebagai static method agar
  /// dapat diuji unit tanpa perlu menginisialisasi Supabase/Ref.
  ///
  /// Aturan:
  ///  - Abaikan jika [senderId] == [currentUserId] (echo broadcast diri sendiri).
  ///  - Abaikan jika user sedang membuka [roomId] ([activeRoomId] sama).
  ///  - Abaikan jika pesan di-soft-delete ([isDeleted] true).
  static bool shouldNotify({
    required String currentUserId,
    required String senderId,
    required String roomId,
    required String? activeRoomId,
    required bool isDeleted,
  }) {
    if (senderId == currentUserId) return false; // echo
    if (activeRoomId == roomId) return false; // lagi di room ini
    if (isDeleted) return false; // pesan dihapus
    return true;
  }

  /// Format cuplikan isi notifikasi sesuai tipe pesan dan setelan privasi
  static String formatNotificationBody({
    required String msgType,
    required String content,
    bool isEncrypted = false,
    bool isStealthPreview = false,
  }) {
    if (isEncrypted) {
      return MekaarCopy.hiddenPreviewFallback;
    }
    if (isStealthPreview) {
      return '••••••••';
    }
    switch (msgType) {
      case 'image':
        final trimmed = content.trim();
        if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
          try {
            final decoded = jsonDecode(trimmed);
            if (decoded is Map<String, dynamic>) {
              final kind = decoded['kind'] as String?;
              if (kind == 'sticker') return '✨ Stiker';
              if (kind == 'gif') return '🎞️ GIF';
            }
          } catch (_) {}
        }
        return '📷 Foto';
      case 'voice':
        return '🎤 Pesan suara';
      case 'video':
        return '🎬 Video';
      case 'file':
        if (MessagePreviewResolver.isRecognizedDocument(content)) {
          return '📎 Dokumen';
        }
        return '📎 Berkas';
      case 'location':
        return '📍 Lokasi';
      default:
        final cleaned = replaceCustomEmojiTokens(content, (_) => '[emoji]');
        return cleaned.isNotEmpty ? cleaned : 'Pesan baru';
    }
  }

  final Map<String, String> _senderNameCache = {};
  final Map<String, ({bool isMuted, DateTime? mutedUntil, DateTime cachedAt})>
  _roomMuteCache = {};

  Future<void> _notify(
    String roomId,
    String senderId,
    String content,
    bool isEncrypted, {
    String msgType = 'text',
    String? messageId,
  }) async {
    // Gerbang Prioritas Panggilan (T29-1): selama panggilan aktif, tekan presentasi notifikasi pesan
    final hasActiveCallSession = _ref
        .read(activeCallOverlayProvider)
        .hasActiveSession;
    final activeCallId = _ref.read(activeCallIdProvider);
    if (shouldSuppressMessagePresentationDuringCall(
      hasActiveCallSession: hasActiveCallSession,
      activeCallId: activeCallId,
    )) {
      return;
    }

    // Cek apakah room di-mute oleh user (dengan cache in-memory)
    if (await _isRoomMuted(roomId)) return;

    final repo = _ref.read(chatRepositoryProvider);
    String senderName = _senderNameCache[senderId] ?? 'Seseorang';
    if (!_senderNameCache.containsKey(senderId)) {
      try {
        final profile = await repo.searchProfileById(senderId);
        if (profile != null) {
          senderName = ProfileNameResolver.fromMap(
            profile,
            fallback: 'Seseorang',
          );
          _senderNameCache[senderId] = senderName;
        }
      } catch (_) {
        // Fallback ke nama default jika profil gagal diambil.
      }
    }

    // Cek apakah room adalah group chat
    bool isGroup = false;
    String? groupName;
    String? groupAvatar;
    String? groupAvatarUrl;

    final cachedRooms = _ref.read(chatRoomsProvider).valueOrNull ?? [];
    final room = cachedRooms.cast<Map<String, dynamic>?>().firstWhere(
      (r) => r?['id'] == roomId,
      orElse: () => null,
    );
    String? roomAvatarUrl;
    if (room != null) {
      isGroup = room['isGroup'] == true;
      roomAvatarUrl = room['avatarUrl'] as String?;
      if (isGroup) {
        groupName = room['name'] as String?;
        groupAvatar = room['avatar'] as String?;
        groupAvatarUrl = roomAvatarUrl;
      }
    }

    // Jika pesan dari grup, periksa preferensi pengguna apakah notifikasi grup aktif
    if (isGroup) {
      final notifPrefs = _ref.read(notificationPreferencesProvider).valueOrNull;
      if (notifPrefs != null && !notifPrefs.groupNotificationsEnabled) {
        return; // Pengguna mematikan notifikasi grup secara global
      }
    }

    // Cek apakah room/sender disembunyikan dalam Private Contact Vault (terisolasi per-slot)
    final isCloaked = VaultIsolationHelper.isRoomCloaked(
      _ref,
      roomId: roomId,
      otherUserId: senderId,
    );

    final authState = _ref.read(authProvider);
    final isLocked = _ref.read(autoLockControllerProvider).isLockScreenActive;
    final lockedEnabled = _ref
        .read(notificationPreferencesProvider)
        .valueOrNull
        ?.lockedNotificationsEnabled;
    final sessionMode = authState.isGuestActive ? 'decoy' : 'master';
    final policyAction = LockedNotificationPolicy.evaluate(
      isLocked: isLocked,
      lockedNotificationsEnabled: lockedEnabled,
      kind: LockedNotificationKind.message,
      isActiveCall: shouldSuppressMessagePresentationDuringCall(
        hasActiveCallSession: false,
        activeCallId: _ref.read(activeCallIdProvider),
      ),
      isVaultRestricted: isCloaked,
      sessionMode: sessionMode,
    );
    if (policyAction == LockedNotificationAction.suppressSilent) {
      if (isLocked && !(lockedEnabled ?? false) && messageId != null) {
        final queue =
            debugOpaqueQueueOverride ?? OpaqueNotificationQueueService.instance;
        await queue.enqueue(
          OpaqueQueueEnvelope(
            envelopeId: messageId,
            roomId: roomId,
            senderId: senderId,
            receivedAtUtc: DateTime.now().toUtc(),
          ),
        );
      }
      return;
    }

    final isMasked =
        isCloaked || policyAction == LockedNotificationAction.showGeneric;
    final isStealthPreview = _ref.read(stealthChatPreviewProvider);

    final String finalTitle;
    final String finalBody;

    if (isMasked) {
      // Masking total ala WhatsApp Locked Chat / Layar Terkunci:
      // Tampilkan nama brand & teks netral tanpa membocorkan pengirim/isi pesan
      finalTitle = 'Mekaar';
      finalBody = 'Pesan baru masuk';
    } else if (isGroup) {
      // Format Notifikasi Grup Standar: Judul = Nama Grup, Isi = Nama Pengirim: Isi Pesan
      finalTitle = (groupName != null && groupName.isNotEmpty)
          ? groupName
          : 'Grup Mekaar';
      final formattedBody = formatNotificationBody(
        msgType: msgType,
        content: content,
        isEncrypted: isEncrypted,
        isStealthPreview: isStealthPreview,
      );
      finalBody = '$senderName: $formattedBody';
    } else {
      finalTitle = senderName;
      finalBody = formatNotificationBody(
        msgType: msgType,
        content: content,
        isEncrypted: isEncrypted,
        isStealthPreview: isStealthPreview,
      );
    }

    final avatarInitial = isMasked
        ? null
        : (isGroup
            ? (groupAvatar ??
                (groupName != null && groupName.isNotEmpty
                    ? groupName[0].toUpperCase()
                    : 'G'))
            : (senderName.isNotEmpty ? senderName[0].toUpperCase() : 'U'));

    final avatarUrl = isMasked
        ? null
        : (isGroup ? groupAvatarUrl : roomAvatarUrl);

    await NotificationService.showMessageNotification(
      title: finalTitle,
      body: finalBody,
      roomId: roomId,
      isGroup: isGroup,
      groupName: isMasked ? null : groupName,
      senderName: isMasked ? null : senderName,
      isVaultLocked: isMasked,
      route: NotificationRoute(
        type: NotificationRouteType.message,
        roomId: roomId,
        chatName: isMasked ? null : (isGroup ? groupName : senderName),
        chatAvatar: avatarInitial,
        chatAvatarUrl: avatarUrl,
        otherUserId: isMasked ? null : senderId,
        isGroup: isGroup,
        groupName: isMasked ? null : groupName,
      ),
    );
  }

  /// Cek apakah room saat ini di-mute oleh user yang sedang login (dengan TTL 5 menit).
  Future<bool> _isRoomMuted(String roomId) async {
    if (await PushNotificationService.isRoomMuted(roomId)) {
      return true;
    }
    final now = DateTime.now();
    final cached = _roomMuteCache[roomId];
    if (cached != null &&
        now.difference(cached.cachedAt) < const Duration(minutes: 5)) {
      if (!cached.isMuted) return false;
      if (cached.mutedUntil == null) return true;
      return cached.mutedUntil!.isAfter(DateTime.now().toUtc());
    }

    try {
      final client = _ref.read(supabaseServiceProvider).client;
      final userId = client.auth.currentUser?.id;
      if (userId == null) return false;

      final response = await client
          .from('room_participants')
          .select('is_muted, muted_until')
          .eq('room_id', roomId)
          .eq('profile_id', userId)
          .maybeSingle();

      if (response == null) {
        _roomMuteCache[roomId] = (
          isMuted: false,
          mutedUntil: null,
          cachedAt: now,
        );
        return false;
      }

      final isMuted = response['is_muted'] as bool? ?? false;
      final mutedUntilStr = response['muted_until'] as String?;
      final mutedUntil = mutedUntilStr != null
          ? DateTime.parse(mutedUntilStr)
          : null;

      _roomMuteCache[roomId] = (
        isMuted: isMuted,
        mutedUntil: mutedUntil,
        cachedAt: now,
      );

      if (!isMuted) return false;
      if (mutedUntil == null) return true; // muted tanpa batas waktu

      return mutedUntil.isAfter(DateTime.now().toUtc());
    } catch (_) {
      return false; // default: jangan blokir notifikasi jika query gagal
    }
  }

  void dispose() {
    _disposed = true;
    _resetReactionBuffers();
    try {
      final repo = _ref.read(chatRepositoryProvider);
      if (repo.onIncomingV2ReactionApplied == handleV2ReactionEvent) {
        repo.onIncomingV2ReactionApplied = null;
      }
    } catch (_) {}
  }
}

/// Provider untuk listener agar lifecycle terikat ke widget root (MekaarApp).
final messageNotificationListenerProvider =
    Provider<MessageNotificationListener>((ref) {
  final listener = MessageNotificationListener(ref);
  ref.onDispose(listener.dispose);
  return listener;
});

/// Widget root yang bertugas memulai listener sejak app jalan.
/// Ditempelkan di atas MekaarApp agar lifecycle listener terikat ke tree.
class NotificationListenerHost extends ConsumerStatefulWidget {
  final Widget child;
  const NotificationListenerHost({super.key, required this.child});

  @override
  ConsumerState<NotificationListenerHost> createState() =>
      _NotificationListenerHostState();
}

class _NotificationListenerHostState
    extends ConsumerState<NotificationListenerHost>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Pastikan tidak ada room "aktif" tersisa dari sesi sebelumnya.
    ref.read(activeRoomIdProvider.notifier).state = null;
    ref.read(appRealtimeListenerProvider).start();
    ref.read(tripMonitorSchedulerProvider).start();
    unawaited(NotificationDedupService.initPersisted());
    // Cek antrian panggilan offline saat cold start
    Future.microtask(() {
      ref.read(callInvitationListenerProvider).checkPendingCallsOnResume();
      ref.read(sosAlertListenerProvider).checkActiveSOSOnResume();
      ref.read(emojiCatalogProvider.future);
      ref.read(installedPacksProvider);
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Reconnect realtime & refreshRooms sudah ditangani terpusat oleh MekaarApp
      // setelah jeda stabilisasi TCP/DNS 350ms agar tidak memicu fetch ganda.
      // Di sini cukup periksa antrian panggilan & SOS darurat aktif.
      ref.read(callInvitationListenerProvider).checkPendingCallsOnResume();
      ref.read(sosAlertListenerProvider).checkActiveSOSOnResume();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
