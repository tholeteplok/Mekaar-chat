import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/services/pin_verifier_service.dart';
import '../../../core/services/pseudo_pending_request_store.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/widgets/bubbles/view_once_store.dart';
import '../../../data/repositories/auth_repository.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/local_storage_usage_service.dart';
import '../../../data/services/local_vault_database.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../chat/providers/chat_draft_provider.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/auto_lock_provider.dart';

enum RoomResetMarkerStatus { cleared, held }

class RoomResetMarkerResult {
  final RoomResetMarkerStatus status;
  final DateTime? clearedAtUtc;

  const RoomResetMarkerResult.cleared(DateTime clearedAt)
      : status = RoomResetMarkerStatus.cleared,
        clearedAtUtc = clearedAt;

  const RoomResetMarkerResult.held()
      : status = RoomResetMarkerStatus.held,
        clearedAtUtc = null;

  bool get isHeld => status == RoomResetMarkerStatus.held;
}

class ResetRoomScope {
  final String roomId;
  final bool isGroup;
  final String? otherUserId;

  const ResetRoomScope({
    required this.roomId,
    required this.isGroup,
    this.otherUserId,
  });
}

class SessionResetResult {
  final bool completed;
  final bool pinCommitted;
  final int clearedRoomCount;
  final int legalHoldSkippedCount;
  final bool vaultWiped;
  final String? failedAtRoomId;
  final String? errorMessage;

  const SessionResetResult({
    required this.completed,
    this.pinCommitted = false,
    this.clearedRoomCount = 0,
    this.legalHoldSkippedCount = 0,
    this.vaultWiped = false,
    this.failedAtRoomId,
    this.errorMessage,
  });

  bool get hasLegalHoldExclusions => legalHoldSkippedCount > 0;
}

/// Port dependensi agar [SessionResetService] sungguhan dapat diuji penuh
/// tanpa harus terhubung ke Supabase live.
class SessionResetPorts {
  final Future<List<ResetRoomScope>> Function() fetchAllRoomScopes;
  final Future<RoomResetMarkerResult> Function(String roomId) markServerRoomReset;
  final Future<List<({String id, DateTime createdAt})>> Function(String roomId)
      getLocalMessageRefsForRoom;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      deleteLocalRoomMessagesUpTo;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      clearLocalRoomCacheSummaryUpTo;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      deleteLocalRoomCallsUpTo;
  final Future<void> Function(String roomId) deleteLocalDraft;
  final Future<void> Function(Iterable<String> messageIds) removeViewOnceMarkers;
  final Future<void> Function(String roomId) cancelRoomNotification;
  final void Function(Set<String> roomIds) removePendingRoutes;
  final Future<void> Function({
    required Set<String> targetMessageIds,
    required Set<String> protectedMessageIds,
    required bool deleteUnmappedCache,
  }) clearScopedMediaCache;
  final Future<void> Function(String accountId) clearPseudoPendingRequests;
  final Future<void> Function(String newPin) backupE2eeWithPin;
  final Future<VaultWipeResult> Function({
    required VaultSpace space,
    required String userId,
    String? databasesDirPath,
    String? appDocsDirPath,
  }) wipeVaultSpace;

  const SessionResetPorts({
    required this.fetchAllRoomScopes,
    required this.markServerRoomReset,
    required this.getLocalMessageRefsForRoom,
    required this.deleteLocalRoomMessagesUpTo,
    required this.clearLocalRoomCacheSummaryUpTo,
    required this.deleteLocalRoomCallsUpTo,
    required this.deleteLocalDraft,
    required this.removeViewOnceMarkers,
    required this.cancelRoomNotification,
    required this.removePendingRoutes,
    required this.clearScopedMediaCache,
    required this.clearPseudoPendingRequests,
    required this.backupE2eeWithPin,
    required this.wipeVaultSpace,
  });
}

/// Layanan terpusat Reset Per Sesi Pilihan A (kosongkan-untuk-diri).
///
/// Urutan ketat:
/// 1. Kumpulkan seluruh room lingkup & identifikasi room ber-hold (perlu jaringan).
/// 2. Validasi PIN baru lewat [LocalPinVerifierService] (lemah/kolisi/sama-lama + lockout bersama).
/// 3. Terapkan PIN baru sesi aktif (untuk Master: bungkus ulang backup E2EE lebih dulu;
///    gagal membungkus = batal sebelum pengosongan, PIN lama tetap berlaku).
/// 4. Penanda server per room lingkup (`markRoomHistoryClearedForReset`).
///    Gagal penanda server = reset berhenti dan dinyatakan gagal (idempoten).
/// 5. Pengosongan lokal tersaring per room lingkup non-hold (butir 1–11).
/// 6. Pemusnahan berkas vault sesi aktif (`wipeSpace`).
class SessionResetService {
  SessionResetService._();
  static final SessionResetService instance = SessionResetService._();

  static const String pendingMarkerPrefix = 'pending_session_reset_v1_';

  static String _markerKey(String userId) => '$pendingMarkerPrefix$userId';

  Future<void> markResetInProgress({
    required String userId,
    required VaultSpace space,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_markerKey(userId), space.name);
  }

  Future<void> clearResetInProgress({required String userId}) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_markerKey(userId));
  }

  Future<VaultSpace?> getPendingResetSpace({required String userId}) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_markerKey(userId));
    if (raw == 'guest') return VaultSpace.guest;
    if (raw == 'master') return VaultSpace.master;
    return null;
  }

  /// Mengeksekusi reset sesi aktif dari UI dengan `WidgetRef`.
  Future<SessionResetResult> resetActiveSession(
    WidgetRef ref, {
    String? newPin,
    bool resumePendingReset = false,
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final authState = ref.read(authProvider);
    final userId = authState.user?.id ?? SupabaseService().currentUserId;
    if (userId == null || userId.isEmpty) {
      return const SessionResetResult(
        completed: false,
        errorMessage: 'Pengguna belum masuk.',
      );
    }

    final authRepo = ref.read(authRepositoryProvider);
    final chatRepo = ref.read(chatRepositoryProvider);
    final draftsNotifier = ref.read(chatDraftsProvider.notifier);
    final gate = ref.read(sessionVisibilityGateProvider);
    final autoLock = ref.read(autoLockControllerProvider);

    final ports = SessionResetPorts(
      fetchAllRoomScopes: () async {
        final rows = await chatRepo.fetchAllUserRoomScopes();
        return rows
            .map(
              (r) => ResetRoomScope(
                roomId: r.roomId,
                isGroup: r.isGroup,
                otherUserId: r.otherUserId,
              ),
            )
            .toList(growable: false);
      },
      markServerRoomReset: (roomId) async {
        final res = await chatRepo.markRoomHistoryClearedForReset(roomId);
        if (res.isHeld) {
          return const RoomResetMarkerResult.held();
        }
        return RoomResetMarkerResult.cleared(res.clearedAtUtc!);
      },
      getLocalMessageRefsForRoom:
          LocalMessageDatabase.instance.getMessageRefsForRoom,
      deleteLocalRoomMessagesUpTo:
          LocalMessageDatabase.instance.deleteRoomMessagesUpTo,
      clearLocalRoomCacheSummaryUpTo:
          LocalMessageDatabase.instance.clearRoomCacheSummaryUpTo,
      deleteLocalRoomCallsUpTo:
          LocalMessageDatabase.instance.deleteRoomCallsUpTo,
      deleteLocalDraft: (roomId) async {
        draftsNotifier.deleteDraft(roomId);
        await LocalMessageDatabase.instance.deleteDraft(roomId);
      },
      removeViewOnceMarkers: ViewOnceStore.removeViewedIds,
      cancelRoomNotification: NotificationService.cancelMessageNotification,
      removePendingRoutes: autoLock.removePendingRoutesForRooms,
      clearScopedMediaCache: ({
        required Set<String> targetMessageIds,
        required Set<String> protectedMessageIds,
        required bool deleteUnmappedCache,
      }) =>
          LocalStorageUsageService().purgeScopedDecryptedMedia(
        targetMessageIds: targetMessageIds,
        protectedMessageIds: protectedMessageIds,
        deleteUnmappedCache: deleteUnmappedCache,
        accountId: userId,
      ),
      clearPseudoPendingRequests: (uid) async {
        final existingPseudo =
            await PseudoPendingRequestStore.instance.listActive(senderId: uid);
        for (final req in existingPseudo) {
          await PseudoPendingRequestStore.instance.cancelPseudoPending(
            req.id,
            senderId: uid,
          );
        }
      },
      backupE2eeWithPin: (pin) => E2eeService.instance.backupWithPin(pin),
      wipeVaultSpace: ({
        required space,
        required userId,
        databasesDirPath,
        appDocsDirPath,
      }) =>
          LocalVaultDatabase.instance.wipeSpace(
        space: space,
        userId: userId,
        databasesDirPath: databasesDirPath,
        appDocsDirPath: appDocsDirPath,
      ),
    );

    final result = await executeResetWithPorts(
      userId: userId,
      isGuestSession: authState.isGuestActive,
      newPin: newPin,
      resumePendingReset: resumePendingReset,
      authRepo: authRepo,
      gate: gate,
      ports: ports,
      databasesDirPath: databasesDirPath,
      appDocsDirPath: appDocsDirPath,
    );

    if (result.completed) {
      if (authState.isGuestActive) {
        ref.read(unlockedVaultSlotsProvider.notifier).state = {};
        ref.read(privateVaultUnlockedProvider.notifier).state = false;
      }
      try {
        await ref
            .read(chatRoomsProvider.notifier)
            .reloadFromLocalCache(syncRemoteInBackground: false);
      } catch (_) {}
    }

    return result;
  }

  /// Eksekusi inti reset Pilihan A dengan urutan tetap dan dependensi terinjeksi.
  Future<SessionResetResult> executeResetWithPorts({
    required String userId,
    required bool isGuestSession,
    String? newPin,
    bool resumePendingReset = false,
    required AuthRepository authRepo,
    required SessionVisibilityGate gate,
    required SessionResetPorts ports,
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final targetSpace = isGuestSession ? VaultSpace.guest : VaultSpace.master;

    if (!resumePendingReset && (newPin == null || newPin.isEmpty)) {
      return const SessionResetResult(
        completed: false,
        pinCommitted: false,
        errorMessage: 'PIN baru wajib diisi untuk reset sesi.',
      );
    }

    // 1. Kumpulkan seluruh room lingkup (wajib online).
    final List<ResetRoomScope> allScopes;
    try {
      allScopes = await ports.fetchAllRoomScopes();
    } catch (e) {
      return SessionResetResult(
        completed: false,
        pinCommitted: resumePendingReset,
        errorMessage: resumePendingReset
            ? 'PIN baru tetap berlaku, namun pengosongan isi belum tuntas karena koneksi gagal: $e. Ulangi reset untuk menuntaskan tanpa perlu mengganti PIN lagi.'
            : 'Reset sesi memerlukan koneksi jaringan untuk membaca daftar ruang: $e',
      );
    }

    // 2. Validasi PIN baru sesi aktif lewat verifier (kecuali saat melanjutkan reset tertunda).
    if (!resumePendingReset) {
      final verifier = LocalPinVerifierService(authRepo);
      final pinCheck = await verifier.validateNewPinForActiveSession(
        newPin: newPin!,
        isGuestSession: isGuestSession,
      );
      if (!pinCheck.accepted) {
        return SessionResetResult(
          completed: false,
          pinCommitted: false,
          errorMessage:
              pinCheck.errorMessage ?? PinPolicyValidator.genericRejectedMessage,
        );
      }
    }

    // Snapshot pemetaan ID pesan per room SEBELUM penanda server & penghapusan apa pun,
    // mencakup room lingkup maupun room vault.
    final preResetRefsByRoom = <String, List<({String id, DateTime createdAt})>>{};
    for (final room in allScopes) {
      preResetRefsByRoom[room.roomId] =
          await ports.getLocalMessageRefsForRoom(room.roomId);
    }

    // Tentukan room lingkup sesuai sesi (Guest = non-vault saja; Master = semua room).
    final scopedRooms = <ResetRoomScope>[];
    final protectedMessageIds = <String>{};
    for (final room in allScopes) {
      final isVaultedRoom = isGuestSession &&
          (gate.vaultedRoomIds.contains(room.roomId) ||
              (!room.isGroup &&
                  room.otherUserId != null &&
                  gate.vaultedUserIds.contains(room.otherUserId)));
      if (isVaultedRoom) {
        protectedMessageIds.addAll(
          (preResetRefsByRoom[room.roomId] ?? const []).map((r) => r.id),
        );
      } else {
        scopedRooms.add(room);
      }
    }

    var pinCommitted = resumePendingReset;

    Future<SessionResetResult?> commitNewPinOnce() async {
      if (pinCommitted) return null;
      if (!isGuestSession) {
        try {
          await ports.backupE2eeWithPin(newPin!);
        } catch (e) {
          return SessionResetResult(
            completed: false,
            pinCommitted: false,
            errorMessage:
                'Gagal membungkus ulang cadangan enkripsi ke PIN baru: $e',
          );
        }
        await authRepo.setPIN(newPin);
        try {
          if (await DatabaseKeyService.instance.hasPinlessMasterVaultUnlock()) {
            await DatabaseKeyService.instance
                .storePinlessMasterVaultUnlock(newPin);
          }
        } catch (_) {}
      } else {
        await authRepo.setDecoyPIN(newPin!);
      }
      await authRepo.clearPinLockout();
      await markResetInProgress(userId: userId, space: targetSpace);
      pinCommitted = true;
      return null;
    }

    // 3–4. Titik tidak-kembali = penanda server pertama yang berhasil.
    //      Sebelum itu, kegagalan membiarkan PIN lama & isi utuh.
    //      Sesudah penanda pertama berhasil, PIN baru terpasang dan dinyatakan tetap berlaku
    //      bila room ke-N gagal (ulangan idempoten tanpa perlu mengganti PIN lagi).
    final clearedRooms = <({ResetRoomScope room, DateTime clearedAtUtc})>[];
    var legalHoldSkippedCount = 0;

    if (scopedRooms.isEmpty) {
      final errResult = await commitNewPinOnce();
      if (errResult != null) return errResult;
    } else {
      for (final room in scopedRooms) {
        final RoomResetMarkerResult marker;
        try {
          marker = await ports.markServerRoomReset(room.roomId);
        } catch (e) {
          if (!pinCommitted) {
            return SessionResetResult(
              completed: false,
              pinCommitted: false,
              legalHoldSkippedCount: legalHoldSkippedCount,
              failedAtRoomId: room.roomId,
              errorMessage:
                  'Reset gagal sebelum perubahan diterapkan. PIN lama dan isi Anda tetap utuh: $e',
            );
          }
          return SessionResetResult(
            completed: false,
            pinCommitted: true,
            legalHoldSkippedCount: legalHoldSkippedCount,
            failedAtRoomId: room.roomId,
            errorMessage:
                'PIN baru tetap berlaku, namun pengosongan isi belum tuntas. Ulangi reset untuk menuntaskan tanpa perlu mengganti PIN lagi: $e',
          );
        }

        if (!pinCommitted) {
          final errResult = await commitNewPinOnce();
          if (errResult != null) return errResult;
        }

        if (marker.isHeld) {
          legalHoldSkippedCount++;
          protectedMessageIds.addAll(
            (preResetRefsByRoom[room.roomId] ?? const []).map((r) => r.id),
          );
        } else {
          clearedRooms.add((
            room: room,
            clearedAtUtc: marker.clearedAtUtc ?? DateTime.now().toUtc(),
          ));
        }
      }
    }

    // 5. Pengosongan lokal tersaring per room lingkup non-hold & tanggal <= clearedAtUtc (butir 1–11).
    final clearedRoomIds = <String>{};
    final targetMessageIds = <String>{};
    var clearedCount = 0;
    for (final entry in clearedRooms) {
      final room = entry.room;
      final cutoffUtc = entry.clearedAtUtc.toUtc();
      final refs = preResetRefsByRoom[room.roomId] ?? const [];
      final eligibleIds = <String>[];
      for (final ref in refs) {
        if (!ref.createdAt.toUtc().isAfter(cutoffUtc)) {
          eligibleIds.add(ref.id);
          targetMessageIds.add(ref.id);
        } else {
          protectedMessageIds.add(ref.id);
        }
      }
      if (eligibleIds.isNotEmpty) {
        await ports.removeViewOnceMarkers(eligibleIds);
      }
      await ports.deleteLocalRoomMessagesUpTo(room.roomId, cutoffUtc);
      await ports.clearLocalRoomCacheSummaryUpTo(room.roomId, cutoffUtc);
      await ports.deleteLocalRoomCallsUpTo(room.roomId, cutoffUtc);
      await ports.deleteLocalDraft(room.roomId);
      await ports.cancelRoomNotification(room.roomId);
      clearedRoomIds.add(room.roomId);
      clearedCount++;
    }

    ports.removePendingRoutes(clearedRoomIds);
    await ports.clearScopedMediaCache(
      targetMessageIds: targetMessageIds,
      protectedMessageIds: protectedMessageIds,
      deleteUnmappedCache: !isGuestSession && legalHoldSkippedCount == 0,
    );
    await ports.clearPseudoPendingRequests(userId);

    // 6. Musnahkan berkas vault sesi aktif (tetap musnah meski ada room ber-hold).
    final wipeResult = await ports.wipeVaultSpace(
      space: targetSpace,
      userId: userId,
      databasesDirPath: databasesDirPath,
      appDocsDirPath: appDocsDirPath,
    );

    await clearResetInProgress(userId: userId);

    return SessionResetResult(
      completed: wipeResult.complete,
      pinCommitted: true,
      clearedRoomCount: clearedCount,
      legalHoldSkippedCount: legalHoldSkippedCount,
      vaultWiped: wipeResult.complete,
      errorMessage: wipeResult.complete
          ? null
          : 'Sebagian berkas lokal sesi gagal dihapus.',
    );
  }
}
