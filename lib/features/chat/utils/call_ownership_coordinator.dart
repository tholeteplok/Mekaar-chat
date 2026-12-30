import 'dart:math' as math;
import 'package:flutter/foundation.dart';

enum CallOwnershipClaimStatus {
  claimed,
  alreadyActiveSameTarget,
  busyDifferentCall,
}

class CallOwnershipToken {
  final String ownerId;
  final String roomId;
  final String? callId;
  final bool isOutgoing;

  const CallOwnershipToken({
    required this.ownerId,
    required this.roomId,
    required this.callId,
    required this.isOutgoing,
  });

  CallOwnershipToken copyWithCallId(String boundCallId) => CallOwnershipToken(
        ownerId: ownerId,
        roomId: roomId,
        callId: boundCallId,
        isOutgoing: isOutgoing,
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

class CallOwnershipClaimResult {
  final CallOwnershipClaimStatus status;
  final CallOwnershipToken? token;

  const CallOwnershipClaimResult({
    required this.status,
    this.token,
  });

  bool get isClaimed => status == CallOwnershipClaimStatus.claimed;
  bool get isSameTarget =>
      status == CallOwnershipClaimStatus.alreadyActiveSameTarget;
  bool get isBusy => status == CallOwnershipClaimStatus.busyDifferentCall;
}

/// Klaim kepemilikan panggilan single-flight sinkron (Bagian 9 Brief Gelombang 4).
///
/// Menjaga setup panggilan keluar yang belum memiliki `callId` agar tetap
/// memegang klaim, menolak panggilan kedua yang berbeda, dan mencegah cleanup
/// sesi lama menghapus milik sesi baru.
class CallOwnershipCoordinator {
  CallOwnershipCoordinator._();
  static final CallOwnershipCoordinator instance = CallOwnershipCoordinator._();

  final math.Random _rng = math.Random.secure();
  CallOwnershipToken? _activeToken;

  CallOwnershipToken? get activeToken => _activeToken;
  bool get hasActiveClaim => _activeToken != null;

  bool isOwnedBy(String? ownerId) =>
      ownerId != null && ownerId.isNotEmpty && _activeToken?.ownerId == ownerId;

  CallOwnershipClaimResult tryClaim({
    required String roomId,
    String? callId,
    required bool isOutgoing,
  }) {
    final cleanRoomId = roomId.trim();
    final cleanCallId =
        (callId != null && callId.trim().isNotEmpty) ? callId.trim() : null;
    final current = _activeToken;

    if (current != null) {
      if (current.matchesTarget(callId: cleanCallId, roomId: cleanRoomId)) {
        return CallOwnershipClaimResult(
          status: CallOwnershipClaimStatus.alreadyActiveSameTarget,
          token: current,
        );
      }
      return const CallOwnershipClaimResult(
        status: CallOwnershipClaimStatus.busyDifferentCall,
      );
    }

    final token = CallOwnershipToken(
      ownerId:
          'call_${DateTime.now().microsecondsSinceEpoch}_${_rng.nextInt(1 << 20)}',
      roomId: cleanRoomId,
      callId: cleanCallId,
      isOutgoing: isOutgoing,
    );
    _activeToken = token;
    return CallOwnershipClaimResult(
      status: CallOwnershipClaimStatus.claimed,
      token: token,
    );
  }

  /// Mengikat `callId` hasil `createCall` ke token pemilik yang masih aktif.
  bool bindCallId(String ownerId, String callId) {
    final current = _activeToken;
    if (current == null || current.ownerId != ownerId) return false;
    _activeToken = current.copyWithCallId(callId.trim());
    return true;
  }

  /// Melepas klaim HANYA jika [ownerId] cocok dengan pemilik saat ini.
  bool release(String? ownerId) {
    if (ownerId == null || ownerId.isEmpty) return false;
    final current = _activeToken;
    if (current == null || current.ownerId != ownerId) return false;
    _activeToken = null;
    return true;
  }

  @visibleForTesting
  void resetForTest() {
    _activeToken = null;
  }
}
