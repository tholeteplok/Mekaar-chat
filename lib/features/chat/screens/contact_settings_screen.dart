import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/typography.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_badge.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../settings/widgets/settings_tiles.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_detail_sticky_action_bar.dart';
import '../../../core/services/guest_session_guard.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/widgets/avatar.dart';
import '../../auth/providers/auth_provider.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../../chat/widgets/private_vault_dialogs.dart';
import '../../chat/widgets/chat_room_privacy_sheet.dart';
import '../../chat/widgets/send_chat_invite_dialog.dart';
import '../../settings/providers/block_provider.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/repositories/report_repository.dart';
import '../../../data/repositories/contact_repository.dart';

class ContactSettingsScreen extends ConsumerStatefulWidget {
  final String roomId;
  final String chatName;
  final String chatAvatar;
  final String otherUserId;
  final bool isGuardian;

  const ContactSettingsScreen({
    super.key,
    required this.roomId,
    required this.chatName,
    required this.chatAvatar,
    required this.otherUserId,
    this.isGuardian = false,
  });

  @override
  ConsumerState<ContactSettingsScreen> createState() =>
      _ContactSettingsScreenState();
}

class _ContactSettingsScreenState extends ConsumerState<ContactSettingsScreen> {
  bool _isMuted = false;
  bool _isLoading = true;
  bool _isBlocked = false;
  String _e2eeFingerprint = '';
  String _ed25519Fingerprint = '';
  bool _showE2eeFingerprint = false;
  PeerKeyEvaluation? _keyTrustEvaluation;
  String? _avatarUrl;
  String? _username;
  String? _bio;
  DateTime? _lastSeenAt;
  String? _resolvedRoomId;
  String _chatInvitationMode = 'approved_only';

  String get _effectiveRoomId =>
      (_resolvedRoomId != null && _resolvedRoomId!.isNotEmpty)
          ? _resolvedRoomId!
          : widget.roomId;
  bool get _hasDirectRoom => _effectiveRoomId.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _loadPreferences();
  }

  Future<void> _loadPreferences() async {
    final repo = ref.read(chatRepositoryProvider);

    // 1. Cek apakah ada roomId bilateral di cache jika widget.roomId kosong
    String directRoom = widget.roomId;
    if (directRoom.isEmpty) {
      final cachedRooms = ref.read(chatRoomsProvider).valueOrNull ?? [];
      final matching = cachedRooms.cast<Map<String, dynamic>?>().firstWhere(
        (r) {
          if (r == null) return false;
          final isGroup = r['isGroup'] == true ||
              r['is_group'] == true ||
              r['room_type'] == 'group';
          if (isGroup) return false;
          return r['otherUserId'] == widget.otherUserId ||
              r['other_user_id'] == widget.otherUserId;
        },
        orElse: () => null,
      );
      if (matching != null) {
        directRoom = matching['id'] as String? ?? '';
      }
    }

    final prefs = directRoom.isNotEmpty
        ? await repo.getRoomPreferences(directRoom)
        : null;
    final blocked = await ref
        .read(blockRepositoryProvider)
        .isBlocked(widget.otherUserId);
    final peerKeys = await E2eeService.instance.getPeerPublicKeys(
      widget.otherUserId,
    );
    final peerPub = peerKeys.x25519PublicKey;
    final peerEdPub = peerKeys.ed25519IdentityKey;
    final fingerprint = peerPub != null
        ? E2eeService.getPublicKeyFingerprint(peerPub)
        : '';
    final ed25519Fingerprint = (peerEdPub != null && peerEdPub.isNotEmpty)
        ? E2eeService.getPublicKeyFingerprint(peerEdPub)
        : '';
    final ownerUserId = ref.read(authProvider).user?.id ?? '';
    PeerKeyEvaluation? keyTrustEvaluation;
    if (fingerprint.isNotEmpty &&
        ownerUserId.isNotEmpty &&
        widget.otherUserId.isNotEmpty &&
        !GuestSessionGuard.isRestrictedSession(ref)) {
      keyTrustEvaluation = await E2eeKeyTrustService.instance
          .evaluatePeerFingerprint(
            ownerUserId: ownerUserId,
            peerUserId: widget.otherUserId,
            currentFingerprint: fingerprint,
            currentEd25519Fingerprint: ed25519Fingerprint,
          );
    }
    final lastSeen = await repo.getLastSeen(widget.otherUserId);

    String? peerAvatarUrl;
    String? peerUsername;
    String? peerBio;
    String invitationMode = 'approved_only';
    try {
      final profileRow = await ref
          .read(supabaseServiceProvider)
          .client
          .from('public_profiles')
          .select('avatar_url, username, bio, chat_invitation_mode')
          .eq('id', widget.otherUserId)
          .maybeSingle();
      peerAvatarUrl = profileRow?['avatar_url'] as String?;
      peerUsername = profileRow?['username'] as String?;
      peerBio = profileRow?['bio'] as String?;
      invitationMode =
          profileRow?['chat_invitation_mode'] as String? ?? 'approved_only';
    } catch (_) {}

    if (!mounted) return;
    setState(() {
      _resolvedRoomId = directRoom;
      _chatInvitationMode = invitationMode;
      _isMuted = prefs?.isMuted ?? false;
      _isBlocked = blocked;
      _e2eeFingerprint = fingerprint;
      _ed25519Fingerprint = ed25519Fingerprint;
      _keyTrustEvaluation = keyTrustEvaluation;
      _avatarUrl = peerAvatarUrl;
      _username = peerUsername;
      _bio = peerBio;
      _lastSeenAt = lastSeen;
      _isLoading = false;
    });
  }

  Future<void> _handleChatTap() async {
    HapticService.trigger(MekaarHapticIntent.selection);

    // 1. Jika sudah ada direct room bilateral
    if (_hasDirectRoom) {
      Navigator.pushNamed(
        context,
        AppRoutes.chat,
        arguments: {
          'chatId': _effectiveRoomId,
          'chatName': widget.chatName,
          'chatAvatar': widget.chatAvatar,
          'chatAvatarUrl': _avatarUrl,
          'otherUserId': widget.otherUserId,
          'isGroup': false,
          'isGuardian': widget.isGuardian,
        },
      );
      return;
    }

    // 2. Jika belum ada direct room, patuhi aturan chat_invitation_mode
    final contacts = ref.read(userContactsProvider).valueOrNull ?? const [];
    final isContact = contacts.any((c) => c.contactUserId == widget.otherUserId);

    if (!isContact) {
      if (_chatInvitationMode == 'qr_only') {
        MekaarDialog.show(
          context: context,
          title: 'Proteksi Undangan QR',
          body:
              '${widget.chatName} hanya menerima pesan baru melalui pemindaian QR Code kontak langsung.',
        );
        return;
      }

      if (_chatInvitationMode == 'approved_only') {
        final sent = await SendChatInviteDialog.show(
          context,
          receiverId: widget.otherUserId,
          receiverUsername: _username ?? widget.chatName,
        );
        if (sent == true && mounted) {
          MekaarSnackbar.success(
            context,
            'Permintaan obrolan berhasil dikirim ke @${_username ?? widget.chatName}.',
          );
        }
        return;
      }
    }

    // 3. Mode 'all' atau kontak biasa: Buka / buat room baru
    try {
      final chatRepo = ref.read(chatRepositoryProvider);
      final newRoomId = await chatRepo.createRoom(
        widget.otherUserId,
        widget.isGuardian ? 'guardian' : 'normal',
      );
      if (mounted) {
        setState(() => _resolvedRoomId = newRoomId);
        Navigator.pushNamed(
          context,
          AppRoutes.chat,
          arguments: {
            'chatId': newRoomId,
            'chatName': widget.chatName,
            'chatAvatar': widget.chatAvatar,
            'chatAvatarUrl': _avatarUrl,
            'otherUserId': widget.otherUserId,
            'isGroup': false,
            'isGuardian': widget.isGuardian,
          },
        );
      }
    } catch (e) {
      if (mounted) {
        MekaarSnackbar.error(
          context,
          'Gagal memulai obrolan: ${ErrorResolver.resolve(e)}',
        );
      }
    }
  }

  void _initiateCall(String callType) {
    final currentUserId = ref.read(authProvider).user?.id;
    if (currentUserId == null) {
      MekaarSnackbar.error(
        context,
        'Panggilan tidak tersedia untuk obrolan ini.',
      );
      return;
    }
    if (!_hasDirectRoom) {
      MekaarSnackbar.info(
        context,
        'Mulai obrolan bilateral terlebih dahulu untuk melakukan panggilan.',
      );
      return;
    }
    Navigator.pushNamed(
      context,
      AppRoutes.call,
      arguments: {
        'roomId': _effectiveRoomId,
        'chatName': widget.chatName,
        'callerId': currentUserId,
        'receiverId': widget.otherUserId,
        'isCaller': true,
        'callType': callType,
      },
    );
  }

  String _formatPresenceSubtitle(DateTime? otherLastSeen) {
    if (otherLastSeen == null) return 'Terakhir dilihat baru-baru ini';

    final now = DateTime.now();
    final lastSeen = otherLastSeen.toLocal();
    final diff = now.difference(lastSeen);

    if (diff.inMinutes < 2) {
      return 'Daring';
    }

    final isSameDay =
        now.year == lastSeen.year &&
        now.month == lastSeen.month &&
        now.day == lastSeen.day;

    final yesterday = now.subtract(const Duration(days: 1));
    final isYesterday =
        yesterday.year == lastSeen.year &&
        yesterday.month == lastSeen.month &&
        yesterday.day == lastSeen.day;

    final hourStr = lastSeen.hour.toString().padLeft(2, '0');
    final minuteStr = lastSeen.minute.toString().padLeft(2, '0');
    final timeStr = '$hourStr:$minuteStr';

    if (isSameDay) {
      return 'Terakhir dilihat hari ini pukul $timeStr';
    } else if (isYesterday) {
      return 'Terakhir dilihat kemarin pukul $timeStr';
    } else if (now.year == lastSeen.year) {
      const monthNames = [
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'Mei',
        'Jun',
        'Jul',
        'Agu',
        'Sep',
        'Okt',
        'Nov',
        'Des',
      ];
      return 'Terakhir dilihat ${lastSeen.day} ${monthNames[lastSeen.month - 1]} pukul $timeStr';
    } else {
      return 'Terakhir dilihat ${lastSeen.day}/${lastSeen.month}/${lastSeen.year}';
    }
  }

  bool _isCurrentlyOnline(DateTime? otherLastSeen) {
    if (otherLastSeen == null) return false;
    final diff = DateTime.now().difference(otherLastSeen.toLocal());
    return diff.inMinutes < 2;
  }

  Future<void> _toggleMute(bool muted) async {
    final previous = _isMuted;
    setState(() => _isMuted = muted);
    try {
      await ref
          .read(chatRepositoryProvider)
          .updateRoomMute(_effectiveRoomId, muted);
    } catch (e) {
      if (mounted) {
        setState(() => _isMuted = previous);
        MekaarSnackbar.error(
          context,
          'Gagal menyimpan pengaturan mute: ${ErrorResolver.resolve(e)}',
        );
      }
    }
  }

  Future<void> _toggleBlock() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => MekaarDialog(
        title: _isBlocked ? 'Buka Blokir?' : 'Blokir ${widget.chatName}?',
        message: _isBlocked
            ? 'Anda akan menerima pesan dari ${widget.chatName} lagi.'
            : 'Blokir ${widget.chatName}? Anda tidak akan menerima pesan dari kontak ini.',
        isDestructive: !_isBlocked,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(
              'Batal',
              style: TextStyle(color: MekaarColors.textMutedOf(context)),
            ),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: _isBlocked
                  ? MekaarColors.guardianTeal
                  : MekaarColors.sosRed,
              foregroundColor: Colors.white,
            ),
            child: Text(_isBlocked ? 'Buka Blokir' : 'Blokir'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      if (GuestSessionGuard.isRestrictedSession(ref)) {
        await GuestSessionGuard.triggerSafeSilentClose(ref);
        return;
      }
      if (_isBlocked) {
        await ref.read(blockProvider.notifier).unblockUser(widget.otherUserId);
      } else {
        await ref.read(blockProvider.notifier).blockUser(widget.otherUserId);
      }
      if (mounted) setState(() => _isBlocked = !_isBlocked);
    }
  }

  List<MekaarDetailActionItem> _buildContactActionItems(
    BuildContext context,
    WidgetRef ref,
  ) {
    final isDecoy = ref.watch(authProvider).isDecoyActive;
    final contacts = ref.watch(userContactsProvider).valueOrNull ?? const [];
    final isContact = contacts.any((c) => c.contactUserId == widget.otherUserId);

    final hiddenRooms = ref.watch(hiddenRoomIdsProvider);
    final hiddenUsers = ref.watch(hiddenContactUserIdsProvider);
    final isHidden = hiddenUsers.contains(widget.otherUserId) ||
        hiddenRooms.contains(_effectiveRoomId);

    return [
      MekaarDetailActionItem(
        icon: SolarIconsOutline.chatRoundDots,
        label: 'Obrolan',
        onTap: _handleChatTap,
      ),
      MekaarDetailActionItem(
        icon: SolarIconsOutline.phone,
        label: 'Panggilan',
        onTap: () => _initiateCall('voice'),
      ),
      MekaarDetailActionItem(
        icon: SolarIconsOutline.videocamera,
        label: 'Video',
        onTap: () => _initiateCall('video'),
      ),
      if (!isContact || !isDecoy)
        if (isContact)
          MekaarDetailActionItem(
            icon: isHidden ? SolarIconsOutline.eye : SolarIconsOutline.eyeClosed,
            label: isHidden ? 'Tampilkan' : 'Sembunyikan',
            isActive: isHidden,
            activeColor: MekaarColors.safeTextOf(context),
            onTap: () {
              if (widget.otherUserId.isNotEmpty) {
                PrivateVaultDialogs.toggleContactHiddenWithAuth(
                  context,
                  ref,
                  contactUserId: widget.otherUserId,
                  contactName: widget.chatName,
                  roomId: _effectiveRoomId,
                );
              } else {
                PrivateVaultDialogs.toggleRoomHiddenWithAuth(
                  context,
                  ref,
                  roomId: _effectiveRoomId,
                  chatName: widget.chatName,
                );
              }
            },
          )
        else
          MekaarDetailActionItem(
            icon: SolarIconsOutline.userPlus,
            label: 'Tambah',
            onTap: () async {
              HapticService.trigger(MekaarHapticIntent.selection);
              try {
                await ref
                    .read(userContactsProvider.notifier)
                    .addContact(widget.otherUserId);
                if (context.mounted) {
                  MekaarSnackbar.success(
                    context,
                    '${widget.chatName} berhasil ditambahkan ke kontak.',
                  );
                }
              } catch (e) {
                if (context.mounted) {
                  MekaarSnackbar.error(
                    context,
                    'Gagal menambahkan kontak: ${ErrorResolver.resolve(e)}',
                  );
                }
              }
            },
          ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final isOnline = _isCurrentlyOnline(_lastSeenAt);
    final contacts = ref.watch(userContactsProvider).valueOrNull ?? const [];
    final isContact =
        contacts.any((c) => c.contactUserId == widget.otherUserId);

    return MekaarScaffold(
      flat: true,
      appBar: const MekaarTopBar(title: 'Info Kontak'),
      body: _isLoading
          ? const MekaarStateView(
              pose: MikaPose.ask,
              title: 'Memuat Info Kontak',
              message: 'Mengambil detail profil kontak Anda...',
              semanticLabel: 'Memuat info kontak',
            )
          : CustomScrollView(
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.only(top: 16, bottom: 12),
                  sliver: SliverToBoxAdapter(
                    child: Center(
                      child: Column(
                        children: [
                      Avatar(
                        initial: widget.chatAvatar.isNotEmpty
                            ? widget.chatAvatar
                            : widget.chatName[0],
                        imageUrl: _avatarUrl,
                        size: 88,
                        isGuardian: widget.isGuardian,
                        heroTag: widget.otherUserId.isNotEmpty
                            ? 'avatar-user-${widget.otherUserId}'
                            : (_effectiveRoomId.isNotEmpty
                                ? 'avatar-room-$_effectiveRoomId'
                                : null),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        widget.chatName,
                        style: MekaarTypography.headingMD.copyWith(
                          fontWeight: FontWeight.bold,
                          letterSpacing: -0.2,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      if (_username != null && _username!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          '@$_username',
                          style: MekaarTypography.bodySM.copyWith(
                            color: MekaarColors.textMutedOf(context),
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                      const SizedBox(height: 6),
                      // Status Presensi (Patuh Privasi Global)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isOnline
                                  ? MekaarColors.successTextOf(context)
                                  : MekaarColors.textMutedOf(context),
                            ),
                          ),
                          const SizedBox(width: 5),
                          Text(
                            _formatPresenceSubtitle(_lastSeenAt),
                            style: MekaarTypography.subtitle.copyWith(
                              fontSize: 12,
                              color: isOnline
                                  ? MekaarColors.successTextOf(context)
                                  : MekaarColors.textMutedOf(context),
                            ),
                          ),
                        ],
                      ),
                      if (widget.isGuardian) ...[
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: MekaarColors.guardianTeal.withValues(
                              alpha: 0.12,
                            ),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: MekaarColors.guardianTeal.withValues(
                                alpha: 0.3,
                              ),
                              width: 1,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                SolarIconsOutline.shieldUser,
                                size: 13,
                                color: MekaarColors.safeTextOf(context),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                'Guardian',
                                style: TextStyle(
                                  color: MekaarColors.safeTextOf(context),
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                  ),
                ),

                // ──── 2. Quick Action Hub Lengket (Frosted Glass) ────
                SliverPersistentHeader(
                  pinned: true,
                  delegate: MekaarDetailStickyActionDelegate(
                    extent: MekaarDetailStickyActionBar.preferredExtentFor(context),
                    items: _buildContactActionItems(context, ref),
                  ),
                ),

                // ──── 3. Bio / Catatan Kontak & Pengaturan ────
                SliverPadding(
                  padding: const EdgeInsets.only(top: 16, bottom: 20),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                        Row(
                          children: [
                            Text(
                              'BIO / TENTANG',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                letterSpacing: 0.8,
                                color: MekaarColors.textMutedOf(context),
                              ),
                            ),
                            const Spacer(),
                            if (_bio != null && _bio!.trim().isNotEmpty)
                              InkWell(
                                onTap: () {
                                  Clipboard.setData(ClipboardData(text: _bio!));
                                  HapticService.trigger(
                                    MekaarHapticIntent.selection,
                                  );
                                  MekaarSnackbar.success(
                                    context,
                                    'Bio berhasil disalin.',
                                  );
                                },
                                child: Row(
                                  children: [
                                    Icon(
                                      SolarIconsOutline.copy,
                                      size: 13,
                                      color: MekaarColors.textSecondaryOf(context),
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      'Salin',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: MekaarColors.textSecondaryOf(context),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        SelectableText(
                          (_bio != null && _bio!.trim().isNotEmpty)
                              ? _bio!
                              : 'Belum ada bio atau catatan keamanan.',
                          style: MekaarTypography.bodyMD.copyWith(
                            color: (_bio != null && _bio!.trim().isNotEmpty)
                                ? MekaarColors.textPrimaryOf(context)
                                : MekaarColors.textMutedOf(context),
                            fontStyle: (_bio != null && _bio!.trim().isNotEmpty)
                                ? FontStyle.normal
                                : FontStyle.italic,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 20),

                // ──── 4. Pengaturan Obrolan (Terpusat via SettingsTiles) ────
                if (_hasDirectRoom) ...[
                  const SettingsSectionHeader(title: 'Pengaturan Obrolan'),
                  Column(
                    children: [
                      SettingsNavTile(
                        icon: SolarIconsOutline.incognito,
                        iconColor: MekaarColors.guardianTeal,
                        title: 'Pengaturan Privasi Obrolan',
                        subtitle:
                            'Proteksi layar, anti-forward, pesan menghilang, & self-destruct',
                        onTap: () {
                          ChatRoomPrivacySheet.show(
                            context,
                            roomId: _effectiveRoomId,
                            onSettingsChanged: () {
                              _loadPreferences();
                            },
                          );
                        },
                      ),
                      const SettingsDivider(),
                      SettingsSwitchTile(
                        icon: SolarIconsOutline.bellOff,
                        iconColor: MekaarColors.warnAmber,
                        title: 'Bisukan Notifikasi',
                        subtitle: 'Nonaktifkan suara notifikasi dari chat ini',
                        value: _isMuted,
                        onChanged: _toggleMute,
                      ),
                      const SettingsDivider(),
                      SettingsNavTile(
                        icon: SolarIconsOutline.shieldCheck,
                        iconColor: _keyTrustEvaluation?.hasKeyChanged == true
                            ? MekaarColors.warnAmber
                            : MekaarColors.guardianTeal,
                        title: 'Sidik Jari Keamanan E2EE',
                        subtitle: _e2eeFingerprint.isEmpty
                            ? 'Belum mengaktifkan E2EE'
                            : (_showE2eeFingerprint
                                  ? _e2eeFingerprint
                                  : (_keyTrustEvaluation?.isVerified == true
                                        ? 'Terverifikasi • Ketuk ikon mata untuk melihat'
                                        : (_keyTrustEvaluation?.hasKeyChanged == true
                                              ? 'Kunci berubah! Ketuk untuk verifikasi ulang'
                                              : 'Belum diverifikasi • Ketuk ikon mata untuk melihat'))),
                        trailing: _e2eeFingerprint.isNotEmpty
                            ? IconButton(
                                tooltip: _showE2eeFingerprint
                                    ? 'Sembunyikan sidik jari keamanan'
                                    : 'Tampilkan sidik jari keamanan',
                                icon: Icon(
                                  _showE2eeFingerprint
                                      ? SolarIconsOutline.eyeClosed
                                      : SolarIconsOutline.eye,
                                  color: MekaarColors.textSecondaryOf(context),
                                ),
                                onPressed: () {
                                  setState(() {
                                    _showE2eeFingerprint =
                                        !_showE2eeFingerprint;
                                  });
                                },
                              )
                            : null,
                        onTap: () {
                          showDialog(
                            context: context,
                            builder: (ctx) => StatefulBuilder(
                              builder: (dialogCtx, setDialogState) {
                                final eval = _keyTrustEvaluation;
                                final isVerified = eval?.isVerified == true;
                                final hasChanged = eval?.hasKeyChanged == true;
                                final ownerId =
                                    ref.read(authProvider).user?.id ?? '';

                                return MekaarDialog(
                                  icon: Icon(
                                    SolarIconsBold.shieldCheck,
                                    color: hasChanged
                                        ? MekaarColors.warnAmber
                                        : MekaarColors.guardianTeal,
                                    size: 26,
                                  ),
                                  title: 'Mekaar Aegis Shield (E2EE)',
                                  customContent: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      if (_e2eeFingerprint.isNotEmpty) ...[
                                        MekaarBadge(
                                          label: isVerified
                                              ? 'Terverifikasi'
                                              : (hasChanged
                                                    ? 'Kunci Keamanan Berubah'
                                                    : 'Belum Diverifikasi'),
                                          color: isVerified
                                              ? MekaarColors.safeTextOf(
                                                  dialogCtx,
                                                )
                                              : (hasChanged
                                                    ? MekaarColors.warnAmber
                                                    : MekaarColors.textMutedOf(
                                                        dialogCtx,
                                                      )),
                                          icon: isVerified
                                              ? SolarIconsBold.verifiedCheck
                                              : (hasChanged
                                                    ? SolarIconsOutline
                                                          .dangerTriangle
                                                    : SolarIconsOutline
                                                          .shieldCheck),
                                        ),
                                        const SizedBox(height: 10),
                                      ],
                                      Text(
                                        'Pesan dan panggilan dalam obrolan ini dilindungi oleh enkripsi ujung-ke-ujung (E2EE) protokol Aegis menggunakan pasangan kunci asimetris X25519 & ChaCha20-Poly1305.',
                                        style: TextStyle(
                                          color: MekaarColors.textPrimaryOf(
                                            dialogCtx,
                                          ),
                                          fontSize: 13,
                                          height: 1.4,
                                        ),
                                      ),
                                      if (hasChanged) ...[
                                        const SizedBox(height: 10),
                                        Text(
                                          'Kunci keamanan lawan bicara berubah sejak terakhir dilihat (mis. ganti perangkat atau reset kunci). Cocokkan sidik jari secara langsung sebelum menandai terverifikasi ulang.',
                                          style: TextStyle(
                                            color: MekaarColors.warnAmber,
                                            fontSize: 12,
                                            height: 1.35,
                                          ),
                                        ),
                                      ],
                                      const SizedBox(height: 14),
                                      if (_e2eeFingerprint.isNotEmpty) ...[
                                        Text(
                                          'Sidik Jari Kunci Keamanan:',
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                            color: MekaarColors.textPrimaryOf(
                                              dialogCtx,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Container(
                                          width: double.infinity,
                                          padding: const EdgeInsets.all(10),
                                          decoration: BoxDecoration(
                                            color: MekaarColors.surface2Of(
                                              dialogCtx,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              MekaarRadius.sm,
                                            ),
                                          ),
                                          child: SelectableText(
                                            _e2eeFingerprint,
                                            style: MekaarTypography.monoMD
                                                .copyWith(
                                                  fontSize: 12,
                                                  color:
                                                      MekaarColors.textPrimaryOf(
                                                        dialogCtx,
                                                      ),
                                                  letterSpacing: 1.0,
                                                ),
                                          ),
                                        ),
                                        const SizedBox(height: 10),
                                      ],
                                      if (_ed25519Fingerprint.isNotEmpty) ...[
                                        Text(
                                          'Sidik Jari Kunci Identitas Grup (Ed25519):',
                                          style: TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 12.5,
                                            color: MekaarColors.textPrimaryOf(
                                              dialogCtx,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Container(
                                          width: double.infinity,
                                          padding: const EdgeInsets.all(10),
                                          decoration: BoxDecoration(
                                            color: MekaarColors.surface2Of(
                                              dialogCtx,
                                            ),
                                            borderRadius: BorderRadius.circular(
                                              MekaarRadius.sm,
                                            ),
                                          ),
                                          child: SelectableText(
                                            _ed25519Fingerprint,
                                            style: MekaarTypography.monoMD
                                                .copyWith(
                                                  fontSize: 12,
                                                  color:
                                                      MekaarColors.textPrimaryOf(
                                                        dialogCtx,
                                                      ),
                                                  letterSpacing: 1.0,
                                                ),
                                          ),
                                        ),
                                        const SizedBox(height: 10),
                                      ],
                                      Text(
                                        'Komitmen Privasi Mutlak:',
                                        style: TextStyle(
                                          color: MekaarColors.safeTextOf(
                                            dialogCtx,
                                          ),
                                          fontWeight: FontWeight.bold,
                                          fontSize: 12,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        'Hanya Anda dan lawan bicara yang memegang kunci untuk membaca pesan ini. Server Mekaar tidak memiliki akses ke konten percakapan Anda.',
                                        style: TextStyle(
                                          color: MekaarColors.textMutedOf(
                                            dialogCtx,
                                          ),
                                          fontSize: 12,
                                          height: 1.35,
                                        ),
                                      ),
                                    ],
                                  ),
                                  actions: [
                                    TextButton(
                                      onPressed: () => Navigator.pop(ctx),
                                      child: const Text(
                                        'Tutup',
                                        style: TextStyle(
                                          color: MekaarColors.guardianTeal,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                    if (_e2eeFingerprint.isNotEmpty &&
                                        ownerId.isNotEmpty &&
                                        widget.otherUserId.isNotEmpty)
                                      if (isVerified)
                                        TextButton(
                                          onPressed: () async {
                                            final next = await E2eeKeyTrustService
                                                .instance
                                                .revokeVerification(
                                                  ownerUserId: ownerId,
                                                  peerUserId:
                                                      widget.otherUserId,
                                                  currentFingerprint:
                                                      _e2eeFingerprint,
                                                  currentEd25519Fingerprint:
                                                      _ed25519Fingerprint,
                                                );
                                            if (mounted) {
                                              setState(
                                                () =>
                                                    _keyTrustEvaluation = next,
                                              );
                                            }
                                            setDialogState(() {});
                                            if (dialogCtx.mounted) {
                                              MekaarSnackbar.info(
                                                dialogCtx,
                                                'Status terverifikasi dicabut.',
                                              );
                                            }
                                          },
                                          child: Text(
                                            'Cabut Verifikasi',
                                            style: TextStyle(
                                              color: MekaarColors.textMutedOf(
                                                dialogCtx,
                                              ),
                                            ),
                                          ),
                                        )
                                      else
                                        FilledButton(
                                          style: FilledButton.styleFrom(
                                            backgroundColor:
                                                MekaarColors.guardianTeal,
                                            foregroundColor: Colors.white,
                                          ),
                                          onPressed: () async {
                                            final next = await E2eeKeyTrustService
                                                .instance
                                                .markVerified(
                                                  ownerUserId: ownerId,
                                                  peerUserId:
                                                      widget.otherUserId,
                                                  currentFingerprint:
                                                      _e2eeFingerprint,
                                                  currentEd25519Fingerprint:
                                                      _ed25519Fingerprint,
                                                );
                                            if (mounted) {
                                              setState(
                                                () =>
                                                    _keyTrustEvaluation = next,
                                              );
                                            }
                                            setDialogState(() {});
                                            if (dialogCtx.mounted) {
                                              MekaarSnackbar.success(
                                                dialogCtx,
                                                'Sidik jari ditandai terverifikasi.',
                                              );
                                            }
                                          },
                                          child: Text(
                                            hasChanged
                                                ? 'Verifikasi Ulang'
                                                : 'Tandai Terverifikasi',
                                          ),
                                        ),
                                  ],
                                );
                              },
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ],

                // ──── 5. Tindakan (Danger Zone) ────
                const SettingsSectionHeader(title: 'Tindakan'),
                Column(
                  children: [
                    if (_hasDirectRoom) ...[
                      SettingsNavTile(
                        icon: MekaarIcons.delete,
                        isDestructive: true,
                        title: 'Hapus Chat (Hanya Saya)',
                        subtitle:
                            'Hapus dari daftar pesan; kontak tetap tersimpan di buku kontak',
                        onTap: () {
                          MekaarDialog.showConfirmation<void>(
                            context: context,
                            title: 'Hapus Chat dari Daftar Anda?',
                            message:
                                'Obrolan ini hanya akan dihapus dari daftar pesan Anda. Kontak ini tetap tersimpan di daftar kontak Anda, dan rekan obrolan tetap dapat melihat percakapan ini.',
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
                                  if (ref.read(authProvider).isGuestActive) {
                                    await VaultIsolationHelper.silentVaultTarget(
                                      ref,
                                      roomId: _effectiveRoomId,
                                    );
                                    if (context.mounted) {
                                      Navigator.of(context).pop();
                                    }
                                    return;
                                  }
                                  await ref
                                      .read(chatActionsProvider)
                                      .deleteChat(_effectiveRoomId);
                                  if (context.mounted) {
                                    Navigator.of(context).pop();
                                  }
                                },
                                child: const Text('Hapus (Hanya Saya)'),
                              ),
                            ],
                          );
                        },
                      ),
                      const SettingsDivider(),
                    ],
                    if (isContact) ...[
                      SettingsNavTile(
                        icon: SolarIconsOutline.userCross,
                        isDestructive: true,
                        title: 'Hapus Kontak',
                        subtitle:
                            'Hapus dari buku kontak dan bersihkan seluruh riwayat chat',
                        onTap: () {
                          MekaarDialog.showConfirmation<void>(
                            context: context,
                            title: 'Hapus Kontak ${widget.chatName}?',
                            message:
                                'Kontak ini akan dihapus dari daftar kontak Anda. Seluruh riwayat obrolan bilateral dengannya juga akan dibersihkan secara otomatis.',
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
                                  if (ref.read(authProvider).isGuestActive) {
                                    await VaultIsolationHelper.silentVaultTarget(
                                      ref,
                                      roomId: _effectiveRoomId,
                                      contactUserId: widget.otherUserId,
                                    );
                                    if (context.mounted) {
                                      MekaarSnackbar.success(
                                        context,
                                        'Kontak dan obrolan berhasil dihapus.',
                                      );
                                      Navigator.of(context).pop();
                                    }
                                    return;
                                  }
                                  await ref
                                      .read(userContactsProvider.notifier)
                                      .deleteContact(widget.otherUserId);
                                  if (context.mounted) {
                                    MekaarSnackbar.success(
                                      context,
                                      'Kontak dan obrolan berhasil dihapus.',
                                    );
                                    Navigator.of(context).pop();
                                  }
                                },
                                child: const Text('Hapus Kontak & Chat'),
                              ),
                            ],
                          );
                        },
                      ),
                      const SettingsDivider(),
                    ],
                    SettingsNavTile(
                      icon: SolarIconsOutline.dangerTriangle,
                      iconColor: _isBlocked
                          ? MekaarColors.guardianTeal
                          : MekaarColors.sosCoral,
                      isDestructive: !_isBlocked,
                      title: _isBlocked ? 'Buka Blokir Kontak' : 'Blokir Kontak',
                      subtitle: _isBlocked
                          ? 'Izinkan kembali pesan dan panggilan dari kontak ini'
                          : 'Cegah kontak ini mengirim pesan atau menelepon Anda',
                      onTap: _toggleBlock,
                    ),
                    const SettingsDivider(),
                    SettingsNavTile(
                      icon: SolarIconsOutline.flag,
                      iconColor: MekaarColors.warnAmber,
                      title: 'Laporkan Pengguna',
                      subtitle:
                          'Laporkan spam, pelecehan, atau penipuan ke tim moderasi',
                      onTap: _showReportDialog,
                    ),
                  ],
                ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  void _showReportDialog() {
    showDialog(
      context: context,
      builder: (_) => _ReportUserDialog(
        otherUserId: widget.otherUserId,
        roomId: _effectiveRoomId,
      ),
    );
  }
}

class _ReportUserDialog extends ConsumerStatefulWidget {
  final String otherUserId;
  final String roomId;

  const _ReportUserDialog({required this.otherUserId, required this.roomId});

  @override
  ConsumerState<_ReportUserDialog> createState() => _ReportUserDialogState();
}

class _ReportUserDialogState extends ConsumerState<_ReportUserDialog> {
  String _selectedCategory = 'spam';
  late final TextEditingController _reasonController;
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    _reasonController = TextEditingController();
  }

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  Future<void> _submitReport() async {
    final reason = _reasonController.text.trim();
    if (reason.isEmpty) {
      MekaarSnackbar.error(context, 'Mohon isi alasan laporan.');
      return;
    }

    setState(() => _isSubmitting = true);
    try {
      await ref
          .read(reportRepositoryProvider)
          .submitReport(
            reportedUserId: widget.otherUserId,
            roomId: widget.roomId,
            category: _selectedCategory,
            reason: reason,
          );
      if (mounted) {
        Navigator.pop(context);
        MekaarSnackbar.success(
          context,
          'Laporan Anda telah dikirim dan akan ditinjau tim moderasi.',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isSubmitting = false);
        MekaarSnackbar.error(
          context,
          'Gagal mengirim laporan: ${ErrorResolver.resolve(e)}',
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return MekaarDialog(
      icon: const Icon(
        SolarIconsOutline.flag,
        color: MekaarColors.warnAmber,
      ),
      title: 'Laporkan Pengguna',
      customContent: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Pilih kategori pelanggaran:',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              initialValue: _selectedCategory,
              decoration: const InputDecoration(
                isDense: true,
                border: OutlineInputBorder(),
              ),
              items: const [
                DropdownMenuItem(value: 'spam', child: Text('Spam / Iklan')),
                DropdownMenuItem(
                  value: 'harassment',
                  child: Text('Pelecehan / Ancaman'),
                ),
                DropdownMenuItem(
                  value: 'inappropriate',
                  child: Text('Konten Tidak Pantas'),
                ),
                DropdownMenuItem(
                  value: 'fraud',
                  child: Text('Penipuan / Fraud'),
                ),
                DropdownMenuItem(value: 'other', child: Text('Lainnya')),
              ],
              onChanged: (val) {
                if (val != null) setState(() => _selectedCategory = val);
              },
            ),
            const SizedBox(height: 14),
            const Text(
              'Jelaskan alasan laporan secara rinci:',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _reasonController,
              maxLines: 3,
              maxLength: 300,
              decoration: const InputDecoration(
                hintText: 'Tuliskan konteks pelanggaran...',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSubmitting ? null : () => Navigator.pop(context),
          child: const Text('Batal'),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: MekaarColors.warnAmber,
            foregroundColor: MekaarColors.textOnYellow,
          ),
          onPressed: _isSubmitting ? null : _submitReport,
          child: _isSubmitting
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: MekaarColors.textOnYellow,
                  ),
                )
              : const Text('Kirim Laporan'),
        ),
      ],
    );
  }
}
