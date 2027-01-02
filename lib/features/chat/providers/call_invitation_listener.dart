import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/navigation/app_navigator.dart';
import '../../../core/utils/profile_name_resolver.dart';
import '../../../core/services/locked_notification_policy.dart';
import '../../../core/services/session_visibility_gate.dart';
import '../../auth/providers/auth_provider.dart';
import '../../auth/providers/auto_lock_provider.dart';
import '../../settings/providers/notification_preferences_provider.dart';
import '../../../data/repositories/call_repository.dart';
import '../../../data/services/local_message_database.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/notification_dedup_service.dart';
import '../../../data/services/push_notification_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import 'chat_provider.dart';
import 'message_notification_listener.dart'
    show cutoffAllowsNotificationEmission;
import 'call_state_provider.dart';
import '../utils/call_display_identity_resolver.dart';
import '../utils/call_ownership_coordinator.dart';
import 'private_vault_provider.dart';
import '../screens/incoming_call_screen.dart';

/// Listener terpusat untuk mendeteksi undangan panggilan masuk secara realtime.
///
/// Handler untuk Realtime `postgres_changes` pada tabel `calls` —
/// channel dikelola bersama oleh `AppRealtimeListener` (satu channel global
/// terpadu, bukan per-listener).
class CallInvitationListener {
  final Ref _ref;
  final Logger _log = Logger();
  final Set<String> _busyRejectedCallIds = <String>{};
  final Set<String> _busyRejectInFlight = <String>{};
  bool _disposed = false;

  @visibleForTesting
  void Function(Map<String, dynamic> args)? debugIncomingCallScreenSink;

  CallInvitationListener(this._ref) {
    PushNotificationService.foregroundBusyHandler = _handleForegroundBusy;
  }

  /// Gerbang cutoff overlay/notifikasi panggilan (C29): panggilan
  /// pra-cutoff atau metadata tak diketahui tidak pernah ditampilkan
  /// sebagai overlay masuk / missed. Decoy memakai DB terpisah.
  Future<bool> _callAllowedByCutoff(
    String? roomId,
    Object? createdAtRaw,
  ) async {
    if (roomId == null || roomId.isEmpty) return false;
    if (LocalMessageDatabase.instance.isDecoy) return true;
    final createdAt = createdAtRaw is String
        ? DateTime.tryParse(createdAtRaw)?.toUtc()
        : null;
    try {
      final meta = await _ref
          .read(chatRepositoryProvider)
          .resolveHistoryClearedMeta(roomId);
      return cutoffAllowsNotificationEmission(
        metaKnown: meta.isKnown,
        historyClearedAt: meta.historyClearedAt,
        createdAtUtc: createdAt,
      );
    } catch (_) {
      return false;
    }
  }

  Future<bool> _handleForegroundBusy(String incomingCallId, String? roomId) =>
      _isBusyWithAnotherCall(incomingCallId, roomId ?? '');

  Future<void> _rejectIncomingAsBusyOnce(String incomingCallId) async {
    final cleanId = incomingCallId.trim();
    if (cleanId.isEmpty) return;
    if (_busyRejectedCallIds.contains(cleanId) ||
        !_busyRejectInFlight.add(cleanId)) {
      return;
    }
    try {
      await CallTerminalCoordinator.instance.runOnce(
        callId: cleanId,
        action: () async {
          await _ref.read(callRepositoryProvider).updateCallStatus(
                cleanId,
                'busy',
              );
        },
      );
      _busyRejectedCallIds.add(cleanId);
    } catch (e) {
      // Jangan mengunci ID pada kegagalan DB agar percobaan ulang berikutnya tetap berjalan.
      _log.e('[CALL_INVITE] Gagal memperbarui status panggilan ke busy: $e');
    } finally {
      _busyRejectInFlight.remove(cleanId);
    }
  }

  Future<bool> _isBusyWithAnotherCall(
    String incomingCallId,
    String incomingRoomId,
  ) async {
    final activeOwner = CallOwnershipCoordinator.instance.activeToken;
    if (activeOwner != null &&
        !activeOwner.matchesTarget(
          callId: incomingCallId,
          roomId: incomingRoomId,
          isOutgoing: false,
        )) {
      _log.w(
        '[CALL_INVITE] Klaim kepemilikan aktif (${activeOwner.ownerId}) memblokir '
        'panggilan masuk $incomingCallId (busy).',
      );
      await _rejectIncomingAsBusyOnce(incomingCallId);
      return true;
    }

    final activeCallId = _ref.read(activeCallIdProvider);
    if (activeCallId != null && activeCallId != incomingCallId) {
      bool isActivelyBusy = false;
      try {
        final activeRow =
            await _ref.read(callRepositoryProvider).getCall(activeCallId);
        isActivelyBusy = CallRepository.isCallRecordActivelyBusy(activeRow);
      } catch (_) {
        // Konservatif saat jaringan buruk agar panggilan aktif tidak tertimpa.
        isActivelyBusy = true;
      }

      // Cek ulang klaim ownership sesudah await getCall.
      final ownerAfterAwait = CallOwnershipCoordinator.instance.activeToken;
      if (ownerAfterAwait != null &&
          !ownerAfterAwait.matchesTarget(
            callId: incomingCallId,
            roomId: incomingRoomId,
            isOutgoing: false,
          )) {
        await _rejectIncomingAsBusyOnce(incomingCallId);
        return true;
      }

      if (isActivelyBusy) {
        _log.w(
          '[CALL_INVITE] User sedang sibuk dalam panggilan $activeCallId. '
          'Menolak panggilan masuk $incomingCallId (busy).',
        );
        await _rejectIncomingAsBusyOnce(incomingCallId);
        return true;
      }

      _log.w(
        '[CALL_INVITE] activeCallId $activeCallId sudah terminal/basi (zombie); '
        'membersihkan state bila tidak ada klaim aktif.',
      );
      _ref
          .read(activeCallIdProvider.notifier)
          .clearVerifiedZombieCallId(zombieCallId: activeCallId);
    }
    return false;
  }

  /// Menentukan apakah panggilan masuk harus dibungkam di sesi aktif:
  /// - Duress: bungkam total.
  /// - Guest: bungkam senyap bila kontak/room termasuk vault; berdering normal untuk kontak terlihat.
  /// - Master: tidak dibungkam.
  @visibleForTesting
  static bool shouldSuppressIncomingCall({
    required SessionVisibilityGate gate,
    required String? roomId,
    required String? callerId,
  }) {
    if (gate.isDuress) return true;
    if (!gate.isGuest) return false;
    return gate.isRoomHiddenInSession(roomId: roomId, otherUserId: callerId);
  }

  /// Menentukan apakah banner missed-call harus dibungkam di sesi aktif:
  /// - Guest / Duress: bungkam total bila kontak/room termasuk vault.
  /// - Master: tetap lanjut ke kebijakan penyamaran vault yang berjalan.
  @visibleForTesting
  static bool shouldSuppressMissedCallNotification({
    required SessionVisibilityGate gate,
    required String? roomId,
    required String? callerId,
  }) {
    if (gate.isDuress) return true;
    if (!gate.isGuest) return false;
    return gate.isRoomHiddenInSession(roomId: roomId, otherUserId: callerId);
  }

  /// Dipanggil oleh `AppRealtimeListener` saat ada INSERT di tabel calls.
  void handleInsertCall(PostgresChangePayload payload) {
    if (_disposed) return;
    processIncomingCallRecord(payload.newRecord);
  }

  /// Dipanggil oleh `AppRealtimeListener` saat ada UPDATE di tabel calls.
  void handleUpdateCall(PostgresChangePayload payload) {
    if (_disposed) return;
    processUpdatedCallRecord(payload.newRecord, oldRow: payload.oldRecord);
  }

  /// Memproses pembaruan status panggilan (missed, ended, declined, failed, busy)
  /// untuk membatalkan ringtone, menghapus notifikasi panggilan masuk secara instan,
  /// dan menggantikannya dengan 1 notifikasi Panggilan Tak Terjawab jika statusnya 'missed'.
  Future<void> processUpdatedCallRecord(
    Map<String, dynamic> newRow, {
    Map<String, dynamic>? oldRow,
  }) async {
    if (_disposed) return;

    final callId = newRow['id'] as String?;
    final roomId = newRow['room_id'] as String?;
    final callerId = newRow['caller_id'] as String?;
    final receiverId = newRow['receiver_id'] as String?;
    final callType = newRow['call_type'] as String? ?? 'voice';
    final status = newRow['status'] as String?;

    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (currentUserId == null || callId == null) return;

    // Hanya proses pembaruan di sisi penerima
    if (receiverId != currentUserId) return;

    _log.i(
      '[CALL_UPDATE] Menerima pembaruan status call $callId -> $status (caller: $callerId)',
    );

    final isTerminal = status == 'missed' ||
        status == 'ended' ||
        status == 'declined' ||
        status == 'failed' ||
        status == 'busy';

    if (isTerminal) {
      _busyRejectedCallIds.remove(callId);
      final guard = _ref.read(incomingCallPresentationGuardProvider);
      if (!guard.isUnlockingVault) {
        guard.release(callId, ownerToken: 'inc_rt_$callId');
      }
      // 1. Batalkan notifikasi panggilan masuk & hentikan dering seketika
      await NotificationService.cancelIncomingCallNotification(callId: callId);

      // 2. Jika status adalah 'missed' (dibatalkan oleh pemanggil atau timeout sebelum dijawab):
      // Gantikan dengan notifikasi Panggilan Tak Terjawab (hanya 1 notifikasi deterministik)
      if (status == 'missed') {
        final dedupKey = 'missed_$callId';
        if (!await NotificationDedupService.isDuplicateAsync(dedupKey)) {
          NotificationDedupService.markNotified(dedupKey);

          if (await _isRoomMuted(roomId)) {
            return;
          }

          final gate = _ref.read(sessionVisibilityGateProvider);
          if (shouldSuppressMissedCallNotification(
            gate: gate,
            roomId: roomId,
            callerId: callerId,
          )) {
            return;
          }

          final vaultTri = VaultIsolationHelper.evaluateCallVaultTriState(
            _ref,
            roomId: roomId,
            otherUserId: callerId,
          );
          final isVaultLocked = !vaultTri.isKnown ||
              (vaultTri.isVaulted && !vaultTri.isUnlockedForMaster);
          final authState = _ref.read(authProvider);
          final isLocked = _ref.read(autoLockControllerProvider).isLockScreenActive;
          final lockedEnabled = _ref
              .read(notificationPreferencesProvider)
              .valueOrNull
              ?.lockedNotificationsEnabled;
          final policyAction = LockedNotificationPolicy.evaluate(
            isLocked: isLocked,
            lockedNotificationsEnabled: lockedEnabled,
            kind: LockedNotificationKind.call,
            isVaultRestricted: isVaultLocked,
            sessionMode: authState.isGuestActive ? 'decoy' : 'master',
          );
          if (policyAction == LockedNotificationAction.suppressSilent) {
            return;
          }
          final mustMask = isVaultLocked ||
              policyAction == LockedNotificationAction.showGeneric;

          String? rawCallerName;
          if (!mustMask && callerId != null && callerId.isNotEmpty) {
            try {
              final profile = await _ref
                  .read(chatRepositoryProvider)
                  .searchProfileById(callerId);
              if (profile != null) {
                rawCallerName = ProfileNameResolver.fromMap(
                  profile,
                  fallback: 'Mekaar',
                );
              }
            } catch (_) {}
          }

          final resolvedMissed = CallDisplayIdentityResolver.resolve(
            surface: CallDisplaySurface.missed,
            rawDisplayName: mustMask ? null : rawCallerName,
            isGuestOrDecoy: authState.isGuestActive,
            isAppLocked: isLocked,
            isVaultStatusKnown: vaultTri.isKnown,
            isRoomOrPeerVaulted: vaultTri.isVaulted,
            isVaultUnlockedForMaster: vaultTri.isUnlockedForMaster,
          );

          await NotificationService.showMissedCallNotification(
            callerName: resolvedMissed.displayName,
            callType: callType,
            roomId: roomId,
            callId: callId,
            callerId: resolvedMissed.isMasked ? null : callerId,
          );
        }
      }
    }
  }

  /// Memproses data panggilan masuk baik dari realtime listener maupun recovery queue
  Future<void> processIncomingCallRecord(Map<String, dynamic> newRow) async {
    if (_disposed) return;

    final gate = _ref.read(sessionVisibilityGateProvider);
    final callId = newRow['id'] as String?;
    final roomId = newRow['room_id'] as String?;
    final callerId = newRow['caller_id'] as String?;
    final receiverId = newRow['receiver_id'] as String?;
    final callType = newRow['call_type'] as String? ?? 'voice';
    final status = newRow['status'] as String?;

    if (shouldSuppressIncomingCall(
      gate: gate,
      roomId: roomId,
      callerId: callerId,
    )) {
      _log.i('[CALL_INVITE] Panggilan masuk dibungkam oleh gerbang visibilitas sesi.');
      return;
    }

    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    _log.i(
      '[CALL_INVITE] Menerima record calls: '
      'callId=$callId, callerId=$callerId, receiverId=$receiverId, '
      'status=$status, currentUserId=$currentUserId',
    );

    if (currentUserId == null) {
      _log.w('[CALL_INVITE] Diabaikan: currentUserId adalah null');
      return;
    }

    if (receiverId != currentUserId) {
      _log.d(
        '[CALL_INVITE] Diabaikan: receiverId ($receiverId) != currentUserId ($currentUserId)',
      );
      return; // Abaikan jika kita bukan penerima panggilan ini
    }

    final isValidStatus = status == 'calling' || status == 'ringing';
    if (callId == null ||
        roomId == null ||
        callerId == null ||
        !isValidStatus) {
      _log.w(
        '[CALL_INVITE] Diabaikan: payload tidak valid atau status bukan calling/ringing '
        '(callId=$callId, roomId=$roomId, callerId=$callerId, status=$status)',
      );
      return;
    }

    if (!await _callAllowedByCutoff(roomId, newRow['created_at'])) {
      _log.i('[CALL_INVITE] Panggilan pra-cutoff/metadata tak diketahui dibungkam.');
      return;
    }

    _log.i(
      '🔔 [CALL_INVITE] Validasi lolos: Memproses panggilan masuk $callId dari $callerId',
    );

    // Call Collision Guard (single-flight ownership termasuk glare satu room saat setup keluar):
    if (await _isBusyWithAnotherCall(callId, roomId)) {
      return;
    }

    // Evaluasi status vault tri-state SEBELUM mengambil profil mentah dari jaringan.
    final vaultTri = VaultIsolationHelper.evaluateCallVaultTriState(
      _ref,
      roomId: roomId,
      otherUserId: callerId,
    );
    final isVaultLocked = !vaultTri.isKnown ||
        (vaultTri.isVaulted && !vaultTri.isUnlockedForMaster);
    final callerSlot = VaultIsolationHelper.getContactVaultSlot(_ref, callerId);

    final authState = _ref.read(authProvider);
    final isLocked = _ref.read(autoLockControllerProvider).isLockScreenActive;
    final lockedEnabled = _ref
        .read(notificationPreferencesProvider)
        .valueOrNull
        ?.lockedNotificationsEnabled;
    final policyAction = LockedNotificationPolicy.evaluate(
      isLocked: isLocked,
      lockedNotificationsEnabled: lockedEnabled,
      kind: LockedNotificationKind.call,
      isVaultRestricted: isVaultLocked,
      sessionMode: authState.isGuestActive ? 'decoy' : 'master',
    );
    if (policyAction == LockedNotificationAction.suppressSilent) {
      return;
    }

    final initialResolved = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.incoming,
      rawDisplayName: null,
      isGuestOrDecoy: authState.isGuestActive,
      isAppLocked: isLocked,
      isVaultStatusKnown: vaultTri.isKnown,
      isRoomOrPeerVaulted: vaultTri.isVaulted,
      isVaultUnlockedForMaster: vaultTri.isUnlockedForMaster,
    );
    final isMaskedPreFetch = initialResolved.isMasked ||
        policyAction == LockedNotificationAction.showGeneric;

    String? rawCallerName;
    String? rawCallerAvatarUrl;
    if (!isMaskedPreFetch) {
      final repo = _ref.read(chatRepositoryProvider);
      try {
        final profile = await repo.searchProfileById(callerId);
        if (profile != null) {
          rawCallerName = ProfileNameResolver.fromMap(
            profile,
            fallback: 'Panggilan Masuk',
          );
          rawCallerAvatarUrl = profile['avatar_url'] as String?;
        }
      } catch (e) {
        _log.w('[CALL_INVITE] Gagal memuat profil pemanggil ($callerId): $e');
      }
      // Cek ulang busy sesudah await profil.
      if (_disposed || await _isBusyWithAnotherCall(callId, roomId)) {
        return;
      }
    }

    if (await _isRoomMuted(roomId)) {
      _log.d('[CALL_INVITE] Ruang $roomId dibisukan; lewati dering & notifikasi.');
      return;
    }
    // Cek ulang busy sesudah await mute sebelum layar/notifikasi ditampilkan.
    if (_disposed || await _isBusyWithAnotherCall(callId, roomId)) {
      return;
    }

    // Re-evaluasi vault & lock sesudah semua await.
    final latestVaultTri = VaultIsolationHelper.evaluateCallVaultTriState(
      _ref,
      roomId: roomId,
      otherUserId: callerId,
    );
    final latestLocked =
        _ref.read(autoLockControllerProvider).isLockScreenActive;
    final latestGuest = _ref.read(authProvider).isGuestActive;
    final latestPolicy = LockedNotificationPolicy.evaluate(
      isLocked: latestLocked,
      lockedNotificationsEnabled: _ref
          .read(notificationPreferencesProvider)
          .valueOrNull
          ?.lockedNotificationsEnabled,
      kind: LockedNotificationKind.call,
      isVaultRestricted: !latestVaultTri.isKnown ||
          (latestVaultTri.isVaulted && !latestVaultTri.isUnlockedForMaster),
      sessionMode: latestGuest ? 'decoy' : 'master',
    );
    if (latestPolicy == LockedNotificationAction.suppressSilent) {
      return;
    }
    final forceGeneric =
        latestPolicy == LockedNotificationAction.showGeneric || isMaskedPreFetch;
    final resolvedIncoming = CallDisplayIdentityResolver.resolve(
      surface: CallDisplaySurface.incoming,
      rawDisplayName: forceGeneric ? null : rawCallerName,
      rawAvatarUrl: forceGeneric ? null : rawCallerAvatarUrl,
      isGuestOrDecoy: latestGuest,
      isAppLocked: latestLocked,
      isVaultStatusKnown: latestVaultTri.isKnown,
      isRoomOrPeerVaulted: latestVaultTri.isVaulted,
      isVaultUnlockedForMaster: latestVaultTri.isUnlockedForMaster,
    );
    final effectiveVaultLocked = !latestVaultTri.isKnown ||
        (latestVaultTri.isVaulted && !latestVaultTri.isUnlockedForMaster);

    TurnCredentialsService.prewarm();

    // 1. Layar panggilan masuk tidak pernah menimpa layar PIN (decoupled saat terkunci)
    if (!latestLocked) {
      void navigateToIncomingScreen(BuildContext ctx, String presentationToken) {
        Navigator.of(ctx).push(
          // PENGECAHAN TRANSISI: layar panggilan masuk sengaja memakai
          // MaterialPageRoute (platform-feel ala dialer OS).
          MaterialPageRoute(
            builder: (_) => IncomingCallScreen(
              callId: callId,
              roomId: roomId,
              callerId: callerId,
              callerName: resolvedIncoming.displayName,
              callerAvatarUrl: resolvedIncoming.avatarUrl,
              callType: callType,
              isVaultLocked: effectiveVaultLocked,
              isVaultStatusKnown: latestVaultTri.isKnown,
              isRoomOrPeerVaulted: latestVaultTri.isVaulted,
              isVaultUnlockedForMaster: latestVaultTri.isUnlockedForMaster,
              callerSlot: callerSlot,
              presentationOwnerToken: presentationToken,
            ),
          ),
        );
      }

      final guard = _ref.read(incomingCallPresentationGuardProvider);
      final presentationToken = 'inc_${callId}_${DateTime.now().microsecondsSinceEpoch}';
      if (guard.tryClaim(callId, ownerToken: presentationToken)) {
        if (debugIncomingCallScreenSink != null) {
          debugIncomingCallScreenSink!(<String, dynamic>{
            'callId': callId,
            'roomId': roomId,
            'callerId': callerId,
            'callerName': resolvedIncoming.displayName,
            'callerAvatarUrl': resolvedIncoming.avatarUrl,
            'callType': callType,
            'isVaultLocked': effectiveVaultLocked,
            'isVaultStatusKnown': latestVaultTri.isKnown,
            'isRoomOrPeerVaulted': latestVaultTri.isVaulted,
            'isVaultUnlockedForMaster': latestVaultTri.isUnlockedForMaster,
            'callerSlot': callerSlot,
          });
        } else {
          final context = AppNavigator.currentContext;
          if (context != null && context.mounted) {
            _log.i('[CALL_INVITE] Membuka IncomingCallScreen untuk callId=$callId (isVaultLocked: $effectiveVaultLocked)');
            navigateToIncomingScreen(context, presentationToken);
          } else {
            _log.w(
              '[CALL_INVITE] PERINGATAN: AppNavigator.currentContext bernilai null atau unmounted! '
              'Mencoba via addPostFrameCallback...',
            );
            WidgetsBinding.instance.addPostFrameCallback((_) async {
              final activeOwnerNow = CallOwnershipCoordinator.instance.activeToken;
              final activeCallIdNow = _ref.read(activeCallIdProvider);
              final lockedNow =
                  _ref.read(autoLockControllerProvider).isLockScreenActive;
              final busyNow = (activeOwnerNow != null &&
                      !activeOwnerNow.matchesTarget(
                        callId: callId,
                        roomId: roomId,
                        isOutgoing: false,
                      )) ||
                  (activeCallIdNow != null && activeCallIdNow != callId);
              if (busyNow) {
                guard.release(callId, ownerToken: presentationToken);
                unawaited(
                  NotificationService.cancelIncomingCallNotification(
                    callId: callId,
                  ),
                );
                try {
                  await CallTerminalCoordinator.instance.runOnce(
                    callId: callId,
                    action: () async {
                      final row = await _ref
                          .read(callRepositoryProvider)
                          .getCall(callId);
                      if (!CallRepository.isCallRecordActivelyBusy(row)) {
                        return;
                      }
                      await _ref
                          .read(callRepositoryProvider)
                          .updateCallStatus(callId, 'busy');
                    },
                  );
                } catch (_) {}
                return;
              }
              if (_disposed || lockedNow || guard.isUnlockingVault) {
                guard.release(callId, ownerToken: presentationToken);
                return;
              }
              try {
                final row = await _ref
                    .read(callRepositoryProvider)
                    .getCall(callId);
                final st = row?['status'] as String?;
                if (st != 'calling' && st != 'ringing') {
                  guard.release(callId, ownerToken: presentationToken);
                  unawaited(
                    NotificationService.cancelIncomingCallNotification(
                      callId: callId,
                    ),
                  );
                  return;
                }
              } catch (_) {
                // W1e fail-closed: error getCall tidak membuka IncomingCallScreen.
                guard.release(callId, ownerToken: presentationToken);
                return;
              }
              final retryLocked =
                  _ref.read(autoLockControllerProvider).isLockScreenActive;
              final retryGuest = _ref.read(authProvider).isGuestActive;
              final retryTri = VaultIsolationHelper.evaluateCallVaultTriState(
                _ref,
                roomId: roomId,
                otherUserId: callerId,
              );
              if (retryLocked ||
                  (retryGuest && (!retryTri.isKnown || retryTri.isVaulted))) {
                guard.release(callId, ownerToken: presentationToken);
                return;
              }
              final retryContext = AppNavigator.currentContext;
              if (!_disposed && retryContext != null && retryContext.mounted) {
                _log.i(
                  '[CALL_INVITE] Membuka IncomingCallScreen (via post-frame retry) untuk callId=$callId (isVaultLocked: $effectiveVaultLocked)',
                );
                navigateToIncomingScreen(retryContext, presentationToken);
              } else {
                guard.release(callId, ownerToken: presentationToken);
                _log.e(
                  '[CALL_INVITE] GAGAL TOTAL: Tidak ada context aktif untuk membuka IncomingCallScreen',
                );
              }
            });
          }
        }
      }
    }

    // 2. Bunyikan ringtone & tampilkan notifikasi secara terpisah (disamarkan jika vault/layar terkunci)
    // Terapkan deduplikasi seragam `call_` lintas jalur agar tidak berdering ganda (N-09)
    final notifyDedupKey = 'call_$callId';
    if (!NotificationDedupService.isDuplicate(notifyDedupKey)) {
      NotificationDedupService.markNotified(notifyDedupKey);
      try {
        await NotificationService.showIncomingCallNotification(
          callerName: resolvedIncoming.displayName,
          callType: callType,
          roomId: roomId,
          callId: callId,
          callerId: resolvedIncoming.isMasked ? null : callerId,
          callerAvatarUrl: resolvedIncoming.avatarUrl,
          isMasked: resolvedIncoming.isMasked,
        );
      } catch (e) {
        _log.e('[CALL_INVITE] Gagal menyalakan notifikasi/ringtone panggilan masuk: $e');
      }
    }
  }

  /// Memeriksa panggilan masuk yang tertunda atau panggilan tak terjawab saat aplikasi
  /// dibuka kembali (mitigasi ketika aplikasi tertutup/dimatikan OS).
  Future<void> checkPendingCallsOnResume() async {
    if (_disposed) return;
    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (currentUserId == null) return;

    // Sinkronkan penolakan panggilan yang sempat dilakukan dari notifikasi native (N-05)
    await NotificationService.consumeAndSyncNativeDeclinedCalls();
    // Sinkronkan panggilan yang ditekan native karena busy saat panggilan lain aktif (§2)
    await PushNotificationService.consumePendingNativeBusyCalls();

    try {
      final callRepo = _ref.read(callRepositoryProvider);

      // 1. Cek apakah ada panggilan yang masih berdering (dalam window 45 detik)
      final pendingCall = await callRepo.getPendingIncomingCall(currentUserId);
      if (pendingCall != null) {
        final callId = pendingCall['id'] as String?;
        final guard = _ref.read(incomingCallPresentationGuardProvider);
        if (callId != null && !guard.isShowing(callId) && !guard.isUnlockingVault) {
          _log.i('[CALL_RESUME] Menemukan panggilan tertunda yang masih aktif: $callId');
          await processIncomingCallRecord(pendingCall);
          return;
        }
      } else {
        // Jangan memanggil cancelIncomingCallNotification tanpa callId agar
        // tidak membatalkan notifikasi panggilan baru yang mungkin aktif.
      }

      // 2. Cek apakah ada panggilan tak terjawab yang terjadi saat offline (persempit ke window 5 menit)
      final missedCalls = await callRepo.getRecentMissedCalls(
        currentUserId,
        window: const Duration(minutes: 5),
      );
      for (final missed in missedCalls) {
        final callId = missed['id'] as String?;
        final callerId = missed['caller_id'] as String?;
        final roomId = missed['room_id'] as String?;
        final callType = missed['call_type'] as String? ?? 'voice';
        if (callId == null || callerId == null) continue;
        if (!await _callAllowedByCutoff(roomId, missed['created_at'])) {
          continue;
        }

        final dedupKey = 'missed_$callId';
        if (!await NotificationDedupService.isDuplicateAsync(dedupKey)) {
          NotificationDedupService.markNotified(dedupKey);

          if (await _isRoomMuted(roomId)) {
            continue;
          }

          final gate = _ref.read(sessionVisibilityGateProvider);
          if (shouldSuppressMissedCallNotification(
            gate: gate,
            roomId: roomId,
            callerId: callerId,
          )) {
            continue;
          }

          final vaultTri = VaultIsolationHelper.evaluateCallVaultTriState(
            _ref,
            roomId: roomId,
            otherUserId: callerId,
          );
          final isVaultLocked = !vaultTri.isKnown ||
              (vaultTri.isVaulted && !vaultTri.isUnlockedForMaster);
          final authState = _ref.read(authProvider);
          final isLocked = _ref.read(autoLockControllerProvider).isLockScreenActive;
          final lockedEnabled = _ref
              .read(notificationPreferencesProvider)
              .valueOrNull
              ?.lockedNotificationsEnabled;
          final policyAction = LockedNotificationPolicy.evaluate(
            isLocked: isLocked,
            lockedNotificationsEnabled: lockedEnabled,
            kind: LockedNotificationKind.call,
            isVaultRestricted: isVaultLocked,
            sessionMode: authState.isGuestActive ? 'decoy' : 'master',
          );
          if (policyAction == LockedNotificationAction.suppressSilent) {
            continue;
          }
          final mustMask = isVaultLocked ||
              policyAction == LockedNotificationAction.showGeneric;

          String? rawCallerName;
          if (!mustMask) {
            try {
              final profile = await _ref
                  .read(chatRepositoryProvider)
                  .searchProfileById(callerId);
              if (profile != null) {
                rawCallerName = ProfileNameResolver.fromMap(
                  profile,
                  fallback: 'Mekaar',
                );
              }
            } catch (_) {}
          }

          final resolvedMissed = CallDisplayIdentityResolver.resolve(
            surface: CallDisplaySurface.missed,
            rawDisplayName: mustMask ? null : rawCallerName,
            isGuestOrDecoy: authState.isGuestActive,
            isAppLocked: isLocked,
            isVaultStatusKnown: vaultTri.isKnown,
            isRoomOrPeerVaulted: vaultTri.isVaulted,
            isVaultUnlockedForMaster: vaultTri.isUnlockedForMaster,
          );

          await NotificationService.showMissedCallNotification(
            callerName: resolvedMissed.displayName,
            callType: callType,
            roomId: roomId,
            callId: callId,
            callerId: resolvedMissed.isMasked ? null : callerId,
          );
        }
      }
    } catch (e) {
      _log.w('[CALL_RESUME] Gagal memeriksa antrian panggilan offline: $e');
    }
  }

  /// Gerbang senyap per-ruang (Keputusan Terkunci 3): membungkam panggilan masuk
  /// dan tak terjawab saat ruang disenyapkan (terbuka/terkunci, kedua sesi PIN).
  Future<bool> _isRoomMuted(String? roomId) async {
    if (roomId == null || roomId.isEmpty) return false;
    if (await PushNotificationService.isRoomMuted(roomId)) {
      return true;
    }
    try {
      final client = _ref.read(supabaseServiceProvider).client;
      final userId = client.auth.currentUser?.id;
      if (userId == null) return false;
      final response = await client
          .from('room_participants')
          .select('is_muted, muted_until')
          .eq('room_id', roomId)
          .eq('profile_id', userId)
          .maybeSingle();
      if (response == null) return false;
      final isMuted = response['is_muted'] as bool? ?? false;
      if (!isMuted) return false;
      final mutedUntilStr = response['muted_until'] as String?;
      if (mutedUntilStr == null) return true;
      return DateTime.parse(mutedUntilStr).isAfter(DateTime.now().toUtc());
    } catch (_) {
      return false;
    }
  }

  void dispose() {
    _disposed = true;
    if (PushNotificationService.foregroundBusyHandler == _handleForegroundBusy) {
      PushNotificationService.foregroundBusyHandler = null;
    }
  }
}

final callInvitationListenerProvider = Provider<CallInvitationListener>((ref) {
  final listener = CallInvitationListener(ref);
  ref.onDispose(listener.dispose);
  return listener;
});
