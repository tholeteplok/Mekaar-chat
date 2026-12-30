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
import '../../../core/widgets/avatar.dart';
import '../../../core/widgets/mekaar_bottom_sheet.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/repositories/call_repository.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../../../data/services/video_playback_lifecycle_service.dart';
import '../../../data/services/wakelock_service.dart';
import '../../../data/services/webrtc_signaling_service.dart';
import '../../auth/providers/auth_provider.dart' hide AuthState;
import '../../auth/providers/auto_lock_provider.dart';
import '../providers/call_state_provider.dart';
import '../providers/chat_provider.dart';
import '../utils/call_display_identity_resolver.dart';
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
  final int callerSlot;

  const IncomingCallScreen({
    super.key,
    required this.callId,
    required this.roomId,
    required this.callerId,
    required this.callerName,
    this.callerAvatarUrl,
    required this.callType,
    this.isVaultLocked = false,
    this.callerSlot = 1,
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

  bool get _effectiveVaultLocked =>
      widget.isVaultLocked && !_isVaultUnlockedLocally;

  @override
  void initState() {
    super.initState();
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
      unawaited(WakelockService.enable());
    } catch (_) {}
    _watchAuthStateForDeviceRevocation();
    _watchCallCancelledByCaller();
    _broadcastDeviceRinging();
    _markCallRingingInDb();
    TurnCredentialsService.prewarm();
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
    if (!mounted || _isResponding) return;
    _isResponding = true;
    NotificationService.cancelIncomingCallNotification(callId: widget.callId);
    await _releaseSignalingChannel();
    if (mounted) {
      Navigator.of(context).maybePop();
    }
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
                  if (mounted) {
                    Navigator.of(context).pop();
                  }
                } else {
                  _callEndedWhileUnlocking = true;
                }
              }
            },
          )
          .subscribe();
    } catch (_) {}
  }

  Future<void> _acceptCall() async {
    if (_isResponding) return;

    final preAcceptResolved = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.incoming,
      rawDisplayName: widget.callerName,
      rawAvatarUrl: widget.callerAvatarUrl,
      isGuestOrDecoy: ref.read(authProvider).isGuestActive,
      isAppLocked: false,
      isVaultStatusKnown: true,
      isRoomOrPeerVaulted: _effectiveVaultLocked,
      isVaultUnlockedForMaster: !_effectiveVaultLocked,
    );
    if (preAcceptResolved.shouldBlockGuestVaultCall) {
      MekaarSnackbar.info(
        context,
        'Panggilan tidak tersedia pada sesi ini.',
      );
      _declineCall();
      return;
    }

    // Jika kontak panggilan berada di vault dan sedang terkunci, minta PIN terlebih dahulu
    if (_effectiveVaultLocked) {
      _isUnlockingVault = true;
      try {
        ref.read(incomingCallPresentationGuardProvider).setUnlockingVault(true);
      } catch (_) {}
      try {
        ref.read(autoLockControllerProvider).setIncomingCallVaultUnlocking(true);
      } catch (_) {}

      bool unlocked = false;
      try {
        unlocked = await PrivateVaultDialogs.verifyVaultAccessWithPin(
          context,
          ref,
        );
      } finally {
        _isUnlockingVault = false;
        try {
          ref.read(incomingCallPresentationGuardProvider).setUnlockingVault(false);
        } catch (_) {}
        try {
          ref.read(autoLockControllerProvider).setIncomingCallVaultUnlocking(false);
        } catch (_) {}
      }

      if (!mounted) return;
      if (!unlocked) {
        bool shouldDeferLock = false;
        try {
          shouldDeferLock =
              ref.read(autoLockControllerProvider).consumeDeferredLockRequest();
        } catch (_) {}
        if (_callEndedWhileUnlocking) {
          NotificationService.cancelIncomingCallNotification(
            callId: widget.callId,
          );
          MekaarSnackbar.info(
            context,
            'Panggilan telah berakhir saat Anda membuka kunci.',
          );
          Navigator.of(context).pop();
        }
        if (shouldDeferLock && mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            try {
              ref.read(autoLockControllerProvider).lockApplication(ref);
            } catch (_) {}
          });
        }
        return; // Pengguna membatalkan atau PIN salah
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

      if (!mounted) return;
      if (isCallTerminalAfterVaultUnlock(
        endedWhileUnlocking: _callEndedWhileUnlocking,
        latestDbStatus: latestStatus,
      )) {
        bool shouldDeferLock = false;
        try {
          shouldDeferLock =
              ref.read(autoLockControllerProvider).consumeDeferredLockRequest();
        } catch (_) {}
        unawaited(
          NotificationService.cancelIncomingCallNotification(
            callId: widget.callId,
          ),
        );
        MekaarSnackbar.info(
          context,
          'Panggilan telah berakhir saat Anda membuka kunci.',
        );
        Navigator.of(context).pop();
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

    setState(() => _isResponding = true);
    HapticService.trigger(MekaarHapticIntent.success);

    // Set active call ID in Riverpod so collision guard protects ongoing call
    ref.read(activeCallIdProvider.notifier).state = widget.callId;

    bool markedAnswered = false;
    Object? lastError;
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        await ref
            .read(callRepositoryProvider)
            .updateCallStatus(widget.callId, 'answered');
        markedAnswered = true;
        break;
      } catch (e) {
        lastError = e;
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
        }
      }
    }

    if (!markedAnswered) {
      debugPrint('[CALL_ACCEPT] Gagal memperbarui status answered: $lastError');
      ref.read(activeCallIdProvider.notifier).state = null;
      if (mounted) {
        setState(() => _isResponding = false);
        MekaarSnackbar.error(
          context,
          'Gagal menerima panggilan. Periksa koneksi Anda.',
        );
      }
      return;
    }
    unawaited(NotificationService.cancelIncomingCallNotification(callId: widget.callId));
    await _releaseSignalingChannel();

    if (!mounted) return;
    final myUserId = ref.read(authProvider).user?.id ?? '';

    final resolvedAfterUnlock = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: widget.callerName,
      rawAvatarUrl: widget.callerAvatarUrl,
      isGuestOrDecoy: ref.read(authProvider).isGuestActive,
      isAppLocked: false,
      isVaultStatusKnown: true,
      isRoomOrPeerVaulted: _effectiveVaultLocked,
      isVaultUnlockedForMaster: !_effectiveVaultLocked,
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
        'isVaultMasked': resolvedAfterUnlock.isMasked,
      },
    );
  }

  void _declineCall() {
    if (_isResponding) return;
    setState(() => _isResponding = true);
    HapticService.trigger(MekaarHapticIntent.destructive);

    final activeId = ref.read(activeCallIdProvider);
    if (activeId == null || activeId == widget.callId) {
      ref.read(activeCallIdProvider.notifier).state = null;
    }

    // Fire & forget background update
    unawaited(ref.read(callRepositoryProvider).updateCallStatus(widget.callId, 'declined'));
    unawaited(NotificationService.cancelIncomingCallNotification(callId: widget.callId));

    if (mounted) {
      Navigator.of(context).pop();
    }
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
    NotificationService.cancelIncomingCallNotification();
    try {
      ref.read(incomingCallPresentationGuardProvider).release(widget.callId);
      if (_isUnlockingVault) {
        ref.read(incomingCallPresentationGuardProvider).setUnlockingVault(false);
        ref.read(autoLockControllerProvider).setIncomingCallVaultUnlocking(false);
      }
    } catch (_) {}
    unawaited(WakelockService.disable());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isVideo = widget.callType == 'video';

    return Scaffold(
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
                          if (_effectiveVaultLocked)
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
                              initial: widget.callerName.isNotEmpty
                                  ? widget.callerName[0].toUpperCase()
                                  : 'U',
                              imageUrl: widget.callerAvatarUrl,
                              size: isCompact ? 68 : 110,
                            ),
                          SizedBox(height: isCompact ? 12 : 24),
                          Text(
                            _effectiveVaultLocked
                                ? 'Panggilan Masuk'
                                : widget.callerName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: isCompact ? 20 : 26,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                            ),
                          ),
                          if (_effectiveVaultLocked) ...[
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

                      if (!_effectiveVaultLocked)
                        Padding(
                          padding: const EdgeInsets.only(top: 12, bottom: 4),
                          child: Semantics(
                            label: 'Tolak panggilan dengan pesan cepat',
                            button: true,
                            excludeSemantics: true,
                            onTap: _isResponding
                                ? null
                                : _showDeclineWithMessageSheet,
                            child: Tooltip(
                              message: 'Tolak dengan pesan',
                              excludeFromSemantics: true,
                              child: TextButton.icon(
                                onPressed: _isResponding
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
                              disabled: _isResponding,
                            ),

                            // Slider Terima (Geser ke atas)
                            _SlideUpCallButton(
                              label: 'Terima',
                              icon: SolarIconsBold.phone,
                              color: MekaarColors.safeTeal,
                              iconColor: MekaarColors.textOnTeal,
                              onTrigger: _acceptCall,
                              disabled: _isResponding,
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

  const _SlideUpCallButton({
    required this.label,
    required this.icon,
    this.iconRotationRadians = 0.0,
    required this.color,
    this.iconColor,
    required this.onTrigger,
    required this.disabled,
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
    if (oldWidget.disabled && !widget.disabled) {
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
                    _hasTriggered = true;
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
