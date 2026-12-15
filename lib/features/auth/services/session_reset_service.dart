import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/services/pseudo_pending_request_store.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../data/repositories/chat_repository.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/local_storage_usage_service.dart';
import '../../../data/services/local_vault_database.dart';
import '../../../data/services/supabase_service.dart';
import '../../chat/providers/chat_draft_provider.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../providers/auth_provider.dart';

class SessionResetResult {
  final bool completed;
  final int clearedRoomCount;
  final int legalHoldSkippedCount;
  final bool vaultWiped;

  const SessionResetResult({
    required this.completed,
    this.clearedRoomCount = 0,
    this.legalHoldSkippedCount = 0,
    this.vaultWiped = false,
  });
}

/// Layanan terpusat Reset Per Sesi (Fase 3: 2A + bentuk 1A).
///
/// Kontrak Keputusan #3:
/// - Mengosongkan: pesan lokal+server, media/cache, draf, pending chat request,
///   dan berkas vault sesi aktif (`LocalVaultDatabase.wipeSpace`).
/// - Mempertahankan: kontak (`user_contacts`), keanggotaan grup (tanpa keluar/bubarkan),
///   guardian/trip, trust record (`E2eeKeyTrustService`), serta item di bawah Legal Hold.
/// - Guest reset: hanya isi terlihat bersama + berkas vault guest; identitas E2EE
///   tidak berubah, PIN master & brankas master utuh.
/// - Master reset: seluruh isi termasuk vault + berkas vault master; PIN guest &
///   brankas guest utuh.
/// - DILARANG memanggil `AuthRepository.resetPIN()` (reset semua PIN).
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

  /// Mengeksekusi reset sesi aktif tanpa menyentuh PIN atau brankas sesi lain.
  Future<SessionResetResult> resetActiveSession(
    WidgetRef ref, {
    String? databasesDirPath,
    String? appDocsDirPath,
  }) async {
    final authState = ref.read(authProvider);
    final userId = authState.user?.id ?? SupabaseService().currentUserId;
    if (userId == null || userId.isEmpty) {
      return const SessionResetResult(completed: false);
    }

    final isGuest = authState.isGuestActive;
    final targetSpace = isGuest ? VaultSpace.guest : VaultSpace.master;
    final accountLegalHold = authState.profile?.legalHoldActive ?? false;

    await markResetInProgress(userId: userId, space: targetSpace);

    final gate = ref.read(sessionVisibilityGateProvider);
    final rooms = ref.read(chatRoomsProvider).valueOrNull ??
        const <Map<String, dynamic>>[];
    final chatRepo = ref.read(chatRepositoryProvider);
    final draftsNotifier = ref.read(chatDraftsProvider.notifier);

    var clearedRooms = 0;
    var legalHoldSkipped = 0;

    for (final room in rooms) {
      final roomId = (room['id'] ?? '').toString();
      if (roomId.isEmpty) continue;

      final isGroup = room['isGroup'] == true;
      final otherUserId = (room['otherUserId'] ?? '').toString();
      final isVaultedRoom = gate.vaultedRoomIds.contains(roomId) ||
          (!isGroup &&
              otherUserId.isNotEmpty &&
              gate.vaultedUserIds.contains(otherUserId));

      // Guest reset hanya mengosongkan isi terlihat bersama (non-vault).
      if (isGuest && isVaultedRoom) {
        continue;
      }

      if (accountLegalHold) {
        legalHoldSkipped++;
      } else {
        final res = await chatRepo.executeRoomScheduledWipe(roomId);
        if (res.outcome == RoomDeletionOutcome.heldByLegalHold) {
          legalHoldSkipped++;
        } else {
          clearedRooms++;
        }
      }

      draftsNotifier.deleteDraft(roomId);
      await LocalMessageDatabase.instance.deleteDraft(roomId);
    }

    // Bersihkan cache media lokal sesi aktif.
    await LocalStorageUsageService().clearMediaCache(accountId: userId);

    // Bersihkan pending chat request sesuai cakupan sesi (tanpa menyentuh kontak/grup/guardian/trust).
    try {
      final existingPseudo =
          await PseudoPendingRequestStore.instance.listActive(senderId: userId);
      for (final req in existingPseudo) {
        await PseudoPendingRequestStore.instance.cancelPseudoPending(
          req.id,
          senderId: userId,
        );
      }
    } catch (_) {}

    if (!isGuest && SupabaseService.isInitialized) {
      try {
        await SupabaseService().client
            .from('chat_requests')
            .delete()
            .eq('sender_id', userId)
            .eq('status', 'pending');
      } catch (_) {}
    }

    // Musnahkan brankas berkas & salt hanya untuk ruang sesi aktif (bukan ruang lain).
    final wipeResult = await LocalVaultDatabase.instance.wipeSpace(
      space: targetSpace,
      userId: userId,
      databasesDirPath: databasesDirPath,
      appDocsDirPath: appDocsDirPath,
    );

    if (isGuest) {
      ref.read(unlockedVaultSlotsProvider.notifier).state = {};
      ref.read(privateVaultUnlockedProvider.notifier).state = false;
    }

    // Muat ulang daftar room dari cache lokal yang sudah dibersihkan.
    try {
      await ref
          .read(chatRoomsProvider.notifier)
          .reloadFromLocalCache(syncRemoteInBackground: false);
    } catch (_) {}

    await clearResetInProgress(userId: userId);

    return SessionResetResult(
      completed: wipeResult.complete,
      clearedRoomCount: clearedRooms,
      legalHoldSkippedCount: legalHoldSkipped,
      vaultWiped: wipeResult.complete,
    );
  }
}
