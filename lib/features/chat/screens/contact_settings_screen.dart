import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import '../../../core/constants/colors.dart';
import '../providers/call_state_provider.dart';
import '../utils/call_display_identity_resolver.dart';
import '../utils/call_ownership_coordinator.dart';
import '../../../core/constants/icons.dart';
import '../../../core/constants/strings.dart';
import '../../../core/widgets/mekaar_about_section.dart';
import '../../../core/widgets/mekaar_dialog.dart';
import '../../../core/widgets/mekaar_scaffold.dart';
import '../../settings/widgets/settings_tiles.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../core/widgets/mekaar_state_view.dart';
import '../../../core/widgets/mekaar_detail_sticky_action_bar.dart';
import '../../../core/widgets/mekaar_detail_pull_avatar_header.dart';
import '../../../core/widgets/mekaar_top_bar.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/utils/error_resolver.dart';
import '../../../core/widgets/mika_illustration.dart';
import '../../auth/providers/auth_provider.dart';
import '../../auth/providers/auto_lock_provider.dart';
import '../../chat/providers/chat_provider.dart';
import '../../chat/providers/private_vault_provider.dart';
import '../../chat/widgets/private_vault_dialogs.dart';
import '../../chat/widgets/chat_room_privacy_sheet.dart';
import '../../chat/widgets/safety_number_sheet.dart';
import '../../chat/widgets/send_chat_invite_dialog.dart';
import '../../chat/services/group_key_recovery_coordinator.dart';
import '../../chat/services/quarantine_visibility.dart';
import '../../settings/providers/block_provider.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/repositories/report_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/repositories/chat_request_repository.dart';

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
  // C20/R7: kandidat karantina grup kontak ini tetap terlihat di detail
  // kontak walau sidik jari 1:1 kosong/terverifikasi; error cek fail-closed.
  bool _hasQuarantinedGroupKey = false;
  bool _quarantineCheckFailed = false;
  KeyTrustNamespace _activeTrustNamespace = KeyTrustNamespace.v1;
  String? _avatarUrl;
  String? _username;
  String? _bio;
  DateTime? _lastSeenAt;
  String? _resolvedRoomId;
  String _chatInvitationMode = 'approved_only';
  OwnIdentityFingerprintStatus _ownIdentityStatus =
      E2eeService.instance.identityStatusNotifier.value;

  String get _effectiveRoomId =>
      (_resolvedRoomId != null && _resolvedRoomId!.isNotEmpty)
          ? _resolvedRoomId!
          : widget.roomId;
  bool get _hasDirectRoom => _effectiveRoomId.isNotEmpty;

  @override
  void initState() {
    super.initState();
    E2eeService.instance.identityStatusNotifier
        .addListener(_onOwnIdentityStatusChanged);
    _loadPreferences();
    unawaited(_checkQuarantinedGroupKey());
  }

  Future<void> _checkQuarantinedGroupKey() async {
    if (widget.otherUserId.isEmpty) return;
    // C20 satu sumber kebenaran: guest TIDAK blanket-return — kandidat
    // grup terlihat tetap tampil, hanya grup cloaked yang disaring.
    final visibility = await QuarantineVisibility.load(
      senderId: widget.otherUserId,
      cloakedGroupIds: ref.read(authProvider).isGuestActive
          ? ref.read(cloakedRoomIdsProvider)
          : const {},
    );
    if (!mounted || visibility.suppressed) return;
    setState(() {
      _hasQuarantinedGroupKey = visibility.hasAny;
      _quarantineCheckFailed = visibility.checkFailed;
    });
  }

  @override
  void dispose() {
    E2eeService.instance.identityStatusNotifier
        .removeListener(_onOwnIdentityStatusChanged);
    super.dispose();
  }

  void _onOwnIdentityStatusChanged() {
    if (!mounted) return;
    setState(() {
      _ownIdentityStatus = E2eeService.instance.identityStatusNotifier.value;
    });
  }

  Future<void> _handleResolveOwnV1Conflict() async {
    OwnIdentityFingerprintStatus status;
    try {
      status = await E2eeService.instance.inspectOwnIdentityFingerprints(
        refreshServer: true,
      );
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.warning(
        context,
        'Gagal memeriksa status kunci perangkat: ${ErrorResolver.resolve(e)}',
        actionLabel: 'Coba Lagi',
        onAction: () {
          if (mounted) {
            unawaited(_handleResolveOwnV1Conflict());
          }
        },
      );
      return;
    }
    if (!mounted) return;
    if (status.errorMessage != null && !status.isConflict) {
      MekaarSnackbar.warning(
        context,
        'Status kunci perangkat belum dapat dikonfirmasi. Periksa koneksi lalu coba lagi.',
        actionLabel: 'Coba Lagi',
        onAction: () {
          if (mounted) {
            unawaited(_handleResolveOwnV1Conflict());
          }
        },
      );
      return;
    }
    if (!status.isConflict) {
      await _loadPreferences();
      return;
    }
    final choice = await SafetyNumberSheet.showV1IdentityConflictDialog(
      context,
      status: status,
    );
    if (!mounted || choice == null) return;
    switch (choice) {
      case V1IdentityConflictChoice.publishThisDeviceKey:
        try {
          await E2eeService.instance
              .resolveIdentityConflictByPublishingThisDevice();
          await ref
              .read(chatRepositoryProvider)
              .invalidateDirectRoomKeyAndRetry(
                roomId: _effectiveRoomId.isNotEmpty ? _effectiveRoomId : null,
                peerUserId: widget.otherUserId,
                refreshV2: false,
              );
          if (!mounted) return;
          MekaarSnackbar.success(
            context,
            'Kunci perangkat ini telah dipublikasikan.',
          );
          await _loadPreferences();
        } catch (e) {
          if (!mounted) return;
          MekaarSnackbar.error(
            context,
            'Gagal mempublikasikan kunci perangkat: ${ErrorResolver.resolve(e)}',
          );
        }
      case V1IdentityConflictChoice.stopUsingThisDevice:
        await ref.read(authProvider.notifier).logout();
    }
  }

  Future<void> _loadPreferences() async {
    // C20: error muat detail kontak tidak boleh loading selamanya.
    try {
      await _loadPreferencesInner();
    } catch (_) {
      if (mounted) {
        setState(() => _isLoading = false);
        MekaarSnackbar.error(
          context,
          'Gagal memuat detail kontak. Coba lagi nanti.',
        );
      }
    }
  }

  Future<void> _loadPreferencesInner() async {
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
    String? peerPub;
    String? peerEdPub;
    var trustNamespace = KeyTrustNamespace.v1;
    if (ProtocolV2Service.instance.isEnabled &&
        ProtocolV2Service.instance.isEngineReady &&
        widget.otherUserId.isNotEmpty) {
      final isV2Room = directRoom.isNotEmpty &&
          await repo.isRoomProtocolV2Active(directRoom);
      if (isV2Room) {
        final freezeGen = ProtocolV2Service.instance
            .currentPeerFreezeGeneration(widget.otherUserId);
        final v2Id = await ProtocolV2Service.instance.refreshPeerIdentity(
          widget.otherUserId,
        );
        if (v2Id != null) {
          peerPub = base64Encode(v2Id.x25519);
          peerEdPub = base64Encode(v2Id.ed25519);
          trustNamespace = KeyTrustNamespace.v2;
        }
        if (peerPub == null || peerPub.isEmpty) {
          final peerKeys = await E2eeService.instance.getPeerPublicKeys(
            widget.otherUserId,
          );
          peerPub = peerKeys.x25519PublicKey;
          peerEdPub = peerKeys.ed25519IdentityKey;
        }
        _activeTrustNamespace = trustNamespace;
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
            widget.otherUserId.isNotEmpty) {
          keyTrustEvaluation = await E2eeKeyTrustService.instance
              .evaluatePeerFingerprint(
                ownerUserId: ownerUserId,
                peerUserId: widget.otherUserId,
                currentFingerprint: fingerprint,
                currentEd25519Fingerprint: ed25519Fingerprint,
                namespace: trustNamespace,
              );
          if (trustNamespace == KeyTrustNamespace.v2) {
            await ProtocolV2Service.instance
                .syncPeerIdentityFreezeStateSerialized(
                  widget.otherUserId,
                  keyTrustEvaluation,
                  expectedGeneration: freezeGen,
                );
          }
          if (keyTrustEvaluation.hasKeyChanged ||
              keyTrustEvaluation.shouldShowBanner) {
            unawaited(
              repo.invalidateDirectRoomKeyAndRetry(
                roomId: directRoom.isNotEmpty ? directRoom : null,
                peerUserId: widget.otherUserId,
                refreshV2: trustNamespace == KeyTrustNamespace.v2,
              ),
            );
          }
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
        return;
      }
    }
    final peerKeys = await E2eeService.instance.getPeerPublicKeys(
      widget.otherUserId,
    );
    peerPub = peerKeys.x25519PublicKey;
    peerEdPub = peerKeys.ed25519IdentityKey;
    _activeTrustNamespace = trustNamespace;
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
        widget.otherUserId.isNotEmpty) {
      keyTrustEvaluation = await E2eeKeyTrustService.instance
          .evaluatePeerFingerprint(
            ownerUserId: ownerUserId,
            peerUserId: widget.otherUserId,
            currentFingerprint: fingerprint,
            currentEd25519Fingerprint: ed25519Fingerprint,
            namespace: trustNamespace,
          );
      if (trustNamespace == KeyTrustNamespace.v2) {
        final freezeGen = ProtocolV2Service.instance
            .currentPeerFreezeGeneration(widget.otherUserId);
        await ProtocolV2Service.instance.syncPeerIdentityFreezeStateSerialized(
          widget.otherUserId,
          keyTrustEvaluation,
          expectedGeneration: freezeGen,
        );
      }
      if (keyTrustEvaluation.hasKeyChanged ||
          keyTrustEvaluation.shouldShowBanner) {
        unawaited(
          repo.invalidateDirectRoomKeyAndRetry(
            roomId: directRoom.isNotEmpty ? directRoom : null,
            peerUserId: widget.otherUserId,
            refreshV2: trustNamespace == KeyTrustNamespace.v2,
          ),
        );
      }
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

  Future<void> _handleShowSafetyNumberV2() async {
    final peerId = widget.otherUserId;
    try {
      final freezeGen =
          ProtocolV2Service.instance.currentPeerFreezeGeneration(peerId);
      final peerIdentity =
          await ProtocolV2Service.instance.refreshPeerIdentity(peerId);
      if (!mounted) return;
      if (peerIdentity == null) {
        MekaarSnackbar.info(
          context,
          'Kunci Protokol v2 lawan bicara belum tersedia.',
        );
        return;
      }
      final safetyNumber = await ProtocolV2Service.instance.computeSafetyNumber(
        peerX25519: peerIdentity.x25519,
        peerEd25519: peerIdentity.ed25519,
      );
      if (!mounted) return;
      final xFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(peerIdentity.x25519),
      );
      final edFp = E2eeService.getPublicKeyFingerprint(
        base64Encode(peerIdentity.ed25519),
      );
      final ownerId = ref.read(authProvider).user?.id ?? '';
      PeerKeyEvaluation? eval;
      if (ownerId.isNotEmpty && xFp.isNotEmpty) {
        eval = await E2eeKeyTrustService.instance.evaluatePeerFingerprint(
          ownerUserId: ownerId,
          peerUserId: peerId,
          currentFingerprint: xFp,
          currentEd25519Fingerprint: edFp.isNotEmpty ? edFp : null,
          namespace: KeyTrustNamespace.v2,
        );
        await ProtocolV2Service.instance.syncPeerIdentityFreezeStateSerialized(
          peerId,
          eval,
          expectedGeneration: freezeGen,
        );
      }
      if (!mounted) return;
      final ownStatus =
          await ProtocolV2Service.instance.inspectOwnV2IdentityFingerprints();
      if (!mounted) return;
      await SafetyNumberSheet.show(
        context,
        peerDisplayName: widget.chatName,
        safetyNumber: safetyNumber,
        isVerified: eval?.isVerified ?? false,
        myLocalFingerprint: ownStatus.localFingerprint,
        myServerFingerprint: ownStatus.serverFingerprint,
        myIdentitySyncStatus: ownStatus.status,
        onMarkVerified: ownerId.isEmpty
            ? null
            : () async {
                final acceptRes = await ProtocolV2Service.instance
                    .acceptVerifiedPeerIdentityChange(
                      peerId,
                      expectedX25519Fingerprint: xFp,
                      expectedEd25519Fingerprint: edFp.isNotEmpty ? edFp : null,
                      markAsVerified: true,
                    );
                if (!acceptRes.isSuccess) {
                  if (!mounted) return;
                  MekaarSnackbar.warning(
                    context,
                    acceptRes.errorMessage ??
                        'Sidik jari lawan gagal diverifikasi. Pengiriman tetap dibekukan.',
                  );
                  return;
                }
                final next =
                    await E2eeKeyTrustService.instance.evaluatePeerFingerprint(
                  ownerUserId: ownerId,
                  peerUserId: peerId,
                  currentFingerprint:
                      acceptRes.verifiedX25519Fingerprint ?? xFp,
                  currentEd25519Fingerprint:
                      acceptRes.verifiedEd25519Fingerprint ??
                      (edFp.isNotEmpty ? edFp : null),
                  namespace: KeyTrustNamespace.v2,
                );
                await ref
                    .read(chatRepositoryProvider)
                    .invalidateDirectRoomKeyAndRetry(
                      roomId: _effectiveRoomId.isNotEmpty
                          ? _effectiveRoomId
                          : null,
                      peerUserId: peerId,
                      refreshV2: true,
                    );
                if (!mounted) return;
                setState(() {
                  _keyTrustEvaluation = next;
                  _activeTrustNamespace = KeyTrustNamespace.v2;
                });
                Navigator.of(context).pop();
              },
        onRequestSessionOverwrite:
            ProtocolV2Service.instance.isEnabled &&
                    ProtocolV2Service.instance.isEngineReady
                ? () async {
                    try {
                      final outcome = await ProtocolV2Service.instance
                          .overwritePeerSessionWithExplicitConsent(
                        peerUserId: peerId,
                        requestExplicitUserConsent: () =>
                            SafetyNumberSheet.showSessionOverwriteConfirmation(
                          context,
                          peerDisplayName: widget.chatName,
                        ),
                      );
                      if (!mounted) return;
                      switch (outcome) {
                        case SessionOverwriteConsentOutcome.overwritten:
                          await ref
                              .read(chatRepositoryProvider)
                              .invalidateDirectRoomKeyAndRetry(
                                roomId: _effectiveRoomId.isNotEmpty
                                    ? _effectiveRoomId
                                    : null,
                                peerUserId: peerId,
                                refreshV2: true,
                              );
                          if (!mounted) return;
                          Navigator.of(context).pop();
                          MekaarSnackbar.success(
                            context,
                            'Sesi enkripsi 1:1 berhasil diperbarui.',
                          );
                        case SessionOverwriteConsentOutcome.timedOut:
                          MekaarSnackbar.info(
                            context,
                            'Waktu konfirmasi habis. Sesi lama dipertahankan.',
                          );
                        case SessionOverwriteConsentOutcome.declinedByUser:
                          break;
                      }
                    } catch (e) {
                      if (!mounted) return;
                      MekaarSnackbar.error(
                        context,
                        'Gagal mengatur ulang sesi: $e',
                      );
                    }
                  }
                : null,
      );
    } catch (e) {
      if (!mounted) return;
      MekaarSnackbar.error(context, 'Gagal memuat nomor keamanan: $e');
    }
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

    // 2. Jika belum ada direct room, patuhi aturan chat_invitation_mode & relasi diterima
    final isContact = await ref
        .read(chatRequestRepositoryProvider)
        .hasAcceptedRelation(widget.otherUserId);
    if (!mounted) return;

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
    final claim = CallOwnershipCoordinator.instance.tryClaim(
      roomId: _effectiveRoomId,
      isOutgoing: true,
    );
    if (claim.isSameTarget) {
      ref.read(activeCallOverlayProvider.notifier).maximize();
      return;
    }
    if (claim.isBusy) {
      MekaarSnackbar.info(context, 'Sedang dalam panggilan lain.');
      return;
    }
    final vaultTri = VaultIsolationHelper.evaluateCallVaultTriState(
      ref,
      roomId: _effectiveRoomId,
      otherUserId: widget.otherUserId,
    );
    final resolved = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: widget.chatName,
      isGuestOrDecoy: ref.read(authProvider).isGuestActive,
      isAppLocked: ref.read(autoLockControllerProvider).isLockScreenActive,
      isVaultStatusKnown: vaultTri.isKnown,
      isRoomOrPeerVaulted: vaultTri.isVaulted,
      isVaultUnlockedForMaster: vaultTri.isUnlockedForMaster,
    );
    if (resolved.shouldBlockGuestVaultCall) {
      CallOwnershipCoordinator.instance.release(claim.token?.ownerId);
      MekaarSnackbar.info(context, 'Panggilan tidak tersedia pada sesi ini.');
      return;
    }
    Navigator.pushNamed(
      context,
      AppRoutes.call,
      arguments: {
        'roomId': _effectiveRoomId,
        'chatName': resolved.displayName,
        'callerId': currentUserId,
        'receiverId': widget.otherUserId,
        'isCaller': true,
        'callType': callType,
        'peerId': widget.otherUserId,
        'isVaultStatusKnown': vaultTri.isKnown,
        'isRoomOrPeerVaulted': vaultTri.isVaulted,
        'isVaultUnlockedForMaster': vaultTri.isUnlockedForMaster,
        'isVaultMasked': resolved.isMasked,
        'ownerId': claim.token?.ownerId,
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
                final alreadyContact = await ref
                    .read(chatRequestRepositoryProvider)
                    .hasAcceptedRelation(widget.otherUserId);
                if (alreadyContact) {
                  if (context.mounted) {
                    MekaarSnackbar.info(context, 'Sudah menjadi kontak');
                  }
                  return;
                }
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
    final contacts = ref.watch(userContactsProvider).valueOrNull ?? const [];
    final isContact =
        contacts.any((c) => c.contactUserId == widget.otherUserId);

    return MekaarScaffold(
      flat: true,
      appBar: _isLoading ? const MekaarTopBar(title: 'Info Kontak') : null,
      body: _isLoading
          ? const MekaarStateView(
              pose: MikaPose.ask,
              title: 'Memuat Info Kontak',
              message: 'Mengambil detail profil kontak Anda...',
              semanticLabel: 'Memuat info kontak',
            )
          : MekaarDetailPullAvatarScaffold(
              title: 'Info Kontak',
              displayName: widget.chatName,
              subtitle: _username != null && _username!.isNotEmpty
                  ? '@$_username · ${_formatPresenceSubtitle(_lastSeenAt)}'
                  : _formatPresenceSubtitle(_lastSeenAt),
              imageUrl: _avatarUrl,
              avatarInitial: widget.chatAvatar.isNotEmpty
                  ? widget.chatAvatar
                  : widget.chatName,
              isGuardian: widget.isGuardian,
              heroTag: widget.otherUserId.isNotEmpty
                  ? 'avatar-user-${widget.otherUserId}'
                  : (_effectiveRoomId.isNotEmpty
                      ? 'avatar-room-$_effectiveRoomId'
                      : null),
              badge: widget.isGuardian
                  ? Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: MekaarColors.guardianTeal.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: MekaarColors.guardianTeal.withValues(alpha: 0.35),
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
                    )
                  : null,
              actionItems: _buildContactActionItems(context, ref),
              bodySlivers: [
                // ──── 3. Bio / Catatan Kontak & Pengaturan ────
                SliverPadding(
                  padding: const EdgeInsets.only(top: 16, bottom: 20),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  child: MekaarAboutSection(
                    title: 'BIO / TENTANG',
                    text: _bio,
                    emptyPlaceholder: 'Belum ada bio atau catatan keamanan.',
                    canEdit: false,
                    collapsible: true,
                    collapsedMaxLines: 3,
                    copiedMessage: 'Bio berhasil disalin.',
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
                      if (ProtocolV2Service.instance.isEnabled &&
                          ProtocolV2Service.instance.isEngineReady &&
                          widget.otherUserId.isNotEmpty) ...[
                        const SettingsDivider(),
                        SettingsNavTile(
                          icon: SolarIconsOutline.shieldCheck,
                          iconColor: MekaarColors.guardianTeal,
                          title: 'Nomor Keamanan (Protokol v2)',
                          subtitle:
                              'Bandingkan 60 digit kunci identitas lawan bicara secara langsung',
                          onTap: _handleShowSafetyNumberV2,
                        ),
                      ],
                      if (_ownIdentityStatus.isConflict) ...[
                        const SettingsDivider(),
                        SettingsNavTile(
                          key: const ValueKey(
                            'contact_settings_v1_conflict_tile',
                          ),
                          icon: SolarIconsBold.shieldWarning,
                          iconColor: MekaarColors.sosCoral,
                          title: 'Konflik Kunci Perangkat',
                          subtitle:
                              'Kunci perangkat ini berbeda dari server. Ketuk untuk meninjau.',
                          onTap: _handleResolveOwnV1Conflict,
                        ),
                      ],
                      const SettingsDivider(),
                      SettingsNavTile(
                        icon: SolarIconsOutline.shieldCheck,
                        iconColor: _keyTrustEvaluation?.hasKeyChanged ==
                                    true ||
                                _hasQuarantinedGroupKey ||
                                _quarantineCheckFailed
                            ? MekaarColors.warnAmber
                            : MekaarColors.guardianTeal,
                        title: 'Sidik Jari Keamanan E2EE',
                        subtitle: _hasQuarantinedGroupKey
                            ? 'Ada kunci pesan grup menunggu verifikasi'
                            : _quarantineCheckFailed
                                ? 'Status kunci grup belum dapat diperiksa'
                                : _e2eeFingerprint.isEmpty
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
                        onTap: () async {
                          final eval = _keyTrustEvaluation;
                          final isVerified = eval?.isVerified == true;
                          final hasChanged = eval?.hasKeyChanged == true;
                          final ownerId = ref.read(authProvider).user?.id ?? '';
                          OwnIdentityFingerprintStatus ownStatus;
                          try {
                            ownStatus = _activeTrustNamespace ==
                                    KeyTrustNamespace.v2
                                ? await ProtocolV2Service.instance
                                    .inspectOwnV2IdentityFingerprints()
                                : await E2eeService.instance
                                    .inspectOwnIdentityFingerprints(
                                      refreshServer: true,
                                    );
                          } catch (e) {
                            if (!mounted) return;
                            MekaarSnackbar.warning(
                              context,
                              'Gagal memeriksa status kunci perangkat: ${ErrorResolver.resolve(e)}',
                              actionLabel: 'Coba Lagi',
                              onAction: () {
                                if (mounted) {
                                  unawaited(_handleResolveOwnV1Conflict());
                                }
                              },
                            );
                            return;
                          }
                          if (!mounted) return;
                          await SafetyNumberSheet
                              .showV1FingerprintVerificationDialog(
                            context,
                            peerFingerprint: _e2eeFingerprint,
                            ed25519Fingerprint: _ed25519Fingerprint,
                            isVerified: isVerified,
                            hasChanged: hasChanged,
                            ownStatus: ownStatus,
                            onResolveOwnConflict: ownStatus.isConflict
                                ? _handleResolveOwnV1Conflict
                                : null,
                            onRevoke: (_e2eeFingerprint.isNotEmpty &&
                                    ownerId.isNotEmpty &&
                                    widget.otherUserId.isNotEmpty &&
                                    isVerified)
                                ? () async {
                                    try {
                                      final next = await E2eeKeyTrustService
                                          .instance
                                          .revokeVerification(
                                            ownerUserId: ownerId,
                                            peerUserId: widget.otherUserId,
                                            currentFingerprint:
                                                _e2eeFingerprint,
                                            currentEd25519Fingerprint:
                                                _ed25519Fingerprint,
                                            namespace: _activeTrustNamespace,
                                          );
                                      if (!mounted) return;
                                      setState(
                                        () => _keyTrustEvaluation = next,
                                      );
                                      MekaarSnackbar.info(
                                        context,
                                        'Status terverifikasi dicabut.',
                                      );
                                    } catch (_) {
                                      if (!mounted) return;
                                      MekaarSnackbar.error(
                                        context,
                                        'Gagal mencabut status verifikasi.',
                                      );
                                    }
                                  }
                                : null,
                            onVerify: (_e2eeFingerprint.isNotEmpty &&
                                    ownerId.isNotEmpty &&
                                    widget.otherUserId.isNotEmpty &&
                                    !isVerified)
                                ? () async {
                                    if (_activeTrustNamespace ==
                                        KeyTrustNamespace.v2) {
                                      final acceptRes = await ProtocolV2Service
                                          .instance
                                          .acceptVerifiedPeerIdentityChange(
                                            widget.otherUserId,
                                            expectedX25519Fingerprint:
                                                _e2eeFingerprint,
                                            expectedEd25519Fingerprint:
                                                _ed25519Fingerprint.isNotEmpty
                                                ? _ed25519Fingerprint
                                                : null,
                                            markAsVerified: true,
                                          );
                                      if (!mounted) return;
                                      if (!acceptRes.isSuccess) {
                                        MekaarSnackbar.warning(
                                          context,
                                          acceptRes.errorMessage ??
                                              'Sidik jari lawan gagal diverifikasi. Pengiriman tetap dibekukan.',
                                        );
                                        return;
                                      }
                                      await ref
                                          .read(chatRepositoryProvider)
                                          .invalidateDirectRoomKeyAndRetry(
                                            roomId: _effectiveRoomId.isNotEmpty
                                                ? _effectiveRoomId
                                                : null,
                                            peerUserId: widget.otherUserId,
                                            refreshV2: true,
                                          );
                                      final next = await E2eeKeyTrustService
                                          .instance
                                          .evaluatePeerFingerprint(
                                            ownerUserId: ownerId,
                                            peerUserId: widget.otherUserId,
                                            currentFingerprint:
                                                acceptRes
                                                    .verifiedX25519Fingerprint ??
                                                _e2eeFingerprint,
                                            currentEd25519Fingerprint:
                                                acceptRes
                                                    .verifiedEd25519Fingerprint ??
                                                _ed25519Fingerprint,
                                            namespace: KeyTrustNamespace.v2,
                                          );
                                      if (!mounted) return;
                                      setState(
                                        () => _keyTrustEvaluation = next,
                                      );
                                      MekaarSnackbar.success(
                                        context,
                                        'Sidik jari ditandai terverifikasi.',
                                      );
                                      return;
                                    }

                                    try {
                                      final v1Res = await E2eeService.instance
                                          .verifyPeerDirectV1KeyStrict(
                                            ownerUserId: ownerId,
                                            peerUserId: widget.otherUserId,
                                            displayedX25519Fingerprint:
                                                _e2eeFingerprint,
                                            displayedEd25519Fingerprint:
                                                _ed25519Fingerprint.isNotEmpty
                                                ? _ed25519Fingerprint
                                                : null,
                                            // C19: markVerified 1:1 sesudah
                                            // recover grup bersama.
                                            deferMarkVerified: true,
                                          );
                                      if (!mounted) return;
                                      if (v1Res.emptyFingerprint) {
                                        MekaarSnackbar.warning(
                                          context,
                                          'Sidik jari ${widget.chatName} belum lengkap atau gagal dimuat. Coba lagi.',
                                        );
                                        return;
                                      }
                                      if (v1Res.changedMidFlight ||
                                          !v1Res.verified) {
                                        setState(() {
                                          if (v1Res
                                              .freshX25519Fingerprint
                                              .isNotEmpty) {
                                            _e2eeFingerprint =
                                                v1Res.freshX25519Fingerprint;
                                          }
                                          if (v1Res
                                              .freshEd25519Fingerprint
                                              .isNotEmpty) {
                                            _ed25519Fingerprint =
                                                v1Res.freshEd25519Fingerprint;
                                          }
                                        });
                                        MekaarSnackbar.warning(
                                          context,
                                          'Sidik jari ${widget.chatName} berubah saat diverifikasi. Cocokkan ulang sebelum menandai terverifikasi.',
                                        );
                                        return;
                                      }
                                    } on E2eeIdentityConflictException {
                                      if (!mounted) return;
                                      MekaarSnackbar.warning(
                                        context,
                                        'Kunci perangkat Anda berkonflik dengan server. Selesaikan konflik kunci terlebih dahulu.',
                                      );
                                      return;
                                    } catch (_) {
                                      if (!mounted) return;
                                      MekaarSnackbar.warning(
                                        context,
                                        'Gagal memeriksa sidik jari ${widget.chatName}. Periksa koneksi lalu coba lagi.',
                                      );
                                      return;
                                    }

                                    final recovery =
                                        await GroupKeyRecoveryCoordinator
                                            .instance
                                            .recoverSharedGroupsForVerifiedContact(
                                              ownerUserId: ownerId,
                                              peerUserId: widget.otherUserId,
                                              displayedX25519Fingerprint:
                                                  _e2eeFingerprint,
                                              displayedEd25519Fingerprint:
                                                  _ed25519Fingerprint,
                                              chatRepository: ref.read(
                                                chatRepositoryProvider,
                                              ),
                                            );
                                    // C19: sesi kedua/cloaked — trust global
                                    // tidak ditandai dari pemulihan ini.
                                    if (recovery.isSuccess &&
                                        !recovery.trustMarkSuppressed) {
                                      try {
                                        await E2eeKeyTrustService.instance
                                            .markVerified(
                                          ownerUserId: ownerId,
                                          peerUserId: widget.otherUserId,
                                          currentFingerprint:
                                              _e2eeFingerprint,
                                          currentEd25519Fingerprint:
                                              _ed25519Fingerprint.isNotEmpty
                                                  ? _ed25519Fingerprint
                                                  : null,
                                          namespace: KeyTrustNamespace.v1,
                                        );
                                      } catch (_) {
                                        if (mounted) {
                                          MekaarSnackbar.warning(
                                            context,
                                            'Grup pulih, tetapi status verifikasi gagal disimpan. Coba lagi.',
                                          );
                                        }
                                        return;
                                      }
                                    }
                                    if (mounted) {
                                      await ref
                                          .read(chatRepositoryProvider)
                                          .invalidateDirectRoomKeyAndRetry(
                                            roomId: _effectiveRoomId.isNotEmpty
                                                ? _effectiveRoomId
                                                : null,
                                            peerUserId: widget.otherUserId,
                                            refreshV2: false,
                                          );
                                      final nextEval =
                                          await E2eeKeyTrustService.instance
                                              .evaluatePeerFingerprint(
                                                ownerUserId: ownerId,
                                                peerUserId: widget.otherUserId,
                                                currentFingerprint:
                                                    _e2eeFingerprint,
                                                currentEd25519Fingerprint:
                                                    _ed25519Fingerprint,
                                                namespace: KeyTrustNamespace.v1,
                                              );
                                      if (!mounted) return;
                                      setState(
                                        () => _keyTrustEvaluation = nextEval,
                                      );
                                      final msg = recovery.buildHonestSummary(
                                        widget.chatName,
                                      );
                                      if (recovery.isSuccess) {
                                        MekaarSnackbar.success(context, msg);
                                      } else {
                                        MekaarSnackbar.warning(context, msg);
                                      }
                                    }
                                  }
                                : null,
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
                            message: MekaarCopy.deleteChatConfirmMessage,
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
                            'Hapus dari kedua daftar kontak dan bersihkan riwayat privat',
                        onTap: () async {
                          final mode =
                              await MekaarDialog.showDeleteContactConfirmation(
                            context: context,
                            title: 'Hapus Kontak ${widget.chatName}?',
                            contactName: widget.chatName,
                            isActiveGuardian: widget.isGuardian,
                          );
                          if (mode == null || !context.mounted) return;
                          try {
                            final result = await ref
                                .read(userContactsProvider.notifier)
                                .deleteContact(
                                  widget.otherUserId,
                                  historyMode: mode,
                                );
                            if (!context.mounted) return;
                            final roomRemoved =
                                widget.roomId.isNotEmpty &&
                                result.localCleanupRoomIds
                                    .contains(widget.roomId);
                            final legalHoldPreserved =
                                result.preservedLegalHoldRoomIds.isNotEmpty;
                            final guardianKept =
                                result.preservedGuardianRoomIds.isNotEmpty;
                            final String msg;
                            if (legalHoldPreserved) {
                              msg =
                                  'Kontak dihapus. Riwayat privat dipertahankan karena penahanan bukti hukum.';
                            } else if (mode ==
                                ContactHistoryDeleteMode.bothSides) {
                              msg = guardianKept
                                  ? 'Kontak dan obrolan privat dihapus permanen. Ruang Guardian aktif dipertahankan.'
                                  : 'Kontak dan obrolan privat berhasil dihapus di kedua perangkat.';
                            } else {
                              msg = guardianKept
                                  ? 'Kontak dihapus dan obrolan privat dibersihkan di perangkat ini. Ruang Guardian aktif dipertahankan.'
                                  : 'Kontak dihapus dan obrolan privat dibersihkan di perangkat ini.';
                            }
                            MekaarSnackbar.success(context, msg);
                            Navigator.of(context).pop(
                              roomRemoved ? 'room_deleted' : 'contact_deleted',
                            );
                          } catch (e) {
                            if (!context.mounted) return;
                            MekaarSnackbar.error(
                              context,
                              ContactRepository.formatDeleteContactError(e),
                            );
                          }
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
