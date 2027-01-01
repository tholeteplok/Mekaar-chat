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
  final Map<String, Set<String>> _linkedTokens = <String, Set<String>>{};
  final Map<String, String> _pendingTerminalReasonByOwner = <String, String>{};
  final Map<String, Future<void> Function(String callId)>
      _pendingTerminalCallbacksByOwner =
      <String, Future<void> Function(String callId)>{};

  List<String> _keysFor({String? ownerId, String? callId}) {
    final seeds = <String>[];
    final cleanOwner = ownerId?.trim();
    if (cleanOwner != null && cleanOwner.isNotEmpty) {
      seeds.add('owner:$cleanOwner');
    }
    final cleanCall = callId?.trim();
    if (cleanCall != null && cleanCall.isNotEmpty) {
      seeds.add('call:$cleanCall');
    }
    if (seeds.isEmpty) return const [];
    // Ekspansi transitif ownerId <-> callId agar mutex/status terminal terhubung
    final visited = <String>{};
    final queue = List<String>.from(seeds);
    while (queue.isNotEmpty) {
      final curr = queue.removeLast();
      if (!visited.add(curr)) continue;
      final neighbors = _linkedTokens[curr];
      if (neighbors != null) {
        queue.addAll(neighbors);
      }
    }
    return visited.toList(growable: false);
  }

  /// Mengikat [ownerId] dan [callId] secara transitif di koordinator terminal,
  /// serta mencatat intent terminal bila owner sempat diterminalkan sebelum
  /// `callId` selesai dibuat.
  Future<void> bindOwnerToCallId({
    required String ownerId,
    required String callId,
    Future<void> Function(String callId)? executePendingTerminal,
  }) async {
    final cleanOwner = ownerId.trim();
    final cleanCall = callId.trim();
    if (cleanOwner.isEmpty || cleanCall.isEmpty) return;
    final ownerKey = 'owner:$cleanOwner';
    final callKey = 'call:$cleanCall';
    _linkedTokens.putIfAbsent(ownerKey, () => <String>{}).add(callKey);
    _linkedTokens.putIfAbsent(callKey, () => <String>{}).add(ownerKey);

    final pendingReason = _pendingTerminalReasonByOwner[cleanOwner];
    final pendingCallback =
        executePendingTerminal ?? _pendingTerminalCallbacksByOwner[cleanOwner];
    if (pendingReason != null && pendingCallback != null) {
      _pendingTerminalReasonByOwner.remove(cleanOwner);
      _pendingTerminalCallbacksByOwner.remove(cleanOwner);
      await runOnce(
        ownerId: cleanOwner,
        callId: cleanCall,
        action: () => pendingCallback(cleanCall),
      );
    } else if (_completedTokens.contains(ownerKey)) {
      _completedTokens.add(callKey);
    } else if (_completedTokens.contains(callKey)) {
      _completedTokens.add(ownerKey);
    }
  }

  /// Mencatat bahwa sesi [ownerId] sudah meminta terminal sebelum `callId`
  /// tersedia di server; akan dieksekusi otomatis saat `bindOwnerToCallId` dipanggil.
  void markPendingTerminalBeforeCallId({
    required String ownerId,
    String reason = 'ended',
    Future<void> Function(String callId)? onCallIdBound,
  }) {
    final cleanOwner = ownerId.trim();
    if (cleanOwner.isEmpty) return;
    _pendingTerminalReasonByOwner[cleanOwner] = reason;
    if (onCallIdBound != null) {
      _pendingTerminalCallbacksByOwner[cleanOwner] = onCallIdBound;
    }
  }

  bool hasPendingTerminalForOwner(String? ownerId) {
    final cleanOwner = ownerId?.trim();
    if (cleanOwner == null || cleanOwner.isEmpty) return false;
    return _pendingTerminalReasonByOwner.containsKey(cleanOwner);
  }

  /// Menjalankan operasi ter-serialisasi (seperti `answered`/`busy`) di dalam
  /// mutex per panggilan yang sama dengan operasi terminal, tanpa menandai
  /// panggilan sebagai selesai/terminal.
  Future<T> runSerialized<T>({
    String? ownerId,
    String? callId,
    required Future<T> Function() action,
  }) async {
    final keys = _keysFor(ownerId: ownerId, callId: callId);
    if (keys.isEmpty) {
      return action();
    }
    while (true) {
      Future<void>? waitOn;
      for (final k in keys) {
        final existing = _inFlightByToken[k];
        if (existing != null) {
          waitOn = existing;
          break;
        }
      }
      if (waitOn == null) break;
      try {
        await waitOn;
      } catch (_) {}
    }
    final completer = Completer<void>();
    completer.future.catchError((_) {});
    for (final k in keys) {
      _inFlightByToken[k] = completer.future;
    }
    try {
      return await action();
    } finally {
      for (final k in keys) {
        _inFlightByToken.remove(k);
      }
      if (!completer.isCompleted) {
        completer.complete();
      }
    }
  }

  bool isCompleted({String? ownerId, String? callId}) {
    final keys = _keysFor(ownerId: ownerId, callId: callId);
    return keys.any(_completedTokens.contains);
  }

  /// Menjalankan aksi terminal tepat sekali untuk pasangan gabungan [ownerId]+[callId].
  /// Bila decline pra-klaim memakai `callId` lalu accept pasca-klaim memakai `ownerId`,
  /// keduanya tetap dipetakan sebagai satu terminal yang sama.
  /// Ditandai selesai HANYA sesudah [action] berhasil (error tidak menelan dan
  /// tidak mengunci percobaan pemulihan berikutnya).
  Future<void> runOnce({
    String? ownerId,
    String? callId,
    required Future<void> Function() action,
  }) async {
    final cleanOwner = ownerId?.trim();
    final cleanCall = callId?.trim();
    if (cleanOwner != null &&
        cleanOwner.isNotEmpty &&
        cleanCall != null &&
        cleanCall.isNotEmpty) {
      final ownerKey = 'owner:$cleanOwner';
      final callKey = 'call:$cleanCall';
      _linkedTokens.putIfAbsent(ownerKey, () => <String>{}).add(callKey);
      _linkedTokens.putIfAbsent(callKey, () => <String>{}).add(ownerKey);
    }
    final keys = _keysFor(ownerId: ownerId, callId: callId);
    if (keys.isEmpty) {
      await action();
      return;
    }
    if (keys.any(_completedTokens.contains)) {
      return;
    }
    for (final k in keys) {
      final existing = _inFlightByToken[k];
      if (existing != null) {
        await existing;
        // Cek ulang bila yang berjalan sebelumnya adalah operasi non-terminal (mis. answered)
        if (_keysFor(ownerId: ownerId, callId: callId)
            .any(_completedTokens.contains)) {
          return;
        }
      }
    }
    final expandedKeys = _keysFor(ownerId: ownerId, callId: callId);
    final completer = Completer<void>();
    completer.future.catchError((_) {});
    for (final k in expandedKeys) {
      _inFlightByToken[k] = completer.future;
    }
    var succeeded = false;
    Object? caughtError;
    StackTrace? caughtStack;
    try {
      await action();
      succeeded = true;
    } catch (e, st) {
      caughtError = e;
      caughtStack = st;
      rethrow;
    } finally {
      final allKeys = _keysFor(ownerId: ownerId, callId: callId);
      for (final k in {...expandedKeys, ...allKeys}) {
        _inFlightByToken.remove(k);
      }
      if (succeeded) {
        for (final k in {...expandedKeys, ...allKeys}) {
          _completedTokens.add(k);
        }
        while (_completedTokens.length > 512) {
          _completedTokens.remove(_completedTokens.first);
        }
        if (!completer.isCompleted) {
          completer.complete();
        }
      } else {
        if (!completer.isCompleted) {
          completer.completeError(
            caughtError ?? StateError('Terminal call gagal'),
            caughtStack,
          );
        }
      }
    }
  }

  @visibleForTesting
  void resetForTest() {
    _completedTokens.clear();
    _inFlightByToken.clear();
    _linkedTokens.clear();
    _pendingTerminalReasonByOwner.clear();
    _pendingTerminalCallbacksByOwner.clear();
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

  /// Menjalankan seluruh handler hangup & DB terminal sampai selesai sebelum
  /// JWT dicabut atau mode sesi PIN diubah. Handler baru dibersihkan sesudah
  /// upaya penuh selesai di `finally`.
  Future<void> hangupActiveCallBeforeSignOut({
    Duration? timeout,
  }) async {
    final entries = List<MapEntry<String, Future<void> Function()>>.from(
      _handlersByToken.entries,
    );
    final legacy = _legacySingleHandler;
    final handlers = <Future<void> Function()>[
      ...entries.map((e) => e.value),
      ?legacy,
    ];
    if (handlers.isEmpty) return;
    try {
      final work = Future.wait(
        handlers.map((h) => h().catchError((_) {})),
      );
      if (timeout != null) {
        await work.timeout(timeout);
      } else {
        await work;
      }
    } catch (_) {
      // Best-effort: jangan pernah memblokir selamanya bila panggilan gagal total.
    } finally {
      for (final e in entries) {
        if (identical(_handlersByToken[e.key], e.value)) {
          _handlersByToken.remove(e.key);
        }
      }
      if (identical(_legacySingleHandler, legacy)) {
        _legacySingleHandler = null;
      }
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
  String? _unlockingVaultOwnerToken;

  bool get isUnlockingVault => _unlockingVaultOwnerToken != null;

  bool isShowing(String callId) =>
      callId.isNotEmpty && _activeIncomingOwners.containsKey(callId);

  bool tryClaim(String callId, {String? ownerToken}) {
    if (callId.isEmpty || isUnlockingVault) return false;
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
    final cleanToken = ownerToken?.trim() ?? '';
    if (cleanToken.isEmpty || existing != cleanToken) return false;
    _activeIncomingOwners.remove(callId);
    return true;
  }

  void setUnlockingVault(bool value, {String? ownerToken}) {
    final cleanToken = ownerToken?.trim() ?? '';
    if (value) {
      _unlockingVaultOwnerToken = cleanToken.isNotEmpty ? cleanToken : 'vault_unlock';
    } else if (cleanToken.isEmpty ||
        _unlockingVaultOwnerToken == null ||
        _unlockingVaultOwnerToken == cleanToken) {
      _unlockingVaultOwnerToken = null;
    }
  }

  void reset() {
    _activeIncomingOwners.clear();
    _unlockingVaultOwnerToken = null;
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
  final bool isGuestOrDecoy;
  final bool isAppLocked;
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
    this.isGuestOrDecoy = false,
    this.isAppLocked = false,
    this.seenIncomingAuthEnvelope = false,
    this.ownerId,
  });

  ActiveCallSession copyWith({
    String? callId,
    bool? isVaultMasked,
    bool? isGuestOrDecoy,
    bool? isAppLocked,
    String? ownerId,
  }) =>
      ActiveCallSession(
        callId: callId ?? this.callId,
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
        isVaultMasked: isVaultMasked ?? this.isVaultMasked,
        isGuestOrDecoy: isGuestOrDecoy ?? this.isGuestOrDecoy,
        isAppLocked: isAppLocked ?? this.isAppLocked,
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
    final resolvedIdentity = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.ongoing,
      rawDisplayName: ownedSession.chatName,
      isGuestOrDecoy: ownedSession.isGuestOrDecoy,
      isAppLocked: ownedSession.isAppLocked,
      isVaultStatusKnown: ownedSession.isVaultStatusKnown,
      isRoomOrPeerVaulted: ownedSession.isRoomOrPeerVaulted,
      isVaultUnlockedForMaster: ownedSession.isVaultUnlockedForMaster,
    );
    final isEffectivelyMasked = resolvedIdentity.isMasked;
    _ongoingNotificationOwnerId = resolvedOwnerId ?? ownedSession.sessionKey;
    unawaited(
      PushNotificationService.syncCallActive(
        true,
        ownerToken: _ongoingNotificationOwnerId,
      ),
    );
    unawaited(
      PushNotificationService.startOngoingCallNotification(
        callId: ownedSession.callId ?? '',
        roomId: ownedSession.roomId,
        callerName: resolvedIdentity.displayName,
        callType: ownedSession.callType,
        peerId: effectivePeerId,
        isVaulted: isEffectivelyMasked,
        ownerToken: _ongoingNotificationOwnerId,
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
      session: ownedSession.copyWith(isVaultMasked: isEffectivelyMasked),
      isMinimized: false,
    );
  }

  /// Menyinkronkan `callId` nyata sesudah `createCall` selesai pada sesi keluar.
  void bindCallId({required String ownerId, required String callId}) {
    final cleanOwner = ownerId.trim();
    final cleanCallId = callId.trim();
    if (cleanOwner.isEmpty || cleanCallId.isEmpty) return;
    final current = state.session;
    if (current == null || current.ownerId != cleanOwner) return;
    state = state.copyWith(
      session: current.copyWith(callId: cleanCallId),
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
      final stopToken = _ongoingNotificationOwnerId;
      _ongoingNotificationOwnerId = null;
      unawaited(PushNotificationService.syncCallActive(false, ownerToken: stopToken));
      unawaited(PushNotificationService.stopOngoingCallNotification(ownerToken: stopToken));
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
