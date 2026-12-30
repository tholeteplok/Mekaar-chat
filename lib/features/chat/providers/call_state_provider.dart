import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/services/push_notification_service.dart';
import '../utils/call_ownership_coordinator.dart';

/// Provider untuk melacak ID panggilan yang sedang aktif di perangkat ini.
/// Digunakan oleh CallInvitationListener untuk menolak panggilan masuk baru (busy)
/// jika user sedang aktif dalam panggilan lain.
final activeCallIdProvider = StateProvider<String?>((ref) => null);

/// Koordinator terpusat agar alur logout/pencabutan sesi mengirim `hangup`
/// dan memperbarui status DB SEBELUM JWT dicabut oleh `auth.signOut()`.
class ActiveCallHangupCoordinator {
  ActiveCallHangupCoordinator._();
  static final ActiveCallHangupCoordinator instance =
      ActiveCallHangupCoordinator._();

  Future<void> Function()? _activeHangupHandler;

  bool get hasActiveHandler => _activeHangupHandler != null;

  void registerHangupHandler(Future<void> Function() handler) {
    _activeHangupHandler = handler;
  }

  void unregisterHangupHandler(Future<void> Function() handler) {
    if (identical(_activeHangupHandler, handler)) {
      _activeHangupHandler = null;
    }
  }

  Future<void> hangupActiveCallBeforeSignOut({
    Duration timeout = const Duration(milliseconds: 1500),
  }) async {
    final handler = _activeHangupHandler;
    if (handler == null) return;
    _activeHangupHandler = null;
    try {
      await handler().timeout(timeout);
    } catch (_) {
      // Best-effort: jangan pernah menghalangi proses logout/pencabutan sesi.
    }
  }

  @visibleForTesting
  void resetForTest() {
    _activeHangupHandler = null;
  }
}

/// Penjaga tampil satu-kali bersama (T30-1 & T30-2) untuk `IncomingCallScreen`.
/// Menjadi sumber kebenaran tunggal agar listener realtime (`CallInvitationListener`)
/// dan rute notifikasi (`main.dart`) tidak menumpuk `IncomingCallScreen` ganda maupun
/// menimpa dialog buka-Vault yang sedang berlangsung.
class IncomingCallPresentationGuard {
  final Set<String> _activeIncomingCallIds = <String>{};
  bool _isUnlockingVault = false;

  bool get isUnlockingVault => _isUnlockingVault;

  bool isShowing(String callId) =>
      callId.isNotEmpty && _activeIncomingCallIds.contains(callId);

  bool tryClaim(String callId) {
    if (callId.isEmpty || _isUnlockingVault) return false;
    if (_activeIncomingCallIds.contains(callId)) return false;
    _activeIncomingCallIds.add(callId);
    return true;
  }

  void release(String callId) {
    if (callId.isEmpty) return;
    _activeIncomingCallIds.remove(callId);
  }

  void setUnlockingVault(bool value) {
    _isUnlockingVault = value;
  }

  void reset() {
    _activeIncomingCallIds.clear();
    _isUnlockingVault = false;
  }
}

final incomingCallPresentationGuardProvider =
    Provider<IncomingCallPresentationGuard>((ref) {
  return IncomingCallPresentationGuard();
});

/// Data sesi panggilan yang di-host di overlay persisten tingkat aplikasi
/// sehingga status WebRTC, audio Bluetooth, dan renderer video tetap hidup
/// saat pengguna meminimalkan panggilan untuk membuka chat lain.
class ActiveCallSession {
  final String? callId;
  final String roomId;
  final String chatName;
  final String callerId;
  final String receiverId;
  final bool isCaller;
  final String callType;
  final String sessionKey;
  final String? peerId;
  final bool isVaultMasked;
  final String? ownerId;

  const ActiveCallSession({
    required this.callId,
    required this.roomId,
    required this.chatName,
    required this.callerId,
    required this.receiverId,
    required this.isCaller,
    required this.callType,
    required this.sessionKey,
    this.peerId,
    this.isVaultMasked = false,
    this.ownerId,
  });

  ActiveCallSession copyWith({String? ownerId}) => ActiveCallSession(
        callId: callId,
        roomId: roomId,
        chatName: chatName,
        callerId: callerId,
        receiverId: receiverId,
        isCaller: isCaller,
        callType: callType,
        sessionKey: sessionKey,
        peerId: peerId,
        isVaultMasked: isVaultMasked,
        ownerId: ownerId ?? this.ownerId,
      );

  bool matchesTarget({String? callId, required String roomId}) {
    if (callId != null &&
        callId.isNotEmpty &&
        this.callId != null &&
        this.callId!.isNotEmpty) {
      return this.callId == callId;
    }
    return this.roomId == roomId;
  }
}

/// Status tampilan overlay panggilan aktif (layar penuh vs mini floating PiP).
class ActiveCallOverlayState {
  final ActiveCallSession? session;
  final bool isMinimized;
  final int hangupRequestCount;

  const ActiveCallOverlayState({
    this.session,
    this.isMinimized = false,
    this.hangupRequestCount = 0,
  });

  bool get hasActiveSession => session != null;

  ActiveCallOverlayState copyWith({
    ActiveCallSession? session,
    bool clearSession = false,
    bool? isMinimized,
    int? hangupRequestCount,
  }) {
    return ActiveCallOverlayState(
      session: clearSession ? null : (session ?? this.session),
      isMinimized: isMinimized ?? this.isMinimized,
      hangupRequestCount: hangupRequestCount ?? this.hangupRequestCount,
    );
  }
}

/// Controller Riverpod untuk memulai, meminimalkan, memaksimalkan,
/// dan menutup sesi panggilan di overlay persisten.
class ActiveCallOverlayController
    extends StateNotifier<ActiveCallOverlayState> {
  ActiveCallOverlayController() : super(const ActiveCallOverlayState());

  void startSession(ActiveCallSession session) {
    final current = state.session;
    if (current != null &&
        !current.matchesTarget(callId: session.callId, roomId: session.roomId)) {
      return;
    }
    final claim = CallOwnershipCoordinator.instance.tryClaim(
      roomId: session.roomId,
      callId: session.callId,
      isOutgoing: session.isCaller,
    );
    if (claim.isBusy) {
      return;
    }
    final resolvedOwnerId = session.ownerId ?? claim.token?.ownerId;
    final ownedSession = session.copyWith(ownerId: resolvedOwnerId);
    final effectivePeerId = ownedSession.peerId ??
        (ownedSession.isCaller ? ownedSession.receiverId : ownedSession.callerId);
    unawaited(PushNotificationService.syncCallActive(true));
    unawaited(
      PushNotificationService.startOngoingCallNotification(
        callId: ownedSession.callId ?? '',
        roomId: ownedSession.roomId,
        callerName: ownedSession.isVaultMasked ? 'Mekaar' : ownedSession.chatName,
        callType: ownedSession.callType,
        peerId: effectivePeerId,
        isVaulted: ownedSession.isVaultMasked,
      ),
    );
    if (current != null &&
        current.matchesTarget(
          callId: ownedSession.callId,
          roomId: ownedSession.roomId,
        )) {
      if (state.isMinimized) {
        state = state.copyWith(isMinimized: false);
      }
      return;
    }
    state = ActiveCallOverlayState(
      session: ownedSession,
      isMinimized: false,
    );
  }

  void minimize() {
    if (!state.hasActiveSession || state.isMinimized) return;
    state = state.copyWith(isMinimized: true);
  }

  void maximize() {
    if (!state.hasActiveSession || !state.isMinimized) return;
    state = state.copyWith(isMinimized: false);
  }

  void requestHangup() {
    if (!state.hasActiveSession) return;
    state = state.copyWith(hangupRequestCount: state.hangupRequestCount + 1);
  }

  void endSession({String? expectedSessionKey, String? expectedOwnerId}) {
    final current = state.session;
    if (expectedSessionKey != null &&
        current != null &&
        current.sessionKey != expectedSessionKey) {
      return;
    }
    if (expectedOwnerId != null &&
        current != null &&
        current.ownerId != expectedOwnerId) {
      return;
    }
    CallOwnershipCoordinator.instance.release(current?.ownerId);
    unawaited(PushNotificationService.syncCallActive(false));
    unawaited(PushNotificationService.stopOngoingCallNotification());
    if (!state.hasActiveSession && !state.isMinimized) return;
    state = const ActiveCallOverlayState();
  }

  @override
  void dispose() {
    final ownerId = state.session?.ownerId;
    if (ownerId != null && ownerId.isNotEmpty) {
      CallOwnershipCoordinator.instance.release(ownerId);
    }
    super.dispose();
  }
}

final activeCallOverlayProvider = StateNotifierProvider<
    ActiveCallOverlayController, ActiveCallOverlayState>((ref) {
  return ActiveCallOverlayController();
});

/// Menjepit posisi vertikal jendela melayang PiP di dalam area aman (`SafeArea`)
/// dan menempelkannya (*snap*) ke tepi kiri atau kanan terdekat layar.
Offset clampAndSnapPipOffset({
  required Offset offset,
  required Size screenSize,
  required EdgeInsets padding,
  required Size pipSize,
  double margin = 12,
}) {
  final minX = padding.left + margin;
  final maxX = math.max(
    minX,
    screenSize.width - padding.right - pipSize.width - margin,
  );
  final minY = padding.top + margin;
  final maxY = math.max(
    minY,
    screenSize.height - padding.bottom - pipSize.height - margin,
  );

  final centerX = offset.dx + (pipSize.width / 2);
  final snappedX = centerX < (screenSize.width / 2) ? minX : maxX;
  final clampedY = offset.dy.clamp(minY, maxY).toDouble();
  return Offset(snappedX, clampedY);
}
