import 'dart:async';
import 'dart:ui';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/constants/colors.dart';
import '../../../core/constants/dimensions.dart';
import '../../../core/constants/motion.dart';
import '../../../core/constants/typography.dart';
import '../../../core/navigation/app_navigator.dart';
import '../../../core/routes/app_routes.dart';
import '../../../core/services/haptic_service.dart';
import '../../../core/services/opt_in_diagnostics_service.dart';
import '../../../core/utils/call_e2ee_helper.dart';
import '../../../core/utils/permissions.dart';
import '../../../data/services/e2ee_key_trust_service.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../utils/call_auth_controller.dart';
import '../utils/call_display_identity_resolver.dart';
import '../utils/call_ownership_coordinator.dart';
import '../../../core/widgets/animations.dart';
import '../../../core/widgets/call_audio_output_sheet.dart';
import '../../../core/widgets/screen_protection_widgets.dart';
import '../../../core/widgets/mekaar_snackbar.dart';
import '../../../data/repositories/call_repository.dart';
import '../../../data/repositories/contact_repository.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/push_notification_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../../core/constants/webrtc_config.dart';
import '../../../data/services/turn_credentials_service.dart';
import '../../../data/services/webrtc_signaling_service.dart';
import '../../../data/services/wakelock_service.dart';
import '../../settings/providers/privacy_provider.dart';
import '../../auth/providers/auto_lock_provider.dart';
import '../providers/screen_protection_provider.dart';
import '../providers/call_state_provider.dart';
import '../providers/private_vault_provider.dart';
import '../providers/chat_provider.dart';
import '../utils/call_sender_quality_controller.dart';
import '../utils/call_connection_quality_evaluator.dart';
import '../utils/call_receiver_quality_advisor.dart';
import '../utils/call_ice_recovery_policy.dart';
import '../utils/call_diagnostics_collector.dart';
import '../utils/call_audio_output_helper.dart';
import '../widgets/call_e2ee_badge.dart';
import '../../auth/providers/auth_provider.dart' hide AuthState;
import '../../../core/widgets/avatar.dart';
import '../../../core/constants/icons.dart';

/// Menentukan apakah konektivitas aktif termasuk Wi-Fi atau Ethernet
/// untuk pemilihan plafon awal kualitas video.
bool isWifiOrEthernetConnectivity(List<ConnectivityResult> results) =>
    results.contains(ConnectivityResult.wifi) ||
    results.contains(ConnectivityResult.ethernet);

/// Menentukan apakah konektivitas aktif merupakan jaringan seluler murni.
bool isCellularConnectivity(List<ConnectivityResult> results) =>
    results.contains(ConnectivityResult.mobile) &&
    !isWifiOrEthernetConnectivity(results);

/// Memformat durasi panggilan dalam detik menjadi `MM:SS` (konsisten dengan tampilan lama).
String formatCallDurationClock(int totalSeconds) {
  final safe = totalSeconds < 0 ? 0 : totalSeconds;
  final m = (safe ~/ 60).toString().padLeft(2, '0');
  final s = (safe % 60).toString().padLeft(2, '0');
  return '$m:$s';
}

/// Menentukan visibilitas kontrol panggilan sambil menghormati mode
/// pembaca layar ([accessibleNavigation]) agar kontrol tidak terkunci.
bool resolveCallControlsVisibility({
  required bool canHideControls,
  required bool controlsVisible,
  required bool accessibleNavigation,
}) {
  return !canHideControls || controlsVisible || accessibleNavigation;
}

/// Menentukan kebijakan layar & sensor proximity selama panggilan (Temuan #28 & #31).
/// - Panggilan tidak aktif atau diminimalkan (PiP): lepas proximity & keep-screen-on.
/// - Panggilan video (rute apa pun termasuk earpiece): nonaktifkan proximity, aktifkan keep-screen-on.
/// - Panggilan suara rute `earpiece`: aktifkan proximity, lepas keep-screen-on.
/// - Panggilan suara rute lain (speaker/bluetooth/wired-headset): nonaktifkan proximity, aktifkan keep-screen-on.
({bool enableProximity, bool keepScreenOn}) resolveCallScreenWakePolicy({
  required bool isCallActive,
  required bool isMinimized,
  required bool isVideoCall,
  required String audioOutputKind,
}) {
  if (!isCallActive || isMinimized) {
    return (enableProximity: false, keepScreenOn: false);
  }
  if (isVideoCall) {
    return (enableProximity: false, keepScreenOn: true);
  }
  if (audioOutputKind == audioOutputEarpiece) {
    return (enableProximity: true, keepScreenOn: false);
  }
  return (enableProximity: false, keepScreenOn: true);
}

/// Menentukan apakah pratinjau kamera lokal perlu dicerminkan horizontal.
/// Hanya kamera depan (selfie) yang dicerminkan; kamera belakang harus natural (`false`).
bool shouldMirrorLocalCameraPreview({required bool isFrontCamera}) =>
    isFrontCamera;

/// Menentukan status kesiapan kontrol media (`_mediaReady`) saat state ICE/PeerConnection berubah.
/// - `failed` / `closed` (terminal) menonaktifkan kontrol.
/// - `disconnected` (transien jaringan) mempertahankan kontrol karena track lokal tetap aktif.
/// - `connected` memulihkan kontrol bila stream lokal masih ada dan panggilan belum diakhiri.
bool resolveCallMediaReadyOnStateChange({
  required String state,
  required bool currentMediaReady,
  required bool hasLocalStream,
  required bool isEnding,
}) {
  if (isEnding) return false;
  final normalized = state.toLowerCase();
  if (normalized == 'failed' || normalized == 'closed') {
    return false;
  }
  if (normalized == 'connected') {
    return hasLocalStream ? true : currentMediaReady;
  }
  return currentMediaReady;
}

/// Memetakan state internal WebRTC/signaling ke label status Bahasa Indonesia.
/// Memisahkan `'disconnected'` (gangguan jaringan sementara / menyambung ulang)
/// dari `'failed'` / `'closed'` (terminal terputus) (Celah #2).
String localizedCallStatusLabel(String state) {
  switch (state.toLowerCase()) {
    case 'preparing':
      return 'Menyiapkan...';
    case 'connecting':
      return 'Menghubungkan...';
    case 'calling':
      return 'Memanggil...';
    case 'ringing':
      return 'Berdering...';
    case 'connected':
      return 'Terhubung';
    case 'disconnected':
    case 'reconnecting':
      return 'Menyambung kembali...';
    case 'failed':
    case 'closed':
      return 'Koneksi terputus';
    case 'ended':
      return 'Panggilan berakhir';
    default:
      return state.isEmpty ? 'Menghubungkan...' : state;
  }
}

/// `true` hanya untuk state galat terminal (`failed` / `closed`), bukan transien `disconnected`.
@visibleForTesting
({bool shouldSubmit, String failureStage})
resolveCallDiagnosticSubmissionDecision({
  required bool wasConnected,
  required bool isNormalPreConnectCancelOrDecline,
  required String recordedFailureStage,
}) {
  if (wasConnected) {
    return (shouldSubmit: true, failureStage: 'none');
  }
  if (isNormalPreConnectCancelOrDecline && recordedFailureStage == 'none') {
    return (shouldSubmit: false, failureStage: 'none');
  }
  return (
    shouldSubmit: true,
    failureStage:
        recordedFailureStage == 'none' ? 'other' : recordedFailureStage,
  );
}

bool isCallStatusErrorState(String state) {
  final normalized = state.toLowerCase();
  return normalized == 'failed' || normalized == 'closed';
}

/// `true` saat koneksi mengalami gangguan sementara dan mencoba menyambung ulang.
bool isCallStatusReconnectingState(String state) {
  final normalized = state.toLowerCase();
  return normalized == 'disconnected' || normalized == 'reconnecting';
}

/// Menentukan status video lokal yang dikirim ke lawan bicara melalui `media_state`.
CallVideoMediaState resolveLocalVideoMediaState({
  required bool isVideoCall,
  required bool isVideoOn,
  required bool isAppInBackground,
  required bool isVideoPausedByWeakSignal,
}) {
  if (!isVideoCall) return CallVideoMediaState.active;
  if (!isVideoOn || isAppInBackground) return CallVideoMediaState.cameraOff;
  if (isVideoPausedByWeakSignal) return CallVideoMediaState.pausedWeakSignal;
  return CallVideoMediaState.active;
}

/// Polling statistik inbound tetap berjalan selama panggilan video terhubung
/// meskipun kamera lokal sedang dimatikan pengguna.
bool shouldRunInboundVideoStatsPolling({
  required bool isVideoCall,
  required bool isConnected,
  required bool isEnding,
  required bool isDisposed,
}) => isVideoCall && isConnected && !isEnding && !isDisposed;

/// Polling adaptasi outbound hanya berjalan saat kamera lokal aktif di foreground.
bool shouldRunOutboundVideoStatsPolling({
  required bool isVideoCall,
  required bool isConnected,
  required bool isVideoOn,
  required bool isAppInBackground,
  required bool isEnding,
  required bool isDisposed,
}) =>
    isVideoCall &&
    isConnected &&
    isVideoOn &&
    !isAppInBackground &&
    !isEnding &&
    !isDisposed;

/// Pengelola penempelan stream remote untuk [CallScreen] (Temuan #16).
/// Menyimpan stream tertunda saat renderer belum siap dan menempelkan ulang
/// saat panggilan mencapai status `connected`.
class CallRemoteStreamAttachment {
  MediaStream? pendingRemoteStream;

  bool handleRemoteStream(
    MediaStream stream, {
    required bool canAttach,
    required void Function(MediaStream) attach,
  }) {
    if (stream.getAudioTracks().isEmpty && stream.getVideoTracks().isEmpty) {
      return false;
    }
    if (!canAttach) {
      pendingRemoteStream = stream;
      return false;
    }
    pendingRemoteStream = null;
    attach(stream);
    return true;
  }

  bool flushPendingIfReady({
    required bool canAttach,
    required void Function(MediaStream) attach,
  }) {
    final stream = pendingRemoteStream;
    if (!canAttach || stream == null) {
      return false;
    }
    pendingRemoteStream = null;
    attach(stream);
    return true;
  }

  bool reattachOnConnected({
    required bool isVideoCall,
    required bool remoteRendererInitialized,
    required MediaStream? signalingRemoteStream,
    required void Function(MediaStream) attach,
    void Function(String message)? log,
  }) {
    if (!isVideoCall || !remoteRendererInitialized) {
      return false;
    }
    final stream = pendingRemoteStream ?? signalingRemoteStream;
    if (stream == null) {
      return false;
    }
    if (stream.getVideoTracks().isEmpty) {
      (log ?? debugPrint)(
        '[CALL_CONNECT] Penempelan ulang renderer remote ditunda: belum ada trek video pada stream.',
      );
      return false;
    }
    pendingRemoteStream = null;
    attach(stream);
    return true;
  }

  void clear() {
    pendingRemoteStream = null;
  }
}

class CallScreen extends ConsumerStatefulWidget {
  final String? callId;
  final String roomId;
  final String chatName;
  final String callerId;
  final String receiverId;
  final bool isCaller;
  final String callType;
  final bool isMinimized;
  final bool hideMiniOverlay;
  final String? ownerId;
  final bool? isVaultStatusKnown;
  final bool? isRoomOrPeerVaulted;
  final bool? isVaultUnlockedForMaster;
  final bool isVaultMasked;
  final bool seenIncomingAuthEnvelope;
  final VoidCallback? onMinimize;
  final VoidCallback? onMaximize;
  final VoidCallback? onCallClosed;

  const CallScreen({
    super.key,
    this.callId,
    required this.roomId,
    required this.chatName,
    required this.callerId,
    required this.receiverId,
    required this.isCaller,
    required this.callType,
    this.isMinimized = false,
    this.hideMiniOverlay = false,
    this.ownerId,
    this.isVaultStatusKnown = false,
    this.isRoomOrPeerVaulted,
    this.isVaultUnlockedForMaster,
    this.isVaultMasked = true,
    this.seenIncomingAuthEnvelope = false,
    this.onMinimize,
    this.onMaximize,
    this.onCallClosed,
  });

  @override
  ConsumerState<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends ConsumerState<CallScreen>
    with WidgetsBindingObserver {
  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();

  WebRtcSignalingService? _signaling;
  final CallRemoteStreamAttachment _remoteStreamAttachment =
      CallRemoteStreamAttachment();
  bool _localRendererInitialized = false;
  bool _remoteRendererInitialized = false;
  bool _mediaReady = false;
  bool _isMuted = false;
  String _activeAudioOutputKind = audioOutputEarpiece;
  String _activeAudioOutputLabel = 'Earpiece';
  bool _hasUserManuallySelectedAudioOutput = false;
  DateTime? _audioStartupGraceUntil;
  Timer? _deviceChangeDebounceTimer;
  bool _isVideoOn = false;
  bool _isEnding = false;
  bool _isCleanedUp = false;
  bool _isDisposed = false;
  bool _allowPop = false;
  bool _hasPopped = false;
  bool _statusIsError = false;
  bool _isReconnecting = false;
  bool _remoteMicMuted = false;
  bool _isWeakConnection = false;
  bool _isVideoPausedByWeakSignal = false;
  CallVideoMediaState _remoteVideoState = CallVideoMediaState.active;
  bool _isAppInBackground = false;
  bool _isCurrentNetworkCellularOrUnknown = true;
  bool _isCurrentNetworkCellular = false;
  bool _isCallDataSaverActive = false;
  bool _showDataSaverSuggestion = false;
  bool _hasRecordedDegradationPreference = false;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  StreamSubscription<AuthState>? _authSub;
  Timer? _statsPollTimer;
  int _statsPollGeneration = 0;
  final CallConnectionQualityEvaluator _qualityEvaluator =
      CallConnectionQualityEvaluator();
  final CallReceiverQualityAdvisor _receiverQualityAdvisor =
      CallReceiverQualityAdvisor();
  final CallDataSaverSuggestionTracker _dataSaverSuggestionTracker =
      CallDataSaverSuggestionTracker();
  final CallMediaStallDetector _mediaStallDetector = CallMediaStallDetector();
  final CallSenderQualityController _senderQualityController =
      CallSenderQualityController();
  final CallDiagnosticsCollector _diagnosticsCollector =
      CallDiagnosticsCollector();
  bool _hasSubmittedCallDiagnostic = false;
  String _diagnosticFailureStage = 'none';
  bool _isNormalPreConnectCancelOrDecline = false;
  bool _controlsVisible = true;
  Offset? _selfViewOffset;
  bool _isDraggingSelfView = false;
  String? _dtlsCombinedFingerprint;
  String _callStatus = 'Menyiapkan...';

  bool get _canHideControls =>
      _isVideoCall &&
      _hasRemoteVideoTrack &&
      !_isReconnecting &&
      !_statusIsError &&
      !_isEnding;

  bool _controlsVisibleFor(BuildContext context) => resolveCallControlsVisibility(
        canHideControls: _canHideControls,
        controlsVisible: _controlsVisible,
        accessibleNavigation: MediaQuery.accessibleNavigationOf(context),
      );

  void _toggleControlsVisibility() {
    if (_canHideControls) {
      setState(() => _controlsVisible = !_controlsVisible);
    }
  }
  String? _myUserId;
  String? _avatarUrl;
  String? _avatarFetchAttemptedPeerId;
  bool _isLoadingAvatar = false;
  bool _isTogglingVideo = false;
  bool _isTogglingAudio = false;
  int _videoToggleGeneration = 0;
  int _audioToggleGeneration = 0;
  bool? _lastSyncedOngoingMasked;
  String? _lastSyncedOngoingName;
  String? _currentCallId;
  String? _effectiveOwnerToken;
  CallRepository? _cachedCallRepo;
  ActiveCallIdController? _cachedActiveCallNotifier;
  ActiveCallOverlayController? _cachedOverlayController;
  RealtimeChannel? _statusChannel;
  Timer? _callTimeoutTimer;
  Timer? _callingHandshakeTimer;
  Timer? _statusPollingTimer;
  Timer? _durationTimer;
  final ValueNotifier<int> _callDurationSeconds = ValueNotifier<int>(0);
  DateTime? _connectedAt;
  bool _isFrontCamera = true;
  bool _isSwitchingCamera = false;

  bool get _isConnected =>
      _connectedAt != null ||
      _callStatus == 'Terhubung' ||
      _callStatus == 'Tersambung';

  String get _displayCallStatus =>
      _connectedAt != null ? 'Terhubung' : _callStatus;

  bool get _isVideoCall => widget.callType == 'video';

  void _dismissKeyboard() {
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      unawaited(
        SystemChannels.textInput
            .invokeMethod<void>('TextInput.hide')
            .then<void>((_) {}, onError: (_) {}),
      );
    } catch (_) {}
  }

  void _invalidateRoomCallHistory() {
    if (widget.roomId.isEmpty) return;
    try {
      ref.invalidate(chatCallsProvider(widget.roomId));
      unawaited(ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false));
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (!widget.isMinimized) {
      _dismissKeyboard();
    }
    _myUserId = ref.read(authProvider).user?.id;
    try {
      _cachedCallRepo = ref.read(callRepositoryProvider);
    } catch (_) {}
    try {
      _cachedActiveCallNotifier = ref.read(activeCallIdProvider.notifier);
    } catch (_) {}
    try {
      _cachedOverlayController = ref.read(activeCallOverlayProvider.notifier);
    } catch (_) {}
    _currentCallId = widget.callId;
    _effectiveOwnerToken = widget.ownerId ??
        CallOwnershipCoordinator.instance.activeToken?.ownerId ??
        'call_ui_${identityHashCode(this)}';
    _isVideoOn = _isVideoCall;
    _activeAudioOutputKind =
        _isVideoCall ? audioOutputSpeaker : audioOutputEarpiece;
    _activeAudioOutputLabel = defaultAudioOutputLabel(_activeAudioOutputKind);

    // Register active call ID in Riverpod (ber-token, tanpa fallback roomId)
    final initialId = _currentCallId;
    final ownerToken = _effectiveOwnerToken!;
    if (initialId != null && initialId.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ref.read(activeCallIdProvider.notifier).setForOwner(
                ownerId: ownerToken,
                callId: initialId,
              );
        }
      });
    }
    ActiveCallHangupCoordinator.instance.registerHangupHandler(
      _hangupBeforeSignOut,
      ownerToken: ownerToken,
    );

    _refreshCallVaultedCache();
    _loadAvatarIfSafe();
    _watchAuthStateForDeviceRevocation();
    _initializeCall();
    _syncScreenAndProximityPolicy();
  }

  CallAuthSessionCoordinator? _authCoordinator;
  bool _isRelayOnlySession = false;
  int? _activeTurnExpiresAtEpoch;
  Future<bool> _refreshTurnConfigurationForRestart(
    RTCPeerConnection connection,
  ) async {
    if (!TurnCredentialsService.isEpochStale(_activeTurnExpiresAtEpoch)) {
      return true;
    }
    final freshTurn = await TurnCredentialsService.fetchIceServerEntry(
      forceRefresh: true,
      timeout: Duration(seconds: _isRelayOnlySession ? 6 : 3),
    );
    if (freshTurn == null) {
      return !_isRelayOnlySession;
    }
    final freshConfig = WebRtcConfig.buildIceConfiguration(
      relayOnly: _isRelayOnlySession,
      dynamicTurn: freshTurn,
      includeCachedDynamic: false,
    );
    try {
      await connection.setConfiguration(freshConfig);
      _activeTurnExpiresAtEpoch = TurnCredentialsService.cachedExpiresAtEpoch;
      return true;
    } catch (_) {
      return !_isRelayOnlySession;
    }
  }

  String? _lookupUnlockedPeerDisplayName() {
    final cleanWidgetName = widget.chatName.trim();
    if (cleanWidgetName.isNotEmpty &&
        cleanWidgetName != CallDisplayIdentityResolver.genericCallTitle &&
        cleanWidgetName != CallDisplayIdentityResolver.genericIncomingTitle) {
      return cleanWidgetName;
    }
    final otherId = widget.isCaller ? widget.receiverId : widget.callerId;
    try {
      final rooms = ref.read(chatRoomsProvider).valueOrNull;
      if (rooms != null) {
        for (final r in rooms) {
          if (r['id'] == widget.roomId) {
            final name = (r['name'] as String?)?.trim();
            if (name != null && name.isNotEmpty) return name;
          }
        }
      }
      final contacts = ref.read(userContactsProvider).valueOrNull;
      if (contacts != null && otherId.isNotEmpty) {
        for (final c in contacts) {
          if (c.contactUserId == otherId) {
            final display = c.displayName?.trim() ?? '';
            final user = c.username.trim();
            if (display.isNotEmpty) return display;
            if (user.isNotEmpty) return user;
          }
        }
      }
    } catch (_) {}
    return cleanWidgetName.isNotEmpty ? cleanWidgetName : null;
  }

  ResolvedCallDisplayIdentity _resolveDisplayIdentity() {
    // W2e fail-closed: kegagalan membaca status Guest/app-lock dianggap terbatas.
    bool isGuest = true;
    bool isLocked = true;
    try {
      isGuest = ref.read(authProvider).isGuestActive;
    } catch (_) {
      isGuest = true;
    }
    try {
      isLocked = ref.read(autoLockControllerProvider).isLockScreenActive;
    } catch (_) {
      isLocked = true;
    }

    final otherUserId = widget.isCaller ? widget.receiverId : widget.callerId;
    final liveTri = VaultIsolationHelper.evaluateCallVaultTriState(
      ref,
      roomId: widget.roomId,
      otherUserId: otherUserId,
    );

    // W2e: live `unknown` selalu mengalahkan snapshot `known` dari rute.
    final bool effectiveKnown = liveTri.isKnown;
    final bool effectiveVaulted = liveTri.isKnown ? liveTri.isVaulted : true;
    final bool effectiveUnlocked =
        liveTri.isKnown && !isLocked && !isGuest && liveTri.isUnlockedForMaster;

    final mustMaskNow = !effectiveKnown ||
        isLocked ||
        (effectiveVaulted && (isGuest || !effectiveUnlocked));
    final safeRawName =
        mustMaskNow ? null : _lookupUnlockedPeerDisplayName();
    final safeRawAvatar = mustMaskNow ? null : _avatarUrl;

    return CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.inCall,
      rawDisplayName: safeRawName,
      rawAvatarUrl: safeRawAvatar,
      isGuestOrDecoy: isGuest,
      isAppLocked: isLocked,
      isVaultStatusKnown: effectiveKnown,
      isRoomOrPeerVaulted: effectiveVaulted,
      isVaultUnlockedForMaster: effectiveUnlocked,
    );
  }

  void _syncOngoingNotificationIdentityIfChanged(
    ResolvedCallDisplayIdentity identity,
  ) {
    if (_isDisposed || _isEnding) return;
    final callId = _currentCallId ?? widget.callId ?? '';
    if (callId.isEmpty && _connectedAt == null) return;
    if (_lastSyncedOngoingMasked == identity.isMasked &&
        _lastSyncedOngoingName == identity.displayName) {
      return;
    }
    final wasMasked = _lastSyncedOngoingMasked;
    _lastSyncedOngoingMasked = identity.isMasked;
    _lastSyncedOngoingName = identity.displayName;
    final otherUserId = widget.isCaller ? widget.receiverId : widget.callerId;
    unawaited(
      PushNotificationService.updateOngoingCallNotification(
        callId: callId,
        roomId: widget.roomId,
        callerName: identity.isMasked
            ? CallDisplayIdentityResolver.genericCallTitle
            : identity.displayName,
        callType: widget.callType,
        connectedAtEpochMs: _connectedAt?.millisecondsSinceEpoch ?? 0,
        peerId: otherUserId,
        isVaulted: identity.isMasked,
        vaultExplicitlyUnlocked: (wasMasked == true) && !identity.isMasked,
        ownerToken: _effectiveOwnerToken,
      ),
    );
  }

  void _loadAvatarIfSafe() {
    if (!_resolveDisplayIdentity().canFetchAvatar) {
      _avatarFetchAttemptedPeerId = null;
      if (_avatarUrl != null && mounted) {
        setState(() => _avatarUrl = null);
      }
      return;
    }
    final otherId = widget.isCaller ? widget.receiverId : widget.callerId;
    if (_avatarUrl != null ||
        _isLoadingAvatar ||
        _avatarFetchAttemptedPeerId == otherId) {
      return;
    }
    unawaited(_loadAvatar());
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

  /// Menutup overlay panggilan secara bersih bila sesi dicabut/logout di tengah panggilan.
  void _watchAuthStateForDeviceRevocation() {
    if (!SupabaseService.isInitialized) return;
    try {
      _authSub = SupabaseService().client.auth.onAuthStateChange.listen((data) {
        if (data.event == AuthChangeEvent.signedOut || data.session == null) {
          _handleAuthSignedOut();
        }
      });
    } catch (_) {}
  }

  Future<void> _hangupBeforeSignOut() async {
    await _runUnifiedTerminal(
      statusLabel: 'Mengakhiri panggilan...',
      sendRemoteHangup: true,
      dbStatusIfNotConnected: widget.isCaller ? 'missed' : 'failed',
      skipDbWrite: false,
      endAsConnectedIfStarted: true,
    );
  }

  void _handleAuthSignedOut() {
    unawaited(
      _runUnifiedTerminal(
        statusLabel: 'Panggilan berakhir',
        sendRemoteHangup: false,
        skipDbWrite: true,
      ).catchError((_) {}),
    );
  }

  /// Satu jalur terminal idempoten untuk seluruh sebab akhir panggilan.
  Future<void> _runUnifiedTerminal({
    required String statusLabel,
    required bool sendRemoteHangup,
    String? dbStatusIfNotConnected,
    required bool skipDbWrite,
    bool endAsConnectedIfStarted = false,
  }) async {
    final ownerToken = _effectiveOwnerToken;
    final callId = _currentCallId ?? widget.callId;
    await CallTerminalCoordinator.instance.runOnce(
      ownerId: ownerToken,
      callId: callId,
      action: () async {
        if (_isEnding && _isCleanedUp) return;
        _isEnding = true;
        _callingHandshakeTimer?.cancel();
        _callTimeoutTimer?.cancel();
        _statusPollingTimer?.cancel();
        _durationTimer?.cancel();
        _stopStatsPolling();

        final signaling = _signaling;
        final userId = _myUserId;
        if (sendRemoteHangup &&
            signaling != null &&
            userId != null &&
            userId.isNotEmpty) {
          signaling.onHangup = null;
          try {
            await signaling
                .sendHangupSignalBestEffort(userId)
                .timeout(const Duration(milliseconds: 500));
          } catch (_) {}
        }

        Object? dbError;
        if (!skipDbWrite && callId != null && callId.isNotEmpty) {
          try {
            final CallRepository repo =
                _cachedCallRepo ?? ref.read(callRepositoryProvider);
            if (endAsConnectedIfStarted &&
                (_connectedAt != null || _isConnected)) {
              await repo.endCall(callId, startedAt: _connectedAt);
            } else if (dbStatusIfNotConnected != null &&
                dbStatusIfNotConnected.isNotEmpty) {
              await repo.updateCallStatus(callId, dbStatusIfNotConnected);
            }
          } catch (e) {
            dbError = e;
            debugPrint(
              '[CALL_TERMINAL] Gagal menulis status terminal DB: ${e.runtimeType}',
            );
          }
        } else if (!skipDbWrite &&
            widget.isCaller &&
            (callId == null || callId.isEmpty) &&
            ownerToken != null &&
            ownerToken.isNotEmpty) {
          // W7a: Terminal diminta sebelum createCall selesai; simpan intent
          // agar baris yang baru tercipta langsung diterminalkan.
          final targetStatus = dbStatusIfNotConnected ?? 'missed';
          CallTerminalCoordinator.instance.markPendingTerminalBeforeCallId(
            ownerId: ownerToken,
            reason: targetStatus,
            onCallIdBound: (boundCallId) async {
              final CallRepository repo =
                  _cachedCallRepo ?? ref.read(callRepositoryProvider);
              await repo.updateCallStatus(boundCallId, targetStatus);
            },
          );
        }

        NotificationService.cancelIncomingCallNotification(callId: callId);
        if (mounted && !_isDisposed) {
          setState(() {
            _mediaReady = false;
            _statusIsError = false;
            _callStatus = statusLabel;
          });
        }
        await _cleanUp();
        _invalidateRoomCallHistory();
        _popOnce();
        if (dbError != null) {
          throw dbError;
        }
      },
    );
  }

  void _syncScreenAndProximityPolicy({bool waitForNoProximityOnDisable = false}) {
    final ownerToken = _effectiveOwnerToken;
    final policy = resolveCallScreenWakePolicy(
      isCallActive: !_isDisposed && !_isEnding,
      isMinimized: widget.isMinimized,
      isVideoCall: _isVideoCall,
      audioOutputKind: _activeAudioOutputKind,
    );
    if (policy.enableProximity) {
      unawaited(WakelockService.disable(ownerToken: ownerToken));
      unawaited(WakelockService.enableProximityScreenOff(ownerToken: ownerToken));
      return;
    }
    unawaited(
      WakelockService.disableProximityScreenOff(
        waitForNoProximity: waitForNoProximityOnDisable,
        ownerToken: ownerToken,
      ),
    );
    if (policy.keepScreenOn) {
      unawaited(WakelockService.enable(ownerToken: ownerToken));
    } else {
      unawaited(WakelockService.disable(ownerToken: ownerToken));
    }
  }

  @override
  void didUpdateWidget(covariant CallScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isMinimized && !widget.isMinimized) {
      _dismissKeyboard();
    }
    if (oldWidget.isMinimized != widget.isMinimized) {
      _syncScreenAndProximityPolicy();
    }
  }

  void _handleStatusChange(String? newStatus) {
    if (newStatus == null || _isEnding || _isDisposed) return;
    if (newStatus == 'declined') {
      _isNormalPreConnectCancelOrDecline = true;
      _callingHandshakeTimer?.cancel();
      _callTimeoutTimer?.cancel();
      _statusPollingTimer?.cancel();
      _durationTimer?.cancel();
      _finishCall('Panggilan ditolak');
    } else if (newStatus == 'busy') {
      _isNormalPreConnectCancelOrDecline = true;
      _callingHandshakeTimer?.cancel();
      _callTimeoutTimer?.cancel();
      _statusPollingTimer?.cancel();
      _durationTimer?.cancel();
      _finishCall('Pengguna sedang dalam panggilan lain');
    } else if (newStatus == 'ended') {
      _callingHandshakeTimer?.cancel();
      _callTimeoutTimer?.cancel();
      _statusPollingTimer?.cancel();
      _durationTimer?.cancel();
      _finishCall('Panggilan berakhir');
    } else if (newStatus == 'missed') {
      _diagnosticFailureStage = 'peer_timeout';
      _callingHandshakeTimer?.cancel();
      _callTimeoutTimer?.cancel();
      _statusPollingTimer?.cancel();
      _durationTimer?.cancel();
      _finishCall('Tidak dijawab');
    } else if (newStatus == 'failed') {
      _diagnosticFailureStage = 'ice';
      _callingHandshakeTimer?.cancel();
      _callTimeoutTimer?.cancel();
      _statusPollingTimer?.cancel();
      _durationTimer?.cancel();
      _finishCall('Koneksi panggilan gagal');
    } else if (newStatus == 'calling') {
      if (widget.isCaller && mounted && !_isConnected) {
        setState(() {
          _callStatus = 'Memanggil...';
        });
      }
    } else if (newStatus == 'ringing') {
      _callingHandshakeTimer?.cancel();
      if (widget.isCaller && mounted && !_isConnected) {
        setState(() {
          _callStatus = 'Berdering...';
        });
      }
    } else if (newStatus == 'answered') {
      _callingHandshakeTimer?.cancel();
      // Reset timeout: cancel timer lama 30 detik, mulai timer koneksi ICE 25 detik
      // agar ada cukup waktu untuk negosiasi SDP + ICE gathering setelah dijawab.
      _callTimeoutTimer?.cancel();
      _startIceConnectionTimer();
      if (mounted && !_isConnected) {
        setState(() {
          _callStatus = 'Menghubungkan...';
        });
      }
      if (widget.isCaller && _myUserId != null) {
        _signaling?.createOfferIfPending(_myUserId!);
      }
    }
  }

  void _watchCallStatus() {
    final callId = _currentCallId;
    if (callId == null) return;
    final client = ref.read(supabaseServiceProvider).client;

    // 1. Realtime Postgres Changes
    _statusChannel = client
        .channel('public:calls:watch:$callId')
        .onPostgresChanges(
          event: PostgresChangeEvent.update,
          schema: 'public',
          table: 'calls',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'id',
            value: callId,
          ),
          callback: (payload) {
            final newStatus = payload.newRecord['status'] as String?;
            _handleStatusChange(newStatus);
          },
        )
        .subscribe();

    // 2. Periodic Polling Fallback (1.5 Detik) - Menjamin status pasti ter-update walau WebSocket missed
    _statusPollingTimer?.cancel();
    _statusPollingTimer = Timer.periodic(const Duration(milliseconds: 1500), (
      _,
    ) async {
      if (_isEnding || _isDisposed || _isConnected) {
        _statusPollingTimer?.cancel();
        return;
      }
      try {
        final callData = await ref.read(callRepositoryProvider).getCall(callId);
        if (callData != null) {
          final status = callData['status'] as String?;
          _handleStatusChange(status);
        }
      } catch (_) {}
    });
  }

  void _startDurationTimer() {
    _durationTimer?.cancel();
    final connectedAt = _connectedAt;
    if (connectedAt == null) return;
    _callDurationSeconds.value = DateTime.now()
        .difference(connectedAt)
        .inSeconds
        .clamp(0, 1 << 30);
    _durationTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final activeConnectedAt = _connectedAt;
      if (!mounted ||
          _isEnding ||
          _isDisposed ||
          activeConnectedAt == null) {
        _durationTimer?.cancel();
        return;
      }
      _callDurationSeconds.value = DateTime.now()
          .difference(activeConnectedAt)
          .inSeconds
          .clamp(0, 1 << 30);
    });
  }

  void _sendCurrentMediaState() {
    final userId = _myUserId;
    if (userId == null || userId.isEmpty) return;
    final videoState = _isVideoCall
        ? resolveLocalVideoMediaState(
            isVideoCall: _isVideoCall,
            isVideoOn: _isVideoOn,
            isAppInBackground: _isAppInBackground,
            isVideoPausedByWeakSignal: _isVideoPausedByWeakSignal,
          )
        : null;
    unawaited(
      _signaling?.sendMediaState(
        userId,
        micMuted: _isMuted,
        videoState: videoState,
      ),
    );
  }

  void _startStatsPolling() {
    if (!shouldRunInboundVideoStatsPolling(
      isVideoCall: _isVideoCall,
      isConnected: _isConnected,
      isEnding: _isEnding,
      isDisposed: _isDisposed,
    )) {
      return;
    }
    _statsPollTimer?.cancel();
    final myGen = ++_statsPollGeneration;
    _scheduleNextStatsPoll(
      myGen,
      CallSenderQualityController.nextStatsPollInterval(
        isWeakConnection: _isWeakConnection,
        currentLevel: _senderQualityController.currentLevel,
        consecutiveBadSamples: _senderQualityController.consecutiveBadCount,
      ),
    );
  }

  void _scheduleNextStatsPoll(int myGen, Duration delay) {
    _statsPollTimer?.cancel();
    _statsPollTimer = Timer(delay, () async {
      if (!mounted ||
          !shouldRunInboundVideoStatsPolling(
            isVideoCall: _isVideoCall,
            isConnected: _isConnected,
            isEnding: _isEnding,
            isDisposed: _isDisposed,
          ) ||
          myGen != _statsPollGeneration) {
        _stopStatsPolling();
        return;
      }
      final statsGen = _diagnosticsCollector.currentGeneration;
      final reports = await _signaling?.getPeerStats();
      if (!mounted ||
          !shouldRunInboundVideoStatsPolling(
            isVideoCall: _isVideoCall,
            isConnected: _isConnected,
            isEnding: _isEnding,
            isDisposed: _isDisposed,
          ) ||
          myGen != _statsPollGeneration) {
        return;
      }

      if (reports != null && reports.isNotEmpty) {
        final sig = _signaling;
        if (sig != null) {
          _diagnosticsCollector.recordIceRestart(
            totalAttempts: sig.totalIceRestartsTriggered,
            timestamp: sig.lastIceRestartAt,
          );
          _diagnosticsCollector.ingestStats(
            reports,
            expectedGeneration: statsGen,
          );
          _diagnosticsCollector.setCodecPreference(sig.codecPreferenceSummary);
          _diagnosticsCollector.setOpusFmtp(
            local: sig.lastLocalOpusFmtp,
            remote: sig.lastRemoteOpusFmtp,
          );
          if (!_hasRecordedDegradationPreference) {
            unawaited(
              sig.getActiveVideoDegradationPreference().then((pref) {
                if (pref != null && !_isDisposed && !_isCleanedUp) {
                  _hasRecordedDegradationPreference = true;
                  _diagnosticsCollector.setDegradationPreference(pref);
                }
              }),
            );
          }
        } else {
          _diagnosticsCollector.ingestStats(
            reports,
            expectedGeneration: statsGen,
          );
        }

        if (_remoteVideoState == CallVideoMediaState.active) {
          final sample =
              CallConnectionQualityEvaluator.extractVideoInboundSample(reports);
          if (sample != null) {
            final nextWeak = _qualityEvaluator.evaluate(sample);
            if (mounted && nextWeak != _isWeakConnection) {
              setState(() => _isWeakConnection = nextWeak);
            }
            final req = _receiverQualityAdvisor.evaluate(
              sample,
              dataSaverEnabled: _isCallDataSaverActive,
            );
            final myUid = _myUserId;
            if (req != null && myUid != null && myUid.isNotEmpty) {
              unawaited(_signaling?.sendVideoQualityRequest(myUid, req));
              _diagnosticsCollector.recordLocalQualityRequestSent();
            }
          }
        }

        if (shouldRunOutboundVideoStatsPolling(
          isVideoCall: _isVideoCall,
          isConnected: _isConnected,
          isVideoOn: _isVideoOn,
          isAppInBackground: _isAppInBackground,
          isEnding: _isEnding,
          isDisposed: _isDisposed,
        )) {
          final outboundSample =
              CallSenderQualityController.extractOutboundSample(reports);
          if (outboundSample != null) {
            final prevLevel = _senderQualityController.currentLevel;
            final nextLevel = _senderQualityController.evaluate(outboundSample);
            if (nextLevel != prevLevel) {
              _applySenderQualityLevelChange(
                prevLevel: prevLevel,
                nextLevel: nextLevel,
                reason:
                    _senderQualityController.lastTransitionReason ??
                    (nextLevel > prevLevel ? 'degrade' : 'recover'),
              );
            }
          }
        }

        _diagnosticsCollector.recordRemoteQualityCap(
          _senderQualityController.activeRemoteRequestMaxBitrateKbps,
        );
        final shouldSuggest = _dataSaverSuggestionTracker.evaluate(
          isVideoCall: _isVideoCall,
          isConnected: _isConnected,
          isCellular: _isCurrentNetworkCellular,
          isDataSaverActive: _isCallDataSaverActive,
          isSignalWeak:
              _isWeakConnection ||
              _senderQualityController.currentLevel >=
                  CallSenderQualityController.lowMotionSafeLevel,
        );
        if (mounted && shouldSuggest != _showDataSaverSuggestion) {
          setState(() => _showDataSaverSuggestion = shouldSuggest);
        }
        final activeSig = _signaling;
        if (activeSig != null && activeSig.isIceDisconnectedWaitingGrace) {
          if (_mediaStallDetector.evaluate(reports)) {
            activeSig.accelerateDisconnectedIceRestartIfPending();
            _mediaStallDetector.reset();
          }
        } else {
          _mediaStallDetector.reset();
        }
      }

      if (mounted &&
          shouldRunInboundVideoStatsPolling(
            isVideoCall: _isVideoCall,
            isConnected: _isConnected,
            isEnding: _isEnding,
            isDisposed: _isDisposed,
          ) &&
          myGen == _statsPollGeneration) {
        _scheduleNextStatsPoll(
          myGen,
          CallSenderQualityController.nextStatsPollInterval(
            isWeakConnection: _isWeakConnection,
            currentLevel: _senderQualityController.currentLevel,
            consecutiveBadSamples: _senderQualityController.consecutiveBadCount,
            isReconnecting: _isReconnecting,
          ),
        );
      }
    });
  }

  void _applySenderQualityLevelChange({
    required int prevLevel,
    required int nextLevel,
    required String reason,
  }) {
    _diagnosticsCollector.recordLadderTransition(
      fromLevel: prevLevel,
      toLevel: nextLevel,
      reason: reason,
    );
    final nextPaused = nextLevel >= CallSenderQualityController.pausedLevel;
    final shouldEnableLocalTrack =
        _isVideoOn && !_isAppInBackground && !nextPaused;
    for (final track in (_signaling?.localStream?.getVideoTracks() ?? const [])
        .where(WebRtcSignalingService.isTrackLive)) {
      track.enabled = shouldEnableLocalTrack;
    }
    unawaited(_signaling?.applyVideoQualityLevel(nextLevel));
    if (nextPaused != _isVideoPausedByWeakSignal) {
      if (mounted) {
        setState(() => _isVideoPausedByWeakSignal = nextPaused);
      } else {
        _isVideoPausedByWeakSignal = nextPaused;
      }
      _sendCurrentMediaState();
    }
  }

  /// Mengaktifkan atau menonaktifkan mode hemat data khusus untuk sesi panggilan ini saja
  /// (tidak mengubah preferensi permanen di Pengaturan).
  void _setCallDataSaverForSession(bool enabled) {
    if (_isDisposed || _isEnding) return;
    if (mounted) {
      setState(() {
        _isCallDataSaverActive = enabled;
        if (enabled) {
          _dataSaverSuggestionTracker.dismiss();
          _showDataSaverSuggestion = false;
        }
      });
    } else {
      _isCallDataSaverActive = enabled;
      if (enabled) {
        _dataSaverSuggestionTracker.dismiss();
        _showDataSaverSuggestion = false;
      }
    }
    _diagnosticsCollector.setDataSaverEnabled(enabled);
    final prevLevel = _senderQualityController.currentLevel;
    final nextLevel = _senderQualityController.setDataSaverEnabled(enabled);
    if (nextLevel != prevLevel) {
      _applySenderQualityLevelChange(
        prevLevel: prevLevel,
        nextLevel: nextLevel,
        reason: _senderQualityController.lastTransitionReason ??
            (enabled ? 'data_saver_on' : 'data_saver_off'),
      );
    }
    final myUid = _myUserId;
    if (enabled &&
        _isVideoCall &&
        _isConnected &&
        myUid != null &&
        myUid.isNotEmpty) {
      final req = _receiverQualityAdvisor.buildImmediateDataSaverRequest();
      unawaited(_signaling?.sendVideoQualityRequest(myUid, req));
      _diagnosticsCollector.recordLocalQualityRequestSent();
    }
  }

  void _stopStatsPolling() {
    _statsPollGeneration++;
    _statsPollTimer?.cancel();
    _statsPollTimer = null;
    _qualityEvaluator.reset();
    _receiverQualityAdvisor.reset();
    if (mounted && _isWeakConnection) {
      setState(() => _isWeakConnection = false);
    } else {
      _isWeakConnection = false;
    }
  }

  /// Timer handshake calling: jika penerima belum mengirimkan sinyal berdering (ACK)
  /// dalam 15 detik, akhiri panggilan dengan status 'Penerima tidak dapat dihubungi'.
  void _startCallingHandshakeTimer() {
    _callingHandshakeTimer?.cancel();
    if (!widget.isCaller) return;
    _callingHandshakeTimer = Timer(const Duration(seconds: 15), () {
      if (!_isConnected && !_isEnding && !_isDisposed && _callStatus == 'Memanggil...') {
        _diagnosticFailureStage = 'peer_timeout';
        unawaited(
          _runUnifiedTerminal(
            statusLabel: 'Penerima tidak dapat dihubungi',
            sendRemoteHangup: false,
            dbStatusIfNotConnected: 'missed',
            skipDbWrite: false,
          ),
        );
      }
    });
  }

  void _startCallTimeoutTimer() {
    _callTimeoutTimer?.cancel();
    // Keputusan T30-5 Opsi (a): dinaikkan dari 30s -> 45s agar penerima sempat
    // memasukkan PIN Vault tanpa membocorkan sinyal penahanan ke sisi pemanggil.
    _callTimeoutTimer = Timer(const Duration(seconds: 45), () {
      if (!_isConnected && !_isEnding && !_isDisposed) {
        _diagnosticFailureStage = 'peer_timeout';
        unawaited(
          _runUnifiedTerminal(
            statusLabel: 'Tidak dijawab',
            sendRemoteHangup: false,
            dbStatusIfNotConnected: 'missed',
            skipDbWrite: false,
          ),
        );
      }
    });
    if (widget.isCaller) {
      _startCallingHandshakeTimer();
    }
  }

  /// Timer koneksi ICE — dimulai setelah panggilan dijawab.
  /// Memberi 25 detik tambahan untuk negosiasi SDP + ICE gathering + TURN relay.
  void _startIceConnectionTimer() {
    _callTimeoutTimer?.cancel();
    _callTimeoutTimer = Timer(const Duration(seconds: 25), () {
      if (!_isConnected && !_isEnding && !_isDisposed) {
        _diagnosticFailureStage = 'ice';
        unawaited(
          _runUnifiedTerminal(
            statusLabel: 'Koneksi panggilan gagal',
            sendRemoteHangup: false,
            dbStatusIfNotConnected: 'failed',
            skipDbWrite: false,
          ),
        );
      }
    });
  }

  Future<void> _loadAvatar() async {
    if (_isLoadingAvatar || !_resolveDisplayIdentity().canFetchAvatar) return;
    _isLoadingAvatar = true;
    final otherId = widget.isCaller ? widget.receiverId : widget.callerId;
    try {
      final profileRow = await ref
          .read(supabaseServiceProvider)
          .client
          .from('public_profiles')
          .select('avatar_url')
          .eq('id', otherId)
          .maybeSingle();
      // Cek ulang resolver sesudah await agar avatar tidak bocor bila vault terkunci di tengah fetch.
      if (!mounted || _isDisposed || !_resolveDisplayIdentity().canFetchAvatar) {
        return;
      }
      _avatarFetchAttemptedPeerId = otherId;
      setState(() {
        _avatarUrl = profileRow?['avatar_url'] as String?;
      });
    } catch (_) {
    } finally {
      _isLoadingAvatar = false;
    }
  }

  Future<void> _initializeCall() async {
    try {
      if (mounted) {
        setState(() {
          _callStatus = 'Menyiapkan...';
          _statusIsError = false;
        });
      }

      await _localRenderer.initialize();
      _localRendererInitialized = true;
      if (_isDisposed) {
        _localRenderer.dispose();
        _localRendererInitialized = false;
        return;
      }

      await _remoteRenderer.initialize();
      _remoteRendererInitialized = true;
      if (_isDisposed) {
        _remoteRenderer.dispose();
        _remoteRendererInitialized = false;
        return;
      }
      _remoteStreamAttachment.flushPendingIfReady(
        canAttach: mounted && !_isDisposed && _remoteRendererInitialized,
        attach: (stream) {
          if (!mounted || _isDisposed) return;
          setState(() {
            _remoteRenderer.srcObject = stream;
          });
        },
      );

      final userId = _myUserId;
      if (userId == null || userId.isEmpty) {
        throw StateError('Pengguna tidak tersedia');
      }

      final userRequestedRelay =
          await ref.read(relayCallsProvider.notifier).ensureLoaded();
      if (_isDisposed || _isEnding) {
        _cleanUp();
        return;
      }

      final cachedTurn = TurnCredentialsService.cachedEntry;
      final hadInFlightPrewarm =
          cachedTurn == null && TurnCredentialsService.hasInFlightFetch;
      int? turnFetchMs;
      final Map<String, dynamic>? dynamicTurn;
      if (cachedTurn != null) {
        dynamicTurn = cachedTurn;
      } else {
        final turnWatch = Stopwatch()..start();
        dynamicTurn = await TurnCredentialsService.fetchIceServerEntry(
          timeout: Duration(
            seconds: (widget.isCaller || userRequestedRelay) ? 6 : 3,
          ),
        );
        turnWatch.stop();
        turnFetchMs = turnWatch.elapsedMilliseconds;
      }
      final turnFetchOutcome = cachedTurn != null
          ? 'cache'
          : (dynamicTurn != null ? 'fresh' : 'fallback');
      if (_isDisposed || _isEnding) {
        _cleanUp();
        return;
      }

      // Anti-IP Leak (fail-closed): jika saklar relay aktif dan TURN privat
      // tidak tersedia, batalkan panggilan dengan pesan jujur — dilarang turun
      // ke `iceTransportPolicy: 'all'` maupun fallback openrelay.
      final relayDecision = WebRtcConfig.evaluateRelayCallPolicy(
        userRequestedRelay: userRequestedRelay,
        dynamicTurn: dynamicTurn,
        includeCachedDynamic: false,
      );
      if (relayDecision == RelayCallDecision.abortNoPrivateTurn) {
        _diagnosticFailureStage = 'turn_fetch';
        const abortMessage =
            'Panggilan dibatalkan: server relay tidak tersedia.';
        if (mounted) {
          MekaarSnackbar.error(context, abortMessage);
        }
        unawaited(
          _runUnifiedTerminal(
            statusLabel: abortMessage,
            sendRemoteHangup: false,
            dbStatusIfNotConnected: 'failed',
            skipDbWrite: false,
          ),
        );
        return;
      }
      final isRelayOnly = relayDecision == RelayCallDecision.relayEnforced;
      _isRelayOnlySession = isRelayOnly;
      _activeTurnExpiresAtEpoch = TurnCredentialsService.cachedExpiresAtEpoch;
      final rtcConfiguration = WebRtcConfig.buildIceConfiguration(
        relayOnly: isRelayOnly,
        dynamicTurn: dynamicTurn,
        includeCachedDynamic: false,
      );
      _diagnosticsCollector.recordSessionContext(
        turnSource: WebRtcConfig.describeTurnSource(rtcConfiguration),
        turnFetchOutcome: turnFetchOutcome,
        turnFetchMs: turnFetchMs,
        turnPrewarmJoined: hadInFlightPrewarm && dynamicTurn != null,
        relayOnly: isRelayOnly,
        captureProfile: _isVideoCall
            ? '${WebRtcSignalingService.defaultVideoCaptureWidth}x${WebRtcSignalingService.defaultVideoCaptureHeight}@${WebRtcSignalingService.defaultVideoCaptureFrameRate}'
            : 'audio',
      );
      final persistedDataSaver =
          await ref.read(callDataSaverProvider.notifier).ensureLoaded();
      if (_isDisposed || _isEnding) {
        _cleanUp();
        return;
      }
      _isCallDataSaverActive = _isVideoCall && persistedDataSaver;
      _diagnosticsCollector.setDataSaverEnabled(_isCallDataSaverActive);
      List<ConnectivityResult> initialConnectivity = const [];
      try {
        initialConnectivity = await Connectivity().checkConnectivity();
      } catch (_) {}
      final isWifiOrEth = isWifiOrEthernetConnectivity(initialConnectivity);
      _isCurrentNetworkCellularOrUnknown = !isWifiOrEth;
      _isCurrentNetworkCellular = isCellularConnectivity(initialConnectivity);
      final initialVideoLevel =
          CallSenderQualityController.initialLevelForNetwork(
            isWifiOrEthernet: isWifiOrEth,
          );
      _senderQualityController.setDataSaverEnabled(_isCallDataSaverActive);
      _senderQualityController.configureInitialLevel(initialVideoLevel);
      final effectiveInitialLevel = _senderQualityController.currentLevel;
      final expectedPeerUserId =
          widget.isCaller ? widget.receiverId : widget.callerId;
      // Pemanggil wajib memperoleh ID baris `calls` nyata SEBELUM bootstrap mode
      // dan penandatanganan offer (tanpa fallback `roomId` sebagai `call_id`).
      if (widget.isCaller && (_currentCallId == null || _currentCallId!.isEmpty)) {
        try {
          final bindOwner = widget.ownerId ?? _effectiveOwnerToken;
          final callRow = await ref
              .read(callRepositoryProvider)
              .createCall(
                roomId: widget.roomId,
                callerId: widget.callerId,
                receiverId: widget.receiverId,
                callType: widget.callType,
                onCallIdReserved: (reservedId) {
                  _currentCallId = reservedId;
                  if (bindOwner != null && bindOwner.isNotEmpty) {
                    CallOwnershipCoordinator.instance.bindCallId(
                      bindOwner,
                      reservedId,
                    );
                    unawaited(
                      CallTerminalCoordinator.instance.bindOwnerToCallId(
                        ownerId: bindOwner,
                        callId: reservedId,
                      ),
                    );
                  }
                },
              );
          _currentCallId = callRow['id'] as String?;
          if (_currentCallId != null && _currentCallId!.isNotEmpty) {
            if (bindOwner != null && bindOwner.isNotEmpty) {
              CallOwnershipCoordinator.instance.bindCallId(
                bindOwner,
                _currentCallId!,
              );
              await CallTerminalCoordinator.instance.bindOwnerToCallId(
                ownerId: bindOwner,
                callId: _currentCallId!,
              );
              try {
                final ActiveCallOverlayController overlayCtrl =
                    _cachedOverlayController ??
                    ref.read(activeCallOverlayProvider.notifier);
                overlayCtrl.bindCallId(
                  ownerId: bindOwner,
                  callId: _currentCallId!,
                );
              } catch (_) {}
            }
            if (mounted && _effectiveOwnerToken != null) {
              ref.read(activeCallIdProvider.notifier).setForOwner(
                    ownerId: _effectiveOwnerToken!,
                    callId: _currentCallId!,
                  );
            }
          }
          if (_isDisposed || _isEnding) {
            unawaited(
              _runUnifiedTerminal(
                statusLabel: 'Panggilan berakhir',
                sendRemoteHangup: false,
                dbStatusIfNotConnected: 'missed',
                skipDbWrite: false,
              ).catchError((_) {}),
            );
            return;
          }
        } catch (e, st) {
          _diagnosticFailureStage = 'signaling';
          debugPrint('[CallScreen] createCall error: $e\n$st');
          _finishCall('Gagal terhubung ke panggilan');
          return;
        }
      }
      final effectiveCallId = _currentCallId ?? widget.callId ?? '';
      if (effectiveCallId.isEmpty) {
        _diagnosticFailureStage = 'signaling';
        _finishCall('Gagal terhubung ke panggilan');
        return;
      }
      if (SupabaseService.isInitialized) {
        final bootstrap = await CallAuthBootstrap.evaluateForCall(
          myUserId: userId,
          peerUserId: expectedPeerUserId,
          roomId: widget.roomId,
          callId: effectiveCallId,
          callType: _isVideoCall ? 'video' : 'voice',
          v2Service: ProtocolV2Service.instance,
          trustService: E2eeKeyTrustService.instance,
          lookupRoomEncryption: _lookupRoomEncryption,
          receivedAuthEnvelopePresent: widget.seenIncomingAuthEnvelope,
        );
        _authCoordinator = bootstrap.coordinator;
        if (bootstrap.decision.mode == CallAuthMode.blocked) {
          _diagnosticFailureStage = 'signaling';
          unawaited(
            _runUnifiedTerminal(
              statusLabel: bootstrap.decision.userMessage ??
                  'Panggilan tidak dapat diverifikasi.',
              sendRemoteHangup: false,
              dbStatusIfNotConnected: 'failed',
              skipDbWrite: false,
            ),
          );
          return;
        }
      } else {
        _diagnosticFailureStage = 'signaling';
        unawaited(
          _runUnifiedTerminal(
            statusLabel: 'Panggilan tidak dapat diverifikasi.',
            sendRemoteHangup: false,
            dbStatusIfNotConnected: 'failed',
            skipDbWrite: false,
          ),
        );
        return;
      }
      final signaling = WebRtcSignalingService(
        Supabase.instance.client,
        configuration: rtcConfiguration,
        initialVideoQualityLevel: effectiveInitialLevel,
        authCoordinator: _authCoordinator,
        onRefreshTurnForRestart: _refreshTurnConfigurationForRestart,
      );
      _signaling = signaling;
      _configureSignaling(signaling);

      // Penerima harus berlangganan kanal sinyal SEBELUM izin/initMedia selesai
      // agar sinyal offer dari penelepon tidak pernah terlewat (#14 Butir A).
      if (!widget.isCaller) {
        final calleeCallId = _currentCallId;
        if (calleeCallId == null || calleeCallId.isEmpty) {
          _diagnosticFailureStage = 'signaling';
          _finishCall('Gagal terhubung ke panggilan');
          return;
        }
        _watchCallStatus();
        _startCallTimeoutTimer();
        await signaling.startSignaling(
          roomId: widget.roomId,
          callId: calleeCallId,
          myUserId: userId,
          expectedPeerUserId: expectedPeerUserId,
          isCaller: false,
          isVideo: _isVideoCall,
          deferJoinedUntilMediaReady: true,
        );
        if (_isDisposed || _isEnding) {
          _cleanUp();
          return;
        }
      }

      // Cek & minta izin mikrofon (dan kamera untuk video call) sebelum initMedia
      final hasPermission = await _requestCallPermissions();
      if (!hasPermission) {
        _diagnosticFailureStage = 'permission';
        unawaited(
          _runUnifiedTerminal(
            statusLabel: 'Izin mikrofon diperlukan untuk panggilan',
            sendRemoteHangup: false,
            dbStatusIfNotConnected: 'failed',
            skipDbWrite: false,
          ),
        );
        return;
      }
      if (_isDisposed || _isEnding) {
        _cleanUp();
        return;
      }

      await signaling
          .initMedia(_isVideoCall && _isVideoOn)
          .timeout(const Duration(seconds: 10));
      if (_isDisposed || _isEnding) {
        _cleanUp();
        return;
      }
      if (!widget.isCaller) {
        signaling.announceCalleeJoined(userId);
      }

      await _initializeAudioOutputRoute();
      if (_isDisposed || _isEnding) {
        _cleanUp();
        return;
      }

      if (mounted) {
        setState(() {
          _mediaReady = true;
          _callStatus = widget.isCaller ? 'Memanggil...' : 'Menghubungkan...';
          _statusIsError = false;
        });
      }

      if (widget.isCaller) {
        final callerCallId = _currentCallId;
        if (callerCallId == null || callerCallId.isEmpty) {
          _diagnosticFailureStage = 'signaling';
          _finishCall('Gagal terhubung ke panggilan');
          return;
        }
        _watchCallStatus();
        _startCallTimeoutTimer();

        await signaling.startSignaling(
          roomId: widget.roomId,
          callId: callerCallId,
          myUserId: userId,
          expectedPeerUserId: expectedPeerUserId,
          isCaller: true,
          isVideo: _isVideoCall,
        );
      }

      if (mounted && !_isConnected) {
        setState(() {
          _callStatus = widget.isCaller ? 'Memanggil...' : 'Menghubungkan...';
        });
      }

      if (_isDisposed || _isEnding) {
        _cleanUp();
      }
    } catch (error) {
      if (_isDisposed || _isEnding) {
        _cleanUp();
        return;
      }
      _diagnosticFailureStage =
          error is TimeoutException ? 'permission' : 'signaling';
      final failureMessage = error is TimeoutException
          ? 'Gagal mengaktifkan kamera/mikrofon'
          : 'Panggilan gagal disiapkan';
      await _runUnifiedTerminal(
        statusLabel: failureMessage,
        sendRemoteHangup: true,
        dbStatusIfNotConnected: 'failed',
        skipDbWrite: false,
      );
    }
  }

  /// Minta izin mikrofon (dan kamera untuk video call).
  /// Menampilkan SnackBar informatif jika izin ditolak, dengan opsi buka Settings.
  Future<bool> _requestCallPermissions() async {
    // Cek mikrofon
    final hasMic = await PermissionsHelper.hasMicPermission();
    if (!hasMic) {
      final granted = await PermissionsHelper.requestMic();
      if (!granted) {
        if (mounted) {
          final isPermanent = await PermissionsHelper.isMicPermanentlyDenied();
          if (mounted) {
            if (isPermanent) {
              MekaarSnackbar.error(
                context,
                'Izin mikrofon diblokir. Aktifkan di Pengaturan > Izin Aplikasi.',
              );
            } else {
              MekaarSnackbar.error(
                context,
                'Izin mikrofon diperlukan untuk melakukan panggilan.',
              );
            }
          }
        }
        return false;
      }
    }

    // Cek kamera untuk video call
    if (_isVideoCall) {
      final hasCam = await PermissionsHelper.hasCameraPermission();
      if (!hasCam) {
        final granted = await PermissionsHelper.requestCamera();
        if (!granted) {
          if (mounted) {
            MekaarSnackbar.warning(
              context,
              'Izin kamera ditolak. Panggilan dilanjutkan tanpa video.',
            );
          }
          // Tetap lanjutkan panggilan tanpa video
          _isVideoOn = false;
        }
      }
    }

    // Cek izin Bluetooth Connect (Android 12+) secara non-blocking
    // agar AudioSwitch dapat merutekan suara & mic ke earphone Bluetooth.
    final hasBt = await PermissionsHelper.hasBluetoothConnectPermission();
    if (!hasBt) {
      await PermissionsHelper.requestBluetoothConnect();
    }

    return true;
  }

  void _configureSignaling(WebRtcSignalingService signaling) {
    signaling.onLocalStream = (stream) {
      if (!mounted || _isDisposed || !_localRendererInitialized) {
        return;
      }
      setState(() {
        _localRenderer.srcObject = stream;
      });
    };

    signaling.onRemoteStream = (stream) {
      _remoteStreamAttachment.handleRemoteStream(
        stream,
        canAttach: mounted && !_isDisposed && _remoteRendererInitialized,
        attach: (target) {
          if (!mounted || _isDisposed) return;
          setState(() {
            _remoteRenderer.srcObject = target;
          });
        },
      );
    };

    _dtlsCombinedFingerprint = signaling.combinedDtlsFingerprint;
    signaling.onDtlsFingerprintReady = (combined) {
      if (!mounted || _isDisposed) return;
      setState(() {
        _dtlsCombinedFingerprint = combined;
      });
    };
    _remoteMicMuted = signaling.remoteMicMuted;
    _remoteVideoState = signaling.remoteVideoState;
    signaling.onRemoteMediaStateChanged = (muted) {
      if (!mounted || _isDisposed) return;
      setState(() {
        _remoteMicMuted = muted;
      });
    };
    signaling.onRemoteVideoStateChanged = (videoState) {
      if (!mounted || _isDisposed) return;
      if (videoState != CallVideoMediaState.active) {
        _qualityEvaluator.reset();
        _receiverQualityAdvisor.resetBaseline();
      }
      setState(() {
        _remoteVideoState = videoState;
        if (videoState != CallVideoMediaState.active) {
          _isWeakConnection = false;
        }
      });
    };

    signaling.onRemoteVideoQualityRequest = (request) {
      if (!mounted || _isDisposed || _isEnding || !_isVideoCall) return;
      final prevLevel = _senderQualityController.currentLevel;
      final nextLevel = _senderQualityController.applyRemoteQualityRequest(
        request,
      );
      _diagnosticsCollector.recordRemoteQualityCap(
        request.maxBitrateKbps,
        receivedNew: true,
      );
      if (nextLevel != prevLevel) {
        _applySenderQualityLevelChange(
          prevLevel: prevLevel,
          nextLevel: nextLevel,
          reason:
              _senderQualityController.lastTransitionReason ??
              'remote_request_${request.reason}',
        );
      }
    };

    signaling.onCallStateChange = (state) {
      if (!mounted || _isDisposed || _isEnding) {
        return;
      }
      final normalizedState = state.toLowerCase();
      final isTerminalError = isCallStatusErrorState(normalizedState);
      final isReconnecting = isCallStatusReconnectingState(normalizedState);
      final nextMediaReady = resolveCallMediaReadyOnStateChange(
        state: normalizedState,
        currentMediaReady: _mediaReady,
        hasLocalStream: _signaling?.localStream != null,
        isEnding: _isEnding,
      );
      setState(() {
        _callStatus = _localizedCallState(state);
        _statusIsError = isTerminalError;
        _isReconnecting = isReconnecting;
        if (isTerminalError || isReconnecting) {
          _controlsVisible = true;
        }
        _mediaReady = nextMediaReady;
      });
      if (normalizedState == 'ringing') {
        _callingHandshakeTimer?.cancel();
      } else if (normalizedState == 'connected') {
        _callingHandshakeTimer?.cancel();
        _connectedAt ??= DateTime.now();
        _callTimeoutTimer?.cancel();
        _startDurationTimer();
        _startStatsPolling();
        _mediaStallDetector.reset();
        _diagnosticsCollector.recordConnected();
        _diagnosticsCollector.setCodecPreference(
          signaling.codecPreferenceSummary,
        );
        _diagnosticsCollector.setOpusFmtp(
          local: signaling.lastLocalOpusFmtp,
          remote: signaling.lastRemoteOpusFmtp,
        );
        _diagnosticsCollector.recordIceRestart(
          totalAttempts: signaling.totalIceRestartsTriggered,
          timestamp: signaling.lastIceRestartAt,
        );
        unawaited(
          signaling.getActiveVideoDegradationPreference().then((pref) {
            if (!_isDisposed && !_isCleanedUp) {
              if (pref != null) {
                _hasRecordedDegradationPreference = true;
              }
              _diagnosticsCollector.setDegradationPreference(pref);
            }
          }),
        );
        unawaited(
          () {
            final resolved = _resolveDisplayIdentity();
            final otherUserId =
                widget.isCaller ? widget.receiverId : widget.callerId;
            _lastSyncedOngoingMasked = resolved.isMasked;
            _lastSyncedOngoingName = resolved.displayName;
            return PushNotificationService.updateOngoingCallNotification(
              callId: _currentCallId ?? widget.callId ?? '',
              roomId: widget.roomId,
              callerName: resolved.isMasked
                  ? CallDisplayIdentityResolver.genericCallTitle
                  : resolved.displayName,
              callType: widget.callType,
              connectedAtEpochMs: _connectedAt!.millisecondsSinceEpoch,
              peerId: otherUserId,
              isVaulted: resolved.isMasked,
              vaultExplicitlyUnlocked: !resolved.isMasked,
              ownerToken: _effectiveOwnerToken,
            );
          }(),
        );
        _sendCurrentMediaState();
        final myUid = _myUserId;
        if (_isVideoCall &&
            _isCallDataSaverActive &&
            myUid != null &&
            myUid.isNotEmpty) {
          final req = _receiverQualityAdvisor.buildImmediateDataSaverRequest();
          unawaited(signaling.sendVideoQualityRequest(myUid, req));
          _diagnosticsCollector.recordLocalQualityRequestSent();
        }
        if (_currentCallId != null && !widget.isCaller) {
          final answeredCallId = _currentCallId!;
          final answeredOwner = _effectiveOwnerToken;
          unawaited(
            CallTerminalCoordinator.instance
                .runSerialized<bool>(
                  ownerId: answeredOwner,
                  callId: answeredCallId,
                  action: () async {
                    if (CallTerminalCoordinator.instance.isCompleted(
                      ownerId: answeredOwner,
                      callId: answeredCallId,
                    )) {
                      return false;
                    }
                    return ref.read(callRepositoryProvider).updateCallStatus(
                          answeredCallId,
                          'answered',
                          startedAt: _connectedAt,
                        );
                  },
                )
                .catchError((Object e) {
                  debugPrint('[CALL_CONNECT] Peringatan update call: $e');
                  return false;
                }),
          );
        }
        NotificationService.cancelIncomingCallNotification(
          callId: _currentCallId ?? widget.callId,
        );
        HapticService.trigger(MekaarHapticIntent.success);
        _remoteStreamAttachment.reattachOnConnected(
          isVideoCall: _isVideoCall,
          remoteRendererInitialized: _remoteRendererInitialized,
          signalingRemoteStream: _signaling?.remoteStream,
          attach: (stream) {
            if (!mounted || _isDisposed) return;
            setState(() {
              _remoteRenderer.srcObject = stream;
            });
          },
        );
      } else if (isTerminalError || isReconnecting) {
        NotificationService.cancelIncomingCallNotification(
          callId: _currentCallId ?? widget.callId,
        );
        HapticService.trigger(MekaarHapticIntent.warning);
      }
    };

    signaling.onHangup = () {
      _finishCall('Panggilan berakhir');
    };

    signaling.onAuthRejected = (reason) {
      if (!mounted || _isDisposed || _isEnding) return;
      _diagnosticFailureStage = 'signaling';
      unawaited(
        _runUnifiedTerminal(
          statusLabel: 'Panggilan tidak dapat diverifikasi.',
          sendRemoteHangup: true,
          dbStatusIfNotConnected: 'failed',
          skipDbWrite: false,
          endAsConnectedIfStarted: true,
        ),
      );
    };

    signaling.onLocalTrackEnded = _handleLocalTrackEnded;

    signaling.onAuthModeChanged = (_) {
      if (mounted && !_isDisposed) setState(() {});
    };

    signaling.onAuthStateUpdated = () {
      if (mounted && !_isDisposed) setState(() {});
    };

    signaling.onIceRestartFailed = (reason) {
      if (!mounted || _isDisposed || _isEnding) return;
      _diagnosticsCollector.recordIceRestart(
        totalAttempts: _signaling?.totalIceRestartsTriggered ?? 0,
        timestamp: _signaling?.lastIceRestartAt,
      );
      _diagnosticFailureStage = 'ice';
      unawaited(
        _runUnifiedTerminal(
          statusLabel: reason,
          sendRemoteHangup: true,
          dbStatusIfNotConnected: 'failed',
          skipDbWrite: false,
          endAsConnectedIfStarted: true,
        ),
      );
    };

    signaling.onIceRestartOrNetworkChanged = (reason) {
      if (!mounted || _isDisposed || _isEnding || !_isVideoCall) return;
      _diagnosticsCollector.recordIceRestart(
        totalAttempts: _signaling?.totalIceRestartsTriggered ?? 0,
        timestamp: _signaling?.lastIceRestartAt,
      );
      _qualityEvaluator.resetBaselineKeepWeakState();
      _receiverQualityAdvisor.resetBaseline();
      _mediaStallDetector.reset();
      final prevLevel = _senderQualityController.currentLevel;
      final holdReason = reason.startsWith('network_change')
          ? 'network_change'
          : 'ice_restart_hold';
      final nextLevel = _senderQualityController.onIceRestartOrNetworkChange(
        isCellularOrUnknown: _isCurrentNetworkCellularOrUnknown,
        reason: holdReason,
      );
      if (nextLevel != prevLevel) {
        _diagnosticsCollector.recordLadderTransition(
          fromLevel: prevLevel,
          toLevel: nextLevel,
          reason: holdReason,
        );
      }
      unawaited(_signaling?.applyVideoQualityLevel(nextLevel));
    };

    _connectivitySub?.cancel();
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      if (!mounted || _isDisposed || _isEnding) return;
      _isCurrentNetworkCellularOrUnknown = !isWifiOrEthernetConnectivity(
        results,
      );
      _isCurrentNetworkCellular = isCellularConnectivity(results);
      final sig = results.map((r) => r.name).toList()..sort();
      _signaling?.notifyNetworkChanged(sig.isEmpty ? 'none' : sig.join('+'));
    });

    signaling.onError = (error) {
      if (!mounted || _isDisposed || _isEnding) {
        return;
      }
      if (!isFatalWebRtcSignalingError(error)) {
        debugPrint('[CallScreen] Non-fatal signaling error: $error');
        return;
      }
      if (error is WebRtcSignalingError) {
        _diagnosticFailureStage =
            error.code == WebRtcSignalingErrorCode.mediaInitFailed
                ? 'permission'
                : 'signaling';
      }
      if (mounted && !_isDisposed) {
        setState(() {
          _mediaReady = false;
          _statusIsError = true;
          _callStatus = 'Panggilan gagal';
        });
      }
      unawaited(
        _runUnifiedTerminal(
          statusLabel: 'Panggilan gagal',
          sendRemoteHangup: true,
          dbStatusIfNotConnected: 'failed',
          skipDbWrite: false,
        ),
      );
    };
  }

  Future<bool> _selectAudioOutput(String output) async {
    try {
      await Helper.selectAudioOutput(output);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<List<CallAudioOutputDevice>> _enumerateAudioOutputs() async {
    try {
      final rawDevices = await Helper.enumerateDevices('audiooutput');
      final seenKinds = <String>{};
      final result = <CallAudioOutputDevice>[];
      for (final dev in rawDevices) {
        final parsed = CallAudioOutputDevice.fromRaw(
          deviceId: dev.deviceId,
          label: dev.label,
        );
        if (seenKinds.add(parsed.kind)) {
          result.add(parsed);
        }
      }
      return result;
    } catch (_) {
      return const [];
    }
  }

  Future<void> _initializeAudioOutputRoute() async {
    _audioStartupGraceUntil =
        DateTime.now().toUtc().add(const Duration(milliseconds: 2500));
    final devices = await _enumerateAudioOutputs();
    if (_isDisposed || _isEnding) return;

    final availableKinds = devices.map((d) => d.kind).toList();
    final initialKind = resolveInitialAudioOutput(
      availableKinds: availableKinds,
      isVideoCall: _isVideoCall,
    );

    await _selectAudioOutput(initialKind);
    if (_isDisposed || _isEnding) return;

    final matched = devices.cast<CallAudioOutputDevice?>().firstWhere(
      (d) => d?.kind == initialKind,
      orElse: () => null,
    );

    if (mounted) {
      setState(() {
        _activeAudioOutputKind = initialKind;
        _activeAudioOutputLabel =
            matched?.label ?? defaultAudioOutputLabel(initialKind);
      });
    } else {
      _activeAudioOutputKind = initialKind;
      _activeAudioOutputLabel =
          matched?.label ?? defaultAudioOutputLabel(initialKind);
    }
    _syncScreenAndProximityPolicy();

    _attachAudioDeviceChangeListener();
  }

  void _attachAudioDeviceChangeListener() {
    try {
      navigator.mediaDevices.ondevicechange = _handleAudioDeviceChange;
    } catch (_) {}
  }

  void _handleAudioDeviceChange(dynamic _) {
    if (_isDisposed || _isEnding || !_mediaReady) return;
    _deviceChangeDebounceTimer?.cancel();
    _deviceChangeDebounceTimer = Timer(
      const Duration(milliseconds: 150),
      () async {
        if (_isDisposed || _isEnding || !_mediaReady) return;
        final devices = await _enumerateAudioOutputs();
        if (_isDisposed || _isEnding) return;

        final availableKinds = devices.map((d) => d.kind).toList();
        final graceUntil = _audioStartupGraceUntil;
        final withinGrace =
            graceUntil != null && DateTime.now().toUtc().isBefore(graceUntil);

        final nextKind = resolveNextAudioOutputOnDeviceChange(
          currentKind: _activeAudioOutputKind,
          availableKinds: availableKinds,
          isVideoCall: _isVideoCall,
          userManuallySelected: _hasUserManuallySelectedAudioOutput,
          withinStartupGraceWindow: withinGrace,
        );

        final effectiveKind = nextKind ?? _activeAudioOutputKind;
        if (nextKind != null) {
          await _selectAudioOutput(nextKind);
          if (_isDisposed || _isEnding) return;
        }

        final matched = devices.cast<CallAudioOutputDevice?>().firstWhere(
          (d) => d?.kind == effectiveKind,
          orElse: () => null,
        );

        if (mounted) {
          setState(() {
            _activeAudioOutputKind = effectiveKind;
            _activeAudioOutputLabel =
                matched?.label ?? defaultAudioOutputLabel(effectiveKind);
          });
          _syncScreenAndProximityPolicy();
        }
      },
    );
  }

  IconData _audioOutputIcon(String kind) => audioOutputIconForKind(kind);

  String _localizedCallState(String state) => localizedCallStatusLabel(state);

  Future<void> _toggleMute() async {
    if (!_mediaReady || _isEnding || _isTogglingAudio) {
      return;
    }
    _isTogglingAudio = true;
    try {
      final liveTracks = (_signaling?.localStream?.getAudioTracks() ?? const [])
          .where(WebRtcSignalingService.isTrackLive)
          .toList();
      if (liveTracks.isEmpty) {
        final opGen = ++_audioToggleGeneration;
        bool hasMic = await PermissionsHelper.hasMicPermission();
        if (!hasMic) {
          hasMic = await PermissionsHelper.requestMic();
        }
        if (!mounted || _isDisposed || _isEnding) return;
        if (!hasMic) {
          if (mounted) {
            MekaarSnackbar.warning(
              context,
              'Izin mikrofon diperlukan untuk mengaktifkan mikrofon.',
            );
          }
          setState(() => _isMuted = true);
          _sendCurrentMediaState();
          return;
        }
        final attached =
            await _signaling?.acquireAndAttachAudioTrack() ?? false;
        if (!mounted || _isDisposed || _isEnding) return;
        if (opGen != _audioToggleGeneration) {
          final liveNow = (_signaling?.localStream?.getAudioTracks() ?? const [])
              .where(WebRtcSignalingService.isTrackLive)
              .toList();
          setState(() => _isMuted = liveNow.isEmpty || !liveNow.first.enabled);
          _sendCurrentMediaState();
          return;
        }
        final liveAfterAudio =
            (_signaling?.localStream?.getAudioTracks() ?? const [])
                .where(WebRtcSignalingService.isTrackLive)
                .toList();
        final audioActuallyOn =
            attached && liveAfterAudio.isNotEmpty && liveAfterAudio.first.enabled;
        setState(() => _isMuted = !audioActuallyOn);
        if (!audioActuallyOn && mounted) {
          MekaarSnackbar.info(
            context,
            'Gagal mengaktifkan kembali mikrofon.',
          );
        }
        _sendCurrentMediaState();
        return;
      }
      final enabled = !liveTracks.first.enabled;
      for (final track in liveTracks) {
        track.enabled = enabled;
      }
      final nextMuted = !enabled;
      if (mounted) {
        setState(() => _isMuted = nextMuted);
        HapticService.trigger(MekaarHapticIntent.selection);
      } else {
        _isMuted = nextMuted;
      }
      _sendCurrentMediaState();
    } catch (_) {
      if (mounted && !_isDisposed) {
        setState(() => _isMuted = true);
        MekaarSnackbar.error(context, 'Gagal mengubah status mikrofon.');
      }
      _sendCurrentMediaState();
    } finally {
      _isTogglingAudio = false;
    }
  }

  Future<void> _onAudioOutputTapped() async {
    if (!_mediaReady || _isEnding) {
      return;
    }
    final devices = await _enumerateAudioOutputs();
    if (!mounted || _isDisposed || _isEnding) return;

    final hasBtPerm = await PermissionsHelper.hasBluetoothConnectPermission();
    if (!mounted || _isDisposed || _isEnding) return;

    final hasBluetoothDevice =
        devices.any((d) => d.kind == audioOutputBluetooth);
    final showBtPrompt = !hasBtPerm && !hasBluetoothDevice;

    if (!shouldOpenAudioOutputPicker(
      devices,
      showBluetoothPermissionPrompt: showBtPrompt,
    )) {
      final nextKind = _activeAudioOutputKind == audioOutputSpeaker
          ? audioOutputEarpiece
          : audioOutputSpeaker;
      final ok = await _selectAudioOutput(nextKind);
      if (!ok || !mounted || _isDisposed || _isEnding) return;
      setState(() {
        _activeAudioOutputKind = nextKind;
        _activeAudioOutputLabel = defaultAudioOutputLabel(nextKind);
        _hasUserManuallySelectedAudioOutput = true;
      });
      _syncScreenAndProximityPolicy();
      HapticService.trigger(MekaarHapticIntent.selection);
      return;
    }

    final sheetDevices = devices.isNotEmpty
        ? devices
        : [
            CallAudioOutputDevice.fromRaw(
              deviceId: audioOutputSpeaker,
              label: 'Speaker',
            ),
            CallAudioOutputDevice.fromRaw(
              deviceId: audioOutputEarpiece,
              label: 'Earpiece',
            ),
          ];

    final selection = await CallAudioOutputSheet.show(
      context: context,
      devices: sheetDevices,
      activeKind: _activeAudioOutputKind,
      showBluetoothPermissionPrompt: showBtPrompt,
    );
    if (selection == null || !mounted || _isDisposed || _isEnding) return;

    if (selection.requestBluetoothPermission) {
      final granted = await PermissionsHelper.requestBluetoothConnect();
      if (!mounted || _isDisposed || _isEnding) return;
      if (!granted) {
        final permanent =
            await PermissionsHelper.isBluetoothConnectPermanentlyDenied();
        if (permanent && mounted) {
          MekaarSnackbar.info(
            context,
            'Izin Bluetooth diblokir. Aktifkan di Pengaturan.',
          );
          await PermissionsHelper.openSettings();
        }
        return;
      }

      final refreshed = await _enumerateAudioOutputs();
      if (!mounted || _isDisposed || _isEnding) return;
      final btDevice = refreshed.cast<CallAudioOutputDevice?>().firstWhere(
        (d) => d?.kind == audioOutputBluetooth,
        orElse: () => null,
      );
      if (btDevice != null) {
        final ok = await _selectAudioOutput(btDevice.deviceId);
        if (ok && mounted && !_isEnding) {
          setState(() {
            _activeAudioOutputKind = btDevice.kind;
            _activeAudioOutputLabel = btDevice.label;
            _hasUserManuallySelectedAudioOutput = true;
          });
          _syncScreenAndProximityPolicy();
          HapticService.trigger(MekaarHapticIntent.selection);
        }
      } else {
        MekaarSnackbar.info(
          context,
          'Izin Bluetooth aktif. Sambungkan ulang earphone jika belum muncul.',
        );
      }
      return;
    }

    final selected = selection.selectedDevice;
    if (selected == null) return;

    // Verifikasi ulang perangkat masih terhubung tepat sebelum memilih (anti race unplug)
    final latest = await _enumerateAudioOutputs();
    if (!mounted || _isDisposed || _isEnding) return;
    final stillAvailable = latest.cast<CallAudioOutputDevice?>().firstWhere(
      (d) => d?.kind == selected.kind,
      orElse: () => null,
    );
    if (latest.isNotEmpty && stillAvailable == null) {
      MekaarSnackbar.warning(
        context,
        '${selected.label} tidak lagi terhubung.',
      );
      return;
    }

    final targetDevice = stillAvailable ?? selected;
    final ok = await _selectAudioOutput(targetDevice.deviceId);
    if (!ok || !mounted || _isDisposed || _isEnding) return;

    setState(() {
      _activeAudioOutputKind = targetDevice.kind;
      _activeAudioOutputLabel = targetDevice.label;
      _hasUserManuallySelectedAudioOutput = true;
    });
    _syncScreenAndProximityPolicy();
    HapticService.trigger(MekaarHapticIntent.selection);
  }

  void _handleLocalTrackEnded(String kind) {
    if (_isDisposed || _isEnding) return;
    if (kind == 'video') {
      _videoToggleGeneration++;
      final aliveVideo = _signaling?.localStream
              ?.getVideoTracks()
              .where(WebRtcSignalingService.isTrackLive)
              .toList() ??
          const [];
      if (aliveVideo.isNotEmpty) return;
      if (mounted) {
        setState(() {
          _isVideoOn = false;
          _isVideoPausedByWeakSignal = false;
        });
      } else {
        _isVideoOn = false;
        _isVideoPausedByWeakSignal = false;
      }
      _sendCurrentMediaState();
    } else if (kind == 'audio') {
      _audioToggleGeneration++;
      final aliveAudio = _signaling?.localStream
              ?.getAudioTracks()
              .where(WebRtcSignalingService.isTrackLive)
              .toList() ??
          const [];
      if (aliveAudio.isNotEmpty) return;
      if (mounted) {
        setState(() => _isMuted = true);
      } else {
        _isMuted = true;
      }
      _sendCurrentMediaState();
    }
  }

  Future<void> _toggleVideo() async {
    if (!_mediaReady || _isEnding || !_isVideoCall || _isTogglingVideo) {
      return;
    }
    _isTogglingVideo = true;
    try {
      final liveTracks = (_signaling?.localStream?.getVideoTracks() ?? const [])
          .where(WebRtcSignalingService.isTrackLive)
          .toList();
      if (liveTracks.isEmpty) {
        final opGen = ++_videoToggleGeneration;
        // Kamera awalnya ditolak atau track berakhir: periksa izin ulang & beri umpan balik jujur.
        bool hasCam = await PermissionsHelper.hasCameraPermission();
        if (!hasCam) {
          hasCam = await PermissionsHelper.requestCamera();
        }
        if (!mounted || _isDisposed || _isEnding) return;
        if (!hasCam) {
          final isPermanent = await PermissionsHelper.isCameraPermanentlyDenied();
          if (mounted) {
            MekaarSnackbar.warning(
              context,
              isPermanent
                  ? 'Izin kamera diblokir. Aktifkan di Pengaturan untuk menyalakan video.'
                  : 'Izin kamera diperlukan untuk menyalakan video.',
              actionLabel: isPermanent ? 'Pengaturan' : null,
              onAction: isPermanent ? PermissionsHelper.openSettings : null,
            );
          }
          setState(() => _isVideoOn = false);
          _sendCurrentMediaState();
          return;
        }
        final attached =
            await _signaling?.acquireAndAttachVideoTrack() ?? false;
        if (!mounted || _isDisposed || _isEnding) return;
        if (opGen != _videoToggleGeneration) {
          final liveNow = (_signaling?.localStream?.getVideoTracks() ?? const [])
              .where(WebRtcSignalingService.isTrackLive)
              .toList();
          setState(() {
            _isVideoOn = liveNow.isNotEmpty && liveNow.first.enabled;
            if (!_isVideoOn) _isVideoPausedByWeakSignal = false;
          });
          _sendCurrentMediaState();
          return;
        }
        final liveAfterVideo =
            (_signaling?.localStream?.getVideoTracks() ?? const [])
                .where(WebRtcSignalingService.isTrackLive)
                .toList();
        final videoActuallyOn =
            attached && liveAfterVideo.isNotEmpty && liveAfterVideo.first.enabled;
        if (videoActuallyOn) {
          setState(() {
            _isVideoOn = true;
            _isVideoPausedByWeakSignal = false;
          });
          _sendCurrentMediaState();
          HapticService.trigger(MekaarHapticIntent.selection);
        } else {
          setState(() {
            _isVideoOn = false;
            _isVideoPausedByWeakSignal = false;
          });
          MekaarSnackbar.info(
            context,
            'Izin kamera aktif. Mulai ulang panggilan video untuk mengaktifkan kamera.',
          );
          _sendCurrentMediaState();
        }
        return;
      }
      final enabled = !_isVideoOn;
      if (!enabled) {
        for (final track in liveTracks) {
          track.enabled = false;
        }
        if (mounted) {
          setState(() {
            _isVideoOn = false;
            _isVideoPausedByWeakSignal = false;
          });
          HapticService.trigger(MekaarHapticIntent.selection);
        } else {
          _isVideoOn = false;
          _isVideoPausedByWeakSignal = false;
        }
        _sendCurrentMediaState();
        return;
      }

      final prevLevel = _senderQualityController.currentLevel;
      final syncedLevel = _senderQualityController.syncOnCameraEnabled(
        isCellularOrUnknown: _isCurrentNetworkCellularOrUnknown,
      );
      if (syncedLevel != prevLevel) {
        _diagnosticsCollector.recordLadderTransition(
          fromLevel: prevLevel,
          toLevel: syncedLevel,
          reason: 'camera_enabled',
        );
      }
      final shouldEnableTracks = !_isAppInBackground;
      for (final track in liveTracks) {
        track.enabled = shouldEnableTracks;
      }
      if (mounted) {
        setState(() {
          _isVideoOn = true;
          _isVideoPausedByWeakSignal = false;
        });
        HapticService.trigger(MekaarHapticIntent.selection);
      } else {
        _isVideoOn = true;
        _isVideoPausedByWeakSignal = false;
      }
      unawaited(_signaling?.applyVideoQualityLevel(syncedLevel));
      if (_isConnected && _statsPollTimer == null) {
        _startStatsPolling();
      }
      _sendCurrentMediaState();
    } catch (_) {
      if (mounted && !_isDisposed) {
        setState(() => _isVideoOn = false);
        MekaarSnackbar.error(context, 'Gagal mengaktifkan kamera.');
      }
      _sendCurrentMediaState();
    } finally {
      _isTogglingVideo = false;
    }
  }

  Future<void> _switchCamera() async {
    if (!_mediaReady || _isEnding || !_isVideoCall || _isSwitchingCamera) {
      return;
    }
    final liveTracks = (_signaling?.localStream?.getVideoTracks() ?? const [])
        .where(WebRtcSignalingService.isTrackLive)
        .toList();
    if (liveTracks.isEmpty) return;
    _isSwitchingCamera = true;
    try {
      final isFront = await Helper.switchCamera(liveTracks.first);
      if (mounted) {
        setState(() => _isFrontCamera = isFront);
        HapticService.trigger(MekaarHapticIntent.selection);
      }
    } catch (e) {
      debugPrint('[CallScreen] Gagal membalikkan kamera: $e');
    } finally {
      _isSwitchingCamera = false;
    }
  }

  void _onCameraButtonTapped() {
    if (!_mediaReady || _isEnding) return;
    if (_isVideoCall) {
      _toggleVideo();
    } else {
      HapticService.trigger(MekaarHapticIntent.selection);
      MekaarSnackbar.info(
        context,
        'Ini panggilan suara. Mulai panggilan video untuk kamera.',
      );
    }
  }

  Future<void> _hangup() async {
    if (!_isConnected && _connectedAt == null) {
      _isNormalPreConnectCancelOrDecline = true;
    }
    HapticService.trigger(MekaarHapticIntent.destructive);
    final userId = _myUserId;
    try {
      await _runUnifiedTerminal(
        statusLabel: 'Mengakhiri panggilan...',
        sendRemoteHangup: userId != null && userId.isNotEmpty,
        dbStatusIfNotConnected: widget.isCaller ? 'missed' : 'failed',
        skipDbWrite: false,
        endAsConnectedIfStarted: true,
      );
    } catch (e) {
      // Error DB sengaja dilempar dari koordinator agar status tidak ditandai
      // completed dan retry berikutnya tetap menulis; UI tidak boleh crash.
      debugPrint('[CALL_HANGUP] Terminal DB tertunda (retryable): ${e.runtimeType}');
    }
  }

  void _finishCall(String status) {
    unawaited(
      _runUnifiedTerminal(
        statusLabel: status,
        sendRemoteHangup: false,
        skipDbWrite: true,
      ).catchError((_) {}),
    );
  }

  void _popOnce() {
    if (_hasPopped) {
      return;
    }
    _hasPopped = true;
    if (!mounted) {
      // Tetap tutup sesi overlay ber-token meski widget sudah unmounted.
      if (widget.onCallClosed != null) {
        widget.onCallClosed!();
      }
      return;
    }
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.onCallClosed != null) {
        widget.onCallClosed!();
      } else if (mounted && Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    });
  }

  @override
  Future<bool> didPopRoute() async {
    if (!widget.isMinimized &&
        widget.onMinimize != null &&
        !_isEnding &&
        !_isDisposed) {
      widget.onMinimize!();
      return true;
    }
    return super.didPopRoute();
  }

  bool _cachedIsCallVaulted = true;
  bool _hasCachedCallVaulted = false;

  void _refreshCallVaultedCache() {
    if (!mounted || _isDisposed) return;
    final otherUserId = widget.isCaller ? widget.receiverId : widget.callerId;
    try {
      final tri = VaultIsolationHelper.evaluateCallVaultTriState(
        ref,
        roomId: widget.roomId,
        otherUserId: otherUserId,
      );
      _hasCachedCallVaulted = tri.isKnown;
      _cachedIsCallVaulted = !tri.isKnown || tri.isVaulted;
    } catch (_) {
      // Fail-closed: bila status vault tidak dapat dibaca, anggap unknown/dikecualikan.
      _hasCachedCallVaulted = false;
      _cachedIsCallVaulted = true;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _refreshCallVaultedCache();
    _loadAvatarIfSafe();
  }

  void _submitCallDiagnosticIfEligible() {
    if (_hasSubmittedCallDiagnostic) return;
    _hasSubmittedCallDiagnostic = true;
    final otherUserId = widget.isCaller ? widget.receiverId : widget.callerId;
    if (mounted && !_isDisposed) {
      _refreshCallVaultedCache();
    }
    final isVaulted = _hasCachedCallVaulted ? _cachedIsCallVaulted : true;
    if (!_hasCachedCallVaulted ||
        isVaulted ||
        widget.isVaultMasked ||
        OptInDiagnosticsService.instance.isRoomExcluded(
          widget.roomId,
          peerUserId: otherUserId,
        )) {
      return;
    }

    final wasConnected = _connectedAt != null || _isConnected;
    final decision = resolveCallDiagnosticSubmissionDecision(
      wasConnected: wasConnected,
      isNormalPreConnectCancelOrDecline: _isNormalPreConnectCancelOrDecline,
      recordedFailureStage: _diagnosticFailureStage,
    );
    if (!decision.shouldSubmit) {
      return; // Keputusan 1A: batal-sendiri / declined / busy tanpa gagal teknis
    }
    final failureStage = decision.failureStage;

    final snap = _diagnosticsCollector.latestSnapshot;
    final networkClass = _isCurrentNetworkCellular
        ? 'cellular'
        : (!_isCurrentNetworkCellularOrUnknown ? 'wifi' : 'unknown');
    final pair = snap.selectedPair;
    final selectedCandidateType =
        CallDiagnosticsCollector.classifySelectedCandidateType(pair);
    final selectedProtocol =
        pair?.relayProtocol ?? pair?.protocol ?? 'unknown';
    final turnFetchResult =
        OptInDiagnosticsService.mapTurnFetchOutcome(snap.turnFetchOutcome);
    final callKind = _isVideoCall ? 'video' : 'voice';

    if (!wasConnected) {
      unawaited(
        OptInDiagnosticsService.instance.submitCallDiagnostic(
          callKind: callKind,
          connected: false,
          networkClass: networkClass,
          failureStage: failureStage,
          selectedCandidateType: selectedCandidateType,
          selectedProtocol: selectedProtocol,
          turnFetchResult: turnFetchResult,
          iceRestartCount: snap.iceRestartCount,
          dataSaverEnabled: snap.dataSaverEnabled,
        ),
      );
      return;
    }

    final durationSeconds = _connectedAt != null
        ? DateTime.now().difference(_connectedAt!).inSeconds.clamp(0, 1 << 30)
        : 0;
    final videoCodec = OptInDiagnosticsService.normalizeVideoCodec(
      snap.videoOutboundCodec?.mimeType ?? snap.videoInboundCodec?.mimeType,
    );
    final audioCodec = OptInDiagnosticsService.normalizeAudioCodec(
      snap.audioOutboundCodec?.mimeType ?? snap.audioInboundCodec?.mimeType,
    );

    unawaited(
      OptInDiagnosticsService.instance.submitCallDiagnostic(
        callKind: callKind,
        connected: true,
        networkClass: networkClass,
        failureStage: 'none',
        durationSeconds: durationSeconds,
        videoCodec: videoCodec,
        audioCodec: audioCodec,
        selectedCandidateType: selectedCandidateType,
        selectedProtocol: selectedProtocol,
        turnFetchResult: turnFetchResult,
        endLadderLevel: snap.currentLadderLevel,
        ladderTransitions: snap.totalLadderTransitions,
        iceRestartCount: snap.iceRestartCount,
        dataSaverEnabled: snap.dataSaverEnabled,
        receiverQualityRequests: snap.remoteQualityRequestsReceived,
        freezeCount: snap.maxFreezeCount,
        avgRttMs: snap.avgRttMs,
        lossPctX10: snap.avgLossPctX10,
        avgJitterMs: snap.avgJitterMs,
        qualityLimitationReason:
            snap.outboundVideo?.qualityLimitationReason ?? 'none',
      ),
    );
  }

  Future<void> _cleanUp() async {
    if (_isCleanedUp) {
      return;
    }
    _isCleanedUp = true;
    ActiveCallHangupCoordinator.instance.unregisterHangupHandler(
      _hangupBeforeSignOut,
      ownerToken: _effectiveOwnerToken,
    );
    _submitCallDiagnosticIfEligible();
    _callingHandshakeTimer?.cancel();
    _callTimeoutTimer?.cancel();
    _statusPollingTimer?.cancel();
    _durationTimer?.cancel();
    _deviceChangeDebounceTimer?.cancel();
    try {
      navigator.mediaDevices.ondevicechange = null;
    } catch (_) {}
    final statusCh = _statusChannel;
    _statusChannel = null;
    if (statusCh != null) {
      try {
        Supabase.instance.client.removeChannel(statusCh);
      } catch (_) {
        try {
          statusCh.unsubscribe();
        } catch (_) {}
      }
    }

    // Reset activeCallIdProvider & ongoing notification hanya bila dimiliki sesi ini.
    final ownerToken = _effectiveOwnerToken;
    try {
      final ActiveCallIdController activeNotifier =
          _cachedActiveCallNotifier ?? ref.read(activeCallIdProvider.notifier);
      activeNotifier.clearForOwner(
        ownerToken,
        expectedCallId: _currentCallId ?? widget.callId,
      );
    } catch (_) {}

    if (ownerToken != null &&
        CallOwnershipCoordinator.instance.isOwnedBy(ownerToken)) {
      unawaited(PushNotificationService.syncCallActive(false, ownerToken: ownerToken));
      unawaited(PushNotificationService.stopOngoingCallNotification(ownerToken: ownerToken));
      CallOwnershipCoordinator.instance.release(ownerToken);
    }
    NotificationService.cancelIncomingCallNotification(
      callId: _currentCallId ?? widget.callId,
    );
    final signaling = _signaling;
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _stopStatsPolling();
    if (signaling != null) {
      signaling.onLocalStream = null;
      signaling.onRemoteStream = null;
      signaling.onDtlsFingerprintReady = null;
      signaling.onRemoteMediaStateChanged = null;
      signaling.onRemoteVideoStateChanged = null;
      signaling.onRemoteVideoQualityRequest = null;
      signaling.onCallStateChange = null;
      signaling.onIceRestartFailed = null;
      signaling.onIceRestartOrNetworkChanged = null;
      signaling.onHangup = null;
      await signaling.cleanUp();
    }
    // W3c: Bersihkan registri envelope HANYA sesudah signaling benar-benar berhenti.
    CallAuthEnvelopeRegistry.clear(_currentCallId ?? widget.callId);
    _remoteMicMuted = false;
    _remoteVideoState = CallVideoMediaState.active;
    _isAppInBackground = false;
    _isCurrentNetworkCellularOrUnknown = true;
    _isCurrentNetworkCellular = false;
    _isCallDataSaverActive = false;
    _showDataSaverSuggestion = false;
    _hasRecordedDegradationPreference = false;
    _receiverQualityAdvisor.reset();
    _mediaStallDetector.reset();
    _dataSaverSuggestionTracker.reset();
    _senderQualityController.setDataSaverEnabled(false);
    _senderQualityController.reset();
    _diagnosticsCollector.reset();
    _isVideoPausedByWeakSignal = false;
    if (!_isDisposed) {
      _callDurationSeconds.value = 0;
    }
    if (_localRendererInitialized) {
      _localRenderer.srcObject = null;
    }
    if (_remoteRendererInitialized) {
      _remoteRenderer.srcObject = null;
    }
    _remoteStreamAttachment.clear();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isDisposed) return;
    final localStream = _localRenderer.srcObject;
    if (localStream == null) return;

    switch (state) {
      case AppLifecycleState.paused:
        // Hanya jeda kamera lokal saat app benar-benar di background (paused),
        // bukan saat inactive (notifikasi/dialog sistem) agar layar lawan tidak hitam.
        _isAppInBackground = true;
        for (final track in localStream.getVideoTracks()) {
          track.enabled = false;
        }
        _sendCurrentMediaState();
        break;
      case AppLifecycleState.inactive:
        break;
      case AppLifecycleState.resumed:
        _isAppInBackground = false;
        // Restore local video tracks when app returns to foreground if video was enabled
        // and not currently paused due to weak signal (tingkat jeda).
        if (_isVideoOn && !_isVideoPausedByWeakSignal) {
          final liveVideo = localStream
              .getVideoTracks()
              .where(WebRtcSignalingService.isTrackLive)
              .toList();
          if (liveVideo.isEmpty) {
            if (mounted) {
              setState(() => _isVideoOn = false);
            } else {
              _isVideoOn = false;
            }
          } else {
            for (final track in liveVideo) {
              track.enabled = true;
            }
            unawaited(
              _signaling?.applyVideoQualityLevel(
                _senderQualityController.currentLevel,
              ),
            );
          }
        }
        _sendCurrentMediaState();
        break;
      default:
        break;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _isDisposed = true;
    _callingHandshakeTimer?.cancel();
    _callingHandshakeTimer = null;
    _callTimeoutTimer?.cancel();
    _callTimeoutTimer = null;
    _statusPollingTimer?.cancel();
    _statusPollingTimer = null;
    _durationTimer?.cancel();
    _durationTimer = null;
    _statsPollTimer?.cancel();
    _statsPollTimer = null;
    _statsPollGeneration++;
    _connectivitySub?.cancel();
    _connectivitySub = null;
    _authSub?.cancel();
    _authSub = null;
    if (!_isEnding) {
      unawaited(
        _runUnifiedTerminal(
          statusLabel: 'Panggilan berakhir',
          sendRemoteHangup: true,
          skipDbWrite: false,
          endAsConnectedIfStarted: true,
          dbStatusIfNotConnected: 'failed',
        ).catchError((_) {}),
      );
    } else {
      _cleanUp();
    }
    _callDurationSeconds.dispose();
    if (_localRendererInitialized) {
      _localRenderer.srcObject = null;
      _localRenderer.dispose();
      _localRendererInitialized = false;
    }
    if (_remoteRendererInitialized) {
      _remoteRenderer.srcObject = null;
      _remoteRenderer.dispose();
      _remoteRendererInitialized = false;
    }
    unawaited(
      WakelockService.disableProximityScreenOff(
        waitForNoProximity: true,
        ownerToken: _effectiveOwnerToken,
      ),
    );
    unawaited(WakelockService.disable(ownerToken: _effectiveOwnerToken));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(
      activeCallOverlayProvider.select((s) => s.hangupRequestCount),
      (prev, next) {
        if (prev != null && next > prev && !_isEnding && !_isDisposed) {
          _hangup();
        }
      },
    );

    final protection = ref
        .watch(roomScreenProtectionProvider(widget.roomId))
        .valueOrNull;
    // Pantau perubahan status vault/unlock secara reaktif agar seluruh permukaan,
    // badge, dan notifikasi ongoing ikut berubah secara konsisten.
    ref.watch(unlockedVaultSlotsProvider);
    ref.watch(privateVaultUnlockedProvider);
    ref.watch(hiddenRoomIdsProvider);
    ref.watch(hiddenContactUserIdsProvider);
    try {
      ref.watch(userContactsProvider);
    } catch (_) {}
    try {
      ref.watch(authProvider.select((s) => s.isGuestActive));
    } catch (_) {}
    try {
      ref.watch(autoLockControllerProvider.select((s) => s.isLockScreenActive));
    } catch (_) {}
    final displayIdentity = _resolveDisplayIdentity();
    if (displayIdentity.canFetchAvatar &&
        _avatarUrl == null &&
        !_isLoadingAvatar) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_isDisposed && !_isEnding) {
          _loadAvatarIfSafe();
        }
      });
    }
    if (_connectedAt != null || (_currentCallId ?? widget.callId ?? '').isNotEmpty) {
      _syncOngoingNotificationIdentityIfChanged(displayIdentity);
    }

    if (widget.isMinimized) {
      if (_shouldHideMiniOverlay()) {
        return const SizedBox.shrink();
      }
      return _buildMinimizedPipOverlay(context, displayIdentity);
    }
    final media = MediaQuery.of(context);
    final controlsVisible = _controlsVisibleFor(context);
    final showRemoteVideo =
        _isVideoCall &&
        _hasRemoteVideoTrack &&
        _remoteVideoState == CallVideoMediaState.active;
    const selfViewSize = Size(120, 160);
    final selfViewInsets = EdgeInsets.only(
      left: media.padding.left,
      right: media.padding.right,
      top: media.padding.top + 64,
      bottom: media.padding.bottom + (controlsVisible ? 128 : 16),
    );
    final defaultSelfViewOffset = Offset(
      media.size.width - selfViewInsets.right - selfViewSize.width - 12,
      selfViewInsets.top + 12,
    );
    final svMinX = selfViewInsets.left + 12;
    final svMaxX =
        (media.size.width - selfViewInsets.right - selfViewSize.width - 12)
            .clamp(svMinX, double.infinity);
    final svMinY = selfViewInsets.top + 12;
    final svMaxY =
        (media.size.height - selfViewInsets.bottom - selfViewSize.height - 12)
            .clamp(svMinY, double.infinity);
    final rawSelfViewOffset = _selfViewOffset ?? defaultSelfViewOffset;
    final resolvedSelfViewOffset = _isDraggingSelfView
        ? Offset(
            rawSelfViewOffset.dx.clamp(svMinX, svMaxX).toDouble(),
            rawSelfViewOffset.dy.clamp(svMinY, svMaxY).toDouble(),
          )
        : clampAndSnapPipOffset(
            offset: rawSelfViewOffset,
            screenSize: media.size,
            padding: selfViewInsets,
            pipSize: selfViewSize,
          );
    return PopScope(
      canPop: _allowPop,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          if (widget.onMinimize != null && !_isEnding) {
            widget.onMinimize!();
          } else {
            _hangup();
          }
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // 0. Live region tunggal untuk status panggilan (mencegah pengumuman ganda)
            Positioned(
              top: 0,
              left: 0,
              child: Semantics(
                key: const ValueKey('call_status_live_region'),
                container: true,
                liveRegion: true,
                label: _isReconnecting
                    ? '$_displayCallStatus, jaringan sedang dipulihkan'
                    : _displayCallStatus,
                child: const SizedBox(width: 1, height: 1),
              ),
            ),

            // 1. Lapisan Background (Stream video penuh atau Background Blur Dinamis)
            if (showRemoteVideo)
              Positioned.fill(
                child: Semantics(
                  button: _canHideControls,
                  label: controlsVisible
                      ? 'Sembunyikan kontrol panggilan'
                      : 'Tampilkan kontrol panggilan',
                  onTap: _canHideControls ? _toggleControlsVisibility : null,
                  child: MekaarFocusable(
                    enabled: _canHideControls,
                    showFocusHighlight: false,
                    onActivate: _toggleControlsVisibility,
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onTap: _toggleControlsVisibility,
                      child: RTCVideoView(
                        _remoteRenderer,
                        objectFit:
                            RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                      ),
                    ),
                  ),
                ),
              )
            else
              Positioned.fill(
                child: _buildCallBackground(displayIdentity),
              ),

            // Gradient overlay halus jika video aktif
            if (showRemoteVideo)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    opacity: controlsVisible ? 1.0 : 0.35,
                    duration: context.motion(MekaarMotion.fast),
                    child: Container(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [
                            Colors.black.withValues(alpha: 0.6),
                            Colors.transparent,
                            Colors.black.withValues(alpha: 0.8),
                          ],
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                        ),
                      ),
                    ),
                  ),
                ),
              ),

            // 2. Bar Atas: Tombol Minimize, E2EE Emoji Badge & Screen Protection Badge
            Positioned(
              top: 8,
              left: 16,
              right: 16,
              child: ExcludeSemantics(
                excluding: !controlsVisible,
                child: IgnorePointer(
                  ignoring: !controlsVisible,
                  child: AnimatedOpacity(
                    opacity: controlsVisible ? 1.0 : 0.0,
                    duration: context.motion(MekaarMotion.fast),
                    child: SafeArea(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (widget.onMinimize != null && !_isEnding) ...[
                                Semantics(
                                  label: 'Minimalkan panggilan',
                                  button: true,
                                  excludeSemantics: true,
                                  onTap: () {
                                    HapticService.trigger(
                                      MekaarHapticIntent.selection,
                                    );
                                    widget.onMinimize!();
                                  },
                                  child: Tooltip(
                                    message: 'Minimalkan panggilan',
                                    excludeFromSemantics: true,
                                    child: Material(
                                      color: Colors.black.withValues(alpha: 0.45),
                                      shape: const CircleBorder(),
                                      child: InkWell(
                                        customBorder: const CircleBorder(),
                                        onTap: () {
                                          HapticService.trigger(
                                            MekaarHapticIntent.selection,
                                          );
                                          widget.onMinimize!();
                                        },
                                        child: const SizedBox(
                                          width: 48,
                                          height: 48,
                                          child: Icon(
                                            Icons.keyboard_arrow_down_rounded,
                                            color: Colors.white,
                                            size: 24,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                              Builder(
                                builder: (_) {
                                  final coord = _authCoordinator;
                                  final myUid = _myUserId ?? '';
                                  final peerUid = widget.isCaller
                                      ? widget.receiverId
                                      : widget.callerId;
                                  final cId = _currentCallId ?? '';
                                  final resolved = _resolveDisplayIdentity();

                                  CallE2eeBadgeMode badgeMode =
                                      CallE2eeBadgeMode.preparing;
                                  List<String>? sasEmojis;
                                  bool showKeyWarn = false;

                                  if (coord != null) {
                                    if (coord.mode ==
                                        CallAuthMode.authenticatedV2) {
                                      if (coord.bothSdpsVerified &&
                                          coord.localIdentity != null &&
                                          coord.peerBundle != null) {
                                        final local = coord.localIdentity!;
                                        final peer = coord.peerBundle!;
                                        sasEmojis = CallE2eeHelper
                                            .computeAuthenticatedCallSasEmojis(
                                          callId: cId,
                                          partyA: CallSasParty(
                                            userId: myUid,
                                            x25519: local.x25519,
                                            ed25519: local.ed25519,
                                            fingerprintsHex64:
                                                coord.localVerifiedFingerprints!,
                                          ),
                                          partyB: CallSasParty(
                                            userId: peerUid,
                                            x25519: peer.x25519,
                                            ed25519: peer.ed25519,
                                            fingerprintsHex64:
                                                coord.remoteVerifiedFingerprints!,
                                          ),
                                        );
                                        if (sasEmojis != null &&
                                            sasEmojis.length == 8) {
                                          badgeMode = coord.identityTrustState ==
                                                  CallPeerIdentityTrustState
                                                      .verified
                                              ? CallE2eeBadgeMode
                                                  .authenticatedVerified
                                              : CallE2eeBadgeMode
                                                  .authenticatedUnverified;
                                          showKeyWarn =
                                              coord.showKeyChangeWarning;
                                        }
                                      }
                                    } else if (coord.mode ==
                                        CallAuthMode.legacyUnauthenticated) {
                                      final lFps = coord.legacyLocalFingerprints;
                                      final rFps = coord.legacyRemoteFingerprints;
                                      if (lFps != null &&
                                          lFps.isNotEmpty &&
                                          rFps != null &&
                                          rFps.isNotEmpty) {
                                        badgeMode = CallE2eeBadgeMode
                                            .legacyUnauthenticated;
                                        sasEmojis = CallE2eeHelper
                                            .computeLegacyCallSasEmojis(
                                          callId: cId,
                                          userId1: myUid,
                                          fingerprints1Hex64: lFps,
                                          userId2: peerUid,
                                          fingerprints2Hex64: rFps,
                                        );
                                      } else if (_dtlsCombinedFingerprint !=
                                          null) {
                                        badgeMode = CallE2eeBadgeMode
                                            .legacyUnauthenticated;
                                      }
                                    }
                                  }

                                  return CallE2eeBadge(
                                    callId: cId,
                                    myUserId: myUid,
                                    remoteUserId: peerUid,
                                    chatName: resolved.displayName,
                                    sdpFingerprint: _dtlsCombinedFingerprint,
                                    modeOverride: badgeMode,
                                    sasEmojisOverride: sasEmojis,
                                    showKeyChangeWarning: showKeyWarn,
                                    diagnosticsSummaryBuilder: () =>
                                        _diagnosticsCollector
                                            .toSanitizedReportText(),
                                    isCallDataSaverEnabled: _isVideoCall
                                        ? _isCallDataSaverActive
                                        : null,
                                    onToggleCallDataSaver: _isVideoCall
                                        ? _setCallDataSaverForSession
                                        : null,
                                  );
                                },
                              ),
                            ],
                          ),
                          if (protection?.effective ?? true)
                            Flexible(
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: ScreenProtectionStatusBadge(
                                  label:
                                      protection?.statusLabel ?? 'Proteksi aktif',
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // Pill/chip/banner status atas & blok Avatar disatukan dalam satu tumpukan
            // terjangkar atas agar tidak pernah saling menimpa pada textScaler besar,
            // layar pendek, atau landscape.
            Positioned(
              top: 64,
              left: 20,
              right: 20,
              bottom: showRemoteVideo ? null : 136,
              child: SafeArea(
                bottom: false,
                child: CallTopOverlayStack(
                  showRemoteVideo: showRemoteVideo,
                  isVideoCall: _isVideoCall,
                  isVideoOn: _isVideoOn,
                  isReconnecting: _isReconnecting,
                  remoteMicMuted: _remoteMicMuted,
                  isWeakConnection: _isWeakConnection,
                  isVideoPausedByWeakSignal: _isVideoPausedByWeakSignal,
                  showDataSaverSuggestion:
                      _showDataSaverSuggestion && !_isCallDataSaverActive,
                  chatName: displayIdentity.displayName,
                  reconnectingLabel: _displayCallStatus,
                  onAcceptDataSaver: () => _setCallDataSaverForSession(true),
                  onDismissDataSaver: () {
                    _dataSaverSuggestionTracker.dismiss();
                    if (mounted) {
                      setState(() => _showDataSaverSuggestion = false);
                    } else {
                      _showDataSaverSuggestion = false;
                    }
                  },
                  avatarSection: showRemoteVideo
                      ? null
                      : Column(
                          key: const Key('call_remote_avatar_block'),
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.35),
                                    blurRadius: 28,
                                    spreadRadius: 2,
                                    offset: const Offset(0, 10),
                                  ),
                                ],
                              ),
                              child: displayIdentity.isMasked
                                  ? Container(
                                      width: 110,
                                      height: 110,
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
                                      child: const Center(
                                        child: Icon(
                                          MekaarIcons.shield,
                                          size: 52,
                                          color: MekaarColors.guardianTeal,
                                        ),
                                      ),
                                    )
                                  : Avatar(
                                      initial:
                                          displayIdentity.avatarInitial ?? 'M',
                                      imageUrl: displayIdentity.avatarUrl,
                                      size: 110,
                                    ),
                            ),
                            const SizedBox(height: 24),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                if (_statusIsError) ...[
                                  const Icon(
                                    MekaarIcons.errorOutline,
                                    color: MekaarColors.errorDarkInk,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 6),
                                ] else if (_isReconnecting) ...[
                                  const Icon(
                                    Icons.sync_rounded,
                                    color: MekaarColors.stealthWarning,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 6),
                                ],
                                Flexible(
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      Flexible(
                                        child: Text(
                                          _displayCallStatus,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontSize: 15,
                                            color: _statusIsError
                                                ? MekaarColors.errorDarkInk
                                                : (_isReconnecting
                                                      ? MekaarColors
                                                            .stealthWarning
                                                      : Colors.white70),
                                            letterSpacing: 0.3,
                                          ),
                                        ),
                                      ),
                                      if (_connectedAt != null)
                                        ValueListenableBuilder<int>(
                                          valueListenable: _callDurationSeconds,
                                          builder: (context, seconds, _) =>
                                              Text(
                                                ' (${formatCallDurationClock(seconds)})',
                                                style: const TextStyle(
                                                  fontSize: 15,
                                                  color: Colors.white70,
                                                  letterSpacing: 0.3,
                                                ),
                                              ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Text(
                              displayIdentity.displayName,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 26,
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                letterSpacing: 0.4,
                              ),
                            ),
                            if (_isVideoCall &&
                                _hasRemoteVideoTrack &&
                                _remoteVideoState !=
                                    CallVideoMediaState.active) ...[
                              const SizedBox(height: 12),
                              CallRemoteVideoPlaceholder(
                                chatName: displayIdentity.displayName,
                                videoState: _remoteVideoState,
                              ),
                            ],
                            if (_remoteMicMuted) ...[
                              const SizedBox(height: 12),
                              CallRemoteMutedChip(
                                chatName: displayIdentity.displayName,
                              ),
                            ],
                          ],
                        ),
                ),
              ),
            ),

            // 4. Video PiP Self-View (dapat digeser & snap sudut) & Flip Camera
            if (_isVideoCall &&
                _isVideoOn &&
                !_isVideoPausedByWeakSignal &&
                _localRenderer.srcObject != null) ...[
              Positioned(
                left: resolvedSelfViewOffset.dx,
                top: resolvedSelfViewOffset.dy,
                width: selfViewSize.width,
                height: selfViewSize.height,
                child: GestureDetector(
                  onPanStart: (_) {
                    setState(() {
                      _isDraggingSelfView = true;
                      _selfViewOffset = resolvedSelfViewOffset;
                    });
                  },
                  onPanUpdate: (details) {
                    final current = _selfViewOffset ?? resolvedSelfViewOffset;
                    setState(() {
                      _selfViewOffset = current + details.delta;
                    });
                  },
                  onPanEnd: (_) {
                    final current = _selfViewOffset ?? resolvedSelfViewOffset;
                    setState(() {
                      _isDraggingSelfView = false;
                      _selfViewOffset = clampAndSnapPipOffset(
                        offset: current,
                        screenSize: media.size,
                        padding: selfViewInsets,
                        pipSize: selfViewSize,
                      );
                    });
                  },
                  onPanCancel: () {
                    setState(() => _isDraggingSelfView = false);
                  },
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: 0.25),
                        width: 1.5,
                      ),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(16),
                      child: RTCVideoView(
                        _localRenderer,
                        mirror: shouldMirrorLocalCameraPreview(
                          isFrontCamera: _isFrontCamera,
                        ),
                        objectFit:
                            RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                      ),
                    ),
                  ),
                ),
              ),
            ],
            Positioned(
              bottom: 40,
              left: 20,
              right: 20,
              child: ExcludeSemantics(
                excluding: !controlsVisible,
                child: IgnorePointer(
                  ignoring: !controlsVisible,
                child: AnimatedOpacity(
                  opacity: controlsVisible ? 1.0 : 0.0,
                  duration: context.motion(MekaarMotion.fast),
                  child: SafeArea(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_isVideoCall && _isVideoOn) ...[
                          Semantics(
                            label: 'Ganti kamera',
                            button: true,
                            excludeSemantics: true,
                            onTap: _switchCamera,
                            child: Tooltip(
                              message: 'Ganti kamera',
                              excludeFromSemantics: true,
                              child: Material(
                                color: Colors.black.withValues(alpha: 0.45),
                                shape: const CircleBorder(),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: _switchCamera,
                                  child: const SizedBox(
                                    width: 48,
                                    height: 48,
                                    child: Center(
                                      child: Icon(
                                        MekaarIcons.cameraRotate,
                                        color: Colors.white,
                                        size: 22,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 12),
                        ],
                        Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 14,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(32),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.12),
                          width: 1,
                        ),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          // 1. Output Audio (Bluetooth / Headset / Speaker / Earpiece)
                          Expanded(
                            child: _controlButton(
                              icon: _audioOutputIcon(_activeAudioOutputKind),
                              label: shortAudioOutputButtonLabel(
                                _activeAudioOutputKind,
                              ),
                              isActive:
                                  _activeAudioOutputKind != audioOutputEarpiece,
                              onTap: _mediaReady && !_isEnding
                                  ? _onAudioOutputTapped
                                  : null,
                              tooltip:
                                  'Output Audio: $_activeAudioOutputLabel',
                            ),
                          ),
                          // 2. Mikrofon (dipisahkan dari Akhiri pada video call oleh Kamera;
                          //    pada voice call 3 kolom berjarak pusat >= 96dp @360dp)
                          Expanded(
                            child: _controlButton(
                              icon: MekaarIcons.micBold,
                              iconBuilder: _isMuted
                                  ? (color) => MekaarIcons.micOffWidget(
                                        size: 24,
                                        color: color,
                                      )
                                  : null,
                              label: _isMuted ? 'Bisu' : 'Mikrofon',
                              isAlert: _isMuted,
                              onTap:
                                  _mediaReady && !_isEnding ? _toggleMute : null,
                              tooltip: _isMuted
                                  ? 'Nyalakan Mikrofon'
                                  : 'Bisukan Mikrofon',
                            ),
                          ),
                          // 3. Kamera (hanya pada panggilan video)
                          if (_isVideoCall)
                          Expanded(
                            child: _controlButton(
                              icon: MekaarIcons.videocamBold,
                              iconBuilder: (_isVideoCall && !_isVideoOn)
                                  ? (color) => MekaarIcons.videocamOffWidget(
                                        size: 24,
                                        color: color,
                                        cutColor: Colors.white,
                                      )
                                  : null,
                              label: _isVideoOn ? 'Kamera' : 'Kamera Mati',
                              isActive: _isVideoOn,
                              isAlert: !_isVideoOn,
                              onTap: _mediaReady && !_isEnding
                                  ? _onCameraButtonTapped
                                  : null,
                              tooltip: _isVideoOn
                                  ? 'Matikan Kamera'
                                  : 'Nyalakan Kamera',
                            ),
                          ),
                          // 4. Akhiri Panggilan
                          Expanded(
                            child: _controlButton(
                              icon: MekaarIcons.callEnd,
                              label: 'Akhiri',
                              backgroundColor: MekaarColors.sosDeep,
                              iconColor: Colors.white,
                              onTap: _isEnding ? null : _hangup,
                              tooltip: 'Akhiri Panggilan',
                            ),
                          ),
                        ],
                      ),
                    ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            ),
          ],
        ),
      ),
    );
  }

  /// Menghasilkan latar belakang dinamis dengan Gaussian blur tinggi pada avatar kontak
  /// dan ambient dark vignette overlay sesuai estetika referensi modern.
  Widget _buildCallBackground(ResolvedCallDisplayIdentity displayIdentity) {
    final safeAvatarUrl =
        displayIdentity.isMasked ? null : displayIdentity.avatarUrl;
    return Stack(
      fit: StackFit.expand,
      children: [
        // 1. Ambient gradient dasar yang elegan (slate-800 ke deep dark)
        Container(
          decoration: const BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(0, -0.3),
              radius: 1.3,
              colors: [
                Color(0xFF1E293B), // slate-800
                Color(0xFF0F172A), // slate-900
                Color(0xFF050811), // deep slate dark
              ],
            ),
          ),
        ),

        // 2. Avatar blur hanya jika resolver mengizinkan (tidak masked)
        if (safeAvatarUrl != null && safeAvatarUrl.isNotEmpty)
          Positioned.fill(
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 35, sigmaY: 35),
              child: Transform.scale(
                scale: 1.25,
                child: Image.network(
                  safeAvatarUrl,
                  fit: BoxFit.cover,
                  errorBuilder: (context, error, stackTrace) =>
                      const SizedBox.shrink(),
                ),
              ),
            ),
          ),

        // 3. Vignette gelap bertingkat untuk keterbacaan tipografi optimal
        Positioned.fill(
          child: Container(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  Colors.black.withValues(alpha: 0.5),
                  Colors.black.withValues(alpha: 0.3),
                  Colors.black.withValues(alpha: 0.8),
                ],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _controlButton({
    required IconData icon,
    required String label,
    required VoidCallback? onTap,
    Widget Function(Color color)? iconBuilder,
    bool isActive = false,
    bool isAlert = false,
    Color? backgroundColor,
    Color? iconColor,
    String? tooltip,
    double size = 52,
  }) {
    final effectiveBgColor = backgroundColor ??
        (isAlert
            ? Colors.white
            : isActive
                ? Colors.white
                : Colors.white.withValues(alpha: 0.18));
    final effectiveIconColor = iconColor ??
        (isAlert
            ? MekaarColors.sosDeep
            : isActive
                ? Colors.black87
                : Colors.white);

    return Semantics(
      label: tooltip ?? label,
      button: true,
      excludeSemantics: true,
      enabled: onTap != null,
      onTap: onTap,
      child: Tooltip(
        message: tooltip ?? label,
        excludeFromSemantics: true,
        child: Opacity(
          opacity: onTap == null ? 0.4 : 1.0,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(16),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: size,
                    height: size,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: effectiveBgColor,
                    ),
                    child: Center(
                      child: iconBuilder != null
                          ? iconBuilder(effectiveIconColor)
                          : Icon(
                              icon,
                              color: effectiveIconColor,
                              size: 24,
                            ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      color: isAlert ? MekaarColors.errorDarkInk : Colors.white70,
                      letterSpacing: 0.2,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  bool _shouldHideMiniOverlay() {
    if (widget.hideMiniOverlay) return true;
    final routeName = AppNavigator.currentRouteName;
    if (routeName == AppRoutes.pin || routeName == AppRoutes.splash) {
      return true;
    }
    try {
      if (ref.read(autoLockControllerProvider).isLockScreenActive) return true;
    } catch (_) {}
    return false;
  }

  String get _miniStatusText {
    if (_connectedAt != null) {
      final seconds = DateTime.now().difference(_connectedAt!).inSeconds;
      final m = (seconds ~/ 60).toString().padLeft(2, '0');
      final s = (seconds % 60).toString().padLeft(2, '0');
      return '$m:$s';
    }
    return _callStatus;
  }

  bool get _hasRemoteVideoTrack {
    final stream = _remoteRenderer.srcObject;
    return stream != null && stream.getVideoTracks().isNotEmpty;
  }

  Widget _buildMinimizedPipOverlay(
    BuildContext context,
    ResolvedCallDisplayIdentity displayIdentity,
  ) {
    return CallFloatingPipView(
      isVideoCall: _isVideoCall,
      chatName: displayIdentity.displayName,
      avatarUrl: displayIdentity.avatarUrl,
      avatarInitial: displayIdentity.avatarInitial,
      isMasked: displayIdentity.isMasked,
      statusText: _miniStatusText,
      durationSecondsListenable:
          _connectedAt != null ? _callDurationSeconds : null,
      remoteRenderer: _remoteRenderer,
      isEnding: _isEnding,
      onMaximize: () {
        HapticService.trigger(MekaarHapticIntent.selection);
        widget.onMaximize?.call();
      },
      onHangup: _hangup,
    );
  }
}

/// Chip info efemeral ketika lawan bicara mematikan mikrofonnya (T1).
class CallRemoteMutedChip extends StatelessWidget {
  final String chatName;

  const CallRemoteMutedChip({
    super.key,
    required this.chatName,
  });

  @override
  Widget build(BuildContext context) {
    final message = '$chatName mematikan mikrofon';
    return Semantics(
      liveRegion: true,
      excludeSemantics: true,
      label: message,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.62),
          borderRadius: BorderRadius.circular(MekaarRadius.pill),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.16),
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            MekaarIcons.micOffWidget(size: 14, color: Colors.white),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                message,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MekaarTypography.caption.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Jendela melayang (*draggable*) saat panggilan video/suara diminimalkan.
class CallFloatingPipView extends StatefulWidget {
  final bool isVideoCall;
  final String chatName;
  final String? avatarUrl;
  final String? avatarInitial;
  final bool isMasked;
  final String statusText;
  final ValueListenable<int>? durationSecondsListenable;
  final RTCVideoRenderer? remoteRenderer;
  final bool isEnding;
  final VoidCallback? onMaximize;
  final VoidCallback? onHangup;

  const CallFloatingPipView({
    super.key,
    required this.isVideoCall,
    required this.chatName,
    required this.statusText,
    this.durationSecondsListenable,
    this.avatarUrl,
    this.avatarInitial,
    this.isMasked = false,
    this.remoteRenderer,
    this.isEnding = false,
    this.onMaximize,
    this.onHangup,
  });

  @override
  State<CallFloatingPipView> createState() => _CallFloatingPipViewState();
}

class _CallFloatingPipViewState extends State<CallFloatingPipView> {
  Offset? _pipOffset;
  bool _isDragging = false;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final pipSize =
        widget.isVideoCall ? const Size(124, 176) : const Size(224, 64);
    final defaultOffset = Offset(
      media.size.width - media.padding.right - pipSize.width - 12,
      media.padding.top + 64,
    );

    final minX = media.padding.left + 12;
    final maxX = (media.size.width - media.padding.right - pipSize.width - 12)
        .clamp(minX, double.infinity);
    final minY = media.padding.top + 12;
    final maxY = (media.size.height - media.padding.bottom - pipSize.height - 12)
        .clamp(minY, double.infinity);

    final rawOffset = _pipOffset ?? defaultOffset;
    final resolvedOffset = _isDragging
        ? Offset(
            rawOffset.dx.clamp(minX, maxX).toDouble(),
            rawOffset.dy.clamp(minY, maxY).toDouble(),
          )
        : clampAndSnapPipOffset(
            offset: rawOffset,
            screenSize: media.size,
            padding: media.padding,
            pipSize: pipSize,
          );

    return Stack(
      children: [
        Positioned(
          left: resolvedOffset.dx,
          top: resolvedOffset.dy,
          width: pipSize.width,
          height: pipSize.height,
          child: GestureDetector(
            onPanStart: (_) {
              setState(() {
                _isDragging = true;
                _pipOffset = resolvedOffset;
              });
            },
            onPanUpdate: (details) {
              final current = _pipOffset ?? resolvedOffset;
              setState(() {
                _pipOffset = current + details.delta;
              });
            },
            onPanEnd: (_) {
              final current = _pipOffset ?? resolvedOffset;
              setState(() {
                _isDragging = false;
                _pipOffset = clampAndSnapPipOffset(
                  offset: current,
                  screenSize: media.size,
                  padding: media.padding,
                  pipSize: pipSize,
                );
              });
            },
            onPanCancel: () {
              setState(() => _isDragging = false);
            },
            onTap: widget.onMaximize,
            child: widget.isVideoCall
                ? _buildVideoMiniCard(context)
                : _buildVoiceMiniPill(context),
          ),
        ),
      ],
    );
  }

  Widget _buildVideoMiniCard(BuildContext context) {
    final renderer = widget.remoteRenderer;
    final hasRemoteVideo =
        renderer != null &&
        renderer.srcObject != null &&
        renderer.srcObject!.getVideoTracks().isNotEmpty;

    return Semantics(
      label: 'Panggilan video diminimalkan, ketuk untuk memperbesar',
      button: true,
      onTap: widget.onMaximize,
      child: Material(
        color: MekaarColors.surfaceDark,
        elevation: 10,
        borderRadius: BorderRadius.circular(MekaarRadius.lg),
        clipBehavior: Clip.antiAlias,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.22),
              width: 1.5,
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (hasRemoteVideo)
                RTCVideoView(
                  renderer,
                  objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                )
              else
                Container(
                  color: MekaarColors.backgroundDark,
                  child: Center(
                    child: widget.isMasked
                        ? Container(
                            width: 56,
                            height: 56,
                            decoration: BoxDecoration(
                              color: MekaarColors.guardianTeal
                                  .withValues(alpha: 0.15),
                              shape: BoxShape.circle,
                            ),
                            child: const Center(
                              child: Icon(
                                MekaarIcons.shield,
                                size: 28,
                                color: MekaarColors.guardianTeal,
                              ),
                            ),
                          )
                        : Avatar(
                            initial: widget.avatarInitial ??
                                (widget.chatName.isNotEmpty
                                    ? widget.chatName[0].toUpperCase()
                                    : 'M'),
                            imageUrl: widget.avatarUrl,
                            size: 56,
                          ),
                  ),
                ),
              Positioned(
                top: 2,
                right: 2,
                child: _buildMiniHangupButton(
                  hitSize: 48,
                  visualSize: 34,
                  iconSize: 17,
                ),
              ),
              Positioned(
                left: 6,
                right: 6,
                bottom: 6,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(MekaarRadius.sm),
                  ),
                  child: _buildStatusText(
                    MekaarTypography.caption.copyWith(
                      color: Colors.white,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                    textAlign: TextAlign.center,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildVoiceMiniPill(BuildContext context) {
    return Semantics(
      label: 'Panggilan suara diminimalkan, ketuk untuk memperbesar',
      button: true,
      onTap: widget.onMaximize,
      child: Material(
        color: MekaarColors.surfaceDark,
        elevation: 10,
        borderRadius: BorderRadius.circular(32),
        clipBehavior: Clip.antiAlias,
        child: Container(
          padding: const EdgeInsets.only(left: 10, right: 6, top: 6, bottom: 6),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(32),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.18),
              width: 1.2,
            ),
          ),
          child: Row(
            children: [
              widget.isMasked
                  ? Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color:
                            MekaarColors.guardianTeal.withValues(alpha: 0.15),
                        shape: BoxShape.circle,
                      ),
                      child: const Center(
                        child: Icon(
                          MekaarIcons.shield,
                          size: 18,
                          color: MekaarColors.guardianTeal,
                        ),
                      ),
                    )
                  : Avatar(
                      initial: widget.avatarInitial ??
                          (widget.chatName.isNotEmpty
                              ? widget.chatName[0].toUpperCase()
                              : 'M'),
                      imageUrl: widget.avatarUrl,
                      size: 36,
                    ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.chatName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: MekaarTypography.caption.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    _buildStatusText(
                      MekaarTypography.caption.copyWith(
                        color: Colors.white70,
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              _buildMiniHangupButton(
                hitSize: 48,
                visualSize: 38,
                iconSize: 18,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildMiniHangupButton({
    required double hitSize,
    required double visualSize,
    required double iconSize,
  }) {
    return Semantics(
      label: 'Akhiri panggilan',
      button: true,
      excludeSemantics: true,
      onTap: widget.isEnding ? null : widget.onHangup,
      child: Material(
        color: Colors.transparent,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: widget.isEnding ? null : widget.onHangup,
          child: SizedBox(
            width: hitSize,
            height: hitSize,
            child: Center(
              child: Container(
                width: visualSize,
                height: visualSize,
                decoration: const BoxDecoration(
                  color: MekaarColors.sosDeep,
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  MekaarIcons.callEnd,
                  color: Colors.white,
                  size: iconSize,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildStatusText(TextStyle style, {TextAlign? textAlign}) {
    final listenable = widget.durationSecondsListenable;
    if (listenable == null) {
      return Text(
        widget.statusText,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: textAlign,
        style: style,
      );
    }
    return ValueListenableBuilder<int>(
      valueListenable: listenable,
      builder: (context, seconds, _) => Text(
        formatCallDurationClock(seconds),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: textAlign,
        style: style,
      ),
    );
  }
}

/// Tumpukan status atas panggilan video/suara & blok avatar anti-overlap.
@visibleForTesting
class CallTopOverlayStack extends StatelessWidget {
  final bool showRemoteVideo;
  final bool isVideoCall;
  final bool isVideoOn;
  final bool isReconnecting;
  final bool remoteMicMuted;
  final bool isWeakConnection;
  final bool isVideoPausedByWeakSignal;
  final bool showDataSaverSuggestion;
  final String chatName;
  final String reconnectingLabel;
  final VoidCallback onAcceptDataSaver;
  final VoidCallback onDismissDataSaver;
  final Widget? avatarSection;

  const CallTopOverlayStack({
    super.key,
    required this.showRemoteVideo,
    required this.isVideoCall,
    required this.isVideoOn,
    required this.isReconnecting,
    required this.remoteMicMuted,
    required this.isWeakConnection,
    required this.isVideoPausedByWeakSignal,
    required this.showDataSaverSuggestion,
    required this.chatName,
    required this.reconnectingLabel,
    required this.onAcceptDataSaver,
    required this.onDismissDataSaver,
    this.avatarSection,
  });

  @override
  Widget build(BuildContext context) {
    final topItems = <Widget>[];
    void addTopItem(Widget item) {
      if (topItems.isNotEmpty) {
        topItems.add(const SizedBox(height: MekaarSpacing.xs));
      }
      topItems.add(Center(child: item));
    }

    if (showRemoteVideo && isReconnecting) {
      addTopItem(
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.65),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: MekaarColors.stealthWarning.withValues(alpha: 0.55),
              width: 1,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.sync_rounded,
                color: MekaarColors.stealthWarning,
                size: 15,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  reconnectingLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: MekaarTypography.caption.copyWith(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    if (showRemoteVideo && remoteMicMuted) {
      addTopItem(CallRemoteMutedChip(chatName: chatName));
    }

    if (isVideoCall && isWeakConnection) {
      addTopItem(const CallWeakConnectionChip());
    }

    if (isVideoCall && isVideoOn && isVideoPausedByWeakSignal) {
      addTopItem(
        Container(
          key: const Key('call_sender_audio_only_chip'),
          padding: const EdgeInsets.symmetric(
            horizontal: MekaarSpacing.md,
            vertical: MekaarSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.72),
            borderRadius: BorderRadius.circular(MekaarRadius.lg),
            border: Border.all(
              color: Colors.white.withValues(alpha: 0.16),
              width: 1,
            ),
          ),
          child: Text(
            'Sinyal lemah — video dijeda, suara tetap aktif.',
            textAlign: TextAlign.center,
            style: MekaarTypography.caption.copyWith(
              color: Colors.white,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
    }

    if (isVideoCall && showDataSaverSuggestion) {
      addTopItem(
        CallDataSaverSuggestionBanner(
          onAccept: onAcceptDataSaver,
          onDismiss: onDismissDataSaver,
        ),
      );
    }

    final statusColumn = topItems.isEmpty
        ? null
        : Column(
            key: const Key('call_top_status_column'),
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: topItems,
          );

    if (showRemoteVideo || avatarSection == null) {
      return statusColumn ?? const SizedBox.shrink();
    }

    return SingleChildScrollView(
      physics: const BouncingScrollPhysics(),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          ?statusColumn,
          SizedBox(height: statusColumn != null ? 16 : 36),
          avatarSection!,
        ],
      ),
    );
  }
}

/// Chip ringan indikator "Koneksi lemah" khusus panggilan video (tanpa blur GPU).
class CallWeakConnectionChip extends StatelessWidget {
  const CallWeakConnectionChip({super.key});

  @override
  Widget build(BuildContext context) {
    const message = 'Koneksi lemah';
    return Semantics(
      liveRegion: true,
      excludeSemantics: true,
      label: message,
      child: Container(
        key: const Key('call_weak_connection_chip'),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(MekaarRadius.pill),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.16),
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            MekaarIcons.weakSignalWidget(size: 14, color: Colors.white),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                message,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: MekaarTypography.caption.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Placeholder jujur saat video lawan bicara dijeda karena sinyal lemah
/// atau kamera dimatikan (termasuk saat aplikasi lawan ke background).
/// Tidak mengumumkan sebagai live region agar jumlah live region utama CallScreen tetap 3.
class CallRemoteVideoPlaceholder extends StatelessWidget {
  final String chatName;
  final CallVideoMediaState videoState;

  const CallRemoteVideoPlaceholder({
    super.key,
    required this.chatName,
    required this.videoState,
  });

  @override
  Widget build(BuildContext context) {
    final isPaused = videoState == CallVideoMediaState.pausedWeakSignal;
    final message = isPaused
        ? 'Sinyal lemah — video dijeda, suara tetap aktif.'
        : 'Kamera $chatName dimatikan';

    return Semantics(
      excludeSemantics: true,
      label: message,
      child: Container(
        key: const Key('call_remote_video_placeholder'),
        padding: const EdgeInsets.symmetric(
          horizontal: MekaarSpacing.md,
          vertical: MekaarSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.72),
          borderRadius: BorderRadius.circular(
            isPaused ? MekaarRadius.lg : MekaarRadius.pill,
          ),
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.16),
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            isPaused
                ? MekaarIcons.weakSignalWidget(size: 14, color: Colors.white)
                : MekaarIcons.videocamOffWidget(size: 14, color: Colors.white),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                message,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: MekaarTypography.caption.copyWith(
                  color: Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Banner saran opsional mode hemat data untuk panggilan seluler sinyal lemah.
/// Tidak memakai `BackdropFilter` agar ringan pada perangkat kelas bawah.
class CallDataSaverSuggestionBanner extends StatelessWidget {
  final VoidCallback onAccept;
  final VoidCallback onDismiss;

  const CallDataSaverSuggestionBanner({
    super.key,
    required this.onAccept,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('call_data_saver_suggestion_banner'),
      padding: const EdgeInsets.symmetric(
        horizontal: MekaarSpacing.md,
        vertical: MekaarSpacing.sm,
      ),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.80),
        borderRadius: BorderRadius.circular(MekaarRadius.lg),
        border: Border.all(
          color: MekaarColors.guardianTeal.withValues(alpha: 0.45),
          width: 1,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            MekaarIcons.dataSaver,
            size: 18,
            color: MekaarColors.guardianTeal,
          ),
          const SizedBox(width: MekaarSpacing.sm),
          Flexible(
            child: Text(
              'Sinyal seluler lemah. Hemat data panggilan ini (250 kbps)?',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: MekaarTypography.caption.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: MekaarSpacing.sm),
          TextButton(
            key: const Key('call_data_saver_suggestion_accept'),
            style: TextButton.styleFrom(
              foregroundColor: MekaarColors.guardianTeal,
              padding: const EdgeInsets.symmetric(
                horizontal: MekaarSpacing.sm,
                vertical: MekaarSpacing.xs,
              ),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onAccept,
            child: Text(
              'Aktifkan',
              style: MekaarTypography.caption.copyWith(
                color: MekaarColors.guardianTeal,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          TextButton(
            key: const Key('call_data_saver_suggestion_dismiss'),
            style: TextButton.styleFrom(
              foregroundColor: Colors.white70,
              padding: const EdgeInsets.symmetric(
                horizontal: MekaarSpacing.xs,
                vertical: MekaarSpacing.xs,
              ),
              minimumSize: const Size(0, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: onDismiss,
            child: Text(
              'Tutup',
              style: MekaarTypography.caption.copyWith(color: Colors.white70),
            ),
          ),
        ],
      ),
    );
  }
}
