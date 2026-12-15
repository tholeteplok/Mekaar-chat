import 'dart:convert';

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
  final Future<DateTime> Function() fetchServerTimeStrict;
  final Future<RoomResetMarkerResult> Function(
    String roomId,
    DateTime resetStartedAtUtc,
  ) markServerRoomReset;
  final Future<List<({String id, DateTime createdAt})>> Function(String roomId)
      getLocalMessageRefsForRoom;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      deleteLocalRoomMessagesUpTo;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      clearLocalRoomCacheSummaryUpTo;
  final Future<void> Function(String roomId, DateTime cutoffUtc)
      deleteLocalRoomCallsUpTo;
  final Future<void> Function(String roomId, DateTime cutoffUtc) deleteLocalDraft;
  final Future<void> Function(Iterable<String> messageIds) removeViewOnceMarkers;
  final Future<void> Function(String roomId) cancelRoomNotification;
  final void Function(Set<String> roomIds) removePendingRoutes;
  final Future<void> Function({
    required Set<String> targetMessageIds,
    required Set<String> protectedMessageIds,
    required bool deleteUnmappedCache,
  }) clearScopedMediaCache;
  final Future<void> Function(String accountId) clearPseudoPendingRequests;
  final Future<bool> Function(String pin) backupE2eeWithPin;
  final Future<String?> Function() fetchE2eeBackupBlob;
  final Future<void> Function(String? blob) restoreE2eeBackupBlob;
  final Future<String?> Function() readPinlessUnlockSnapshot;
  final Future<void> Function(String? payload) restorePinlessUnlockSnapshot;
  final Future<void> Function(String masterPin) updatePinlessUnlock;
  final Future<VaultWipeResult> Function({
    required VaultSpace space,
    required String userId,
    String? databasesDirPath,
    String? appDocsDirPath,
  }) wipeVaultSpace;

  const SessionResetPorts({
    required this.fetchAllRoomScopes,
    required this.fetchServerTimeStrict,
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
    required this.fetchE2eeBackupBlob,
    required this.restoreE2eeBackupBlob,
    required this.readPinlessUnlockSnapshot,
    required this.restorePinlessUnlockSnapshot,
    required this.updatePinlessUnlock,
    required this.wipeVaultSpace,
  });
}

/// Layanan terpusat Reset Per Sesi Pilihan A (kosongkan-untuk-diri).
class SessionResetService {
  SessionResetService._();
  static final SessionResetService instance = SessionResetService._();

  static const String legacyPendingMarkerPrefix = 'pending_session_reset_v1_';
  static const String pendingMarkerV2Prefix = 'pending_session_reset_v2_';

  static String _markerV2Key(String userId, VaultSpace space) =>
      '$pendingMarkerV2Prefix${userId}_${space.name}';

  static String _legacyMarkerKey(String userId) =>
      '$legacyPendingMarkerPrefix$userId';

  static const String _pinCommittedResumeNotice =
      'PIN baru tetap berlaku, namun pengosongan isi belum tuntas. Ulangi reset untuk menuntaskan tanpa perlu mengganti PIN lagi.';

  Future<void> _purgeLegacyV1Marker(
    SharedPreferences prefs,
    String userId,
  ) async {
    final legacyKey = _legacyMarkerKey(userId);
    if (prefs.containsKey(legacyKey)) {
      await prefs.remove(legacyKey);
    }
  }

  Future<bool> writePendingResetV2({
    required String userId,
    required VaultSpace space,
    required DateTime resetStartedAtUtc,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _purgeLegacyV1Marker(prefs, userId);
      final payload = jsonEncode({
        'space': space.name,
        'reset_started_at': resetStartedAtUtc.toUtc().toIso8601String(),
        'phase': 'pin_applied',
      });
      return await prefs.setString(_markerV2Key(userId, space), payload);
    } catch (_) {
      return false;
    }
  }

  Future<DateTime?> readPendingReset({
    required String userId,
    required VaultSpace space,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _purgeLegacyV1Marker(prefs, userId);
      final key = _markerV2Key(userId, space);
      final raw = prefs.getString(key);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        await prefs.remove(key);
        return null;
      }
      if (decoded['space'] != space.name ||
          decoded['phase'] != 'pin_applied') {
        await prefs.remove(key);
        return null;
      }
      final tsRaw = decoded['reset_started_at'];
      final parsed = tsRaw is String ? DateTime.tryParse(tsRaw)?.toUtc() : null;
      if (parsed == null) {
        await prefs.remove(key);
        return null;
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  Future<bool> clearPendingReset({
    required String userId,
    required VaultSpace space,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _purgeLegacyV1Marker(prefs, userId);
      return await prefs.remove(_markerV2Key(userId, space));
    } catch (_) {
      return false;
    }
  }

  Future<VaultSpace?> getPendingResetSpace({
    required String userId,
    required VaultSpace space,
  }) async {
    final ts = await readPendingReset(userId: userId, space: space);
    return ts != null ? space : null;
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
      fetchServerTimeStrict: authRepo.getServerTimeStrict,
      markServerRoomReset: (roomId, resetStartedAtUtc) async {
        final res = await chatRepo.markRoomHistoryClearedForReset(
          roomId,
          resetStartedAtUtc,
        );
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
      deleteLocalDraft: (roomId, cutoffUtc) async {
        await draftsNotifier.deleteDraftUpTo(roomId, cutoffUtc);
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
      backupE2eeWithPin: (pin) async {
        final e2ee = E2eeService.instance;
        if (e2ee.needsRestore || !await e2ee.hasLocalIdentity(userId: userId)) {
          return false;
        }
        await e2ee.backupWithPinStrict(pin);
        return true;
      },
      fetchE2eeBackupBlob: E2eeService.instance.fetchBackupBlobStrict,
      restoreE2eeBackupBlob: E2eeService.instance.restoreBackupBlobStrict,
      readPinlessUnlockSnapshot: () => DatabaseKeyService.instance
          .readPinlessMasterVaultUnlockSnapshot(userId: userId),
      restorePinlessUnlockSnapshot: (payload) => DatabaseKeyService.instance
          .restorePinlessMasterVaultUnlockStrict(
        userId: userId,
        payload: payload,
      ),
      updatePinlessUnlock: (pin) => DatabaseKeyService.instance
          .storePinlessMasterVaultUnlockStrict(pin, userId: userId),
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

    DateTime? pendingStartedAt;
    if (resumePendingReset) {
      // Baca keadaan tertunda v2 ruang sesi aktif lebih dulu sebelum pengumpulan room.
      pendingStartedAt = await readPendingReset(
        userId: userId,
        space: targetSpace,
      );
      if (pendingStartedAt == null) {
        return const SessionResetResult(
          completed: false,
          pinCommitted: false,
          errorMessage: 'Tidak ada proses reset tertunda untuk sesi ini.',
        );
      }
    } else {
      final existingPending = await readPendingReset(
        userId: userId,
        space: targetSpace,
      );
      if (existingPending != null) {
        return const SessionResetResult(
          completed: false,
          pinCommitted: true,
          errorMessage: _pinCommittedResumeNotice,
        );
      }
      if (newPin == null || newPin.isEmpty) {
        return const SessionResetResult(
          completed: false,
          pinCommitted: false,
          errorMessage: 'PIN baru wajib diisi untuk reset sesi.',
        );
      }
    }

    // 1. Kumpulkan seluruh room lingkup, validasi PIN baru (bila reset baru),
    //    dan snapshot pemetaan pesan lokal secara ketat.
    final List<ResetRoomScope> allScopes;
    try {
      allScopes = await ports.fetchAllRoomScopes();
    } catch (e) {
      return SessionResetResult(
        completed: false,
        pinCommitted: resumePendingReset,
        errorMessage: resumePendingReset
            ? _pinCommittedResumeNotice
            : 'Reset sesi memerlukan koneksi jaringan untuk membaca daftar ruang: $e',
      );
    }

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

    final preResetRefsByRoom = <String, List<({String id, DateTime createdAt})>>{};
    try {
      for (final room in allScopes) {
        preResetRefsByRoom[room.roomId] =
            await ports.getLocalMessageRefsForRoom(room.roomId);
      }
    } catch (e) {
      return SessionResetResult(
        completed: false,
        pinCommitted: resumePendingReset,
        errorMessage: resumePendingReset
            ? _pinCommittedResumeNotice
            : 'Gagal membaca pemetaan pesan lokal sebelum reset: $e',
      );
    }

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

    late final DateTime resetStartedAt;
    String? pinHashSnapshot;
    String? backupBlobSnapshot;
    String? pinlessSnapshot;
    var backupApplied = false;
    var pinApplied = false;
    var pinlessApplied = false;

    Future<void> restoreSnapshotStrict() async {
      if (pinlessApplied) {
        await ports.restorePinlessUnlockSnapshot(pinlessSnapshot);
      }
      if (pinApplied) {
        await authRepo.restorePinHashStrict(
          guest: isGuestSession,
          hash: pinHashSnapshot,
        );
      }
      if (backupApplied) {
        await ports.restoreE2eeBackupBlob(backupBlobSnapshot);
      }
    }

    Future<SessionResetResult> handleRollbackOrLeavePending(
      String baseMsg, {
      int legalHoldSkippedCount = 0,
      String? failedAtRoomId,
    }) async {
      try {
        await restoreSnapshotStrict();
        await clearPendingReset(userId: userId, space: targetSpace);
        return SessionResetResult(
          completed: false,
          pinCommitted: false,
          legalHoldSkippedCount: legalHoldSkippedCount,
          failedAtRoomId: failedAtRoomId,
          errorMessage: '$baseMsg PIN lama dan isi Anda tetap utuh.',
        );
      } catch (_) {
        await writePendingResetV2(
          userId: userId,
          space: targetSpace,
          resetStartedAtUtc: resetStartedAt,
        );
        return SessionResetResult(
          completed: false,
          pinCommitted: true,
          legalHoldSkippedCount: legalHoldSkippedCount,
          failedAtRoomId: failedAtRoomId,
          errorMessage: _pinCommittedResumeNotice,
        );
      }
    }

    if (!resumePendingReset) {
      // 2. Ambil waktu server ketat satu kali.
      try {
        resetStartedAt = (await ports.fetchServerTimeStrict()).toUtc();
      } catch (e) {
        return SessionResetResult(
          completed: false,
          pinCommitted: false,
          errorMessage: 'Gagal memperoleh waktu server terverifikasi: $e',
        );
      }

      // 3. Snapshot pemulihan ketat (Guest tidak menyentuh backup/pinless).
      try {
        pinHashSnapshot = await authRepo.readPinHashForSnapshot(
          guest: isGuestSession,
        );
        if (!isGuestSession) {
          backupBlobSnapshot = await ports.fetchE2eeBackupBlob();
          pinlessSnapshot = await ports.readPinlessUnlockSnapshot();
        }
      } catch (e) {
        return SessionResetResult(
          completed: false,
          pinCommitted: false,
          errorMessage: 'Gagal menyiapkan snapshot pemulihan sebelum reset: $e',
        );
      }

      // 4. Pasang PIN baru ketat.
      try {
        if (!isGuestSession) {
          backupApplied = await ports.backupE2eeWithPin(newPin!);
          await authRepo.setPINStrict(newPin);
          pinApplied = true;
          if (pinlessSnapshot != null) {
            await ports.updatePinlessUnlock(newPin);
            pinlessApplied = true;
          }
        } else {
          await authRepo.setDecoyPINStrict(newPin!);
          pinApplied = true;
        }
      } catch (e) {
        return await handleRollbackOrLeavePending(
          'Gagal memperbarui PIN atau cadangan enkripsi: $e.',
        );
      }

      // 5. Tulis keadaan tertunda v2 fase pin_applied.
      final wrotePending = await writePendingResetV2(
        userId: userId,
        space: targetSpace,
        resetStartedAtUtc: resetStartedAt,
      );
      if (!wrotePending) {
        return await handleRollbackOrLeavePending(
          'Gagal menyimpan status reset tertunda.',
        );
      }
      await authRepo.clearPinLockout();
    } else {
      resetStartedAt = pendingStartedAt!;
    }

    // 6. Penanda server per room lingkup dengan resetStartedAt yang sama.
    final clearedRooms = <({ResetRoomScope room, DateTime clearedAtUtc})>[];
    var legalHoldSkippedCount = 0;
    var hasClearedRoom = resumePendingReset;

    for (final room in scopedRooms) {
      final RoomResetMarkerResult marker;
      try {
        marker = await ports.markServerRoomReset(room.roomId, resetStartedAt);
      } catch (e) {
        if (!hasClearedRoom) {
          return await handleRollbackOrLeavePending(
            'Gagal menandai riwayat di server: $e.',
            legalHoldSkippedCount: legalHoldSkippedCount,
            failedAtRoomId: room.roomId,
          );
        }
        return SessionResetResult(
          completed: false,
          pinCommitted: true,
          legalHoldSkippedCount: legalHoldSkippedCount,
          failedAtRoomId: room.roomId,
          errorMessage: _pinCommittedResumeNotice,
        );
      }

      if (marker.isHeld) {
        legalHoldSkippedCount++;
        protectedMessageIds.addAll(
          (preResetRefsByRoom[room.roomId] ?? const []).map((r) => r.id),
        );
      } else {
        hasClearedRoom = true;
        clearedRooms.add((
          room: room,
          clearedAtUtc: marker.clearedAtUtc ?? resetStartedAt,
        ));
      }
    }

    // 7. Pengosongan lokal tersaring + pending semu + wipe vault dalam satu blok ketat.
    var clearedCount = 0;
    try {
      final clearedRoomIds = <String>{};
      final targetMessageIds = <String>{};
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
        await ports.deleteLocalDraft(room.roomId, cutoffUtc);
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

      final wipeResult = await ports.wipeVaultSpace(
        space: targetSpace,
        userId: userId,
        databasesDirPath: databasesDirPath,
        appDocsDirPath: appDocsDirPath,
      );
      if (!wipeResult.complete) {
        return SessionResetResult(
          completed: false,
          pinCommitted: true,
          clearedRoomCount: clearedCount,
          legalHoldSkippedCount: legalHoldSkippedCount,
          vaultWiped: false,
          errorMessage: _pinCommittedResumeNotice,
        );
      }
    } catch (_) {
      return SessionResetResult(
        completed: false,
        pinCommitted: true,
        clearedRoomCount: clearedCount,
        legalHoldSkippedCount: legalHoldSkippedCount,
        vaultWiped: false,
        errorMessage: _pinCommittedResumeNotice,
      );
    }

    // 9. Hapus keadaan tertunda hanya sesudah tahap 7 tuntas seluruhnya.
    final clearedPending = await clearPendingReset(
      userId: userId,
      space: targetSpace,
    );
    if (!clearedPending) {
      return SessionResetResult(
        completed: false,
        pinCommitted: true,
        clearedRoomCount: clearedCount,
        legalHoldSkippedCount: legalHoldSkippedCount,
        vaultWiped: true,
        errorMessage: _pinCommittedResumeNotice,
      );
    }

    return SessionResetResult(
      completed: true,
      pinCommitted: true,
      clearedRoomCount: clearedCount,
      legalHoldSkippedCount: legalHoldSkippedCount,
      vaultWiped: true,
    );
  }
}
