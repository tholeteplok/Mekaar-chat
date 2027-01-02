import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../data/services/e2ee_service.dart';
import '../../../data/services/protocol_v2_decryption_coordinator.dart';
import '../../../data/services/protocol_v2_service.dart';
import '../../../data/services/supabase_service.dart';
import '../../auth/services/new_device_clean_slate_service.dart';

enum E2eeRoomStatus {
  preparing,
  negotiating,
  ready,
  peerMissingKey,
  v1IdentityConflict,
  v1PublishPending,
  v1IdentityUnconfirmed,
  v1StorageUnavailable,
  groupServerEncrypted,
  groupE2eeReady,
  groupV2Blocked,
  v2Ready,
  v2Preparing,
  v2ReadyFallback,
  v2BootstrapFailed,
  v2IdentityFrozen,
  v2DowngradeBlocked,
  v2PendingApproval;

  bool get isE2ee =>
      this == E2eeRoomStatus.ready ||
      this == E2eeRoomStatus.groupE2eeReady ||
      this == E2eeRoomStatus.v2Ready ||
      this == E2eeRoomStatus.v2ReadyFallback;
}

class E2eeRoomStatusNotifier extends StateNotifier<E2eeRoomStatus> {
  final String _roomId;
  bool _isGroup = false;
  int _encryptionVersion = 0;
  String? _peerUserId;
  int _initGeneration = 0;

  E2eeRoomStatusNotifier(this._roomId) : super(E2eeRoomStatus.preparing) {
    ProtocolV2Service.instance.bootstrapStateNotifier
        .addListener(_onProtocolV2StateChanged);
    ProtocolV2Service.instance.frozenVerifiedPeersNotifier
        .addListener(_onProtocolV2StateChanged);
    ProtocolV2Service.instance.fallbackPrekeyPeersNotifier
        .addListener(_onProtocolV2StateChanged);
    ProtocolV2Service.instance.pendingApprovalPeersNotifier
        .addListener(_onProtocolV2StateChanged);
    E2eeService.instance.identityStatusNotifier
        .addListener(_onV1IdentityStatusChanged);
    initializeRoomSecurity();
  }

  @override
  void dispose() {
    ProtocolV2Service.instance.bootstrapStateNotifier
        .removeListener(_onProtocolV2StateChanged);
    ProtocolV2Service.instance.frozenVerifiedPeersNotifier
        .removeListener(_onProtocolV2StateChanged);
    ProtocolV2Service.instance.fallbackPrekeyPeersNotifier
        .removeListener(_onProtocolV2StateChanged);
    ProtocolV2Service.instance.pendingApprovalPeersNotifier
        .removeListener(_onProtocolV2StateChanged);
    E2eeService.instance.identityStatusNotifier
        .removeListener(_onV1IdentityStatusChanged);
    super.dispose();
  }

  E2eeRoomStatus? _resolveOwnIdentityBlockerStatus() {
    final status = E2eeService.instance.identityStatusNotifier.value;
    if (status.isConflict) return E2eeRoomStatus.v1IdentityConflict;
    if (status.isStorageError) return E2eeRoomStatus.v1StorageUnavailable;
    if (status.isPublishPending) return E2eeRoomStatus.v1PublishPending;
    if (status.isUnconfirmed || status.isServerMissing) {
      return E2eeRoomStatus.v1IdentityUnconfirmed;
    }
    return null;
  }

  void _onV1IdentityStatusChanged() {
    if (!mounted) return;
    if (!_isGroup && _encryptionVersion >= 2) {
      return;
    }
    if (_isGroup && _encryptionVersion >= 2) {
      state = E2eeRoomStatus.groupV2Blocked;
      return;
    }
    if (_isGroup && _encryptionVersion >= 1) {
      final blocker = _resolveOwnIdentityBlockerStatus();
      if (blocker != null) {
        state = blocker;
      } else if (E2eeService.instance.identityStatusNotifier.value.isSynced) {
        state = E2eeRoomStatus.groupE2eeReady;
      } else {
        state = E2eeRoomStatus.preparing;
      }
      return;
    }
    if (_isGroup) {
      return;
    }
    final status = E2eeService.instance.identityStatusNotifier.value;
    if (status.isConflict) {
      state = E2eeRoomStatus.v1IdentityConflict;
    } else if (status.isStorageError) {
      state = E2eeRoomStatus.v1StorageUnavailable;
    } else if (status.isPublishPending) {
      state = E2eeRoomStatus.v1PublishPending;
    } else if (status.isUnconfirmed || status.isServerMissing) {
      state = E2eeRoomStatus.v1IdentityUnconfirmed;
    } else if (status.isSynced &&
        (state == E2eeRoomStatus.v1PublishPending ||
            state == E2eeRoomStatus.v1IdentityConflict ||
            state == E2eeRoomStatus.v1IdentityUnconfirmed ||
            state == E2eeRoomStatus.v1StorageUnavailable)) {
      unawaited(
        initializeRoomSecurity(
          encryptionVersion: _encryptionVersion,
          peerUserId: _peerUserId,
        ),
      );
    }
  }

  void _onProtocolV2StateChanged() {
    if (!mounted) return;
    if (!_isGroup && _encryptionVersion >= 2) {
      state = _resolveDirectV2Status(_peerUserId);
    }
  }

  E2eeRoomStatus _resolveDirectV2Status(String? peerUserId) {
    final v2 = ProtocolV2Service.instance;
    if (!v2.isEnabled) {
      return E2eeRoomStatus.v2DowngradeBlocked;
    }
    // R3: Engine siap SELALU mengalahkan state failed lama.
    if (v2.isEngineReady) {
      if (peerUserId != null && v2.isPeerFrozen(peerUserId)) {
        return E2eeRoomStatus.v2IdentityFrozen;
      }
      if (peerUserId != null && v2.isPeerPendingApproval(peerUserId)) {
        return E2eeRoomStatus.v2PendingApproval;
      }
      if (peerUserId != null && v2.didPeerUseFallbackPrekey(peerUserId)) {
        return E2eeRoomStatus.v2ReadyFallback;
      }
      return E2eeRoomStatus.v2Ready;
    }
    if (v2.bootstrapStateNotifier.value.hasFailed) {
      return E2eeRoomStatus.v2BootstrapFailed;
    }
    // Flag aktif + engine belum siap (running/idle/teardown SOS):
    // kirim boleh mencapai repository agar bootstrap-dulu jalan (R2),
    // bukan ditahan gerbang composer sebagai ruang terkunci.
    return E2eeRoomStatus.v2Preparing;
  }

  void configureForRoom({
    required bool isGroup,
    int encryptionVersion = 0,
    String? peerUserId,
  }) {
    if (!mounted) return;
    ++_initGeneration;
    _isGroup = isGroup;
    _encryptionVersion = encryptionVersion;
    if (peerUserId != null && peerUserId.isNotEmpty) {
      _peerUserId = peerUserId;
    }
    if (isGroup) {
      if (encryptionVersion >= 2) {
        state = E2eeRoomStatus.groupV2Blocked;
      } else if (encryptionVersion >= 1) {
        final blocker = _resolveOwnIdentityBlockerStatus();
        if (blocker != null) {
          state = blocker;
        } else if (E2eeService.instance.identityStatusNotifier.value.isSynced) {
          state = E2eeRoomStatus.groupE2eeReady;
        } else {
          state = E2eeRoomStatus.preparing;
        }
      } else {
        state = E2eeRoomStatus.groupServerEncrypted;
      }
    } else if (encryptionVersion >= 2) {
      state = _resolveDirectV2Status(_peerUserId);
    } else if (state == E2eeRoomStatus.groupServerEncrypted ||
        state == E2eeRoomStatus.groupE2eeReady ||
        state == E2eeRoomStatus.groupV2Blocked ||
        state == E2eeRoomStatus.v2Ready ||
        state == E2eeRoomStatus.v2ReadyFallback ||
        state == E2eeRoomStatus.v2BootstrapFailed ||
        state == E2eeRoomStatus.v2Preparing ||
        state == E2eeRoomStatus.v2IdentityFrozen ||
        state == E2eeRoomStatus.v2DowngradeBlocked ||
        state == E2eeRoomStatus.v2PendingApproval ||
        state == E2eeRoomStatus.preparing) {
      initializeRoomSecurity(
        encryptionVersion: encryptionVersion,
        peerUserId: _peerUserId,
      );
    }
  }

  Future<void> initializeRoomSecurity({
    bool isGroup = false,
    int encryptionVersion = 0,
    String? peerUserId,
  }) async {
    if (!mounted) return;
    final int gen = ++_initGeneration;
    bool isStale() => !mounted || gen != _initGeneration;
    _isGroup = isGroup;
    _encryptionVersion = encryptionVersion;
    if (peerUserId != null && peerUserId.isNotEmpty) {
      _peerUserId = peerUserId;
    }
    if (isGroup) {
      if (encryptionVersion >= 2) {
        state = E2eeRoomStatus.groupV2Blocked;
        return;
      }
      if (encryptionVersion >= 1) {
        final initialBlocker = _resolveOwnIdentityBlockerStatus();
        if (initialBlocker != null) {
          state = initialBlocker;
          return;
        }
        final ownStatus = E2eeService.instance.identityStatusNotifier.value;
        if (ownStatus.status == OwnIdentitySyncStatus.uninitialized) {
          state = E2eeRoomStatus.preparing;
          final uid = SupabaseService().currentUserId;
          final skip = await NewDeviceCleanSlateService.instance
              .shouldSkipBackgroundIdentityInit(uid);
          if (isStale() || !_isGroup) return;
          if (!skip) {
            try {
              await E2eeService.instance.ensureIdentity();
            } on E2eeIdentityConflictException {
              if (isStale() || !_isGroup) return;
              state = E2eeRoomStatus.v1IdentityConflict;
              return;
            } on E2eeStorageReadException {
              if (isStale() || !_isGroup) return;
              state = E2eeRoomStatus.v1StorageUnavailable;
              return;
            } catch (_) {}
          }
          if (isStale() || !_isGroup) return;
        }
        final finalBlocker = _resolveOwnIdentityBlockerStatus();
        if (finalBlocker != null) {
          state = finalBlocker;
        } else if (E2eeService.instance.identityStatusNotifier.value.isSynced) {
          state = E2eeRoomStatus.groupE2eeReady;
        } else {
          state = E2eeRoomStatus.preparing;
        }
      } else {
        state = E2eeRoomStatus.groupServerEncrypted;
      }
      return;
    }

    // Protokol v2 (D-8 A): bila room sudah v2, jangan pernah downgrade diam-diam ke v1.
    if (encryptionVersion >= 2) {
      state = _resolveDirectV2Status(_peerUserId);
      return;
    }

    state = E2eeRoomStatus.preparing;

    // Jeda singkat tahap 1 agar banner animasi terlihat tenang oleh pengguna
    await Future.delayed(const Duration(milliseconds: 350));
    if (isStale() || _isGroup) return;

    // 1. Pastikan identitas lokal E2EE sudah siap (lewati bila clean slate tertunda)
    final uid = SupabaseService().currentUserId;
    if (!await NewDeviceCleanSlateService.instance
        .shouldSkipBackgroundIdentityInit(uid)) {
      try {
        await E2eeService.instance.ensureIdentity();
      } on E2eeIdentityConflictException {
        if (isStale() || _isGroup) return;
        state = E2eeRoomStatus.v1IdentityConflict;
        return;
      } on E2eeStorageReadException {
        if (isStale() || _isGroup) return;
        state = E2eeRoomStatus.v1StorageUnavailable;
        return;
      }
    }
    if (isStale() || _isGroup) return;

    final ownStatus = E2eeService.instance.identityStatusNotifier.value;
    if (ownStatus.isConflict) {
      state = E2eeRoomStatus.v1IdentityConflict;
      return;
    }
    if (ownStatus.isStorageError) {
      state = E2eeRoomStatus.v1StorageUnavailable;
      return;
    }
    if (ownStatus.isPublishPending) {
      state = E2eeRoomStatus.v1PublishPending;
      return;
    }
    if (ownStatus.isUnconfirmed || ownStatus.isServerMissing) {
      state = E2eeRoomStatus.v1IdentityUnconfirmed;
      return;
    }

    state = E2eeRoomStatus.negotiating;
    await Future.delayed(const Duration(milliseconds: 350));
    if (isStale() || _isGroup) return;

    // 2. Tes derivasi enkripsi kamar
    try {
      final testResult = await E2eeService.instance.encryptForRoom(_roomId, 'test-handshake');
      if (isStale() || _isGroup) return;
      if (testResult == null) {
        state = E2eeRoomStatus.peerMissingKey;
        return;
      }
    } on E2eeIdentityConflictException {
      if (isStale() || _isGroup) return;
      state = E2eeRoomStatus.v1IdentityConflict;
      return;
    } on E2eeStorageReadException {
      if (isStale() || _isGroup) return;
      state = E2eeRoomStatus.v1StorageUnavailable;
      return;
    } on E2eePublishPendingException {
      if (isStale() || _isGroup) return;
      state = E2eeRoomStatus.v1PublishPending;
      return;
    } on E2eeIdentityUnconfirmedException {
      if (isStale() || _isGroup) return;
      state = E2eeRoomStatus.v1IdentityUnconfirmed;
      return;
    } catch (_) {
      // Network error atau peer key belum tersedia — jangan crash,
      // biarkan user retry via tombol di UI.
      if (isStale() || _isGroup) return;
      state = E2eeRoomStatus.peerMissingKey;
      return;
    }

    // Tahap 3: Selesai — pastikan status akhir tetap jujur bila identitas berubah di tengah.
    if (isStale() || _isGroup) return;
    final finalOwn = E2eeService.instance.identityStatusNotifier.value;
    if (finalOwn.isConflict) {
      state = E2eeRoomStatus.v1IdentityConflict;
    } else if (finalOwn.isStorageError) {
      state = E2eeRoomStatus.v1StorageUnavailable;
    } else if (finalOwn.isPublishPending) {
      state = E2eeRoomStatus.v1PublishPending;
    } else if (finalOwn.isUnconfirmed || finalOwn.isServerMissing) {
      state = E2eeRoomStatus.v1IdentityUnconfirmed;
    } else {
      state = E2eeRoomStatus.ready;
    }
  }

  Future<void> retry({bool isGroup = false}) async {
    if (state == E2eeRoomStatus.v1PublishPending) {
      await E2eeService.instance.retryPendingIdentityPublishIfNeeded();
      if (!mounted) return;
      final st = E2eeService.instance.identityStatusNotifier.value;
      if (st.isSynced) {
        await initializeRoomSecurity(
          isGroup: isGroup,
          encryptionVersion: _encryptionVersion,
          peerUserId: _peerUserId,
        );
      } else if (st.isConflict) {
        state = E2eeRoomStatus.v1IdentityConflict;
      } else if (st.isStorageError) {
        state = E2eeRoomStatus.v1StorageUnavailable;
      } else if (st.isUnconfirmed || st.isServerMissing) {
        state = E2eeRoomStatus.v1IdentityUnconfirmed;
      } else {
        state = E2eeRoomStatus.v1PublishPending;
      }
      return;
    }
    if (state == E2eeRoomStatus.v1IdentityUnconfirmed ||
        state == E2eeRoomStatus.v1StorageUnavailable) {
      await E2eeService.instance.reconcileOwnIdentityWithServer();
      if (!mounted) return;
      await initializeRoomSecurity(
        isGroup: isGroup,
        encryptionVersion: _encryptionVersion,
        peerUserId: _peerUserId,
      );
      return;
    }
    if (!isGroup &&
        (state == E2eeRoomStatus.v2BootstrapFailed ||
            state == E2eeRoomStatus.v2Preparing ||
            (ProtocolV2Service.instance.isEnabled &&
                _encryptionVersion >= 2 &&
                !ProtocolV2Service.instance.isEngineReady))) {
      await ProtocolV2Service.instance.retryBootstrap();
      if (mounted) {
        state = _resolveDirectV2Status(_peerUserId);
      }
      return;
    }
    if (!isGroup &&
        state == E2eeRoomStatus.v2PendingApproval &&
        _peerUserId != null &&
        _peerUserId!.isNotEmpty) {
      final peerId = _peerUserId!;
      ProtocolV2Service.instance.clearPeerPendingApproval(peerId);
      try {
        await ProtocolV2DecryptionCoordinator.instance.runPeerSerialized(
          peerUserId: peerId,
          action: () => ProtocolV2Service.instance.ensurePeerSession(
            peerUserId: peerId,
          ),
        );
      } catch (_) {}
      if (mounted) {
        state = _resolveDirectV2Status(peerId);
      }
      return;
    }
    await initializeRoomSecurity(
      isGroup: isGroup,
      encryptionVersion: _encryptionVersion,
      peerUserId: _peerUserId,
    );
  }
}

final e2eeRoomStatusProvider = StateNotifierProvider.autoDispose.family<
    E2eeRoomStatusNotifier, E2eeRoomStatus, String>((ref, roomId) {
  return E2eeRoomStatusNotifier(roomId);
});
