import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/navigation/app_navigator.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/chat_request_coordination_service.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/models/contact_model.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../auth/providers/auto_lock_provider.dart';
import '../providers/private_vault_provider.dart';

class PrivateVaultDialogs {
  /// Membantu menyembunyikan / menampilkan kontak dan obrolan terkait dengan validasi passcode
  static Future<bool?> toggleContactHiddenWithAuth(
    BuildContext context,
    WidgetRef ref, {
    required String contactUserId,
    required String contactName,
    String? roomId,
  }) async {
    if (!context.mounted) return null;

    final isHiddenNow =
        await ref.read(hiddenContactUserIdsProvider.notifier).toggleHide(contactUserId);

    // Dapatkan nomor vaultSlot yang saat ini dimiliki kontak (jika ada) agar tidak ter-reset ke Slot 1
    final existingContact = ref.read(userContactsProvider).valueOrNull?.firstWhere(
          (c) => c.contactUserId == contactUserId,
          orElse: () => null as dynamic,
        );
    final targetSlot = existingContact?.vaultSlot ?? 1;

    // Sinkronkan ke cloud Supabase agar status vault tetap terlindungi saat uninstall / clear data
    try {
      await ref.read(userContactsProvider.notifier).updateVaultStatus(contactUserId, isHiddenNow, vaultSlot: targetSlot);
    } catch (_) {
      try {
        await ref.read(contactRepositoryProvider).updateContactVaultStatus(contactUserId, isHiddenNow, vaultSlot: targetSlot);
      } catch (_) {}
    }

    // Sinkronkan juga roomId jika tersedia agar kompatibilitas legacy/room listeners terjaga
    if (roomId != null && roomId.isNotEmpty) {
      final isRoomHidden = ref.read(hiddenRoomIdsProvider).contains(roomId);
      if (isHiddenNow && !isRoomHidden) {
        await ref.read(hiddenRoomIdsProvider.notifier).toggleHide(roomId);
      } else if (!isHiddenNow && isRoomHidden) {
        await ref.read(hiddenRoomIdsProvider.notifier).toggleHide(roomId);
      }
    }

    // Jika kontak baru saja ditampilkan kembali (!isHiddenNow), periksa apakah masih
    // ada kontak rahasia atau obrolan tersembunyi yang tersisa pada slot yang sedang terbuka.
    // Jika tidak ada lagi (0 kontak tersisa), relock sesi vault seketika agar banner otomatis hilang.
    if (!isHiddenNow) {
      final contacts =
          ref.read(userContactsProvider).valueOrNull ?? const <ContactItem>[];
      final unlockedSlots = ref.read(unlockedVaultSlotsProvider);
      final hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      final hiddenRooms = ref.read(hiddenRoomIdsProvider);

      final hasOtherVaultedContacts = contacts.any((c) =>
          c.contactUserId != contactUserId &&
          c.isVaulted &&
          (unlockedSlots.isEmpty || unlockedSlots.contains(c.vaultSlot)));

      final hasOtherHiddenUsers = hiddenUsers.any((id) => id != contactUserId);
      final hasOtherHiddenRooms = (roomId != null && roomId.isNotEmpty)
          ? hiddenRooms.any((id) => id != roomId)
          : hiddenRooms.isNotEmpty;

      final hasAnyRemaining =
          hasOtherVaultedContacts || hasOtherHiddenUsers || hasOtherHiddenRooms;

      if (!hasAnyRemaining) {
        ref.read(unlockedVaultSlotsProvider.notifier).state = {};
        ref.read(privateVaultUnlockedProvider.notifier).state = false;
      }

      // Promosikan pending semu milik kontak yang baru ditampilkan kembali
      // menjadi permintaan chat sungguhan berstatus pending (pemicu (a)).
      await ref
          .read(chatRequestCoordinationServiceProvider)
          .promoteEligiblePseudoRequests(onlyReceiverId: contactUserId);
    }

    HapticService.trigger(MekaarHapticIntent.selection);

    if (context.mounted) {
      if (isHiddenNow) {
        MekaarSnackbar.success(
          context,
          'Kontak & obrolan "$contactName" telah disembunyikan dalam Private Vault',
        );
      } else {
        MekaarSnackbar.info(
          context,
          'Kontak & obrolan "$contactName" ditampilkan kembali ke daftar utama',
        );
      }
    }
    return isHiddenNow;
  }

  /// Membantu menyembunyikan / menampilkan obrolan dengan validasi passcode terlebih dahulu.
  /// Jika otherUserId disertakan (1-on-1 direct chat), otomatis menyembunyikan kontak terkait.
  static Future<void> toggleRoomHiddenWithAuth(
    BuildContext context,
    WidgetRef ref, {
    required String roomId,
    required String chatName,
    String? otherUserId,
  }) async {
    if (otherUserId != null && otherUserId.isNotEmpty) {
      await toggleContactHiddenWithAuth(
        context,
        ref,
        contactUserId: otherUserId,
        contactName: chatName,
        roomId: roomId,
      );
      return;
    }

    if (!context.mounted) return;

    final isHiddenNow =
        await ref.read(hiddenRoomIdsProvider.notifier).toggleHide(roomId);

    // Jika obrolan baru saja ditampilkan kembali (!isHiddenNow), periksa apakah masih
    // ada kontak rahasia atau obrolan tersembunyi yang tersisa pada slot yang sedang terbuka.
    // Jika tidak ada lagi (0 obrolan/kontak tersisa), relock sesi vault seketika agar banner otomatis hilang.
    if (!isHiddenNow) {
      final contacts =
          ref.read(userContactsProvider).valueOrNull ?? const <ContactItem>[];
      final unlockedSlots = ref.read(unlockedVaultSlotsProvider);
      final hiddenUsers = ref.read(hiddenContactUserIdsProvider);
      final hiddenRooms = ref.read(hiddenRoomIdsProvider);

      final hasVaultedContacts = contacts.any((c) =>
          c.isVaulted &&
          (unlockedSlots.isEmpty || unlockedSlots.contains(c.vaultSlot)));

      final hasOtherHiddenUsers = hiddenUsers.isNotEmpty;
      final hasOtherHiddenRooms = hiddenRooms.any((id) => id != roomId);

      final hasAnyRemaining =
          hasVaultedContacts || hasOtherHiddenUsers || hasOtherHiddenRooms;

      if (!hasAnyRemaining) {
        ref.read(unlockedVaultSlotsProvider.notifier).state = {};
        ref.read(privateVaultUnlockedProvider.notifier).state = false;
      }
    }

    HapticService.trigger(MekaarHapticIntent.selection);

    if (context.mounted) {
      if (isHiddenNow) {
        MekaarSnackbar.success(
          context,
          'Obrolan "$chatName" telah disembunyikan dalam Private Vault',
        );
      } else {
        MekaarSnackbar.info(
          context,
          'Obrolan "$chatName" ditampilkan kembali ke daftar utama',
        );
      }
    }
  }

  /// Memverifikasi akses kontak/obrolan tersembunyi menggunakan PIN sesi aktif
  /// melalui sheet keypad dalam aplikasi (tanpa dialog kode vault lama).
  /// Jika [targetSlot] diisi (1..3), hanya slot tersebut yang dibuka.
  /// Jika [unlockAllForMasterSession] true (atau `targetSlot == null` pada sesi
  /// Master), seluruh slot `{1, 2, 3}` dibuka.
  static Future<bool> verifyVaultAccessWithPin(
    BuildContext context, [
    WidgetRef? ref,
    int? targetSlot,
    bool unlockAllForMasterSession = false,
  ]) async {
    // Defense-in-depth: jangan pernah membuka sheet vault di atas layar PIN/Splash
    final routeName = AppNavigator.currentRouteName;
    if (routeName == AppRoutes.pin || routeName == AppRoutes.splash) {
      return false;
    }
    try {
      final autoLock = ref != null
          ? ref.read(autoLockControllerProvider)
          : ProviderScope.containerOf(context, listen: false)
              .read(autoLockControllerProvider);
      if (autoLock.isLockScreenActive) {
        return false;
      }
    } catch (_) {
      // Tetap lanjut bila dipanggil di unit test terisolasi tanpa ProviderScope
    }

    if (!context.mounted) return false;
    final verified = await MekaarPinVerificationSheet.verify(
      context,
      title: 'Buka Kontak Tersembunyi',
      subtitle: 'Masukkan 6 digit PIN sesi aktif untuk melanjutkan',
      allowDuress: false,
      allowDecoy: false,
      bindToActiveSession: true,
    );

    if (!verified || !context.mounted) {
      return false;
    }

    try {
      final currentSlots = ref != null
          ? ref.read(unlockedVaultSlotsProvider)
          : ProviderScope.containerOf(context, listen: false)
              .read(unlockedVaultSlotsProvider);
      final Set<int> nextSlots;
      if (unlockAllForMasterSession) {
        nextSlots = {...currentSlots, 1, 2, 3};
      } else if (targetSlot != null) {
        nextSlots = {...currentSlots, targetSlot};
      } else {
        // Sesi tanpa targetSlot eksplisit: jangan membuka slot secara implisit;
        // pemanggil Master yang sengaja membuka semua slot harus lewat
        // `unlockAllForMasterSession: true`.
        nextSlots = currentSlots;
      }

      if (ref != null) {
        ref.read(unlockedVaultSlotsProvider.notifier).state = nextSlots;
        if (nextSlots.isNotEmpty) {
          ref.read(privateVaultUnlockedProvider.notifier).state = true;
        }
      } else {
        final container = ProviderScope.containerOf(context, listen: false);
        container.read(unlockedVaultSlotsProvider.notifier).state = nextSlots;
        if (nextSlots.isNotEmpty) {
          container.read(privateVaultUnlockedProvider.notifier).state = true;
        }
      }
    } catch (_) {}
    return true;
  }
}
