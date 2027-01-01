import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/constants/colors.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/utils/profile_name_resolver.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/utils/validators.dart';
import '../../../data/repositories/chat_request_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../../settings/providers/block_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/private_vault_provider.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_search_field.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import 'private_vault_dialogs.dart';
import 'send_chat_invite_dialog.dart';

/// Bottom sheet terpusat untuk mencari dan menambahkan kontak baru
/// via `@username` atau email, lalu membuka ruang obrolan langsung.
class AddContactSheet {
  AddContactSheet._();

  /// Membuka bottom sheet tambah kontak.
  ///
  /// Jika [replaceRouteOnChat] bernilai `true` (misalnya dari layar penuh
  /// `NewChatScreen`), rute saat ini akan diganti saat obrolan dibuka.
  static void show(
    BuildContext context, {
    bool replaceRouteOnChat = false,
  }) {
    final parentNavigator = Navigator.of(context);
    MekaarBottomSheet.show<void>(
      context: context,
      title: 'Kontak Baru',
      showDragHandle: true,
      builder: (_) => _AddContactSheetContent(
        parentNavigator: parentNavigator,
        replaceRouteOnChat: replaceRouteOnChat,
      ),
    );
  }
}

class _AddContactSheetContent extends ConsumerStatefulWidget {
  final NavigatorState parentNavigator;
  final bool replaceRouteOnChat;

  const _AddContactSheetContent({
    required this.parentNavigator,
    required this.replaceRouteOnChat,
  });

  @override
  ConsumerState<_AddContactSheetContent> createState() =>
      _AddContactSheetContentState();
}

class _AddContactSheetContentState
    extends ConsumerState<_AddContactSheetContent> {
  final TextEditingController _searchController = TextEditingController();
  bool _isSearching = false;
  String _errorMessage = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _submitSearch() async {
    final rawQuery = _searchController.text.trim();
    if (rawQuery.isEmpty) {
      setState(() => _errorMessage = 'Input tidak boleh kosong');
      return;
    }
    final query = MekaarValidators.normalizeUsernameQuery(rawQuery);
    if (query.isEmpty) {
      setState(() => _errorMessage = 'Input tidak boleh kosong');
      return;
    }
    if (RegExp(r'\s').hasMatch(query)) {
      setState(() => _errorMessage = 'Username tidak boleh mengandung spasi');
      return;
    }

    setState(() {
      _isSearching = true;
      _errorMessage = '';
    });

    try {
      final profile =
          await ref.read(chatRepositoryProvider).searchProfile(query);

      if (!mounted) return;

      if (profile == null) {
        setState(() {
          _isSearching = false;
          _errorMessage = 'Pengguna tidak ditemukan';
        });
        return;
      }

      final targetUserId = profile['id'] as String;
      final myId = ref.read(supabaseServiceProvider).currentUserId;
      if (profile['id'] == myId) {
        setState(() {
          _isSearching = false;
          _errorMessage = 'Tidak bisa memulai chat dengan diri sendiri';
        });
        return;
      }

      // Di sesi Guest, akun yang sudah kontak vault menghasilkan pending semu
      // tanpa membocorkan keberadaan kontak vault maupun dialog buka vault.
      final gate = ref.read(sessionVisibilityGateProvider);
      if (gate.isUserHiddenInSession(targetUserId)) {
        await SendChatInviteDialog.show(
          context,
          receiverId: targetUserId,
          receiverUsername: profile['username'] as String? ?? 'User',
          receiverAvatarUrl: profile['avatar_url'] as String?,
        );
        if (mounted) {
          Navigator.pop(context);
        }
        return;
      }

      // Cegah memulai chat dengan pengguna yang diblokir
      final alreadyBlocked = await ref
          .read(blockRepositoryProvider)
          .isBlocked(profile['id'] as String);
      if (!mounted) return;
      if (alreadyBlocked) {
        setState(() {
          _isSearching = false;
          _errorMessage = 'Pengguna ini telah Anda blokir';
        });
        return;
      }

      // Cek relasi sudah diterima sebelum undangan/tambah kontak (agar tidak ubah alias/buat pending)
      final chatReqRepo = ref.read(chatRequestRepositoryProvider);
      final alreadyContact = await chatReqRepo.hasAcceptedRelation(targetUserId);
      if (!mounted) return;
      if (alreadyContact) {
        MekaarSnackbar.info(context, 'Sudah menjadi kontak');
        Navigator.pop(context);
        return;
      }

      // Cek proteksi undangan chat
      final isApproved = await chatReqRepo.isChatApproved(
        profile['id'] as String,
      );
      if (!mounted) return;

      if (!isApproved) {
        await SendChatInviteDialog.show(
          context,
          receiverId: profile['id'] as String,
          receiverUsername: profile['username'] as String? ?? 'User',
          receiverAvatarUrl: profile['avatar_url'] as String?,
        );
        if (mounted) {
          Navigator.pop(context);
        }
        return;
      }

      // Proteksi Private Vault jika cloaked
      final isCloaked = VaultIsolationHelper.isContactCloaked(
        ref,
        targetUserId,
      );

      if (isCloaked) {
        final targetSlot = VaultIsolationHelper.getContactVaultSlot(
          ref,
          targetUserId,
        );
        final unlocked = await PrivateVaultDialogs.verifyVaultAccessWithPin(
          context,
          ref,
          targetSlot,
        );
        if (!unlocked || !mounted) return;
      }

      // Daftarkan kontak secara eksplisit & sinkronkan state kontak instan
      await ref
          .read(userContactsProvider.notifier)
          .addContact(profile['id'] as String);

      // Buat atau buka room chat
      final roomId = await ref
          .read(chatRoomsProvider.notifier)
          .getOrCreateRoom(
            profile['id'],
            'normal',
            screenshotEnabled: ref.read(screenshotBlockProvider),
          );

      if (!mounted) return;
      Navigator.pop(context);

      final rawName = ProfileNameResolver.fromMap(
        profile,
        fallback: 'User',
      );
      final chatArgs = {
        'chatId': roomId,
        'chatName': rawName,
        'chatAvatar': rawName.isNotEmpty ? rawName[0] : 'U',
        'isGuardian': false,
        'otherUserId': profile['id'] as String?,
        'chatAvatarUrl': profile['avatar_url'] as String?,
      };

      if (!widget.parentNavigator.mounted) return;
      if (widget.replaceRouteOnChat) {
        widget.parentNavigator.pushReplacementNamed(
          AppRoutes.chat,
          arguments: chatArgs,
        );
      } else {
        widget.parentNavigator.pushNamed(
          AppRoutes.chat,
          arguments: chatArgs,
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isSearching = false;
          _errorMessage = ErrorResolver.resolve(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        MekaarSearchField(
          controller: _searchController,
          hintText: 'Username atau Email',
          errorText: _errorMessage.isNotEmpty ? _errorMessage : null,
        ),
        const SizedBox(height: 20),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Batal'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ElevatedButton(
                onPressed: _isSearching ? null : _submitSearch,
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.blue,
                  foregroundColor: Colors.white,
                ),
                child: _isSearching
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('Cari & Chat'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
