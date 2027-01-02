import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/strings.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/utils/e2ee_sentinel_presenter.dart';
import '../../../core/utils/profile_name_resolver.dart';
import '../../../core/utils/video_file_detector.dart';
import '../../../core/widgets/animations.dart';
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/bubbles/bubble_media_helper.dart';
import '../../../core/widgets/bubbles/full_screen_image_viewer.dart';
import '../../../core/widgets/video/mekaar_video_player_controller.dart';
import '../../../core/widgets/video/mekaar_video_player_screen.dart';
import '../../../core/widgets/mekaar_about_section.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_card_divider.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_detail_sticky_action_bar.dart';
import '../../../core/widgets/mekaar_detail_pull_avatar_header.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../../core/widgets/mekaar_search_field.dart';
import '../../../core/widgets/mekaar_sliding_segment_bar.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../data/models/message_model.dart';
import '../../../data/services/app_lifecycle_grace_coordinator.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/file_export_service.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/private_vault_provider.dart';
import '../services/quarantine_visibility.dart';
import '../widgets/add_group_members_sheet.dart';
import '../widgets/chat_room_privacy_sheet.dart';
import '../widgets/group_key_recovery_sheet.dart';

class GroupDetailsScreen extends ConsumerStatefulWidget {
  final String roomId;
  final String groupName;
  final String? groupAvatarUrl;

  const GroupDetailsScreen({
    super.key,
    required this.roomId,
    required this.groupName,
    this.groupAvatarUrl,
  });

  @override
  ConsumerState<GroupDetailsScreen> createState() => _GroupDetailsScreenState();
}

class _GroupDetailsScreenState extends ConsumerState<GroupDetailsScreen> {
  Map<String, dynamic>? _groupData;
  List<dynamic> _participants = [];
  bool _isLoading = true;
  bool _isMuted = false;
  int _selectedTabIndex = 0;
  int _mediaFilterIndex = 0;
  String _memberSearchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  Map<String, PeerKeyEvaluation> _memberKeyTrust = {};
  // C20/R7: karantina-saja dan kegagalan cek kunci tetap terlihat di detail.
  Set<String> _memberQuarantineIds = {};
  Set<String> _memberKeyCheckFailedIds = {};
  bool _quarantineCheckFailed = false;

  @override
  void initState() {
    super.initState();
    _groupData = {
      'id': widget.roomId,
      'name': widget.groupName,
      'avatar_url': widget.groupAvatarUrl,
    };
    _loadDetails();
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadDetails() async {
    try {
      final chatRepo = ref.read(chatRepositoryProvider);
      final details = await chatRepo.getGroupDetails(widget.roomId);
      final prefs = await chatRepo.getRoomPreferences(widget.roomId);
      if (mounted) {
        setState(() {
          if (details != null) {
            _groupData = details['room'] as Map<String, dynamic>? ?? _groupData;
            _participants = (details['participants'] as List?) ?? [];
          }
          if (prefs != null) {
            _isMuted = prefs.isMuted;
          }
        });
        unawaited(_checkAllMembersKeyTrust());
      }
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal menyinkronkan detail grup.');
        // C20: detail gagal dimuat tidak menyembunyikan karantina.
        unawaited(_checkAllMembersKeyTrust());
      }
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  /// Mengevaluasi status kunci identitas anggota grup E2EE v1 (KG-05).
  /// C20/R7: karantina dicek mandiri dari pubkey/trust agar kandidat
  /// karantina-saja tetap terlihat; error cek ditandai, tidak ditelan.
  Future<void> _checkAllMembersKeyTrust() async {
    final ownerId = _currentUserId;
    if (!mounted || ownerId == null || ownerId.isEmpty) {
      return;
    }

    // C20 satu sumber kebenaran (guest hanya menyaring grup cloaked ini).
    final visibility = await QuarantineVisibility.load(
      groupId: widget.roomId,
      cloakedGroupIds: ref.read(authProvider).isGuestActive
          ? ref.read(cloakedRoomIdsProvider)
          : const {},
    );
    final quarantineIds = visibility.senderIds;
    final quarantineCheckFailed = visibility.checkFailed;

    final trustMap = <String, PeerKeyEvaluation>{};
    final failedIds = <String>{};
    if (quarantineCheckFailed) {
      failedIds.addAll(
        _participants
            .map((p) => p['profile_id'] as String?)
            .whereType<String>()
            .where((id) => id.isNotEmpty && id != ownerId),
      );
    }
    final encVer = _groupData?['encryption_version'] as int? ?? 0;
    // C20: pengirim karantina bukan peserta tetap dievaluasi & terlihat.
    final memberIds = visibility.memberIdsToEvaluate(
      participantIds: _participants
          .map((p) => p['profile_id'] as String?)
          .whereType<String>(),
      ownerId: ownerId,
    );
    for (final memberId in memberIds) {
      if (!mounted) return;
      // Grup non-E2EE tanpa karantina: jangan pin TOFU trust dari detail.
      if (encVer < 1 && !quarantineIds.contains(memberId)) continue;
      try {
        final peerKeys = await E2eeService.instance.getPeerPublicKeys(memberId);
        final peerPub = peerKeys.x25519PublicKey;
        final peerEdPub = peerKeys.ed25519IdentityKey;
        if (peerPub == null || peerPub.isEmpty) {
          if (quarantineIds.contains(memberId)) failedIds.add(memberId);
          continue;
        }
        final fp = E2eeService.getPublicKeyFingerprint(peerPub);
        if (fp.isEmpty) {
          if (quarantineIds.contains(memberId)) failedIds.add(memberId);
          continue;
        }
        final edFp = (peerEdPub != null && peerEdPub.isNotEmpty)
            ? E2eeService.getPublicKeyFingerprint(peerEdPub)
            : null;
        final eval = await E2eeKeyTrustService.instance.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: memberId,
          currentFingerprint: fp,
          currentEd25519Fingerprint: edFp,
        );
        trustMap[memberId] = eval;
      } catch (_) {
        // C22/R8: error pubkey/trust = status belum terperiksa, bukan aman.
        failedIds.add(memberId);
      }
    }
    if (mounted) {
      setState(() {
        _memberKeyTrust = trustMap;
        _memberQuarantineIds = quarantineIds;
        _memberKeyCheckFailedIds = failedIds;
        _quarantineCheckFailed = quarantineCheckFailed;
      });
    }
  }

  String? get _currentUserId =>
      ref.read(authProvider).user?.id ??
      ref.read(authProvider).profile?.id ??
      ref.read(chatRepositoryProvider).currentUserId;

  String get _currentUserRole {
    for (final p in _participants) {
      if (p['profile_id'] == _currentUserId) {
        return p['role'] as String? ?? 'member';
      }
    }
    return 'member';
  }

  bool get _isOwner => _currentUserRole == 'owner';
  bool get _isAdmin => _currentUserRole == 'admin' || _isOwner;
  bool get _membersCanEditInfo =>
      _groupData?['members_can_edit_info'] as bool? ?? false;
  bool get _membersCanInvite =>
      _groupData?['members_can_invite'] as bool? ?? false;
  bool get _isAnnouncementOnly =>
      _groupData?['is_announcement_only'] as bool? ?? false;

  bool get _canEditGroupInfo => _isAdmin || _membersCanEditInfo;
  bool get _canInviteMembers => _isAdmin || _membersCanInvite;

  Future<void> _toggleMute(bool muted) async {
    final prev = _isMuted;
    setState(() => _isMuted = muted);
    try {
      await ref
          .read(chatRepositoryProvider)
          .updateRoomMute(widget.roomId, muted);
      if (mounted) {
        MekaarSnackbar.info(
          context,
          muted ? 'Notifikasi grup dibisukan.' : 'Notifikasi grup dibunyikan.',
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isMuted = prev);
        MekaarSnackbar.error(context, 'Gagal mengubah status notifikasi.');
      }
    }
  }

  Future<void> _pickAndUploadAvatar() async {
    if (!_canEditGroupInfo) return;
    HapticService.trigger(MekaarHapticIntent.selection);

    final picker = ImagePicker();
    final image =
        await AppLifecycleGraceCoordinator.instance.runWithExternalFlow(
      () => picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 600,
        maxHeight: 600,
        imageQuality: 85,
        requestFullMetadata: false,
      ),
    );
    if (image == null || !mounted) return;

    try {
      MekaarSnackbar.info(context, 'Mengunggah foto grup...');
      final chatRepo = ref.read(chatRepositoryProvider);
      final publicUrl = await chatRepo.uploadGroupAvatar(
        File(image.path),
        widget.roomId,
      );

      if (publicUrl != null) {
        await chatRepo.updateGroupInfo(
          roomId: widget.roomId,
          avatarUrl: publicUrl,
        );
        await _loadDetails();
        if (mounted) {
          MekaarSnackbar.success(context, 'Foto grup berhasil diperbarui!');
        }
      }
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal mengunggah foto grup.');
      }
    }
  }

  Future<void> _editGroupAboutDialog() async {
    if (!_isAdmin) return;
    final currentDesc = _groupData?['description'] as String? ?? '';
    final descController = TextEditingController(text: currentDesc);

    final updated = await MekaarDialog.showConfirmation<bool>(
      context: context,
      title: 'Tentang Grup',
      customContent: TextField(
        controller: descController,
        maxLines: 6,
        maxLength: 2000,
        autofocus: true,
        decoration: const InputDecoration(
          hintText: 'Tulis aturan, jadwal, atau pengumuman grup...',
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(context).pop(true),
          style: ElevatedButton.styleFrom(
            backgroundColor: MekaarColors.accentOf(context),
            foregroundColor: Colors.white,
          ),
          child: const Text('Simpan'),
        ),
      ],
    );

    final newDesc = descController.text.trim();
    descController.dispose();

    if (updated == true && mounted) {
      try {
        await ref.read(chatRepositoryProvider).updateGroupInfo(
              roomId: widget.roomId,
              description: newDesc,
            );
        await _loadDetails();
        if (mounted) {
          MekaarSnackbar.success(context, 'Tentang grup berhasil diperbarui.');
        }
      } catch (_) {
        if (mounted) {
          MekaarSnackbar.error(context, 'Gagal memperbarui tentang grup.');
        }
      }
    }
  }

  Future<void> _editGroupInfoDialog() async {
    if (!_canEditGroupInfo) return;
    final currentName = _groupData?['name'] as String? ?? widget.groupName;
    final currentDesc = _groupData?['description'] as String? ?? '';

    final nameController = TextEditingController(text: currentName);
    final descController = TextEditingController(text: currentDesc);

    final updated = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: MekaarColors.surfaceOf(ctx),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(MekaarRadius.lg),
        ),
        title: const Text('Edit Info Grup'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: 'Nama Grup',
                  hintText: 'Masukkan nama grup',
                ),
              ),
              if (_isAdmin) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: descController,
                  maxLines: 3,
                  maxLength: 2000,
                  decoration: const InputDecoration(
                    labelText: 'Tentang Grup (Opsional)',
                    hintText: 'Tambahkan aturan atau topik grup...',
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.accentOf(context),
              foregroundColor: Colors.white,
            ),
            child: const Text('Simpan'),
          ),
        ],
      ),
    );

    if (updated == true && mounted) {
      final newName = nameController.text.trim();
      final newDesc = descController.text.trim();
      if (newName.isEmpty) {
        MekaarSnackbar.error(context, 'Nama grup tidak boleh kosong.');
        return;
      }
      try {
        await ref.read(chatRepositoryProvider).updateGroupInfo(
              roomId: widget.roomId,
              name: newName,
              description: _isAdmin ? newDesc : null,
            );
        await _loadDetails();
        if (mounted) {
          MekaarSnackbar.success(context, 'Info grup berhasil diperbarui.');
        }
      } catch (_) {
        if (mounted) {
          MekaarSnackbar.error(context, 'Gagal memperbarui info grup.');
        }
      }
    }
  }

  Future<void> _updatePermission({
    bool? isAnnouncementOnly,
    bool? membersCanEditInfo,
    bool? membersCanInvite,
  }) async {
    if (!_isAdmin) return;
    HapticService.trigger(MekaarHapticIntent.selection);
    try {
      await ref.read(chatRepositoryProvider).updateGroupPermissions(
            roomId: widget.roomId,
            isAnnouncementOnly: isAnnouncementOnly ?? _isAnnouncementOnly,
            membersCanEditInfo: membersCanEditInfo ?? _membersCanEditInfo,
            membersCanInvite: membersCanInvite ?? _membersCanInvite,
          );
      await _loadDetails();
      if (mounted) {
        MekaarSnackbar.success(context, 'Pengaturan grup diperbarui.');
      }
    } catch (_) {
      if (mounted) {
        MekaarSnackbar.error(context, 'Gagal mengubah pengaturan grup.');
      }
    }
  }

  void _openAddMembers() async {
    if (!_canInviteMembers) {
      MekaarSnackbar.info(
        context,
        'Hanya admin yang dapat menambah anggota grup ini.',
      );
      return;
    }
    final existingIds = _participants
        .map<String>((p) => p['profile_id'] as String? ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();

    final added = await AddGroupMembersSheet.show(
      context,
      roomId: widget.roomId,
      existingMemberUserIds: existingIds,
    );
    if (added == true) {
      _loadDetails();
    }
  }

  Future<void> _showMemberOptionsSheet(Map<String, dynamic> participant) async {
    final targetUserId = participant['profile_id'] as String;
    final targetRole = participant['role'] as String? ?? 'member';
    final profile = participant['public_profiles'] as Map<String, dynamic>? ?? {};
    final targetName = ProfileNameResolver.fromMap(
      profile,
      fallback: 'Anggota',
    );

    await MekaarBottomSheet.show<void>(
      context: context,
      title: targetName,
      subtitle: targetRole == 'owner'
          ? 'Pemilik Grup'
          : targetRole == 'admin'
              ? 'Admin Grup'
              : 'Anggota Grup',
      leading: Avatar(
        size: MekaarSizes.avatarLg,
        imageUrl: profile['avatar_url'] as String?,
        initial: targetName.isNotEmpty ? targetName[0] : 'A',
      ),
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
              // 1. Direct Chat
              ListTile(
                leading: const Icon(SolarIconsOutline.chatRoundDots, size: 22),
                title: Text('Kirim Pesan Pribadi ke $targetName'),
                onTap: () async {
                  Navigator.pop(ctx);
                  try {
                    final chatRepo = ref.read(chatRepositoryProvider);
                    final dmRoomId = await chatRepo.createRoom(
                      targetUserId,
                      'normal',
                    );
                    if (mounted) {
                      Navigator.pushNamed(
                        context,
                        AppRoutes.chat,
                        arguments: {
                          'chatId': dmRoomId,
                          'chatName': targetName,
                          'chatAvatar':
                              targetName.isNotEmpty ? targetName[0] : 'K',
                          'otherUserId': targetUserId,
                          'isGroup': false,
                        },
                      );
                    }
                  } catch (_) {
                    if (mounted) {
                      MekaarSnackbar.error(
                        context,
                        'Gagal membuka obrolan pribadi.',
                      );
                    }
                  }
                },
              ),

              // 2. Verifikasi Kunci Keamanan (KG-05)
              ListTile(
                leading: Icon(
                  SolarIconsOutline.shieldCheck,
                  color: _memberKeyTrust[targetUserId]?.shouldShowBanner ==
                              true ||
                          _memberQuarantineIds.contains(targetUserId) ||
                          _memberKeyCheckFailedIds.contains(targetUserId)
                      ? MekaarColors.warnAmber
                      : MekaarColors.guardianTeal,
                  size: 22,
                ),
                title: const Text('Verifikasi Kunci Keamanan'),
                subtitle: _memberKeyTrust[targetUserId]?.shouldShowBanner ==
                            true ||
                        _memberQuarantineIds.contains(targetUserId) ||
                        _memberKeyCheckFailedIds.contains(targetUserId)
                    ? Text(
                        _memberQuarantineIds.contains(targetUserId)
                            ? 'Ada kunci pesan menunggu verifikasi — periksa sidik jari.'
                            : 'Kunci identitas anggota ini berubah — periksa sidik jari.',
                        style: MekaarTypography.caption.copyWith(
                          color: MekaarColors.warnAmber,
                        ),
                      )
                    : null,
                onTap: () {
                  Navigator.pop(ctx);
                  final ownerId = _currentUserId ?? '';
                  final trustEval = _memberKeyTrust[targetUserId];
                  if (ownerId.isEmpty || trustEval == null) {
                    Navigator.pushNamed(
                      context,
                      AppRoutes.contactSettings,
                      arguments: {
                        'roomId': '',
                        'chatName': targetName,
                        'chatAvatar':
                            targetName.isNotEmpty ? targetName[0] : 'K',
                        'otherUserId': targetUserId,
                        'isGuardian': false,
                      },
                    ).then((_) {
                      if (mounted) unawaited(_checkAllMembersKeyTrust());
                    });
                    return;
                  }
                  unawaited(() async {
                    final res = await GroupKeyRecoverySheet.show(
                      context,
                      groupId: widget.roomId,
                      ownerUserId: ownerId,
                      memberUserId: targetUserId,
                      memberDisplayName: targetName,
                      x25519Fingerprint: trustEval.currentFingerprint,
                      ed25519Fingerprint:
                          trustEval.currentEd25519Fingerprint ?? '',
                      chatRepository: ref.read(chatRepositoryProvider),
                    );
                    if (!mounted) return;
                    if (res != null) {
                      final summary = res.buildHonestSummary(targetName);
                      if (res.isSuccess) {
                        MekaarSnackbar.success(context, summary);
                      } else {
                        MekaarSnackbar.warning(context, summary);
                      }
                      unawaited(_checkAllMembersKeyTrust());
                    }
                  }());
                },
              ),

              // 3. Owner-only actions
              if (_isOwner) ...[
                if (targetRole == 'member')
                  ListTile(
                    leading: Icon(
                      SolarIconsOutline.userCheck,
                      color: MekaarColors.textSecondaryOf(context),
                      size: 22,
                    ),
                    title: const Text('Jadikan Admin'),
                    onTap: () async {
                      Navigator.pop(ctx);
                      try {
                        await ref
                            .read(chatRepositoryProvider)
                            .promoteGroupAdmin(widget.roomId, targetUserId);
                        await _loadDetails();
                        if (mounted) {
                          MekaarSnackbar.success(
                            context,
                            '$targetName sekarang adalah Admin.',
                          );
                        }
                      } catch (_) {
                        if (mounted) {
                          MekaarSnackbar.error(
                            context,
                            'Gagal mengangkat Admin.',
                          );
                        }
                      }
                    },
                  ),
                if (targetRole == 'admin')
                  ListTile(
                    leading: const Icon(
                      SolarIconsOutline.userCross,
                      color: MekaarColors.warnAmber,
                      size: 22,
                    ),
                    title: const Text('Turunkan dari Admin'),
                    onTap: () async {
                      Navigator.pop(ctx);
                      try {
                        await ref
                            .read(chatRepositoryProvider)
                            .demoteGroupAdmin(widget.roomId, targetUserId);
                        await _loadDetails();
                        if (mounted) {
                          MekaarSnackbar.info(
                            context,
                            'Hak Admin $targetName telah dicabut.',
                          );
                        }
                      } catch (_) {
                        if (mounted) {
                          MekaarSnackbar.error(
                            context,
                            'Gagal mencabut hak Admin.',
                          );
                        }
                      }
                    },
                  ),
                ListTile(
                  leading: const Icon(
                    SolarIconsOutline.crown,
                    color: MekaarColors.warnAmber,
                    size: 22,
                  ),
                  title: const Text('Jadikan Pemilik Grup (Transfer)'),
                  onTap: () async {
                    Navigator.pop(ctx);
                    final confirm = await showDialog<bool>(
                      context: context,
                      builder: (dCtx) => MekaarDialog(
                        title: 'Alihkan Kepemilikan Grup?',
                        message:
                            'Anda akan mengalihkan hak pemilik grup kepada $targetName. Peran Anda akan berubah menjadi Admin.',
                        isDestructive: false,
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dCtx, false),
                            child: const Text('Batal'),
                          ),
                          ElevatedButton(
                            onPressed: () => Navigator.pop(dCtx, true),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: MekaarColors.warnAmber,
                              foregroundColor: Colors.white,
                            ),
                            child: const Text('Alihkan'),
                          ),
                        ],
                      ),
                    );
                    if (confirm == true) {
                      try {
                        await ref
                            .read(chatRepositoryProvider)
                            .transferGroupOwnership(
                              widget.roomId,
                              targetUserId,
                            );
                        await _loadDetails();
                        if (mounted) {
                          MekaarSnackbar.success(
                            context,
                            'Kepemilikan grup berhasil dialihkan ke $targetName.',
                          );
                        }
                      } catch (e) {
                        if (mounted) {
                          MekaarSnackbar.error(
                            context,
                            'Gagal mengalihkan kepemilikan.',
                          );
                        }
                      }
                    }
                  },
                ),
              ],

              // 3. Remove Member (Owner can kick anyone non-owner; Admin can kick normal members)
              if ((_isOwner && targetRole != 'owner') ||
                  (_isAdmin && !_isOwner && targetRole == 'member'))
                ListTile(
                  leading: const Icon(
                    SolarIconsOutline.userCross,
                    color: MekaarColors.sosRed,
                    size: 22,
                  ),
                  title: Text(
                    'Keluarkan dari Grup',
                    style: TextStyle(
                      color: MekaarColors.sosRed,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  onTap: () async {
                    Navigator.pop(ctx);
                    final confirm = await showDialog<bool>(
                      context: context,
                      builder: (dCtx) => MekaarDialog(
                        title: 'Keluarkan Anggota?',
                        message:
                            'Apakah Anda yakin ingin mengeluarkan $targetName dari grup ini?',
                        isDestructive: true,
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dCtx, false),
                            child: const Text('Batal'),
                          ),
                          ElevatedButton(
                            onPressed: () => Navigator.pop(dCtx, true),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: MekaarColors.sosRed,
                              foregroundColor: Colors.white,
                            ),
                            child: const Text('Keluarkan'),
                          ),
                        ],
                      ),
                    );
                    if (confirm == true) {
                      try {
                        await ref
                            .read(chatRepositoryProvider)
                            .removeGroupParticipant(
                              widget.roomId,
                              targetUserId,
                            );
                        await _loadDetails();
                        if (mounted) {
                          MekaarSnackbar.info(
                            context,
                            '$targetName telah dikeluarkan dari grup.',
                          );
                        }
                      } catch (_) {
                        if (mounted) {
                          MekaarSnackbar.error(
                            context,
                            'Gagal mengeluarkan anggota.',
                          );
                        }
                      }
                    }
                  },
                ),
        ],
      ),
    );
  }

  Future<void> _leaveGroup() async {
    HapticService.trigger(MekaarHapticIntent.selection);

    // Proteksi Opsi 1: Jika Owner dan masih ada peserta lain, wajib alihkan kepemilikan dulu!
    if (_isOwner) {
      final otherActiveCount = _participants
          .where((p) => p['profile_id'] != _currentUserId)
          .length;
      if (otherActiveCount > 0) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => MekaarDialog(
            title: 'Alihkan Kepemilikan Terlebih Dahulu',
            message: MekaarCopy.groupOwnerLeaveBlockedMessage,
            isDestructive: false,
            actions: [
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx),
                style: ElevatedButton.styleFrom(
                  backgroundColor: MekaarColors.accentOf(context),
                  foregroundColor: Colors.white,
                ),
                child: const Text('Mengerti'),
              ),
            ],
          ),
        );
        return;
      }
    }

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => MekaarDialog(
        title: 'Keluar dari Grup?',
        message: 'Apakah Anda yakin ingin keluar dari "${widget.groupName}"?',
        isDestructive: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.sosRed,
              foregroundColor: Colors.white,
            ),
            child: const Text('Keluar'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      try {
        final chatRepo = ref.read(chatRepositoryProvider);
        await chatRepo.leaveGroup(widget.roomId);
        ref.invalidate(chatRoomsProvider);
        if (mounted) {
          MekaarSnackbar.info(context, 'Anda telah keluar dari grup.');
          Navigator.popUntil(context, (route) => route.isFirst);
        }
      } catch (e) {
        if (mounted) {
          MekaarSnackbar.error(
            context,
            'Gagal keluar dari grup: ${e.toString().replaceAll('Exception: ', '')}',
          );
        }
      }
    }
  }

  Future<void> _disbandGroup() async {
    if (!_isOwner) return;
    HapticService.trigger(MekaarHapticIntent.selection);

    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => MekaarDialog(
        title: 'Bubarkan Grup Permanen?',
        message:
            'Grup dibubarkan dan semua anggota dikeluarkan. Tidak bisa dibatalkan.',
        isDestructive: true,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.sosRed,
              foregroundColor: Colors.white,
            ),
            child: const Text('Bubarkan Grup'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      try {
        final chatRepo = ref.read(chatRepositoryProvider);
        await chatRepo.disbandGroup(widget.roomId);
        ref.invalidate(chatRoomsProvider);
        if (mounted) {
          MekaarSnackbar.info(context, 'Grup telah dibubarkan.');
          Navigator.popUntil(context, (route) => route.isFirst);
        }
      } catch (_) {
        if (mounted) {
          MekaarSnackbar.error(context, 'Gagal membubarkan grup.');
        }
      }
    }
  }

  Future<void> _upgradeToE2ee() async {
    HapticService.trigger(MekaarHapticIntent.selection);
    final confirm = await showDialog<bool>(
      context: context,
      builder: (dCtx) => MekaarDialog(
        title: 'Tingkatkan Keamanan Grup ke E2EE?',
        message: 'Aktifkan E2EE grup. Pesan lama tidak berubah.',
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dCtx, false),
            child: const Text('Batal'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dCtx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: MekaarColors.success,
              foregroundColor: Colors.white,
            ),
            child: const Text('Tingkatkan Sekarang'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      try {
        final success = await ref
            .read(chatRepositoryProvider)
            .upgradeGroupToE2ee(widget.roomId);
        if (success) {
          await _loadDetails();
          if (mounted) {
            MekaarSnackbar.success(
              context,
              'Grup berhasil ditingkatkan ke Enkripsi End-to-End!',
            );
          }
        } else {
          if (mounted) {
            MekaarSnackbar.error(context, 'Gagal meningkatkan enkripsi grup.');
          }
        }
      } catch (e) {
        if (mounted) {
          MekaarSnackbar.error(context, 'Gagal meningkatkan enkripsi: $e');
        }
      }
    }
  }

  List<MekaarDetailActionItem> _buildGroupActionItems(BuildContext context) {
    return [
      MekaarDetailActionItem(
        icon: SolarIconsOutline.magnifier,
        label: 'Cari',
        onTap: () => Navigator.pop(context, 'search'),
      ),
      MekaarDetailActionItem(
        icon: _isMuted ? SolarIconsBold.bellOff : SolarIconsOutline.bell,
        label: _isMuted ? 'Dibisukan' : 'Bisukan',
        isActive: _isMuted,
        activeColor: MekaarColors.accentTextOf(context),
        onTap: () => _toggleMute(!_isMuted),
      ),
      if (_canInviteMembers)
        MekaarDetailActionItem(
          icon: SolarIconsOutline.userPlus,
          label: 'Tambah',
          onTap: _openAddMembers,
        ),
      MekaarDetailActionItem(
        icon: SolarIconsOutline.shieldKeyhole,
        label: 'Privasi',
        onTap: () {
          ChatRoomPrivacySheet.show(
            context,
            roomId: widget.roomId,
            isGroup: true,
            onSettingsChanged: _loadDetails,
          );
        },
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final name = _groupData?['name'] as String? ?? widget.groupName;
    final description = _groupData?['description'] as String? ?? '';
    final avatarUrl =
        _groupData?['avatar_url'] as String? ?? widget.groupAvatarUrl;

    final filteredParticipants = _participants.where((p) {
      if (_memberSearchQuery.isEmpty) return true;
      final profile = p['public_profiles'] as Map<String, dynamic>? ?? {};
      final displayName =
          (profile['display_name'] as String?)?.toLowerCase() ?? '';
      final fullName = (profile['full_name'] as String?)?.toLowerCase() ?? '';
      final username = (profile['username'] as String?)?.toLowerCase() ?? '';
      final q = _memberSearchQuery.toLowerCase();
      return displayName.contains(q) ||
          fullName.contains(q) ||
          username.contains(q);
    }).toList();

    return MekaarScaffold(
      flat: true,
      appBar: _isLoading ? const MekaarTopBar(title: 'Info Grup') : null,
      body: _isLoading
          ? const MekaarStateView(
              pose: MikaPose.hi,
              title: 'Memuat Detail Grup',
              message: 'Mengambil informasi dan anggota grup...',
              semanticLabel: 'Memuat detail grup',
            )
          : MekaarDetailPullAvatarScaffold(
              title: 'Info Grup',
              displayName: name,
              subtitle: 'Grup · ${_participants.length} anggota',
              imageUrl: avatarUrl,
              avatarInitial: name.isNotEmpty ? name[0] : 'G',
              heroTag: 'avatar-room-${widget.roomId}',
              avatarOverlayAction: _canEditGroupInfo
                  ? Semantics(
                      button: true,
                      excludeSemantics: true,
                      label: 'Ubah foto grup',
                      onTap: _pickAndUploadAvatar,
                      child: MekaarFocusable(
                        borderRadius: BorderRadius.circular(999),
                        onActivate: _pickAndUploadAvatar,
                        child: GestureDetector(
                          onTap: _pickAndUploadAvatar,
                          child: Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: MekaarColors.accentOf(context),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: MekaarColors.surfaceOf(context),
                                width: 2,
                              ),
                            ),
                            child: const Icon(
                              SolarIconsBold.camera,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ),
                    )
                  : null,
              topBarActions: _canEditGroupInfo
                  ? [
                      IconButton(
                        key: const ValueKey('group_info_header_edit_button'),
                        tooltip: 'Ubah info grup',
                        icon: Icon(
                          SolarIconsOutline.pen,
                          size: 20,
                          color: MekaarColors.textPrimaryOf(context),
                        ),
                        onPressed: _editGroupInfoDialog,
                      ),
                    ]
                  : null,
              actionItems: _buildGroupActionItems(context),
              bodySlivers: [
                  // ──── 2b. Seksi Tentang Grup (Expandable, Owner/Admin R/W, Anggota RO) ────
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                    sliver: SliverToBoxAdapter(
                      child: MekaarAboutSection(
                        title: 'TENTANG',
                        text: description,
                        emptyPlaceholder: _isAdmin
                            ? 'Belum ada tentang grup. Ketuk Ubah untuk menambahkan aturan atau info grup.'
                            : 'Belum ada tentang grup.',
                        canEdit: _isAdmin,
                        onEdit: _isAdmin ? _editGroupAboutDialog : null,
                        collapsible: true,
                        collapsedMaxLines: 3,
                        copiedMessage: 'Tentang grup berhasil disalin.',
                      ),
                    ),
                  ),

                  // ──── 3. Bilah Navigasi Segmen Tab ────
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
                    sliver: SliverToBoxAdapter(
                      child: MekaarSlidingSegmentBar(
                        tabs: [
                          'Anggota (${_participants.length})',
                          'Media & Berkas',
                          'Pengaturan',
                        ],
                        selectedIndex: _selectedTabIndex.clamp(0, 2),
                        onTabSelected: (idx) {
                          HapticService.trigger(MekaarHapticIntent.selection);
                          setState(() => _selectedTabIndex = idx);
                        },
                      ),
                    ),
                  ),

                  // ──── 4. Konten Tab Aktif (Virtualisasi Sliver Penuh) ────
                  if (_selectedTabIndex == 0)
                    ..._buildMembersTabSlivers(filteredParticipants)
                  else if (_selectedTabIndex == 1)
                    ..._buildMediaTabSlivers()
                  else
                    SliverToBoxAdapter(child: _buildSettingsTab()),
                  const SliverToBoxAdapter(child: SizedBox(height: 40)),
                ],
              ),
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Tab 1: Anggota Grup (Sliver Virtualized)
  // ──────────────────────────────────────────────────────────────────────────
  List<Widget> _buildMembersTabSlivers(List<dynamic> filteredParticipants) {
    // C20: karantina pengirim bukan peserta / cek gagal tetap terlihat
    // walau daftar peserta kosong atau pengirim tak ada di daftar.
    final participantIds = _participants
        .map((p) => p['profile_id'] as String?)
        .whereType<String>()
        .toSet();
    final orphanQuarantineIds = _memberQuarantineIds
        .where((id) => !participantIds.contains(id))
        .toList();
    return [
      if (_quarantineCheckFailed || orphanQuarantineIds.isNotEmpty)
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          sliver: SliverToBoxAdapter(
            child: Row(
              children: [
                const Icon(
                  SolarIconsOutline.shieldWarning,
                  size: 16,
                  color: MekaarColors.warnAmber,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _quarantineCheckFailed
                        ? 'Status kunci pesan grup belum dapat diperiksa. Coba lagi nanti.'
                        : 'Ada kunci pesan menunggu verifikasi dari pengirim di luar daftar anggota.',
                    style: MekaarTypography.caption.copyWith(
                      color: MekaarColors.warnAmber,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 20),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'DAFTAR ANGGOTA (${_participants.length})',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.8,
                      color: MekaarColors.textMutedOf(context),
                    ),
                  ),
                  if (_isAdmin || _membersCanInvite)
                    TextButton.icon(
                      onPressed: _openAddMembers,
                      icon: const Icon(SolarIconsOutline.userPlus, size: 16),
                      label: const Text(
                        'Tambah',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      style: TextButton.styleFrom(
                        foregroundColor: MekaarColors.textSecondaryOf(context),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                ],
              ),
              if (_participants.length >= 5) ...[
                const SizedBox(height: 8),
                MekaarSearchField(
                  hintText: 'Cari anggota...',
                  controller: _searchController,
                  onChanged: (val) {
                    setState(() {
                      _memberSearchQuery = val.trim();
                    });
                  },
                ),
              ],
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
      if (filteredParticipants.isEmpty)
        SliverPadding(
          padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 36),
          sliver: SliverToBoxAdapter(
            child: Center(
              child: Text(
                _memberSearchQuery.isNotEmpty
                    ? 'Tidak ada anggota yang cocok dengan pencarian.'
                    : 'Belum ada data anggota yang dimuat.',
                style: TextStyle(
                  fontSize: 13,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ),
          ),
        )
      else
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          sliver: SliverList.separated(
            itemCount: filteredParticipants.length,
            separatorBuilder: (ctx, idx) => const MekaarCardDivider(),
            itemBuilder: (context, index) =>
                _buildMemberTile(filteredParticipants[index]),
          ),
        ),
    ];
  }

  Widget _buildMemberTile(dynamic p) {
    final role = p['role'] as String? ?? 'member';
    final profile = p['public_profiles'] as Map<String, dynamic>? ?? {};
    final memberId = p['profile_id'] as String;
    final isSelf = memberId == _currentUserId;

    final memberName = ProfileNameResolver.fromMap(
      profile,
      fallback: 'Anggota',
    );
    final username = profile['username'] as String? ?? '';
    final memberAvatar = profile['avatar_url'] as String?;
    final memberTrust = _memberKeyTrust[memberId];
    final hasQuarantine = _memberQuarantineIds.contains(memberId);
    final keyCheckFailed = _memberKeyCheckFailedIds.contains(memberId);
    final hasChangedKey =
        memberTrust?.shouldShowBanner == true || hasQuarantine || keyCheckFailed;

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(vertical: 2),
      leading: Avatar(
        size: 40,
        imageUrl: memberAvatar,
        initial: memberName.isNotEmpty ? memberName[0] : 'A',
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              memberName,
              style: MekaarTypography.bodyMD.copyWith(
                color: MekaarColors.textPrimaryOf(context),
                fontWeight: FontWeight.w600,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (isSelf) ...[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 6,
                vertical: 2,
              ),
              decoration: BoxDecoration(
                color: MekaarColors.guardianTeal.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(6),
              ),
              child: const Text(
                'Anda',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: MekaarColors.guardianTeal,
                ),
              ),
            ),
          ],
        ],
      ),
      subtitle: (username.isNotEmpty || hasChangedKey)
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (username.isNotEmpty)
                  Text(
                    '@$username',
                    style: MekaarTypography.bodySM.copyWith(
                      color: MekaarColors.textMutedOf(context),
                    ),
                  ),
                if (hasChangedKey)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        SolarIconsOutline.shieldWarning,
                        size: 13,
                        color: MekaarColors.warnAmber,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        hasQuarantine
                            ? 'Kunci pesan menunggu verifikasi • Ketuk untuk memeriksa'
                            : keyCheckFailed &&
                                    memberTrust?.shouldShowBanner != true
                                ? 'Status kunci belum dapat diperiksa • Ketuk untuk memeriksa'
                                : 'Kunci berubah • Ketuk untuk verifikasi',
                        style: MekaarTypography.caption.copyWith(
                          color: MekaarColors.warnAmber,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
              ],
            )
          : null,
      trailing: role == 'owner' || role == 'admin'
          ? Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 4,
              ),
              decoration: BoxDecoration(
                color: role == 'owner'
                    ? MekaarColors.warnAmber.withValues(alpha: 0.15)
                    : MekaarColors.guardianTeal.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(MekaarRadius.sm),
              ),
              child: Text(
                role == 'owner' ? 'Pemilik' : 'Admin',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                  color: role == 'owner'
                      ? MekaarColors.warnAmber
                      : MekaarColors.guardianTeal,
                ),
              ),
            )
          : null,
      onTap: isSelf ? null : () => _showMemberOptionsSheet(p),
    );
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Tab 2: Media & Berkas (SliverGrid & SliverList Virtualized)
  // ──────────────────────────────────────────────────────────────────────────
  List<Widget> _buildMediaTabSlivers() {
    final messagesAsync = ref.watch(chatMessagesProvider(widget.roomId));

    return messagesAsync.when(
      loading: () => const [
        SliverToBoxAdapter(
          child: Center(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 40),
              child: CircularProgressIndicator(),
            ),
          ),
        ),
      ],
      error: (err, stack) => [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 20),
            child: Center(
              child: Text(
                'Gagal memuat media atau berkas.',
                style: TextStyle(
                  fontSize: 13,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ),
          ),
        ),
      ],
      data: (messages) {
        final mediaList = messages
            .where((m) =>
                (m.type == MessageType.image ||
                    m.type == MessageType.video ||
                    m.type == MessageType.file) &&
                !m.isDeleted &&
                !m.isSilentDeleted)
            .toList();

        final photosAndVideos = mediaList
            .where((m) =>
                m.type == MessageType.image || m.type == MessageType.video)
            .toList();
        final files =
            mediaList.where((m) => m.type == MessageType.file).toList();

        final filteredItems = _mediaFilterIndex == 1
            ? photosAndVideos
            : _mediaFilterIndex == 2
                ? files
                : mediaList;

        final dpr = MediaQuery.devicePixelRatioOf(context);
        final tileLogicalWidth =
            ((MediaQuery.sizeOf(context).width - 52) / 3).clamp(80.0, 240.0);
        final gridCacheWidth = (tileLogicalWidth * dpr).round().clamp(120, 480);

        final slivers = <Widget>[
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        _buildFilterChip('Semua', 0, mediaList.length),
                        const SizedBox(width: 8),
                        _buildFilterChip(
                          'Foto & Video',
                          1,
                          photosAndVideos.length,
                        ),
                        const SizedBox(width: 8),
                        _buildFilterChip('Berkas', 2, files.length),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                ],
              ),
            ),
          ),
        ];

        if (filteredItems.isEmpty) {
          slivers.add(
            SliverPadding(
              padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 20),
              sliver: SliverToBoxAdapter(
                child: Center(
                  child: Column(
                    children: [
                      Icon(
                        SolarIconsOutline.galleryWide,
                        size: 48,
                        color: MekaarColors.textMutedOf(context).withValues(
                          alpha: 0.4,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Belum ada media atau berkas dibagikan',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: MekaarColors.textMutedOf(context),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          return slivers;
        }

        if (_mediaFilterIndex == 0) {
          if (photosAndVideos.isNotEmpty) {
            slivers.add(
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                sliver: SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'FOTO & VIDEO (${photosAndVideos.length})',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.8,
                        color: MekaarColors.textMutedOf(context),
                      ),
                    ),
                  ),
                ),
              ),
            );
            slivers.add(
              _buildMediaSliverGrid(
                photosAndVideos,
                cacheWidth: gridCacheWidth,
              ),
            );
            slivers.add(const SliverToBoxAdapter(child: SizedBox(height: 20)));
          }
          if (files.isNotEmpty) {
            slivers.add(
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                sliver: SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'BERKAS (${files.length})',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.8,
                        color: MekaarColors.textMutedOf(context),
                      ),
                    ),
                  ),
                ),
              ),
            );
            slivers.add(_buildFileSliverList(files));
          }
        } else if (_mediaFilterIndex == 1) {
          slivers.add(
            _buildMediaSliverGrid(photosAndVideos, cacheWidth: gridCacheWidth),
          );
        } else {
          slivers.add(_buildFileSliverList(files));
        }

        return slivers;
      },
    );
  }

  Widget _buildFilterChip(String label, int index, int count) {
    final isSelected = _mediaFilterIndex == index;
    void handleSelect() {
      HapticService.trigger(MekaarHapticIntent.selection);
      setState(() => _mediaFilterIndex = index);
    }

    return Semantics(
      button: true,
      excludeSemantics: true,
      selected: isSelected,
      label: '$label ($count)',
      onTap: handleSelect,
      child: MekaarFocusable(
        borderRadius: BorderRadius.circular(20),
        onActivate: handleSelect,
        child: GestureDetector(
          onTap: handleSelect,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              color: isSelected
                  ? MekaarColors.accentOf(context).withValues(alpha: 0.12)
                  : MekaarColors.surfaceOf(context),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: isSelected
                    ? MekaarColors.accentOf(context).withValues(alpha: 0.4)
                    : MekaarColors.borderOf(context).withValues(alpha: 0.2),
              ),
            ),
            child: Text(
              '$label ($count)',
              style: TextStyle(
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                color: isSelected
                    ? MekaarColors.accentOf(context)
                    : MekaarColors.textSecondaryOf(context),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMediaSliverGrid(
    List<Message> items, {
    required int cacheWidth,
  }) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      sliver: SliverGrid(
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
        ),
        delegate: SliverChildBuilderDelegate(
          (context, index) => RepaintBoundary(
            child: _buildMediaGridItem(items[index], cacheWidth: cacheWidth),
          ),
          childCount: items.length,
        ),
      ),
    );
  }

  Future<void> _openGroupVideoWithLifecycle({
    required Message msg,
    required File sourceFile,
    String? title,
    VideoPlaybackLifecycleService? lifecycleService,
    MekaarVideoAdapterFactory? adapterFactory,
  }) =>
      openGroupVideoWithLifecycle(
        context,
        msg: msg,
        sourceFile: sourceFile,
        title: title,
        lifecycleService: lifecycleService,
        adapterFactory: adapterFactory,
        isMounted: () => mounted,
      );

  Widget _buildMediaGridItem(Message msg, {required int cacheWidth}) {
    final payload = parseMediaPayload(msg);
    final isVideo = msg.type == MessageType.video;

    if (E2eeSentinelPresenter.isSentinel(msg.content) ||
        hasFailedMediaInMemory(
          msg.id,
          url: msg.mediaUrl,
          isEncrypted: msg.isEncrypted,
          fileKeyB64: payload.fileKeyB64,
        )) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(MekaarRadius.md),
        child: Container(
          color: MekaarColors.surfaceOf(context),
          child: Center(
            child: Icon(
              MekaarIcons.brokenImage,
              color: MekaarColors.textMutedOf(context),
            ),
          ),
        ),
      );
    }

    return FutureBuilder<File?>(
      future: getOrDecryptMedia(
        messageId: msg.id,
        url: msg.mediaUrl,
        isEncrypted: msg.isEncrypted,
        fileKeyB64: payload.fileKeyB64,
        roomId: msg.roomId,
        isViewOnce: msg.isViewOnce,
      ),
      builder: (context, snapshot) {
        final file = snapshot.data;
        void openItem() {
          if (file != null && context.mounted) {
            if (isVideo) {
              unawaited(
                _openGroupVideoWithLifecycle(
                  msg: msg,
                  sourceFile: file,
                  title: msg.fileMeta?.fileName,
                ),
              );
            } else {
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => FullScreenImageViewer(
                    imageProvider: FileImage(file),
                  ),
                ),
              );
            }
          }
        }

        return Semantics(
          button: file != null,
          excludeSemantics: file != null,
          image: !isVideo,
          label: isVideo ? 'Buka video bersama' : 'Buka foto bersama',
          onTap: file != null ? openItem : null,
          child: MekaarFocusable(
            enabled: file != null,
            borderRadius: BorderRadius.circular(MekaarRadius.md),
            onActivate: openItem,
            child: GestureDetector(
              onTap: openItem,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(MekaarRadius.md),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (file != null)
                      Image.file(
                        file,
                        fit: BoxFit.cover,
                        cacheWidth: cacheWidth,
                        errorBuilder: (context, error, stackTrace) => Container(
                          color: MekaarColors.surfaceOf(context),
                          child: Icon(
                            isVideo
                                ? SolarIconsBold.videocamera
                                : SolarIconsBold.gallery,
                            color: MekaarColors.textMutedOf(context),
                          ),
                        ),
                      )
                    else if (snapshot.connectionState ==
                        ConnectionState.waiting)
                      Container(
                        color: MekaarColors.surfaceOf(context),
                        child: const Center(
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                      )
                    else
                      Container(
                        color: MekaarColors.surfaceOf(context),
                        child: Center(
                          child: Icon(
                            MekaarIcons.brokenImage,
                            color: MekaarColors.textMutedOf(context),
                          ),
                        ),
                      ),
                    if (isVideo)
                      Center(
                        child: Container(
                          padding: const EdgeInsets.all(6),
                          decoration: const BoxDecoration(
                            color: Colors.black45,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(
                            SolarIconsBold.play,
                            color: Colors.white,
                            size: 20,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildFileSliverList(List<Message> items) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      sliver: SliverList.separated(
        itemCount: items.length,
        separatorBuilder: (context, index) => const MekaarCardDivider(),
        itemBuilder: (context, index) => _buildFileListItem(items[index]),
      ),
    );
  }

  Widget _buildFileListItem(Message msg) {
    final meta = msg.fileMeta;
    final fileName = meta?.fileName ?? 'Berkas';
    final fileSize = meta?.formattedFileSize ?? '';
    final dateStr = _formatDate(msg.createdAt);

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(vertical: 2),
      leading: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: MekaarColors.surface2Of(context),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(
          SolarIconsOutline.documentText,
          color: MekaarColors.textSecondaryOf(context),
          size: 22,
        ),
      ),
      title: Text(
        fileName,
        style: MekaarTypography.bodyMD.copyWith(
          color: MekaarColors.textPrimaryOf(context),
          fontWeight: FontWeight.w600,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        fileSize.isNotEmpty ? '$fileSize · $dateStr' : dateStr,
        style: MekaarTypography.bodySM.copyWith(
          color: MekaarColors.textMutedOf(context),
        ),
      ),
      trailing: IconButton(
        tooltip: 'Unduh berkas',
        icon: const Icon(SolarIconsOutline.downloadSquare, size: 22),
        color: MekaarColors.textSecondaryOf(context),
        onPressed: () async {
          HapticService.trigger(MekaarHapticIntent.selection);
          final file = await FileExportService.resolveOrDownloadFile(msg);
          if (!mounted) return;
          if (file != null) {
            if (VideoFileDetector.isVideo(
              mimeType: meta?.mimeType,
              fileName: meta?.fileName,
              path: file.path,
            )) {
              await _openGroupVideoWithLifecycle(
                msg: msg,
                sourceFile: file,
                title: meta?.fileName,
              );
              return;
            }
            final opened = await FileExportService.openFileWithChooser(
              file: file,
              mimeType: meta?.mimeType,
            );
            if (!mounted) return;
            if (!opened) {
              MekaarSnackbar.success(
                context,
                'Berkas berhasil diunduh.',
              );
            }
          } else {
            MekaarSnackbar.error(
              context,
              'Gagal mengunduh berkas.',
            );
          }
        },
      ),
    );
  }

  String _formatDate(DateTime dt) {
    final now = DateTime.now();
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return 'Hari ini';
    }
    return '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';
  }

  // ──────────────────────────────────────────────────────────────────────────
  // Tab 3: Pengaturan Grup & Tindakan (Borderless)
  // ──────────────────────────────────────────────────────────────────────────
  Widget _buildSettingsTab() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'IZIN & TATA KELOLA GRUP',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
              color: MekaarColors.textMutedOf(context),
            ),
          ),
          const SizedBox(height: 8),
          if (_isAdmin) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: Icon(
                SolarIconsBold.volumeLoud,
                color: MekaarColors.textSecondaryOf(context),
              ),
              title: const Text(
                'Mode Siaran Darurat',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              subtitle: Text(
                'Hanya admin yang dapat mengirim pesan di grup ini',
                style: TextStyle(
                  fontSize: 12,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
              value: _isAnnouncementOnly,
              activeTrackColor: MekaarColors.guardianTeal,
              onChanged: (val) =>
                  _updatePermission(isAnnouncementOnly: val),
            ),
            const MekaarCardDivider(),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: Icon(
                SolarIconsOutline.pen,
                color: MekaarColors.textSecondaryOf(context),
              ),
              title: const Text(
                'Edit Info Grup',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              subtitle: Text(
                'Izinkan anggota biasa mengubah nama, foto & deskripsi',
                style: TextStyle(
                  fontSize: 12,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
              value: _membersCanEditInfo,
              activeTrackColor: MekaarColors.guardianTeal,
              onChanged: (val) =>
                  _updatePermission(membersCanEditInfo: val),
            ),
            const MekaarCardDivider(),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: Icon(
                SolarIconsOutline.userPlus,
                color: MekaarColors.textSecondaryOf(context),
              ),
              title: const Text(
                'Tambah Anggota',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              subtitle: Text(
                'Izinkan anggota biasa mengundang kontak lain ke grup',
                style: TextStyle(
                  fontSize: 12,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
              value: _membersCanInvite,
              activeTrackColor: MekaarColors.guardianTeal,
              onChanged: (val) =>
                  _updatePermission(membersCanInvite: val),
            ),
          ] else ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                SolarIconsOutline.userCheck,
                color: MekaarColors.textSecondaryOf(context),
              ),
              title: const Text(
                'Aturan Grup',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
              ),
              subtitle: Text(
                'Izin & pengelolaan grup dikelola oleh Admin.',
                style: TextStyle(
                  fontSize: 12,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ),
          ],
          const SizedBox(height: 28),

          // ──── Keamanan & Enkripsi Obrolan ────
          Text(
            'KEAMANAN & ENKRIPSI OBROLAN',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
              color: MekaarColors.textMutedOf(context),
            ),
          ),
          const SizedBox(height: 8),
          if ((_groupData?['encryption_version'] as int? ?? 0) >= 1) ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(
                SolarIconsBold.shieldCheck,
                color: MekaarColors.success,
                size: 24,
              ),
              title: const Text(
                'Enkripsi End-to-End Aktif',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              subtitle: Text(
                'Pesan dalam grup ini diamankan menggunakan protokol Signal Sender Keys. Server Mekaar tidak dapat membaca isi pesan Anda.',
                style: TextStyle(
                  fontSize: 12,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
            ),
          ] else ...[
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                SolarIconsOutline.shieldWarning,
                color: MekaarColors.warnAmber,
                size: 24,
              ),
              title: const Text(
                'Belum E2EE (Enkripsi Transport)',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
              subtitle: Text(
                _isAdmin
                    ? 'Grup ini belum menggunakan enkripsi ujung-ke-ujung (E2EE); pesan dan media dapat terbaca oleh server. Ketuk untuk meningkatkan ke Signal Sender Keys.'
                    : 'Grup ini belum menggunakan enkripsi ujung-ke-ujung (E2EE); pesan dan media dapat terbaca oleh server.',
                style: TextStyle(
                  fontSize: 12,
                  color: MekaarColors.textMutedOf(context),
                ),
              ),
              trailing: _isAdmin
                  ? ElevatedButton(
                      onPressed: _upgradeToE2ee,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: MekaarColors.accentOf(context),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                      ),
                      child: const Text(
                        'Tingkatkan',
                        style: TextStyle(fontSize: 12),
                      ),
                    )
                  : null,
            ),
          ],
          const SizedBox(height: 28),

          // ──── Tindakan Grup (Keluar / Bubarkan) ────
          Text(
            'TINDAKAN GRUP',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
              color: MekaarColors.textMutedOf(context),
            ),
          ),
          const SizedBox(height: 8),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(
              SolarIconsOutline.logout,
              color: MekaarColors.sosRed,
              size: 22,
            ),
            title: const Text(
              'Keluar dari Grup',
              style: TextStyle(
                color: MekaarColors.sosRed,
                fontWeight: FontWeight.bold,
                fontSize: 14,
              ),
            ),
            onTap: _leaveGroup,
          ),
          if (_isOwner) ...[
            const MekaarCardDivider(),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(
                MekaarIcons.delete,
                color: MekaarColors.sosRed,
                size: 22,
              ),
              title: const Text(
                'Bubarkan Grup Ini',
                style: TextStyle(
                  color: MekaarColors.sosRed,
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                ),
              ),
              onTap: _disbandGroup,
            ),
          ],
        ],
      ),
    );
  }
}

/// Membuka video grup (grid media & daftar berkas) melalui siklus hidup
/// terenkripsi [VideoPlaybackLifecycleService] + `onClosed` shredder.
Future<void> openGroupVideoWithLifecycle(
  BuildContext context, {
  required Message msg,
  required File sourceFile,
  String? title,
  VideoPlaybackLifecycleService? lifecycleService,
  MekaarVideoAdapterFactory? adapterFactory,
  bool Function()? isMounted,
}) async {
  final lifecycle = lifecycleService ?? VideoPlaybackLifecycleService.instance;
  var playable = await lifecycle.tryDecryptCachedRegular(
    mediaId: msg.id,
    roomId: msg.roomId,
  );
  playable ??= await lifecycle.preparePlayableFile(
    mediaId: msg.id,
    sourceFile: sourceFile,
    kind: VideoPlaybackKind.regular,
    roomId: msg.roomId,
  );
  final stillMounted = isMounted != null ? isMounted() : context.mounted;
  if (!stillMounted || !context.mounted) {
    await lifecycle.onPlayerClosed(
      playbackFile: playable,
      kind: VideoPlaybackKind.regular,
    );
    return;
  }
  await MekaarVideoPlayerScreen.open(
    context,
    file: playable,
    kind: VideoPlaybackKind.regular,
    title: title ?? msg.fileMeta?.fileName,
    roomId: msg.roomId,
    adapterFactory: adapterFactory,
    lifecycleService: lifecycle,
    onClosed: (f, k) => lifecycle.onPlayerClosed(playbackFile: f, kind: k),
  );
}
