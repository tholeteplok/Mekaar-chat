import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/repositories/chat_repository.dart';
import '../../../data/repositories/private_contact_repository.dart';
import '../../../data/services/database_key_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/local_vault_database.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/services/push_notification_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../../chat/providers/chat_draft_provider.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import 'new_device_clean_slate_service.dart';

/// Helper terpusat untuk memulihkan sesi Master (database pesan, cache kontak Vault,
/// slot vault terbuka, serta pembersihan pesan kedaluwarsa/terjadwal) saat pengguna
/// masuk baik melalui Master PIN di `PinScreen` maupun via bypass `SplashScreen`
/// ketika Kunci Otomatis dinonaktifkan (`AutoLockTimeout.off`).
class MasterSessionBootstrap {
  const MasterSessionBootstrap._();

  /// Membuka vault ruang sesi dari PIN (C25). Kegagalan TIDAK senyap:
  /// mengembalikan false agar pemanggil menampilkan pesan dan tidak
  /// mengklaim slot vault terbuka. Sukses = kunci aktif terpasang dan
  /// database vault ruang itu terbuka.
  static Future<bool> openVaultForSession({
    required String pin,
    required VaultSpace space,
    @visibleForTesting
    Future<String> Function(String pin, VaultSpace space)? deriveOverride,
    @visibleForTesting
    Future<void> Function(String key, VaultSpace space, String pin)?
        openOverride,
  }) async {
    try {
      final vaultKey = deriveOverride != null
          ? await deriveOverride(pin, space)
          : await DatabaseKeyService.instance.deriveVaultKey(
              pin,
              space: space,
            );
      DatabaseKeyService.instance.setActiveVaultKey(vaultKey, space: space);
      if (openOverride != null) {
        await openOverride(vaultKey, space, pin);
      } else {
        await LocalVaultDatabase.instance.openVault(
          key: vaultKey,
          space: space,
          pin: pin,
        );
      }
      return true;
    } catch (e) {
      debugPrint('[MasterSessionBootstrap] Vault $space gagal dibuka: $e');
      return false;
    }
  }

  /// Menyiapkan state lokal sesi Master secara penuh dan membuka seluruh slot Vault ({1, 2, 3}).
  /// Mengembalikan false bila teardown decoy belum terkonfirmasi
  /// dalam batas waktu (engine tetap terkarantina+retry latar dan
  /// tidak dapat dipakai); true bila tidak ada teardown gagal.
  static Future<bool> prepareSession(
    WidgetRef ref, {
    required bool isDecoy,
    required bool isDuress,
    bool reloadLocalRooms = true,
    bool triggerPurge = false,
    @visibleForTesting ProtocolV2Service? v2ServiceOverride,
    @visibleForTesting Duration? teardownTimeoutOverride,

    /// False bila pembukaan vault dari PIN gagal: slot vault tetap
    /// terkunci walau sesi master, tidak diklaim terbuka (C25).
    bool vaultOpened = true,
  }) async {
    var teardownConfirmed = true;
    if (isDecoy || isDuress) {
      // Sesi guest/decoy tidak pernah memegang engine v2 terbuka
      // (R1 P0/C6): teardown di-await berbatas SEBELUM pemanggil
      // (splash guest) boleh navigasi, bukan unawaited. Timeout/
      // belum terkonfirmasi tidak ditelan: engine sudah dilepas
      // sinkron+terkarantina, hasil false dilaporkan ke pemanggil.
      try {
        await (v2ServiceOverride ?? ProtocolV2Service.instance)
            .teardownAtomically(
              reason: ProtocolV2TeardownReason.guestSwitch,
            )
            .timeout(teardownTimeoutOverride ?? const Duration(seconds: 5));
      } catch (e) {
        teardownConfirmed = false;
        debugPrint(
          '[MasterSessionBootstrap] Teardown v2 decoy belum '
          'terkonfirmasi, handle terkarantina+retry latar: $e',
        );
      }
    }
    ChatRepository.clearAllSessionCaches();
    try {
      await LocalMessageDatabase.instance.switchMode(isDecoy: isDuress);
    } catch (_) {}

    final sessionMode = isDuress ? 'duress' : (isDecoy ? 'decoy' : 'master');
    unawaited(PushNotificationService.syncSessionUnlockMode(sessionMode));
    if (!isDuress) {
      unawaited(TurnCredentialsService.fetchIceServerEntry());
      try {
        unawaited(ref.read(chatRepositoryProvider).reconnectActiveRoomStreams());
      } catch (_) {}
      if (!isDecoy) {
        try {
          unawaited(ref.read(chatRepositoryProvider).updateLastSeen());
        } catch (_) {}
      }
    }
    if (isDuress) {
      unawaited(NotificationService.cancelAllNotifications());
    } else if (isDecoy) {
      // Tidak memanggil cancelIncomingCallNotification tanpa callId agar tidak
      // membatalkan seluruh notifikasi sesi baru secara membabi buta.
    }

    try {
      ref.invalidate(chatDraftsProvider);
    } catch (_) {}

    // Terapkan status keterbukaan slot Vault secara instan (0ms) sesuai jalur sesi
    try {
      if (!isDecoy && vaultOpened) {
        ref.read(unlockedVaultSlotsProvider.notifier).state = {1, 2, 3};
        ref.read(privateVaultUnlockedProvider.notifier).state = true;
      } else {
        ref.read(unlockedVaultSlotsProvider.notifier).state = {};
        ref.read(privateVaultUnlockedProvider.notifier).state = false;
      }
    } catch (_) {}

    // D-C3: Muat cache Vault & hidden rooms lebih dulu agar reload room tidak
    // pernah mendekripsi ruang Vault sebelum gerbang privasi siap di mode Guest.
    try {
      final vaultRepo = ref.read(privateContactRepositoryProvider);
      await Future.wait([
        vaultRepo.preloadCache(),
        ref.read(hiddenContactUserIdsProvider.notifier).loadHiddenContacts(),
        ref.read(hiddenRoomIdsProvider.notifier).loadHiddenRooms(),
      ]).timeout(const Duration(seconds: 2));
      unawaited(vaultRepo.syncToNativeVault(isVaultUnlocked: false));
      if (isDecoy && !isDuress) {
        final hiddenRooms = await vaultRepo.getHiddenRoomIds();
        for (final rid in hiddenRooms) {
          unawaited(NotificationService.cancelMessageNotification(rid));
        }
      }
    } catch (_) {}

    final tasks = <Future<void>>[
      () async {
        try {
          await ref
              .read(chatDraftsProvider.notifier)
              .reloadDrafts()
              .timeout(const Duration(seconds: 2));
        } catch (_) {}
      }(),
      if (reloadLocalRooms)
        () async {
          try {
            await ref
                .read(chatRoomsProvider.notifier)
                .reloadFromLocalCache(syncRemoteInBackground: !isDuress)
                .timeout(const Duration(seconds: 2));
          } catch (_) {}
        }(),
      if (triggerPurge && !isDuress)
        () async {
          try {
            final purged = await ref
                .read(chatRepositoryProvider)
                .purgeExpiredMessages()
                .timeout(const Duration(seconds: 3));
            if (purged > 0) {
              await ref
                  .read(chatRoomsProvider.notifier)
                  .reloadFromLocalCache(syncRemoteInBackground: true);
            }
          } catch (_) {}
        }(),
    ];

    await Future.wait(tasks);

    if (!isDecoy && !isDuress) {
      unawaited(() async {
        final uid = SupabaseService().currentUserId;
        if (uid == null || uid.isEmpty) return;
        if (await NewDeviceCleanSlateService.instance
            .shouldSkipBackgroundIdentityInit(uid)) {
          return;
        }
        await E2eeService.instance.ensureIdentity();
      }().catchError((_) {}));
    }
    return teardownConfirmed;
  }

  /// Menjalankan bootstrap Protokol v2 lalu segera menguras antrean `v2_staging`
  /// lintas namespace (`dm` dan `group`) selama sesi masih terbuka dan bukan decoy.
  static Future<int> bootstrapV2AndRecoverStaged({
    required String userId,
    required bool isGuestMode,
    required Set<String> hiddenRoomIds,
    required ChatRepository chatRepository,
    required bool Function() isStillUnlocked,
    ProtocolV2Service? v2Service,
    @visibleForTesting String? dbPathOverride,
    @visibleForTesting
    Future<Map<String, dynamic>?> Function(PendingStagedEntry entry)?
        fetchRowOverride,
    @visibleForTesting
    Future<bool> Function(PendingStagedEntry entry, Map<String, dynamic>? row)?
        onGroupStagedOverride,
  }) async {
    final cleanUid = userId.trim();
    final v2 = v2Service ?? ProtocolV2Service.instance;
    if (isGuestMode) {
      try {
        await v2
            .teardownAtomically(
              reason: ProtocolV2TeardownReason.guestSwitch,
            )
            .timeout(const Duration(seconds: 5));
      } catch (e) {
        debugPrint(
          '[MasterSessionBootstrap] Teardown v2 guest belum '
          'terkonfirmasi, handle terkarantina+retry latar: $e',
        );
      }
      return 0;
    }
    if (cleanUid.isEmpty || !v2.isEnabled || LocalMessageDatabase.instance.isDecoy) {
      return 0;
    }
    await v2.tryBootstrapForCurrentUser(
      cleanUid,
      // ignore: invalid_use_of_visible_for_testing_member
      dbPathOverride: dbPathOverride,
    );
    if (!isStillUnlocked() ||
        isGuestMode ||
        LocalMessageDatabase.instance.isDecoy ||
        !v2.isEngineReadyFor(cleanUid)) {
      return 0;
    }
    return chatRepository.recoverStagedV2Messages(
      isGuestMode: isGuestMode,
      hiddenRoomIds: hiddenRoomIds,
      fetchRowOverride: fetchRowOverride,
      // ignore: invalid_use_of_visible_for_testing_member
      onGroupStagedOverride: onGroupStagedOverride,
      // ignore: invalid_use_of_visible_for_testing_member
      currentUserIdOverride: cleanUid,
    );
  }
}
