import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/services/push_notification_service.dart';
import '../../features/auth/providers/auto_lock_provider.dart';
import '../../features/chat/providers/call_state_provider.dart';
import '../../features/chat/providers/chat_provider.dart';
import '../../features/chat/screens/call_screen.dart';
import '../navigation/app_navigator.dart';
import '../routes/app_routes.dart';

/// Host overlay persisten tingkat aplikasi untuk panggilan suara/video aktif.
///
/// Merender [CallScreen] langsung di dalam [Stack] **di atas** `widget.child`
/// (bukan di dalam `Navigator.overlay`) agar kartu mini-PiP **tidak pernah
/// terkubur** oleh `Navigator.push` / `pushReplacement` atau bottom sheet baru.
///
/// Menggunakan [GlobalKey] yang stabil per sesi sehingga perpindahan antara
/// layar penuh (memiliki `Navigator` sendiri untuk sheet/tooltip) dan mode
/// mini-PiP me-reparent [CallScreen] tanpa memutus koneksi WebRTC, rute audio
/// Bluetooth, maupun renderer video.
class ActiveCallOverlay extends ConsumerStatefulWidget {
  final Widget child;

  const ActiveCallOverlay({super.key, required this.child});

  static GlobalKey<NavigatorState>? _activeCallNavigatorKey;

  /// Menutup sheet/dialog di dalam navigator layar panggilan terlebih dahulu
  /// sebelum tombol kembali meminimalkan panggilan.
  static bool maybePopCallSheet() {
    final nav = _activeCallNavigatorKey?.currentState;
    if (nav != null && nav.canPop()) {
      nav.pop();
      return true;
    }
    return false;
  }

  @override
  ConsumerState<ActiveCallOverlay> createState() => _ActiveCallOverlayState();
}

class _ActiveCallOverlayState extends ConsumerState<ActiveCallOverlay> {
  String? _sessionKey;
  GlobalKey? _callScreenKey;
  GlobalKey<NavigatorState>? _callNavigatorKey;

  @override
  void initState() {
    super.initState();
    PushNotificationService.onReturnToActiveCall = _handleReturnToActiveCall;
    PushNotificationService.onHangupOngoingCall = _handleHangupOngoingCall;
  }

  void _handleReturnToActiveCall() {
    if (!mounted) return;
    ref.read(activeCallOverlayProvider.notifier).maximize();
  }

  void _handleHangupOngoingCall() {
    if (!mounted) return;
    ref.read(activeCallOverlayProvider.notifier).requestHangup();
  }

  void _ensureKeysForSession(ActiveCallSession? session) {
    if (session == null) {
      _sessionKey = null;
      _callScreenKey = null;
      if (ActiveCallOverlay._activeCallNavigatorKey == _callNavigatorKey) {
        ActiveCallOverlay._activeCallNavigatorKey = null;
      }
      _callNavigatorKey = null;
      return;
    }
    if (_sessionKey != session.sessionKey) {
      _sessionKey = session.sessionKey;
      _callScreenKey = GlobalKey(debugLabel: 'call_${session.sessionKey}');
      _callNavigatorKey = GlobalKey<NavigatorState>(
        debugLabel: 'call_nav_${session.sessionKey}',
      );
      ActiveCallOverlay._activeCallNavigatorKey = _callNavigatorKey;
    }
  }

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

  void _handleCallClosed(ActiveCallSession session) {
    if (!mounted) return;
    ref.read(activeCallOverlayProvider.notifier).endSession(
          expectedOwnerId: session.ownerId,
          expectedSessionKey: session.sessionKey,
        );
    if (session.roomId.isNotEmpty) {
      ref.invalidate(chatCallsProvider(session.roomId));
      unawaited(
        ref.read(chatRoomsProvider.notifier).refreshRooms(forceLoading: false),
      );
    }
  }

  @override
  void dispose() {
    if (PushNotificationService.onReturnToActiveCall ==
        _handleReturnToActiveCall) {
      PushNotificationService.onReturnToActiveCall = null;
    }
    if (PushNotificationService.onHangupOngoingCall ==
        _handleHangupOngoingCall) {
      PushNotificationService.onHangupOngoingCall = null;
    }
    if (ActiveCallOverlay._activeCallNavigatorKey == _callNavigatorKey) {
      ActiveCallOverlay._activeCallNavigatorKey = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<ActiveCallOverlayState>(activeCallOverlayProvider, (prev, next) {
      if (next.hasActiveSession && !next.isMinimized) {
        if (prev == null || !prev.hasActiveSession || prev.isMinimized) {
          _dismissKeyboard();
        }
      }
    });

    final currentState = ref.watch(activeCallOverlayProvider);
    final activeSession = currentState.session;
    _ensureKeysForSession(activeSession);

    if (activeSession == null ||
        _callScreenKey == null ||
        _callNavigatorKey == null) {
      return widget.child;
    }

    final isLockScreen =
        ref.watch(autoLockControllerProvider).isLockScreenActive;

    return ValueListenableBuilder<String?>(
      valueListenable: AppNavigator.currentRouteNameNotifier,
      builder: (context, routeName, _) {
        final isPinRoute =
            routeName == AppRoutes.pin || routeName == AppRoutes.splash;
        final isPrivacyLocked = isPinRoute || isLockScreen;
        final hideMiniOverlay = currentState.isMinimized && isPrivacyLocked;
        final hideFullOverlay = !currentState.isMinimized && isPrivacyLocked;

        final callWidget = CallScreen(
          key: _callScreenKey,
          callId: activeSession.callId,
          roomId: activeSession.roomId,
          chatName: activeSession.chatName,
          callerId: activeSession.callerId,
          receiverId: activeSession.receiverId,
          isCaller: activeSession.isCaller,
          callType: activeSession.callType,
          isMinimized: currentState.isMinimized,
          hideMiniOverlay: hideMiniOverlay,
          ownerId: activeSession.ownerId,
          isVaultStatusKnown: activeSession.isVaultStatusKnown,
          isRoomOrPeerVaulted: activeSession.isRoomOrPeerVaulted,
          isVaultUnlockedForMaster: activeSession.isVaultUnlockedForMaster,
          isVaultMasked: activeSession.isVaultMasked,
          seenIncomingAuthEnvelope: activeSession.seenIncomingAuthEnvelope,
          onMinimize: () =>
              ref.read(activeCallOverlayProvider.notifier).minimize(),
          onMaximize: () =>
              ref.read(activeCallOverlayProvider.notifier).maximize(),
          onCallClosed: () => _handleCallClosed(activeSession),
        );

        return Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            if (currentState.isMinimized)
              callWidget
            else
              Positioned.fill(
                child: Offstage(
                  offstage: hideFullOverlay,
                  child: IgnorePointer(
                    ignoring: hideFullOverlay,
                    child: ExcludeSemantics(
                      excluding: hideFullOverlay,
                      child: HeroControllerScope.none(
                        child: Navigator(
                          key: _callNavigatorKey,
                          onGenerateRoute: (_) => PageRouteBuilder<void>(
                            opaque: false,
                            transitionDuration: Duration.zero,
                            reverseTransitionDuration: Duration.zero,
                            pageBuilder: (_, _, _) => callWidget,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
