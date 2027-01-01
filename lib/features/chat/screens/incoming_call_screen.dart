import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:solar_icons/solar_icons.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/typography.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/utils/permissions.dart';
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/repositories/call_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../../data/services/wakelock_service.dart';
import '../../../data/services/webrtc_signaling_service.dart';
import '../../auth/providers/auth_provider.dart' hide AuthState;
import '../../auth/providers/auto_lock_provider.dart';
import '../providers/call_state_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/private_vault_provider.dart';
import '../utils/call_auth_controller.dart';
import '../utils/call_display_identity_resolver.dart';
import '../utils/call_ownership_coordinator.dart';
import '../widgets/private_vault_dialogs.dart';

/// Mengenali status terminal panggilan masuk.
bool isTerminalIncomingCallStatus(String? status) =>
    status == 'missed' ||
    status == 'ended' ||
    status == 'failed' ||
    status == 'declined';

/// Pengawas status (T30-3): jangan mem-pop layar saat dialog buka-Vault berlangsung.
bool shouldPopIncomingCallOnTerminalStatus({
  required String? status,
  required bool isUnlockingVault,
}) =>
    isTerminalIncomingCallStatus(status) && !isUnlockingVault;

/// Keputusan pasca-buka Vault (T30-4): pastikan status akhir panggilan diperiksa ulang.
bool isCallTerminalAfterVaultUnlock({
  required bool endedWhileUnlocking,
  required String? latestDbStatus,
}) =>
    endedWhileUnlocking || isTerminalIncomingCallStatus(latestDbStatus);

/// Daftar template balasan cepat saat menolak panggilan masuk (Celah #6).
const List<String> kIncomingCallQuickReplies = <String>[
  'Maaf, belum bisa angkat sekarang. Saya hubungi balik sebentar lagi.',
  'Sedang di jalan, nanti saya telepon kembali.',
  'Sedang sibuk, kirim pesan saja ya.',
  'Bisa chat saja dulu?',
];

class IncomingCallScreen extends ConsumerStatefulWidget {
  final String callId;
  final String roomId;
  final String callerId;
  final String callerName;
  final String? callerAvatarUrl;
  final String callType;
  final bool isVaultLocked;
  final bool isVaultStatusKnown;
  final bool? isRoomOrPeerVaulted;
  final bool? isVaultUnlockedForMaster;
  final int? callerSlot;
  final String? presentationOwnerToken;

  const IncomingCallScreen({
    super.key,
    required this.callId,
    required this.roomId,
    required this.callerId,
    required this.callerName,
    this.callerAvatarUrl,
    required this.callType,
    this.isVaultLocked = true,
    this.isVaultStatusKnown = false,
    this.isRoomOrPeerVaulted,
    this.isVaultUnlockedForMaster,
    this.callerSlot,
    this.presentationOwnerToken,
  });

  @override
  ConsumerState<IncomingCallScreen> createState() => _IncomingCallScreenState();
}

class _IncomingCallScreenState extends ConsumerState<IncomingCallScreen> {
  RealtimeChannel? _statusChannel;
  RealtimeChannel? _signalingChannel;
  StreamSubscription<AuthState>? _authSub;
  Timer? _ringingBroadcastTimer;
  bool _isResponding = false;
  bool _isVaultUnlockedLocally = false;
  bool _isUnlockingVault = false;
  bool _callEndedWhileUnlocking = false;
  bool _seenIncomingAuthEnvelope = false;
  bool _handedOffToCallScreen = false;
  int _slideResetCounter = 0;
  String? _claimedOwnerId;
  late final String _incomingToken;
  CallRepository? _cachedCallRepo;
  ActiveCallIdController? _cachedActiveCallNotifier;
  IncomingCallPresentationGuard? _cachedPresentationGuard;

  bool get _effectiveVaultLocked =>
      !widget.isVaultStatusKnown ||
      (widget.isVaultLocked && !_isVaultUnlockedLocally);

  bool _readIsAppLocked() {
    try {
      return ref.read(autoLockControllerProvider).isLockScreenActive;
    } catch (_) {
      // W2e fail-closed: error status lock dianggap terkunci.
      return true;
    }
  }

  bool _readIsGuestActive() {
    try {
      return ref.read(authProvider).isGuestActive;
    } catch (_) {
      // W2e fail-closed: error status Guest dianggap Guest/terbatas.
      return true;
    }
  }

  ({
    bool isKnown,
    bool isVaulted,
    bool isUnlocked,
    bool isAppLocked,
    bool isGuest,
    ResolvedCallDisplayIdentity identity,
  }) _computeLiveVaultAndDisplay() {
    final isGuest = _readIsGuestActive();
    final isAppLocked = _readIsAppLocked();
    final passedVaulted = widget.isRoomOrPeerVaulted ?? widget.isVaultLocked;
    final liveTri = VaultIsolationHelper.evaluateCallVaultTriState(
      ref,
      roomId: widget.roomId,
      otherUserId: widget.callerId,
      knownSlot: widget.isVaultStatusKnown && passedVaulted
          ? widget.callerSlot
          : null,
    );
    // W2e: status live `unknown` mengalahkan snapshot `known` dari route.
    final effectiveIsKnown = liveTri.isKnown;
    final effectiveIsVaulted = liveTri.isKnown ? liveTri.isVaulted : true;
    final effectiveUnlocked = effectiveIsKnown &&
        !isAppLocked &&
        !isGuest &&
        liveTri.isUnlockedForMaster;
    if (!effectiveUnlocked && _isVaultUnlockedLocally) {
      _isVaultUnlockedLocally = false;
    }
    final mustMask = !effectiveIsKnown ||
        isAppLocked ||
        (effectiveIsVaulted && (isGuest || !effectiveUnlocked));
    final identity = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.incoming,
      rawDisplayName: mustMask ? null : widget.callerName,
      rawAvatarUrl: mustMask ? null : widget.callerAvatarUrl,
      isGuestOrDecoy: isGuest,
      isAppLocked: isAppLocked,
      isVaultStatusKnown: effectiveIsKnown,
      isRoomOrPeerVaulted: effectiveIsVaulted,
      isVaultUnlockedForMaster: effectiveUnlocked,
    );
    return (
      isKnown: effectiveIsKnown,
      isVaulted: effectiveIsVaulted,
      isUnlocked: effectiveUnlocked,
      isAppLocked: isAppLocked,
      isGuest: isGuest,
      identity: identity,
    );
  }

  @override
  void initState() {
    super.initState();
    _incomingToken = widget.presentationOwnerToken ?? 'inc_${widget.callId}';
    try {
      _cachedCallRepo = ref.read(callRepositoryProvider);
    } catch (_) {}
    try {
      _cachedActiveCallNotifier = ref.read(activeCallIdProvider.notifier);
    } catch (_) {}
    try {
      _cachedPresentationGuard =
          ref.read(incomingCallPresentationGuardProvider);
    } catch (_) {}
    VideoPlaybackLifecycleService.instance.notifyInterruption(
      VideoInterruptionReason.incomingCall,
    );
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      unawaited(
        SystemChannels.textInput
            .invokeMethod<void>('TextInput.hide')
            .then<void>((_) {}, onError: (_) {}),
      );
    } catch (_) {}
    try {
      unawaited(WakelockService.enable(ownerToken: _incomingToken));
    } catch (_) {}
    ActiveCallHangupCoordinator.instance.registerHangupHandler(
      _terminateForSignOutOrPinSwitch,
      ownerToken: _incomingToken,
    );
    _watchAuthStateForDeviceRevocation();
    _watchCallCancelledByCaller();
    _broadcastDeviceRinging();
    _markCallRingingInDb();
    TurnCredentialsService.prewarm();
  }

  Future<void> _terminateForSignOutOrPinSwitch() async {
    if (_handedOffToCallScreen) return;
    await _runTerminalExit(
      dbStatus: 'declined',
      skipDbWrite: false,
      popScreen: true,
    );
  }

  Future<void> _runTerminalExit({
    String? dbStatus,
    bool skipDbWrite = false,
    bool popScreen = true,
    String? ownerIdOverride,
    void Function(BuildContext ctx)? afterPop,
  }) async {
    final tokenOwner = ownerIdOverride ?? _claimedOwnerId;
    await CallTerminalCoordinator.instance.runOnce(
      ownerId: tokenOwner,
      callId: widget.callId,
      action: () async {
        _isResponding = true;
        ActiveCallHangupCoordinator.instance.unregisterHangupHandler(
          _terminateForSignOutOrPinSwitch,
          ownerToken: _incomingToken,
        );
        Object? dbError;
        if (!skipDbWrite && dbStatus != null && dbStatus.isNotEmpty) {
          try {
            final CallRepository repo =
                _cachedCallRepo ?? ref.read(callRepositoryProvider);
            final ok = await repo.updateCallStatus(widget.callId, dbStatus);
            if (!ok) {
              debugPrint(
                '[INCOMING_TERMINAL] Transisi DB ($dbStatus) ditolak server (sudah berubah status).',
              );
            }
          } catch (e) {
            dbError = e;
            debugPrint(
              '[INCOMING_TERMINAL] Gagal menulis status terminal DB ($dbStatus): ${e.runtimeType}',
            );
          }
        }
        unawaited(
          NotificationService.cancelIncomingCallNotification(
            callId: widget.callId,
          ),
        );
        await _releaseSignalingChannel();
        if (tokenOwner != null && tokenOwner.isNotEmpty) {
          try {
            final ActiveCallIdController activeNotifier =
                _cachedActiveCallNotifier ?? ref.read(activeCallIdProvider.notifier);
            activeNotifier.clearForOwner(
              tokenOwner,
              expectedCallId: widget.callId,
            );
          } catch (_) {}
          CallOwnershipCoordinator.instance.release(tokenOwner);
          if (_claimedOwnerId == tokenOwner) {
            _claimedOwnerId = null;
          }
        }
        try {
          final IncomingCallPresentationGuard guard = _cachedPresentationGuard ??
              ref.read(incomingCallPresentationGuardProvider);
          guard.release(
            widget.callId,
            ownerToken: _incomingToken,
          );
        } catch (_) {}
        unawaited(WakelockService.disable(ownerToken: _incomingToken));
        if (popScreen && mounted) {
          final nav = Navigator.of(context);
          final ctx = context;
          try {
            nav.pop();
          } catch (_) {}
          if (afterPop != null && ctx.mounted) {
            afterPop(ctx);
          }
        }
        if (dbError != null) {
          throw dbError;
        }
      },
    );
  }

  void _watchAuthStateForDeviceRevocation() {
    try {
      final client = ref.read(supabaseServiceProvider).client;
      _authSub = client.auth.onAuthStateChange.listen((data) {
        if (data.event == AuthChangeEvent.signedOut || data.session == null) {
          unawaited(_handleAuthSignedOut());
        }
      });
    } catch (_) {}
  }

  Future<void> _handleAuthSignedOut() async {
    if (_handedOffToCallScreen) return;
    await _runTerminalExit(
      dbStatus: 'declined',
      skipDbWrite: false,
      popScreen: true,
    );
  }

  /// Memperbarui status panggilan di Supabase dari 'calling' -> 'ringing'
  /// sebagai bukti konfirmasi (ACK) bahwa panggilan telah sampai di perangkat penerima
  void _markCallRingingInDb() {
    try {
      ref.read(callRepositoryProvider).markCallRinging(widget.callId);
    } catch (_) {}
  }

  /// Memberi tahu pemanggil bahwa perangkat penerima sedang aktif berdering
  void _broadcastDeviceRinging() {
    try {
      final client = ref.read(supabaseServiceProvider).client;
      final myUserId = ref.read(authProvider).user?.id ?? '';
      final channelTopic = WebRtcSignalingService.callChannelTopic(widget.callId);
      _signalingChannel = client.channel(
        channelTopic,
        opts: const RealtimeChannelConfig(private: true),
      );
      _signalingChannel!.onBroadcast(
        event: 'signal',
        callback: (payload) {
          try {
            final sender = payload['sender'] as String?;
            final data = payload['data'];
            if (sender == widget.callerId &&
                data is Map &&
                data['auth'] != null) {
              _seenIncomingAuthEnvelope = true;
              CallAuthEnvelopeRegistry.markSeen(widget.callId);
            }
          } catch (_) {}
        },
      );

      void sendRingingSignal() {
        if (!mounted || _isResponding) return;
        try {
          _signalingChannel?.sendBroadcastMessage(
            event: 'signal',
            payload: {
              'sender': myUserId,
              'signal_type': 'device_ringing',
              'type': 'device_ringing',
              'data': {'callId': widget.callId},
            },
          );
        } catch (_) {}
      }

      _signalingChannel!.subscribe((status, [error]) {
        if (status == RealtimeSubscribeStatus.subscribed) {
          sendRingingSignal();
          // Retransmit 1.5 detik kemudian untuk memastikan pemanggil menangkap sinyal
          _ringingBroadcastTimer?.cancel();
          _ringingBroadcastTimer = Timer(const Duration(milliseconds: 1500), sendRingingSignal);
        }
      });
    } catch (_) {}
  }

  /// Memantau jika penelepon membatalkan panggilan sebelum direspons
  void _watchCallCancelledByCaller() {
    try {
      final client = ref.read(supabaseServiceProvider).client;
      _statusChannel = client
          .channel('public:calls:status:${widget.callId}')
          .onPostgresChanges(
            event: PostgresChangeEvent.update,
            schema: 'public',
            table: 'calls',
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'id',
              value: widget.callId,
            ),
            callback: (payload) {
              final newStatus = payload.newRecord['status'] as String?;
              if (isTerminalIncomingCallStatus(newStatus)) {
                NotificationService.cancelIncomingCallNotification(
                  callId: widget.callId,
                );
                if (shouldPopIncomingCallOnTerminalStatus(
                  status: newStatus,
                  isUnlockingVault: _isUnlockingVault,
                )) {
                  unawaited(
                    _runTerminalExit(
                      skipDbWrite: true,
                      popScreen: true,
                    ),
                  );
                } else {
                  _callEndedWhileUnlocking = true;
                }
              }
            },
          )
          .subscribe();
    } catch (_) {}
  }

  Future<CallRoomEncryptionLookup> _lookupRoomEncryption(String roomId) async {
    try {
      final row = await ref
          .read(supabaseServiceProvider)
          .client
          .from('chat_rooms')
          .select('encryption_version')
          .eq('id', roomId)
          .maybeSingle();
      if (row == null) return CallRoomEncryptionLookup.lookupFailed;
      final ver = (row['encryption_version'] as num?)?.toInt();
      if (ver == null) return CallRoomEncryptionLookup.lookupFailed;
      return ver >= 2
          ? CallRoomEncryptionLookup.provedV2OrHigher
          : CallRoomEncryptionLookup.provedLegacyV1;
    } catch (_) {
      return CallRoomEncryptionLookup.lookupFailed;
    }
  }

  void _resetSlideButtons() {
    if (!mounted) return;
    setState(() {
      _isResponding = false;
      _slideResetCounter++;
    });
  }

  Future<void> _acceptCall() async {
    if (_isResponding) return;

    // 1. KLAIM KEPEMILIKAN KOORDINATOR SEBELUM APA PUN.
    // Accept yang kalah busy tidak menulis status apa pun, tidak menimpa
    // activeCallIdProvider, dan tidak menutup layar pemenang.
    final claim = CallOwnershipCoordinator.instance.tryClaim(
      roomId: widget.roomId,
      callId: widget.callId,
      isOutgoing: false,
    );
    if (claim.isBusy) {
      _resetSlideButtons();
      unawaited(
        NotificationService.cancelIncomingCallNotification(
          callId: widget.callId,
        ),
      );
      try {
        await CallTerminalCoordinator.instance.runOnce(
          callId: widget.callId,
          action: () async {
            final CallRepository repo =
                _cachedCallRepo ?? ref.read(callRepositoryProvider);
            final row = await repo.getCall(widget.callId);
            if (!CallRepository.isCallRecordActivelyBusy(row)) return;
            await repo.updateCallStatus(widget.callId, 'busy');
          },
        );
      } catch (_) {}
      if (mounted) {
        MekaarSnackbar.info(context, 'Sedang dalam panggilan lain.');
        final nav = Navigator.of(context);
        if (nav.canPop()) nav.pop();
      }
      return;
    }
    final ownerId = claim.token!.ownerId;
    _claimedOwnerId = ownerId;

    // 2. Evaluasi ulang status vault tri-state nyata saat accept.
    final liveState = _computeLiveVaultAndDisplay();
    final effectiveIsKnown = liveState.isKnown;
    final effectiveIsVaulted = liveState.isVaulted;
    final effectiveUnlocked = liveState.isUnlocked;

    final preAcceptResolved = liveState.identity;
    if (preAcceptResolved.shouldBlockGuestVaultCall) {
      if (mounted) {
        MekaarSnackbar.info(
          context,
          'Panggilan tidak tersedia pada sesi ini.',
        );
      }
      await _runTerminalExit(
        dbStatus: 'declined',
        popScreen: true,
        ownerIdOverride: ownerId,
      );
      return;
    }

    // Jika kontak panggilan berada di vault dan sedang terkunci, minta PIN terlebih dahulu
    if (effectiveIsKnown && effectiveIsVaulted && !effectiveUnlocked) {
      if (mounted) {
        setState(() => _isUnlockingVault = true);
      } else {
        _isUnlockingVault = true;
      }
      try {
        ref
            .read(incomingCallPresentationGuardProvider)
            .setUnlockingVault(true, ownerToken: _incomingToken);
      } catch (_) {}
      try {
        ref.read(autoLockControllerProvider).setIncomingCallVaultUnlocking(true);
      } catch (_) {}

      bool unlocked = false;
      try {
        unlocked = await PrivateVaultDialogs.verifyVaultAccessWithPin(
          context,
          ref,
          liveState.identity.isMasked ? widget.callerSlot : null,
        );
      } catch (_) {
        await _runTerminalExit(
          dbStatus: 'failed',
          popScreen: mounted,
          ownerIdOverride: ownerId,
        );
        _resetSlideButtons();
        return;
      } finally {
        if (mounted) {
          setState(() => _isUnlockingVault = false);
        } else {
          _isUnlockingVault = false;
        }
        try {
          ref
              .read(incomingCallPresentationGuardProvider)
              .setUnlockingVault(false, ownerToken: _incomingToken);
        } catch (_) {}
        try {
          ref.read(autoLockControllerProvider).setIncomingCallVaultUnlocking(false);
        } catch (_) {}
      }

      if (!mounted) {
        CallOwnershipCoordinator.instance.release(ownerId);
        _claimedOwnerId = null;
        return;
      }
      if (!unlocked) {
        CallOwnershipCoordinator.instance.release(ownerId);
        _claimedOwnerId = null;
        bool shouldDeferLock = false;
        try {
          shouldDeferLock =
              ref.read(autoLockControllerProvider).consumeDeferredLockRequest();
        } catch (_) {}
        if (_callEndedWhileUnlocking) {
          MekaarSnackbar.info(
            context,
            'Panggilan telah berakhir saat Anda membuka kunci.',
          );
          await _runTerminalExit(
            skipDbWrite: true,
            popScreen: true,
            ownerIdOverride: ownerId,
          );
        } else {
          // Pulihkan tombol slide-up dan TalkBack setelah batal PIN vault.
          _resetSlideButtons();
        }
        if (shouldDeferLock && mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            try {
              ref.read(autoLockControllerProvider).lockApplication(ref);
            } catch (_) {}
          });
        }
        return;
      }

      setState(() {
        _isVaultUnlockedLocally = true;
      });

      // T30-4: Baca ulang status panggilan terkini sebelum mengirim 'answered'
      String? latestStatus;
      try {
        final row = await ref
            .read(supabaseServiceProvider)
            .client
            .from('calls')
            .select('status')
            .eq('id', widget.callId)
            .maybeSingle();
        latestStatus = row?['status'] as String?;
      } catch (_) {}

      if (!mounted) {
        CallOwnershipCoordinator.instance.release(ownerId);
        _claimedOwnerId = null;
        return;
      }
      if (isCallTerminalAfterVaultUnlock(
        endedWhileUnlocking: _callEndedWhileUnlocking,
        latestDbStatus: latestStatus,
      )) {
        bool shouldDeferLock = false;
        try {
          shouldDeferLock =
              ref.read(autoLockControllerProvider).consumeDeferredLockRequest();
        } catch (_) {}
        MekaarSnackbar.info(
          context,
          'Panggilan telah berakhir saat Anda membuka kunci.',
        );
        await _runTerminalExit(
          skipDbWrite: true,
          popScreen: true,
          ownerIdOverride: ownerId,
        );
        if (shouldDeferLock && mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            try {
              ref.read(autoLockControllerProvider).lockApplication(ref);
            } catch (_) {}
          });
        }
        return;
      }

      // Panggilan aktif berlanjut: bersihkan permintaan auto-lock tertunda
      try {
        ref.read(autoLockControllerProvider).consumeDeferredLockRequest();
      } catch (_) {}
    }

    if (!mounted) {
      CallOwnershipCoordinator.instance.release(ownerId);
      _claimedOwnerId = null;
      return;
    }
    setState(() => _isResponding = true);
    final myUserId = ref.read(authProvider).user?.id ?? '';

    try {
      // 3. KEPUTUSAN MODE OTENTIKASI SEBELUM MENULIS 'answered' / MENGIRIM 'joined'.
      // Bila Supabase atau userId kosong, gagal tertutup (blocked) — bukan legacy diam-diam.
      if (!SupabaseService.isInitialized || myUserId.isEmpty) {
        await _runTerminalExit(
          dbStatus: 'failed',
          popScreen: true,
          ownerIdOverride: ownerId,
          afterPop: (ctx) => MekaarSnackbar.error(
            ctx,
            'Panggilan tidak dapat diverifikasi.',
          ),
        );
        return;
      }

      final bootstrap = await CallAuthBootstrap.evaluateForCall(
        myUserId: myUserId,
        peerUserId: widget.callerId,
        roomId: widget.roomId,
        callId: widget.callId,
        callType: widget.callType == 'video' ? 'video' : 'voice',
        v2Service: ProtocolV2Service.instance,
        trustService: E2eeKeyTrustService.instance,
        lookupRoomEncryption: _lookupRoomEncryption,
        receivedAuthEnvelopePresent: _seenIncomingAuthEnvelope,
      );
      if (bootstrap.decision.mode == CallAuthMode.blocked) {
        final msg = bootstrap.decision.userMessage ??
            'Panggilan tidak dapat diverifikasi.';
        await _runTerminalExit(
          dbStatus: 'failed',
          popScreen: true,
          ownerIdOverride: ownerId,
          afterPop: (ctx) => MekaarSnackbar.error(ctx, msg),
        );
        return;
      }

      // Cek ulang terminal, kepemilikan, dan Guest+vault sesudah bootstrap await.
      if (!mounted ||
          _callEndedWhileUnlocking ||
          !CallOwnershipCoordinator.instance.isOwnedBy(ownerId)) {
        await _runTerminalExit(
          skipDbWrite: true,
          popScreen: false,
          ownerIdOverride: ownerId,
        );
        return;
      }

      // 4. IZIN MIKROFON SEBELUM MENULIS 'answered' / MENGIRIM 'joined'.
      bool hasMic = await PermissionsHelper.hasMicPermission();
      if (!hasMic) {
        hasMic = await PermissionsHelper.requestMic();
      }
      if (!hasMic) {
        final isPermanent = await PermissionsHelper.isMicPermanentlyDenied();
        await _runTerminalExit(
          dbStatus: 'failed',
          popScreen: true,
          ownerIdOverride: ownerId,
          afterPop: (ctx) => MekaarSnackbar.error(
            ctx,
            isPermanent
                ? 'Izin mikrofon diblokir. Aktifkan di Pengaturan untuk menerima panggilan.'
                : 'Izin mikrofon diperlukan untuk menerima panggilan.',
            actionLabel: isPermanent ? 'Pengaturan' : null,
            onAction: isPermanent ? PermissionsHelper.openSettings : null,
          ),
        );
        return;
      }

      // Cek ulang akhir tepat sebelum 'answered': Guest + vaulted/unknown ditolak.
      final preAnswerGuest = _readIsGuestActive();
      final preAnswerTri = VaultIsolationHelper.evaluateCallVaultTriState(
        ref,
        roomId: widget.roomId,
        otherUserId: widget.callerId,
        knownSlot: widget.callerSlot,
      );
      final preAnswerKnown = preAnswerTri.isKnown;
      final preAnswerVaulted =
          preAnswerTri.isKnown ? preAnswerTri.isVaulted : true;
      if (preAnswerGuest && (!preAnswerKnown || preAnswerVaulted)) {
        await _runTerminalExit(
          dbStatus: 'declined',
          popScreen: true,
          ownerIdOverride: ownerId,
        );
        return;
      }
      if (!mounted ||
          _callEndedWhileUnlocking ||
          !CallOwnershipCoordinator.instance.isOwnedBy(ownerId)) {
        await _runTerminalExit(
          skipDbWrite: true,
          popScreen: false,
          ownerIdOverride: ownerId,
        );
        return;
      }
    } catch (_) {
      await _runTerminalExit(
        dbStatus: 'failed',
        popScreen: mounted,
        ownerIdOverride: ownerId,
      );
      return;
    }

    HapticService.trigger(MekaarHapticIntent.success);

    // 5. Hanya setelah klaim + mode + izin mikrofon lolos: ikat activeCallId ber-token
    // dan tulis 'answered'.
    ref.read(activeCallIdProvider.notifier).setForOwner(
          ownerId: ownerId,
          callId: widget.callId,
        );

    bool markedAnswered = false;
    bool rejectedByTerminal = false;
    Object? lastError;
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final ok = await CallTerminalCoordinator.instance.runSerialized<bool>(
          ownerId: ownerId,
          callId: widget.callId,
          action: () async {
            if (CallTerminalCoordinator.instance.isCompleted(
              ownerId: ownerId,
              callId: widget.callId,
            )) {
              return false;
            }
            if (!CallOwnershipCoordinator.instance.isOwnedBy(ownerId) ||
                _callEndedWhileUnlocking) {
              return false;
            }
            return ref
                .read(callRepositoryProvider)
                .updateCallStatus(widget.callId, 'answered');
          },
        );
        if (ok) {
          markedAnswered = true;
        } else {
          rejectedByTerminal = true;
        }
        break;
      } catch (e) {
        lastError = e;
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
        }
      }
    }

    if (!markedAnswered) {
      debugPrint(
        '[CALL_ACCEPT] Gagal memperbarui status answered (rejected=$rejectedByTerminal): $lastError',
      );
      ref
          .read(activeCallIdProvider.notifier)
          .clearForOwner(ownerId, expectedCallId: widget.callId);
      CallOwnershipCoordinator.instance.release(ownerId);
      _claimedOwnerId = null;
      if (rejectedByTerminal) {
        unawaited(
          NotificationService.cancelIncomingCallNotification(
            callId: widget.callId,
          ),
        );
      }
      if (mounted) {
        _resetSlideButtons();
        MekaarSnackbar.error(
          context,
          rejectedByTerminal
              ? 'Panggilan sudah berakhir atau dijawab di tempat lain.'
              : 'Gagal menerima panggilan. Periksa koneksi Anda.',
        );
        if (rejectedByTerminal) {
          final nav = Navigator.of(context);
          if (nav.canPop()) nav.pop();
        }
      }
      return;
    }
    ActiveCallHangupCoordinator.instance.unregisterHangupHandler(
      _terminateForSignOutOrPinSwitch,
      ownerToken: _incomingToken,
    );
    unawaited(NotificationService.cancelIncomingCallNotification(callId: widget.callId));
    await _releaseSignalingChannel();

    if (!mounted) return;
    _handedOffToCallScreen = true;
    WakelockService.transferOwnership(
      fromToken: _incomingToken,
      toToken: ownerId,
    );
    final afterLive = _computeLiveVaultAndDisplay();
    final finalKnown = afterLive.isKnown;
    final finalVaulted = afterLive.isVaulted;
    final finalUnlocked = afterLive.isUnlocked;
    final resolvedAfterUnlock = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: finalKnown && (!finalVaulted || finalUnlocked)
          ? widget.callerName
          : null,
      rawAvatarUrl: finalKnown && (!finalVaulted || finalUnlocked)
          ? widget.callerAvatarUrl
          : null,
      isGuestOrDecoy: afterLive.isGuest,
      isAppLocked: afterLive.isAppLocked,
      isVaultStatusKnown: finalKnown,
      isRoomOrPeerVaulted: finalVaulted,
      isVaultUnlockedForMaster: finalUnlocked,
    );
    Navigator.pushReplacementNamed(
      context,
      AppRoutes.call,
      arguments: {
        'callId': widget.callId,
        'roomId': widget.roomId,
        'chatName': resolvedAfterUnlock.displayName,
        'callerId': widget.callerId,
        'receiverId': myUserId,
        'isCaller': false,
        'callType': widget.callType,
        'peerId': widget.callerId,
        'isVaultStatusKnown': finalKnown,
        'isRoomOrPeerVaulted': finalVaulted,
        'isVaultUnlockedForMaster': finalUnlocked,
        'isVaultMasked': resolvedAfterUnlock.isMasked,
        'seenAuthEnvelope': _seenIncomingAuthEnvelope,
        'ownerId': ownerId,
      },
    );
  }

  void _declineCall() {
    if (_isResponding || _isUnlockingVault) return;
    setState(() => _isResponding = true);
    HapticService.trigger(MekaarHapticIntent.destructive);
    unawaited(
      _runTerminalExit(
        dbStatus: 'declined',
        popScreen: true,
      ),
    );
  }

  void _showDeclineWithMessageSheet() {
    if (_isResponding || _effectiveVaultLocked) return;
    HapticService.trigger(MekaarHapticIntent.selection);
    MekaarBottomSheet.show<void>(
      context: context,
      title: 'Tolak dengan pesan',
      builder: (sheetCtx) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final template in kIncomingCallQuickReplies)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        alignment: Alignment.centerLeft,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 14,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(MekaarRadius.md),
                        ),
                        side: BorderSide(
                          color: MekaarColors.dividerOf(sheetCtx),
                        ),
                      ),
                      onPressed: () {
                        Navigator.of(sheetCtx).pop();
                        _declineWithMessage(template);
                      },
                      child: Text(
                        template,
                        style: MekaarTypography.bodyMD.copyWith(
                          color: MekaarColors.textPrimaryOf(sheetCtx),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  void _declineWithMessage(String messageText) {
    if (_isResponding || _effectiveVaultLocked) return;
    try {
      unawaited(
        ref
            .read(chatRepositoryProvider)
            .sendMessage(widget.roomId, messageText)
            .then<void>((_) {}, onError: (_) {}),
      );
    } catch (_) {}
    _declineCall();
  }

  Future<void> _releaseSignalingChannel() async {
    _ringingBroadcastTimer?.cancel();
    _ringingBroadcastTimer = null;
    final ch = _signalingChannel;
    _signalingChannel = null;
    if (ch != null) {
      try {
        await ref.read(supabaseServiceProvider).client.removeChannel(ch);
      } catch (_) {
        try {
          await ch.unsubscribe();
        } catch (_) {}
      }
    }
  }

  @override
  void dispose() {
    ActiveCallHangupCoordinator.instance.unregisterHangupHandler(
      _terminateForSignOutOrPinSwitch,
      ownerToken: _incomingToken,
    );
    _authSub?.cancel();
    _authSub = null;
    _ringingBroadcastTimer?.cancel();
    _ringingBroadcastTimer = null;
    for (final ch in [_statusChannel, _signalingChannel]) {
      if (ch != null) {
        try {
          ref.read(supabaseServiceProvider).client.removeChannel(ch);
        } catch (_) {
          try {
            ch.unsubscribe();
          } catch (_) {}
        }
      }
    }
    _statusChannel = null;
    _signalingChannel = null;
    // W6b: dispose insidental tidak boleh menulis 'declined' ke DB;
    // decline eksplisit dilakukan oleh _declineCall / _terminateForSignOutOrPinSwitch.
    if (!_handedOffToCallScreen) {
      if (!CallTerminalCoordinator.instance.isCompleted(
        ownerId: _claimedOwnerId,
        callId: widget.callId,
      )) {
        unawaited(
          _runTerminalExit(
            skipDbWrite: true,
            popScreen: false,
          ).catchError((_) {}),
        );
      }
      if (_claimedOwnerId != null) {
        CallOwnershipCoordinator.instance.release(_claimedOwnerId);
        _claimedOwnerId = null;
      }
      NotificationService.cancelIncomingCallNotification(callId: widget.callId);
      unawaited(WakelockService.disable(ownerToken: _incomingToken));
    }
    try {
      final IncomingCallPresentationGuard guard = _cachedPresentationGuard ??
          ref.read(incomingCallPresentationGuardProvider);
      guard.release(
        widget.callId,
        ownerToken: _incomingToken,
      );
      if (_isUnlockingVault) {
        guard.setUnlockingVault(false, ownerToken: _incomingToken);
        ref.read(autoLockControllerProvider).setIncomingCallVaultUnlocking(false);
      }
    } catch (_) {}
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // §5: Pantau perubahan status vault, sesi PIN/Guest, dan kunci aplikasi secara reaktif
    // selama layar incoming berdering agar permukaan segera ter-masking atau pulih.
    try {
      ref.watch(unlockedVaultSlotsProvider);
      ref.watch(privateVaultUnlockedProvider);
      ref.watch(hiddenRoomIdsProvider);
      ref.watch(hiddenContactUserIdsProvider);
    } catch (_) {}
    try {
      ref.watch(userContactsProvider);
    } catch (_) {}
    try {
      ref.watch(authProvider.select((s) => s.isGuestActive));
    } catch (_) {}
    try {
      ref.watch(autoLockControllerProvider.select((s) => s.isLockScreenActive));
    } catch (_) {}

    final isVideo = widget.callType == 'video';
    final displayIdentity = _computeLiveVaultAndDisplay().identity;
    final isMasked = displayIdentity.isMasked;

    return PopScope(
      canPop: _isResponding || _handedOffToCallScreen,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop &&
            !_isResponding &&
            !_isUnlockingVault &&
            !_handedOffToCallScreen) {
          _declineCall();
        }
      },
      child: Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isCompact = constraints.maxHeight < 550;
            return SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: IntrinsicHeight(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      SizedBox(height: isCompact ? 12 : 40),
                      // Header Info Panggilan
                      Column(
                        children: [
                          if (isMasked)
                            Container(
                              width: isCompact ? 68 : 110,
                              height: isCompact ? 68 : 110,
                              decoration: BoxDecoration(
                                color: MekaarColors.guardianTeal
                                    .withValues(alpha: 0.15),
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: MekaarColors.guardianTeal
                                      .withValues(alpha: 0.4),
                                  width: 2,
                                ),
                              ),
                              child: Center(
                                child: Icon(
                                  SolarIconsBold.shieldKeyhole,
                                  size: isCompact ? 32 : 52,
                                  color: MekaarColors.guardianTeal,
                                ),
                              ),
                            )
                          else
                            Avatar(
                              initial: displayIdentity.avatarInitial ?? 'M',
                              imageUrl: displayIdentity.avatarUrl,
                              size: isCompact ? 68 : 110,
                            ),
                          SizedBox(height: isCompact ? 12 : 24),
                          Text(
                            displayIdentity.displayName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: isCompact ? 20 : 26,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                            ),
                          ),
                          if (isMasked) ...[
                            const SizedBox(height: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                              decoration: BoxDecoration(
                                color: MekaarColors.guardianTeal
                                    .withValues(alpha: 0.2),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Icon(
                                    SolarIconsBold.lockPassword,
                                    color: MekaarColors.guardianTeal,
                                    size: 13,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    'Kontak Terlindungi',
                                    style: TextStyle(
                                      color: MekaarColors.guardianTeal,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          const SizedBox(height: 8),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                isVideo
                                    ? SolarIconsOutline.videocamera
                                    : SolarIconsOutline.phone,
                                color: MekaarColors.softCoral,
                                size: 20,
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  isVideo
                                      ? 'Panggilan Video Masuk...'
                                      : 'Panggilan Suara Masuk...',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: isCompact ? 14 : 16,
                                    color: Colors.white70,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            'Geser ke atas untuk terima atau tolak',
                            textAlign: TextAlign.center,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.white.withValues(alpha: 0.85),
                              letterSpacing: 0.4,
                            ),
                          ),
                        ],
                      ),

                      if (!isMasked)
                        Padding(
                          padding: const EdgeInsets.only(top: 12, bottom: 4),
                          child: Semantics(
                            label: 'Tolak panggilan dengan pesan cepat',
                            button: true,
                            excludeSemantics: true,
                            onTap: (_isResponding || _isUnlockingVault)
                                ? null
                                : _showDeclineWithMessageSheet,
                            child: Tooltip(
                              message: 'Tolak dengan pesan',
                              excludeFromSemantics: true,
                              child: TextButton.icon(
                                onPressed: (_isResponding || _isUnlockingVault)
                                    ? null
                                    : _showDeclineWithMessageSheet,
                                style: TextButton.styleFrom(
                                  foregroundColor: Colors.white,
                                  backgroundColor:
                                      Colors.white.withValues(alpha: 0.14),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                    vertical: 10,
                                  ),
                                  shape: const StadiumBorder(),
                                ),
                                icon: const Icon(
                                  SolarIconsOutline.chatRoundDots,
                                  size: 16,
                                ),
                                label: const Text('Tolak dengan pesan'),
                              ),
                            ),
                          ),
                        ),

                      // Tombol Slide Up Terima / Tolak Panggilan
                      Padding(
                        padding: EdgeInsets.only(
                          bottom: isCompact ? 24.0 : 50.0,
                          left: isCompact ? 24.0 : 40.0,
                          right: isCompact ? 24.0 : 40.0,
                          top: 16.0,
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceAround,
                          children: [
                            // Slider Tolak (Geser ke atas)
                            _SlideUpCallButton(
                              label: 'Tolak',
                              icon: SolarIconsBold.phone,
                              iconRotationRadians: 135 * math.pi / 180,
                              color: MekaarColors.sosRed,
                              onTrigger: _declineCall,
                              disabled: _isResponding || _isUnlockingVault,
                              resetCounter: _slideResetCounter,
                            ),

                            // Slider Terima (Geser ke atas)
                            _SlideUpCallButton(
                              label: 'Terima',
                              icon: SolarIconsBold.phone,
                              color: MekaarColors.safeTeal,
                              iconColor: MekaarColors.textOnTeal,
                              onTrigger: _acceptCall,
                              disabled: _isResponding || _isUnlockingVault,
                              resetCounter: _slideResetCounter,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
      ),
    );
  }
}

/// Widget Tombol Slide-Up Interaktif (Geser Ke Atas Untuk Merespons Panggilan)
class _SlideUpCallButton extends StatefulWidget {
  final String label;
  final IconData icon;
  final double iconRotationRadians;
  final Color color;
  final Color? iconColor;
  final VoidCallback onTrigger;
  final bool disabled;
  final int resetCounter;

  const _SlideUpCallButton({
    required this.label,
    required this.icon,
    this.iconRotationRadians = 0.0,
    required this.color,
    this.iconColor,
    required this.onTrigger,
    required this.disabled,
    this.resetCounter = 0,
  });

  @override
  State<_SlideUpCallButton> createState() => _SlideUpCallButtonState();
}

class _SlideUpCallButtonState extends State<_SlideUpCallButton>
    with SingleTickerProviderStateMixin {
  late AnimationController _animController;
  late Animation<double> _pulseAnim;
  double _dragOffsetY = 0.0;
  static const double _triggerThreshold = -85.0; // Pemicu 85px geser ke atas
  bool _hasTriggered = false;

  @override
  void initState() {
    super.initState();
    _animController = AnimationController(
      vsync: this,
      duration: MekaarMotion.loop,
    );

    _pulseAnim = Tween<double>(begin: 0.0, end: 6.0).animate(
      CurvedAnimation(parent: _animController, curve: Curves.easeInOut),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Reduced motion: cincin pulse dimatikan, tombol tetap berfungsi.
    if (MediaQuery.disableAnimationsOf(context)) {
      _animController.stop();
      _animController.value = 0;
    } else if (!_animController.isAnimating) {
      _animController.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  bool _isArmed = false;

  @override
  void didUpdateWidget(covariant _SlideUpCallButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.disabled && !widget.disabled) ||
        oldWidget.resetCounter != widget.resetCounter) {
      _resetSlideState();
    }
  }

  void _resetSlideState() {
    if (!mounted) return;
    setState(() {
      _dragOffsetY = 0.0;
      _hasTriggered = false;
      _isArmed = false;
    });
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    if (widget.disabled || _hasTriggered) return;
    setState(() {
      _dragOffsetY += details.delta.dy;
      if (_dragOffsetY > 0) _dragOffsetY = 0; // Hanya izinkan geser ke atas
      if (_dragOffsetY < -110) _dragOffsetY = -110; // Batasi geser maksimum
      _isArmed = _dragOffsetY <= _triggerThreshold;
    });
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    if (widget.disabled || _hasTriggered) {
      _resetSlideState();
      return;
    }
    if (_isArmed) {
      setState(() {
        _hasTriggered = true;
        _isArmed = false;
        _dragOffsetY = 0.0;
      });
      HapticService.trigger(MekaarHapticIntent.warning);
      widget.onTrigger();
      return;
    }
    // Spring back jika belum mencapai ambang batas
    _resetSlideState();
  }

  void _onVerticalDragCancel() {
    _resetSlideState();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // Panah indikator melayang ke atas dengan animasi
        AnimatedBuilder(
          animation: _pulseAnim,
          builder: (context, child) {
            return Transform.translate(
              offset: Offset(0, -_pulseAnim.value),
              child: Opacity(
                opacity: (1.0 - (_dragOffsetY.abs() / 100.0)).clamp(0.2, 1.0),
                child: const Icon(
                  SolarIconsOutline.altArrowUp,
                  color: Colors.white60,
                  size: 22,
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 8),

        // Handle Tombol yang dapat digeser (didukung Semantics untuk TalkBack/VoiceOver)
        Semantics(
          button: true,
          enabled: !widget.disabled,
          label: widget.label == 'Terima' ? 'Terima panggilan' : 'Tolak panggilan',
          hint: 'Ketuk dua kali atau geser ke atas untuk ${widget.label.toLowerCase()} panggilan',
          onTap: widget.disabled
              ? null
              : () {
                  if (!_hasTriggered) {
                    setState(() => _hasTriggered = true);
                    HapticService.trigger(MekaarHapticIntent.warning);
                    widget.onTrigger();
                  }
                },
          child: GestureDetector(
            onVerticalDragUpdate: _onVerticalDragUpdate,
            onVerticalDragEnd: _onVerticalDragEnd,
            onVerticalDragCancel: _onVerticalDragCancel,
            child: AnimatedContainer(
              duration: MekaarMotion.fast,
              curve: MekaarMotion.standard,
              transform: Matrix4.translationValues(0, _dragOffsetY, 0),
              child: Container(
                width: 76,
                height: 76,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: widget.color,
                  boxShadow: [
                    BoxShadow(
                      color: widget.color.withValues(alpha: 0.4),
                      blurRadius: 16,
                      spreadRadius: 2,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Transform.rotate(
                  angle: widget.iconRotationRadians,
                  child: Icon(
                    widget.icon,
                    color: widget.iconColor ?? Colors.white,
                    size: 34,
                  ),
                ),
              ),
            ),
          ),
        ),

        const SizedBox(height: 12),
        Text(
          widget.label,
          style: const TextStyle(
            color: Colors.white70,
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
        ),
      ],
    );
  }
}
