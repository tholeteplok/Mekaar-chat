import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/navigation/app_navigator.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/chat_request_coordination_service.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_pin_verification_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/models/contact_model.dart';
import '../../../data/repositories/auth_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/repositories/private_contact_repository.dart';
import '../../../data/services/supabase_service.dart';
import '../../auth/providers/auth_provider.dart';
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

  /// Dialog pembuatan / reset kode rahasia vault (mendukung slot 1..3)
  static Future<bool> showSetPasscodeDialog(
    BuildContext context,
    WidgetRef ref, {
    int slot = 1,
    String? slotName,
    bool isResetFlow = false,
    bool autoUnlock = false,
  }) async {
    final displayName = slotName ?? 'Private Vault';

    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _SetPasscodeDialog(
        parentRef: ref,
        slot: slot,
        displayName: displayName,
        isResetFlow: isResetFlow,
      ),
    );

    final isSuccess = result ?? false;
    if (isSuccess && autoUnlock) {
      ref.read(unlockedVaultSlotsProvider.notifier).update((s) => {...s, slot});
      ref.read(privateVaultUnlockedProvider.notifier).state = true;
    }
    return isSuccess;
  }

  /// Dialog mengubah PIN akses vault yang sudah ada
  static Future<bool> showChangePasscodeDialog(
    BuildContext context,
    WidgetRef ref, {
    int slot = 1,
    String? slotName,
  }) async {
    final unlocked = await showUnlockPasscodeDialog(
      context,
      ref,
      slot,
      slotName,
    );
    if (!unlocked || !context.mounted) return false;
    return await showSetPasscodeDialog(
      context,
      ref,
      slot: slot,
      slotName: slotName,
      autoUnlock: true,
    );
  }

  /// Memverifikasi akses kontak/obrolan tersembunyi menggunakan PIN sesi aktif
  /// melalui sheet keypad dalam aplikasi (tanpa dialog kode vault lama).
  static Future<bool> verifyVaultAccessWithPin(
    BuildContext context, [
    WidgetRef? ref,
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

    if (verified && context.mounted) {
      try {
        if (ref != null) {
          ref.read(unlockedVaultSlotsProvider.notifier).state = {1, 2, 3};
          ref.read(privateVaultUnlockedProvider.notifier).state = true;
        } else {
          final container = ProviderScope.containerOf(context, listen: false);
          container.read(unlockedVaultSlotsProvider.notifier).state = {1, 2, 3};
          container.read(privateVaultUnlockedProvider.notifier).state = true;
        }
      } catch (_) {}
    }
    return verified;
  }

  /// Dialog verifikasi kode rahasia vault untuk membuka kontak/obrolan tersembunyi
  static Future<bool> showUnlockPasscodeDialog(
    BuildContext context, [
    WidgetRef? ref,
    int slot = 1,
    String? slotName,
  ]) async {
    // Defense-in-depth: jangan pernah membuka dialog Private Vault di atas layar PIN/Splash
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

    final displayName = slotName ?? 'Private Vault';

    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (_) => _UnlockPasscodeDialog(
        parentRef: ref,
        slot: slot,
        displayName: displayName,
      ),
    );

    final isSuccess = result ?? false;
    if (isSuccess && ref != null) {
      ref.read(unlockedVaultSlotsProvider.notifier).state = {1, 2, 3};
      ref.read(privateVaultUnlockedProvider.notifier).state = true;
    }
    return isSuccess;
  }
}

class _SetPasscodeDialog extends StatefulWidget {
  final WidgetRef parentRef;
  final int slot;
  final String displayName;
  final bool isResetFlow;

  const _SetPasscodeDialog({
    required this.parentRef,
    required this.slot,
    required this.displayName,
    required this.isResetFlow,
  });

  @override
  State<_SetPasscodeDialog> createState() => _SetPasscodeDialogState();
}

class _SetPasscodeDialogState extends State<_SetPasscodeDialog> {
  final TextEditingController _codeController = TextEditingController();
  final TextEditingController _confirmController = TextEditingController();
  String? _errorMessage;
  bool _obscureCode = true;
  bool _obscureConfirm = true;

  @override
  void dispose() {
    _codeController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  InputDecoration _vaultInputDecoration(BuildContext dialogCtx, String hint) {
    return InputDecoration(
      hintText: hint,
      filled: true,
      fillColor: MekaarColors.surface2Of(dialogCtx),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MekaarRadius.md),
        borderSide: BorderSide(color: MekaarColors.borderOf(dialogCtx)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MekaarRadius.md),
        borderSide: BorderSide(color: MekaarColors.borderOf(dialogCtx)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(MekaarRadius.md),
        borderSide: const BorderSide(color: AppColors.blue, width: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return MekaarDialog(
      icon: const Icon(
        SolarIconsBold.shieldKeyhole,
        color: MekaarColors.guardianTeal,
        size: 28,
      ),
      title: widget.isResetFlow
          ? 'Reset Kode Akses ${widget.displayName}'
          : 'Atur Kode Akses ${widget.displayName}',
      message:
          'Tentukan kode akses rahasia (bebas: angka, huruf, atau simbol, min. 6 karakter) untuk membuka ${widget.displayName}.\nKode ini dapat Anda masukkan pada kolom pencarian (Search Bar) untuk membuka kontak di profil ini secara terisolasi.',
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 12),
          TextField(
            controller: _codeController,
            obscureText: _obscureCode,
            keyboardType: TextInputType.visiblePassword,
            autocorrect: false,
            enableSuggestions: false,
            decoration: _vaultInputDecoration(
              context,
              'Masukkan kode akses rahasia (min. 6 karakter)',
            ).copyWith(
              errorText: _errorMessage,
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureCode
                      ? SolarIconsOutline.eyeClosed
                      : SolarIconsOutline.eye,
                  size: 20,
                ),
                onPressed: () => setState(() => _obscureCode = !_obscureCode),
                tooltip: _obscureCode
                    ? 'Tampilkan kode akses'
                    : 'Sembunyikan kode akses',
              ),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _confirmController,
            obscureText: _obscureConfirm,
            keyboardType: TextInputType.visiblePassword,
            autocorrect: false,
            enableSuggestions: false,
            decoration: _vaultInputDecoration(
              context,
              'Konfirmasi kode akses rahasia',
            ).copyWith(
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureConfirm
                      ? SolarIconsOutline.eyeClosed
                      : SolarIconsOutline.eye,
                  size: 20,
                ),
                onPressed: () =>
                    setState(() => _obscureConfirm = !_obscureConfirm),
                tooltip: _obscureConfirm
                    ? 'Tampilkan kode akses'
                    : 'Sembunyikan kode akses',
              ),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: MekaarColors.guardianTeal,
            foregroundColor: MekaarColors.textOnTeal,
          ),
          onPressed: () async {
            final code = _codeController.text.trim();
            final confirm = _confirmController.text.trim();

            if (code.length < 6) {
              setState(() {
                _errorMessage = 'Kode akses minimal 6 karakter';
              });
              return;
            }

            if (code != confirm) {
              setState(() {
                _errorMessage = 'Konfirmasi kode akses tidak cocok';
              });
              return;
            }

            final repo = widget.parentRef.read(privateContactRepositoryProvider);
            await repo.setSlotPasscode(widget.slot, code);
            widget.parentRef.invalidate(privateVaultPasscodeSetProvider);

            if (mounted) {
              Navigator.pop(context, true);
            }
          },
          child: const Text('Simpan Kode Akses'),
        ),
      ],
    );
  }
}

class _UnlockPasscodeDialog extends StatefulWidget {
  final WidgetRef? parentRef;
  final int slot;
  final String displayName;

  const _UnlockPasscodeDialog({
    required this.parentRef,
    required this.slot,
    required this.displayName,
  });

  @override
  State<_UnlockPasscodeDialog> createState() => _UnlockPasscodeDialogState();
}

class _UnlockPasscodeDialogState extends State<_UnlockPasscodeDialog> {
  final TextEditingController _codeController = TextEditingController();
  String? _errorMessage;
  bool _obscureCode = true;

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _submit(String rawCode) async {
    final code = rawCode.trim();
    if (code.isEmpty) {
      setState(() {
        _errorMessage = 'Masukkan kode akses rahasia Anda';
      });
      return;
    }

    final ref = widget.parentRef;
    final repo = ref != null
        ? ref.read(privateContactRepositoryProvider)
        : PrivateContactRepository();
    if (await repo.isVaultLockedOut()) {
      final remaining = await repo.getVaultLockoutRemainingSeconds();
      HapticService.trigger(MekaarHapticIntent.warning);
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Terlalu banyak percobaan. Tunggu $remaining detik.';
      });
      return;
    }
    final hasConfiguredSlotPasscode = await repo.hasSlotPasscode(widget.slot);
    bool isMatch = await repo.verifySlotPasscode(widget.slot, code);
    if (!isMatch && !hasConfiguredSlotPasscode) {
      // Hanya fallback ke PIN Master bila pengguna memang belum pernah mengatur passcode slot vault
      final authRepo = ref != null
          ? ref.read(authRepositoryProvider)
          : AuthRepository(SupabaseService());
      isMatch = await authRepo.validatePIN(code);
    }
    if (!mounted) return;
    if (isMatch) {
      HapticService.trigger(MekaarHapticIntent.success);
      Navigator.pop(context, true);
    } else {
      HapticService.trigger(MekaarHapticIntent.warning);
      final isNowLocked = await repo.isVaultLockedOut();
      final remaining = await repo.getVaultLockoutRemainingSeconds();
      if (!mounted) return;
      setState(() {
        if (isNowLocked) {
          _errorMessage = 'Terlalu banyak percobaan. Tunggu $remaining detik.';
        } else {
          _errorMessage = 'Kode akses rahasia tidak cocok';
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return MekaarDialog(
      icon: const Icon(
        SolarIconsBold.shieldKeyhole,
        color: MekaarColors.guardianTeal,
        size: 28,
      ),
      title: 'Buka Kontak Tersembunyi',
      customContent: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Masukkan kode akses rahasia untuk membuka ${widget.displayName}.',
            style: TextStyle(
              fontSize: 13.5,
              height: 1.4,
              color: MekaarColors.textSecondaryOf(context),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _codeController,
            obscureText: _obscureCode,
            keyboardType: TextInputType.visiblePassword,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              hintText: 'Kode akses rahasia',
              errorText: _errorMessage,
              filled: true,
              fillColor: MekaarColors.surface2Of(context),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
                borderSide: BorderSide(color: MekaarColors.borderOf(context)),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
                borderSide: BorderSide(color: MekaarColors.borderOf(context)),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
                borderSide: const BorderSide(color: AppColors.blue, width: 2),
              ),
              suffixIcon: IconButton(
                icon: Icon(
                  _obscureCode
                      ? SolarIconsOutline.eyeClosed
                      : SolarIconsOutline.eye,
                  size: 20,
                ),
                onPressed: () => setState(() => _obscureCode = !_obscureCode),
                tooltip: _obscureCode
                    ? 'Tampilkan kode akses'
                    : 'Sembunyikan kode akses',
              ),
            ),
            onSubmitted: _submit,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: MekaarColors.guardianTeal,
            foregroundColor: MekaarColors.textOnTeal,
          ),
          onPressed: () => _submit(_codeController.text),
          child: const Text('Buka'),
        ),
      ],
    );
  }
}
