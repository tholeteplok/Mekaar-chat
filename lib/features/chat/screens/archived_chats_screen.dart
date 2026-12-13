import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/models/contact_model.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/private_vault_provider.dart';
import '../widgets/chat_list_tile.dart';
import '../widgets/private_vault_dialogs.dart';

/// Layar Arsip Percakapan terproteksi PIN.
///
/// Menyimpan obrolan yang diarsipkan secara aman dan tersembunyi
/// dari beranda utama (ChatListScreen).
class ArchivedChatsScreen extends ConsumerStatefulWidget {
  const ArchivedChatsScreen({super.key});

  @override
  ConsumerState<ArchivedChatsScreen> createState() =>
      _ArchivedChatsScreenState();
}

class _ArchivedChatsScreenState extends ConsumerState<ArchivedChatsScreen> {
  final TextEditingController _searchController = TextEditingController();
  late final FocusNode _searchFocusNode;
  Timer? _searchDebounceTimer;
  bool _isSearchActive = false;
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    _searchFocusNode = FocusNode();
    _searchController.addListener(_onSearchChanged);
  }

  void _onSearchChanged() {
    _searchDebounceTimer?.cancel();
    _searchDebounceTimer = Timer(const Duration(milliseconds: 180), () {
      if (mounted) {
        final q = _searchController.text.trim().toLowerCase();
        if (_searchQuery != q) {
          setState(() => _searchQuery = q);
        }
      }
    });
  }

  @override
  void dispose() {
    _searchDebounceTimer?.cancel();
    _searchFocusNode.dispose();
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _handleUnarchiveRoom(Map<String, dynamic> room) async {
    HapticService.trigger(MekaarHapticIntent.selection);
    try {
      final repo = ref.read(chatRepositoryProvider);
      await repo.unarchiveRoom(room['id'] as String);
      if (!mounted) return;
      MekaarSnackbar.info(context, 'Obrolan dikembalikan ke kotak masuk');
      ref.read(chatRoomsProvider.notifier).refreshRooms();
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.error(context, 'Gagal membatalkan arsip: $e');
    }
  }

  void _confirmDeleteRoom(Map<String, dynamic> room) {
    HapticService.trigger(MekaarHapticIntent.warning);
    MekaarDialog.showConfirmation<void>(
      context: context,
      title: 'Hapus Chat dari Arsip Anda?',
      message:
          'Obrolan ini hanya akan dihapus dari arsip pesan Anda. Rekan obrolan tetap dapat melihat percakapan ini.',
      isDestructive: true,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: MekaarColors.sosRed,
            foregroundColor: Colors.white,
          ),
          onPressed: () async {
            Navigator.pop(context);
            final roomId = room['id'] as String?;
            final otherUserId = room['otherUserId'] as String?;
            if (ref.read(authProvider).isGuestActive) {
              await VaultIsolationHelper.silentVaultTarget(
                ref,
                roomId: roomId,
                contactUserId: otherUserId,
              );
              if (!mounted) return;
              MekaarSnackbar.success(context, 'Obrolan berhasil dihapus dari arsip');
              return;
            }
            await ref.read(chatActionsProvider).deleteChat(roomId ?? '');
            if (!mounted) return;
            MekaarSnackbar.success(context, 'Obrolan berhasil dihapus dari arsip');
            ref.read(chatRoomsProvider.notifier).refreshRooms();
          },
          child: const Text('Hapus (Hanya Saya)'),
        ),
      ],
    );
  }

  void _showContextMenu(BuildContext context, Map<String, dynamic> room) {
    HapticService.trigger(MekaarHapticIntent.selection);
    final roomName = room['name'] as String? ?? 'Obrolan';

    MekaarBottomSheet.show(
      context: context,
      title: roomName,
      builder: (sheetCtx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: Icon(
              SolarIconsOutline.inboxIn,
              color: MekaarColors.primaryOf(context),
            ),
            title: Text(
              'Keluarkan dari Arsip',
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.textPrimaryOf(context),
              ),
            ),
            onTap: () {
              Navigator.pop(sheetCtx);
              _handleUnarchiveRoom(room);
            },
          ),
          ListTile(
            leading: const Icon(
              MekaarIcons.delete,
              color: MekaarColors.sosRed,
            ),
            title: Text(
              'Hapus Chat',
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.sosRed,
              ),
            ),
            onTap: () {
              Navigator.pop(sheetCtx);
              _confirmDeleteRoom(room);
            },
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chatRoomsAsync = ref.watch(chatRoomsProvider);

    return MekaarScaffold(
      appBar: MekaarTopBar(
        title: 'Arsip Percakapan',
        actions: [
          IconButton(
            icon: Icon(
              _isSearchActive
                  ? SolarIconsOutline.closeCircle
                  : SolarIconsOutline.magnifier,
              color: MekaarColors.primaryOf(context),
            ),
            tooltip: _isSearchActive ? 'Tutup Pencarian' : 'Cari Arsip',
            onPressed: () {
              setState(() {
                _isSearchActive = !_isSearchActive;
                if (!_isSearchActive) {
                  _searchDebounceTimer?.cancel();
                  _searchFocusNode.unfocus();
                  _searchController.clear();
                  _searchQuery = '';
                } else {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && _searchFocusNode.canRequestFocus) {
                      _searchFocusNode.requestFocus();
                    }
                  });
                }
              });
            },
          ),
        ],
      ),
      body: Column(
        children: [
          if (_isSearchActive)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: TextField(
                key: const ValueKey('archived_chats_search_input'),
                controller: _searchController,
                focusNode: _searchFocusNode,
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Cari dalam arsip percakapan...',
                  prefixIcon: const Icon(SolarIconsOutline.magnifier),
                  filled: true,
                  fillColor: MekaarColors.surface2Of(context),
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
          Expanded(
            child: chatRoomsAsync.when(
              loading: () => const Center(
                child: CircularProgressIndicator(),
              ),
              error: (err, _) => Center(
                child: MekaarStateView(
                  illustration: ErrorResolver.resolveIllustration(err),
                  stateIcon: ErrorResolver.resolveIllustration(err) == null
                      ? ErrorResolver.resolveIcon(err)
                      : null,
                  stateIconColor: ErrorResolver.resolveIconColor(err, context),
                  title: 'Gagal Memuat Arsip',
                  message: ErrorResolver.resolve(err),
                  actionLabel: 'Coba Lagi',
                  onAction: () =>
                      ref.read(chatRoomsProvider.notifier).refreshRooms(),
                ),
              ),
              data: (rooms) {
                final cloakedRooms = ref.watch(cloakedRoomIdsProvider);
                final cloakedContacts = ref.watch(cloakedContactUserIdsProvider);
                final hiddenRoomIds = ref.watch(hiddenRoomIdsProvider);
                final hiddenContactUserIds = ref.watch(hiddenContactUserIdsProvider);
                final contactsList = ref.watch(userContactsProvider).valueOrNull ?? const <ContactItem>[];
                final vaultedContactIds = contactsList.where((c) => c.isVaulted).map((c) => c.contactUserId).toSet();

                // Filter hanya room yang diarsipkan & tidak sedang cloaked (terisolasi per-slot)
                final archivedRooms = rooms.where((room) {
                  final isArchived = room['isArchived'] as bool? ?? false;
                  if (!isArchived) return false;

                  final roomId = room['id'] as String;
                  final otherUserId = room['otherUserId'] as String?;

                  // Cloaking Private Vault terisolasi: sembunyikan jika room / kontak cloaked
                  if (cloakedRooms.contains(roomId)) return false;
                  if (otherUserId != null && cloakedContacts.contains(otherUserId)) {
                    return false;
                  }

                  if (_searchQuery.isNotEmpty) {
                    final name =
                        (room['name'] as String? ?? '').toLowerCase();
                    final lastMsg =
                        (room['lastMessage'] as String? ?? '').toLowerCase();
                    return name.contains(_searchQuery) ||
                        lastMsg.contains(_searchQuery);
                  }
                  return true;
                }).toList();

                if (archivedRooms.isEmpty) {
                  return Center(
                    child: MekaarStateView(
                      illustration: _searchQuery.isNotEmpty
                          ? MikaIllustrationType.emptySearch
                          : MikaIllustrationType.emptyArchive,
                      title: _searchQuery.isNotEmpty
                          ? 'Tidak Ditemukan'
                          : 'Arsip Bersih',
                      message: _searchQuery.isNotEmpty
                          ? 'Tidak ada arsip yang cocok dengan "$_searchQuery".'
                          : 'Belum ada obrolan yang diarsipkan.',
                      actionLabel: _searchQuery.isNotEmpty ? null : 'Kembali ke Obrolan',
                      onAction: _searchQuery.isNotEmpty
                          ? null
                          : () => Navigator.pop(context),
                      icon: MekaarIcons.back,
                    ),
                  );
                }

                return RefreshIndicator(
                  onRefresh: () async {
                    await ref.read(chatRoomsProvider.notifier).refreshRooms();
                  },
                  child: ListView.separated(
                    padding: const EdgeInsets.only(top: 8, bottom: 24),
                    itemCount: archivedRooms.length,
                    separatorBuilder: (context, index) => Divider(
                      height: 1,
                      thickness: 0.8,
                      indent: 76,
                      endIndent: 0,
                      color: MekaarColors.borderOf(context).withValues(alpha: 0.35),
                    ),
                    itemBuilder: (context, index) {
                      final room = archivedRooms[index];
                      final roomId = room['id'] as String;
                      final otherUserId = room['otherUserId'] as String?;
                      final isHidden = hiddenRoomIds.contains(roomId) ||
                          (otherUserId != null &&
                              (hiddenContactUserIds.contains(otherUserId) ||
                                  vaultedContactIds.contains(otherUserId)));

                      return ChatListTile(
                        room: room,
                        isHidden: isHidden,
                        onTap: () async {
                          HapticService.trigger(MekaarHapticIntent.selection);
                          if (otherUserId != null) {
                            final isCloaked = VaultIsolationHelper.isContactCloaked(ref, otherUserId);
                            final targetSlot = VaultIsolationHelper.getContactVaultSlot(ref, otherUserId);
                            if (isCloaked) {
                              final unlocked = await PrivateVaultDialogs.showUnlockPasscodeDialog(
                                context,
                                ref,
                                targetSlot,
                              );
                              if (!unlocked || !context.mounted) return;
                            }
                          }
                          if (!context.mounted) return;
                          Navigator.pushNamed(
                            context,
                            AppRoutes.chat,
                            arguments: {
                              'chatId': room['id'],
                              'chatName': room['name'],
                              'chatAvatar': room['avatar'] ??
                                  'assets/images/default_avatar.png',
                              'chatAvatarUrl': room['avatarUrl'],
                              'isGuardian': room['isGuardian'] ?? false,
                              'isGroup': room['isGroup'] ?? false,
                              'otherUserId': room['otherUserId'],
                            },
                          );
                        },
                        onLongPress: () => _showContextMenu(context, room),
                      );
                    },
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
