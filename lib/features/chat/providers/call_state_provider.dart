import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/services/push_notification_service.dart';
import '../utils/call_display_identity_resolver.dart';
import '../utils/call_ownership_coordinator.dart';

/// Controller ber-token untuk melacak ID panggilan aktif di perangkat ini.
/// Cleanup dari sesi basi (termasuk saat `callId == null`) tidak akan pernah
/// menghapus milik sesi panggilan yang lebih baru.
class ActiveCallIdController extends StateNotifier<String?> {
  ActiveCallIdController() : super(null);

  String? _ownerToken;

  String? get ownerToken => _ownerToken;

  void setForOwner({required String ownerId, required String? callId}) {
    final cleanOwner = ownerId.trim();
    if (cleanOwner.isEmpty) return;
    final cleanCallId =
        (callId != null && callId.trim().isNotEmpty) ? callId.trim() : null;
    if (_ownerToken != null &&
        _ownerToken != cleanOwner &&
        !CallOwnershipCoordinator.instance.isOwnedBy(cleanOwner)) {
      return;
    }
    _ownerToken = cleanOwner;
    state = cleanCallId;
  }

  /// Menghapus state HANYA bila [ownerId] cocok dengan pemilik aktif.
  bool clearForOwner(String? ownerId, {String? expectedCallId}) {
    if (ownerId == null || ownerId.trim().isEmpty) return false;
    final cleanOwner = ownerId.trim();
    if (_ownerToken != null && _ownerToken != cleanOwner) {
      return false;
    }
    if (expectedCallId != null &&
        expectedCallId.trim().isNotEmpty &&
        state != null &&
        state != expectedCallId.trim()) {
      return false;
    }
    _ownerToken = null;
    state = null;
    return true;
  }

  /// Khusus pembersihan record zombie oleh `CallInvitationListener` ketika
  /// tidak ada klaim aktif di `CallOwnershipCoordinator`.
  bool clearVerifiedZombieCallId({required String zombieCallId}) {
    final cleanZombie = zombieCallId.trim();
    if (cleanZombie.isEmpty) return false;
    if (CallOwnershipCoordinator.instance.hasActiveClaim) return false;
    if (state != cleanZombie) return false;
    _ownerToken = null;
    state = null;
    return true;
  }
}

/// Provider untuk melacak ID panggilan yang sedang aktif di perangkat ini.
/// Digunakan oleh CallInvitationListener untuk menolak panggilan masuk baru (busy)
/// jika user sedang aktif dalam panggilan lain.
final activeCallIdProvider =
    StateNotifierProvider<ActiveCallIdController, String?>((ref) {
  return ActiveCallIdController();
});

/// Koordinator terminal panggilan idempoten tunggal per sesi/ownerId.
/// Menjamin sinyal `hangup`, penulisan DB terminal, dan cleanup hanya
/// dieksekusi tepat sekali walau dipicu bersamaan dari beberapa jalur akhir
/// (hangup, decline, timeout, auth/pin/TURN/ICE gagal, remote ended, logout,
/// ganti sesi PIN, dispose tanpa pop, atau widget unmounted).
class CallTerminalCoordinator {
  CallTerminalCoordinator._();
  static final CallTerminalCoordinator instance = CallTerminalCoordinator._();

  final Set<String> _completedTokens = <String>{};
  final Map<String, Future<void>> _inFlightByToken = <String, Future<void>>{};

  String _keyFor({String? ownerId, String? callId}) {
    final cleanOwner = ownerId?.trim();
    if (cleanOwner != null && cleanOwner.isNotEmpty) return 'owner:$cleanOwner';
    final cleanCall = callId?.trim();
    if (cleanCall != null && cleanCall.isNotEmpty) return 'call:$cleanCall';
    return '';
  }

  bool isCompleted({String? ownerId, String? callId}) {
    final key = _keyFor(ownerId: ownerId, callId: callId);
    return key.isNotEmpty && _completedTokens.contains(key);
  }

  /// Menjalankan aksi terminal tepat sekali untuk pasangan [ownerId]/[callId].
  /// Pemanggil paralel untuk sesi yang sama menunggu future yang sama.
  Future<void> runOnce({
    String? ownerId,
    String? callId,
    required Future<void> Function() action,
  }) async {
    final key = _keyFor(ownerId: ownerId, callId: callId);
    if (key.isEmpty) {
      await action();
      return;
    }
    if (_completedTokens.contains(key)) {
      return;
    }
    final existing = _inFlightByToken[key];
    if (existing != null) {
      await existing;
      return;
    }
    final completer = Completer<void>();
    _inFlightByToken[key] = completer.future;
    _completedTokens.add(key);
    try {
      await action();
    } finally {
      _inFlightByToken.remove(key);
      if (!completer.isCompleted) {
        completer.complete();
      }
      // Batasi memori set completed tanpa kehilangan idempotensi sesi aktif.
      if (_completedTokens.length > 256) {
        _completedTokens.remove(_completedTokens.first);
      }
    }
  }

  @visibleForTesting
  void resetForTest() {
    _completedTokens.clear();
    _inFlightByToken.clear();
  }
}

/// Koordinator terpusat agar alur logout, sign-out di luar `logout()`,
/// pencabutan sesi, dan ganti sesi PIN mengirim `hangup` dan memperbarui
/// status DB (`ended`/`missed`/`failed`/`declined`) SEBELUM JWT dicabut.
/// Mendukung baik panggilan aktif (`CallScreen`) maupun `IncomingCallScreen`
/// yang sedang berdering, dengan pencatatan ber-token.
class ActiveCallHangupCoordinator {
  ActiveCallHangupCoordinator._();
  static final ActiveCallHangupCoordinator instance =
      ActiveCallHangupCoordinator._();

  final Map<String, Future<void> Function()> _handlersByToken =
      <String, Future<void> Function()>{};
  Future<void> Function()? _legacySingleHandler;

  bool get hasActiveHandler =>
      _handlersByToken.isNotEmpty || _legacySingleHandler != null;

  void registerHangupHandler(
    Future<void> Function() handler, {
    String? ownerToken,
  }) {
    final cleanToken = ownerToken?.trim();
    if (cleanToken != null && cleanToken.isNotEmpty) {
      _handlersByToken[cleanToken] = handler;
      return;
    }
    _legacySingleHandler = handler;
  }

  void unregisterHangupHandler(
    Future<void> Function() handler, {
    String? ownerToken,
  }) {
    final cleanToken = ownerToken?.trim();
    if (cleanToken != null && cleanToken.isNotEmpty) {
      if (identical(_handlersByToken[cleanToken], handler)) {
        _handlersByToken.remove(cleanToken);
      }
      return;
    }
    if (identical(_legacySingleHandler, handler)) {
      _legacySingleHandler = null;
    }
  }

  Future<void> hangupActiveCallBeforeSignOut({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final handlers = <Future<void> Function()>[
      ..._handlersByToken.values,
      ?_legacySingleHandler,
    ];
    _handlersByToken.clear();
    _legacySingleHandler = null;
    if (handlers.isEmpty) return;
    try {
      await Future.wait(
        handlers.map((h) => h().catchError((_) {})),
      ).timeout(timeout);
    } catch (_) {
      // Best-effort: jangan pernah menghalangi proses logout/pencabutan sesi.
    }
  }

  @visibleForTesting
  void resetForTest() {
    _handlersByToken.clear();
    _legacySingleHandler = null;
  }
}

/// Penjaga tampil satu-kali bersama (T30-1 & T30-2) untuk `IncomingCallScreen`.
/// Menjadi sumber kebenaran tunggal agar listener realtime (`CallInvitationListener`)
/// dan rute notifikasi (`main.dart`) tidak menumpuk `IncomingCallScreen` ganda maupun
/// menimpa dialog buka-Vault yang sedang berlangsung. Pelepasan bersifat ber-token.
class IncomingCallPresentationGuard {
  final Map<String, String> _activeIncomingOwners = <String, String>{};
  final math.Random _rng = math.Random.secure();
  bool _isUnlockingVault = false;

  bool get isUnlockingVault => _isUnlockingVault;

  bool isShowing(String callId) =>
      callId.isNotEmpty && _activeIncomingOwners.containsKey(callId);

  bool tryClaim(String callId, {String? ownerToken}) {
    if (callId.isEmpty || _isUnlockingVault) return false;
    if (_activeIncomingOwners.containsKey(callId)) return false;
    final token = (ownerToken != null && ownerToken.trim().isNotEmpty)
        ? ownerToken.trim()
        : 'inc_${DateTime.now().microsecondsSinceEpoch}_${_rng.nextInt(1 << 20)}';
    _activeIncomingOwners[callId] = token;
    return true;
  }

  /// Melepas tampilan hanya bila [ownerToken] cocok dengan pemegang klaim.
  bool release(String callId, {String? ownerToken}) {
    if (callId.isEmpty) return false;
    final existing = _activeIncomingOwners[callId];
    if (existing == null) return false;
    if (ownerToken != null && ownerToken.trim().isNotEmpty) {
      if (existing != ownerToken.trim()) return false;
    }
    _activeIncomingOwners.remove(callId);
    return true;
  }

  void setUnlockingVault(bool value) {
    _isUnlockingVault = value;
  }

  void reset() {
    _activeIncomingOwners.clear();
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
  final bool isVaultStatusKnown;
  final bool isRoomOrPeerVaulted;
  final bool isVaultUnlockedForMaster;
  final bool isVaultMasked;
  final bool seenIncomingAuthEnvelope;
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
    this.isVaultStatusKnown = false,
    this.isRoomOrPeerVaulted = true,
    this.isVaultUnlockedForMaster = false,
    this.isVaultMasked = true,
    this.seenIncomingAuthEnvelope = false,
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
        isVaultStatusKnown: isVaultStatusKnown,
        isRoomOrPeerVaulted: isRoomOrPeerVaulted,
        isVaultUnlockedForMaster: isVaultUnlockedForMaster,
        isVaultMasked: isVaultMasked,
        seenIncomingAuthEnvelope: seenIncomingAuthEnvelope,
        ownerId: ownerId ?? this.ownerId,
      );

  bool matchesTarget({
    String? callId,
    required String roomId,
    bool? isOutgoing,
  }) {
    final cleanIncomingCallId =
        (callId != null && callId.trim().isNotEmpty) ? callId.trim() : null;
    final cleanCurrentCallId =
        (this.callId != null && this.callId!.trim().isNotEmpty)
            ? this.callId!.trim()
            : null;
    if (cleanCurrentCallId != null && cleanIncomingCallId != null) {
      return cleanCurrentCallId == cleanIncomingCallId;
    }
    if (cleanCurrentCallId != null || cleanIncomingCallId != null) {
      return false;
    }
    if (isOutgoing != null && isCaller != isOutgoing) {
      return false;
    }
    return this.roomId == roomId.trim();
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

  String? _ongoingNotificationOwnerId;

  void startSession(ActiveCallSession session) {
    final current = state.session;
    if (current != null &&
        !current.matchesTarget(
          callId: session.callId,
          roomId: session.roomId,
          isOutgoing: session.isCaller,
        )) {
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
    final isEffectivelyMasked =
        !ownedSession.isVaultStatusKnown || ownedSession.isVaultMasked;
    _ongoingNotificationOwnerId = resolvedOwnerId ?? ownedSession.sessionKey;
    unawaited(PushNotificationService.syncCallActive(true));
    unawaited(
      PushNotificationService.startOngoingCallNotification(
        callId: ownedSession.callId ?? '',
        roomId: ownedSession.roomId,
        callerName: isEffectivelyMasked
            ? CallDisplayIdentityResolver.genericCallTitle
            : ownedSession.chatName,
        callType: ownedSession.callType,
        peerId: effectivePeerId,
        isVaulted: isEffectivelyMasked,
      ),
    );
    if (current != null &&
        current.matchesTarget(
          callId: ownedSession.callId,
          roomId: ownedSession.roomId,
          isOutgoing: ownedSession.isCaller,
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

  /// Menutup sesi overlay WAJIB ber-token (`expectedOwnerId` atau `expectedSessionKey`).
  /// Pemanggilan tanpa token atau dengan token sesi basi ditolak total agar sesi baru
  /// maupun notifikasi ongoing-nya tidak pernah ikut terhapus.
  bool endSession({String? expectedSessionKey, String? expectedOwnerId}) {
    final cleanKey = expectedSessionKey?.trim();
    final cleanOwner = expectedOwnerId?.trim();
    final hasToken = (cleanKey != null && cleanKey.isNotEmpty) ||
        (cleanOwner != null && cleanOwner.isNotEmpty);
    if (!hasToken) {
      return false;
    }
    final current = state.session;
    if (current == null) {
      return false;
    }
    if (cleanOwner != null &&
        cleanOwner.isNotEmpty &&
        current.ownerId != cleanOwner) {
      return false;
    }
    if (cleanKey != null &&
        cleanKey.isNotEmpty &&
        current.sessionKey != cleanKey) {
      return false;
    }
    CallOwnershipCoordinator.instance.release(current.ownerId);
    final activeNotifToken = current.ownerId ?? current.sessionKey;
    if (_ongoingNotificationOwnerId == null ||
        _ongoingNotificationOwnerId == activeNotifToken) {
      _ongoingNotificationOwnerId = null;
      unawaited(PushNotificationService.syncCallActive(false));
      unawaited(PushNotificationService.stopOngoingCallNotification());
    }
    state = const ActiveCallOverlayState();
    return true;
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
