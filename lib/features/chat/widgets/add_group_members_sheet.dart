import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_search_field.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_toggle_controls.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/chat_provider.dart';

class AddGroupMembersSheet extends ConsumerStatefulWidget {
  final String roomId;
  final Set<String> existingMemberUserIds;

  const AddGroupMembersSheet({
    super.key,
    required this.roomId,
    required this.existingMemberUserIds,
  });

  /// Pemetaan error penambahan anggota grup ke pesan pengguna yang jujur
  /// (membedakan izin, tidak ditemukan/bukan peserta, dan gangguan jaringan).
  @visibleForTesting
  static String mapErrorMessage(Object error) {
    final code = error is PostgrestException ? error.code : null;
    final text = error.toString().toLowerCase();
    if (code == '42501' ||
        text.contains('42501') ||
        text.contains('akses ditolak') ||
        text.contains('permission denied')) {
      return 'Anda tidak memiliki izin untuk menambahkan anggota ke grup ini.';
    }
    if (code == 'P0002' ||
        text.contains('p0002') ||
        text.contains('tidak ditemukan')) {
      return 'Grup tidak ditemukan atau Anda bukan lagi anggota aktif.';
    }
    if (error is SocketException ||
        error is TimeoutException ||
        text.contains('socketexception') ||
        text.contains('clientexception') ||
        text.contains('failed host lookup') ||
        text.contains('timeout')) {
      return 'Koneksi bermasalah. Periksa internet lalu coba lagi.';
    }
    return 'Gagal menambahkan anggota ke grup. Silakan coba lagi.';
  }

  static Future<bool?> show(
    BuildContext context, {
    required String roomId,
    required Set<String> existingMemberUserIds,
  }) {
    return MekaarBottomSheet.show<bool>(
      context: context,
      showDragHandle: false,
      showCloseButton: false,
      padding: EdgeInsets.zero,
      builder: (ctx) => SizedBox(
        height: MediaQuery.sizeOf(ctx).height * 0.85,
        child: AddGroupMembersSheet(
          roomId: roomId,
          existingMemberUserIds: existingMemberUserIds,
        ),
      ),
    );
  }

  @override
  ConsumerState<AddGroupMembersSheet> createState() =>
      _AddGroupMembersSheetState();
}

class _AddGroupMembersSheetState extends ConsumerState<AddGroupMembersSheet> {
  final Set<String> _selectedUserIds = {};
  final TextEditingController _searchController = TextEditingController();
  late final FocusNode _searchFocusNode;
  Timer? _searchDebounceTimer;
  String _searchQuery = '';
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    _searchFocusNode = FocusNode();
  }

  @override
  void dispose() {
    _searchDebounceTimer?.cancel();
    _searchFocusNode.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _toggleMember(String userId) {
    HapticService.trigger(MekaarHapticIntent.selection);
    setState(() {
      if (_selectedUserIds.contains(userId)) {
        _selectedUserIds.remove(userId);
      } else {
        _selectedUserIds.add(userId);
      }
    });
  }

  Future<void> _submitAddMembers() async {
    if (_selectedUserIds.isEmpty) return;
    setState(() => _isSubmitting = true);
    HapticService.trigger(MekaarHapticIntent.selection);

    try {
      final chatRepo = ref.read(chatRepositoryProvider);
      final addedIds = await chatRepo.addGroupParticipants(
        widget.roomId,
        _selectedUserIds.toList(),
      );
      if (mounted) {
        if (addedIds.isEmpty) {
          MekaarSnackbar.info(
            context,
            'Undangan grup telah diproses.',
          );
        } else if (addedIds.length < _selectedUserIds.length) {
          MekaarSnackbar.success(
            context,
            '${addedIds.length} anggota ditambahkan; undangan lainnya telah dikirim.',
          );
        } else {
          MekaarSnackbar.success(
            context,
            '${addedIds.length} anggota berhasil ditambahkan.',
          );
        }
        Navigator.pop(context, addedIds.isNotEmpty);
      }
    } catch (e) {
      final code = e is PostgrestException ? e.code : null;
      debugPrint(
        '[AddGroupMembersSheet] addGroupParticipants gagal '
        '(room=${widget.roomId}, code=${code ?? 'none'}): ${e.runtimeType}',
      );
      if (mounted) {
        MekaarSnackbar.error(
          context,
          AddGroupMembersSheet.mapErrorMessage(e),
        );
      }
    } finally {
      if (mounted) setState(() => _isSubmitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authProvider);
    final gate = ref.watch(sessionVisibilityGateProvider);
    final contactsAsync = ref.watch(userContactsProvider);

    return Container(
      decoration: BoxDecoration(
        color: MekaarColors.backgroundOf(context),
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(MekaarRadius.xl),
        ),
      ),
      child: Column(
        children: [
          MekaarTopBar(
            title: 'Tambah Anggota',
            subtitle: _selectedUserIds.isEmpty
                ? 'Pilih dari kontak Anda'
                : '${_selectedUserIds.length} dipilih',
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: MekaarSpacing.md,
              vertical: MekaarSpacing.sm,
            ),
            child: MekaarSearchField(
              controller: _searchController,
              focusNode: _searchFocusNode,
              hintText: 'Cari kontak...',
              onChanged: (val) {
                _searchDebounceTimer?.cancel();
                _searchDebounceTimer =
                    Timer(const Duration(milliseconds: 120), () {
                  if (mounted && _searchQuery != val.trim().toLowerCase()) {
                    setState(() => _searchQuery = val.trim().toLowerCase());
                  }
                });
              },
            ),
          ),
          Expanded(
            child: contactsAsync.when(
              loading: () => const MekaarStateView(
                pose: MikaPose.neutral,
                title: 'Memuat Kontak',
                message: 'Mengambil daftar kontak Anda...',
                semanticLabel: 'Memuat kontak',
              ),
              error: (err, stack) => MekaarStateView(
                pose: MikaPose.thinking,
                title: 'Gagal Memuat Kontak',
                message: 'Terjadi kesalahan saat memuat kontak.',
                actionLabel: 'Coba Lagi',
                onAction: () => ref
                    .read(userContactsProvider.notifier)
                    .refreshContacts(forceLoading: true),
              ),
              data: (rawContacts) {
                final currentUserId = authState.user?.id;
                final availableContacts = gate.filterContacts(rawContacts).where((c) {
                  final contactUserId = c.contactUserId;
                  if (contactUserId.isEmpty || contactUserId == currentUserId) {
                    return false;
                  }
                  if (widget.existingMemberUserIds.contains(contactUserId)) {
                    return false;
                  }
                  if (_searchQuery.isNotEmpty) {
                    final name = c.effectiveName.toLowerCase();
                    final username = c.username.toLowerCase();
                    return name.contains(_searchQuery) ||
                        username.contains(_searchQuery);
                  }
                  return true;
                }).toList();

                if (availableContacts.isEmpty) {
                  return const MekaarStateView(
                    pose: MikaPose.thinking,
                    title: 'Tidak Ada Kontak',
                    message:
                        'Semua kontak Anda sudah menjadi anggota grup ini, atau tidak ada kontak yang cocok dengan pencarian.',
                    semanticLabel: 'Tidak ada kontak untuk ditambahkan',
                  );
                }

                return ListView.separated(
                  padding: const EdgeInsets.symmetric(
                    horizontal: MekaarSpacing.md,
                    vertical: MekaarSpacing.sm,
                  ),
                  itemCount: availableContacts.length,
                  separatorBuilder: (ctx, idx) => Divider(
                    height: 1,
                    thickness: 0.6,
                    indent: 64,
                    color: MekaarColors.borderOf(context).withValues(alpha: 0.2),
                  ),
                  itemBuilder: (context, index) {
                    final item = availableContacts[index];
                    final contactUserId = item.contactUserId;
                    final name = item.effectiveName;
                    final username = item.username;
                    final avatarUrl = item.avatarUrl;
                    final isSelected = _selectedUserIds.contains(contactUserId);

                    return MekaarCheckboxTile(
                      value: isSelected,
                      position: MekaarCheckboxPosition.trailing,
                      activeColor: MekaarColors.primaryOf(context),
                      padding: const EdgeInsets.symmetric(
                        horizontal: MekaarSpacing.xs,
                        vertical: 4,
                      ),
                      leading: Avatar(
                        size: 44,
                        imageUrl: avatarUrl,
                        initial: name.isNotEmpty ? name[0] : 'K',
                      ),
                      label: name,
                      labelStyle: MekaarTypography.bodyMD.copyWith(
                        color: MekaarColors.textPrimaryOf(context),
                        fontWeight: FontWeight.w600,
                      ),
                      subtitle: username.isNotEmpty ? '@$username' : null,
                      subtitleStyle: MekaarTypography.bodySM.copyWith(
                        color: MekaarColors.textMutedOf(context),
                      ),
                      onChanged: (_) => _toggleMember(contactUserId),
                    );
                  },
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(MekaarSpacing.md),
              child: SizedBox(
                width: double.infinity,
                height: 48,
                child: ElevatedButton.icon(
                  onPressed: _selectedUserIds.isEmpty || _isSubmitting
                      ? null
                      : _submitAddMembers,
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.blue,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MekaarRadius.md),
                    ),
                  ),
                  icon: _isSubmitting
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(SolarIconsOutline.userPlus, size: 20),
                  label: Text(
                    _selectedUserIds.isEmpty
                        ? 'Pilih Kontak'
                        : 'Tambahkan (${_selectedUserIds.length}) Anggota',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
