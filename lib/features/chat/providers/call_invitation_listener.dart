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
import '../../../data/services/notification_service.dart';
import '../../../data/services/notification_dedup_service.dart';
import '../../../data/services/push_notification_service.dart';
import '../../../data/services/turn_credentials_service.dart';
import 'chat_provider.dart';
import 'call_state_provider.dart';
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
  bool _disposed = false;

  @visibleForTesting
  void Function(Map<String, dynamic> args)? debugIncomingCallScreenSink;

  CallInvitationListener(this._ref);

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
      final guard = _ref.read(incomingCallPresentationGuardProvider);
      if (!guard.isUnlockingVault) {
        guard.release(callId);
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

          final chatRepo = _ref.read(chatRepositoryProvider);
          String callerName = 'Seseorang';
          if (callerId != null && callerId.isNotEmpty) {
            try {
              final profile = await chatRepo.searchProfileById(callerId);
              if (profile != null) {
                callerName = ProfileNameResolver.fromMap(
                  profile,
                  fallback: 'Seseorang',
                );
              }
            } catch (_) {}
          }

          final isVaultLocked = VaultIsolationHelper.isRoomCloaked(
            _ref,
            roomId: roomId,
            otherUserId: callerId,
          );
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
          final isMasked =
              isVaultLocked || policyAction == LockedNotificationAction.showGeneric;

          await NotificationService.showMissedCallNotification(
            callerName: isMasked ? 'Mekaar' : callerName,
            callType: callType,
            roomId: roomId,
            callId: callId,
            callerId: isMasked ? null : callerId,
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

    _log.i(
      '🔔 [CALL_INVITE] Validasi lolos: Memproses panggilan masuk $callId dari $callerId',
    );

    // Call Collision Guard (single-flight ownership termasuk setup keluar tanpa callId):
    final activeOwner = CallOwnershipCoordinator.instance.activeToken;
    if (activeOwner != null &&
        !activeOwner.matchesTarget(callId: callId, roomId: roomId)) {
      _log.w(
        '[CALL_INVITE] Klaim kepemilikan aktif (${activeOwner.ownerId}) memblokir '
        'panggilan masuk $callId (busy).',
      );
      try {
        await _ref.read(callRepositoryProvider).updateCallStatus(callId, 'busy');
      } catch (e) {
        _log.e('[CALL_INVITE] Gagal memperbarui status panggilan ke busy: $e');
      }
      return;
    }

    // Call Collision Guard: Jika user sedang aktif dalam panggilan lain yang masih hidup (bukan zombie),
    // otomatis tolak panggilan baru dengan status 'busy'.
    final activeCallId = _ref.read(activeCallIdProvider);
    if (activeCallId != null && activeCallId != callId) {
      bool isActivelyBusy = false;
      try {
        final activeRow = await _ref.read(callRepositoryProvider).getCall(activeCallId);
        isActivelyBusy = CallRepository.isCallRecordActivelyBusy(activeRow);
      } catch (_) {
        // Jika gagal memeriksa DB karena jaringan buruk, tahan conservatively agar panggilan aktif tidak tertimpa
        isActivelyBusy = true;
      }

      if (isActivelyBusy) {
        _log.w(
          '[CALL_INVITE] User sedang sibuk dalam panggilan $activeCallId. '
          'Menolak panggilan masuk $callId (busy).',
        );
        try {
          await _ref.read(callRepositoryProvider).updateCallStatus(callId, 'busy');
        } catch (e) {
          _log.e('[CALL_INVITE] Gagal memperbarui status panggilan ke busy: $e');
        }
        return;
      }

      _log.w(
        '[CALL_INVITE] activeCallId $activeCallId sudah terminal/basi (zombie); '
        'membersihkan state dan memproses panggilan masuk $callId.',
      );
      _ref.read(activeCallIdProvider.notifier).state = null;
    }

    final repo = _ref.read(chatRepositoryProvider);
    String callerName = 'Panggilan Masuk';
    String? callerAvatarUrl;

    try {
      final profile = await repo.searchProfileById(callerId);
      if (profile != null) {
        callerName = ProfileNameResolver.fromMap(
          profile,
          fallback: 'Seseorang',
        );
        callerAvatarUrl = profile['avatar_url'] as String?;
      }
    } catch (e) {
      _log.w('[CALL_INVITE] Gagal memuat profil pemanggil ($callerId): $e');
    }

    if (await _isRoomMuted(roomId)) {
      _log.d('[CALL_INVITE] Ruang $roomId dibisukan; lewati dering & notifikasi.');
      return;
    }

    // Cek apakah room/caller termasuk kontak Private Vault yang sedang terkunci (terisolasi per-slot)
    final isVaultLocked = VaultIsolationHelper.isRoomCloaked(
      _ref,
      roomId: roomId,
      otherUserId: callerId,
    );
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
    TurnCredentialsService.prewarm();

    final isMasked =
        isVaultLocked || policyAction == LockedNotificationAction.showGeneric;

    // 1. Layar panggilan masuk tidak pernah menimpa layar PIN (decoupled saat terkunci)
    if (!isLocked) {
      void navigateToIncomingScreen(BuildContext ctx) {
        Navigator.of(ctx).push(
          // PENGECAHAN TRANSISI: layar panggilan masuk sengaja memakai
          // MaterialPageRoute (platform-feel ala dialer OS).
          MaterialPageRoute(
            builder: (_) => IncomingCallScreen(
              callId: callId,
              roomId: roomId,
              callerId: callerId,
              callerName: callerName,
              callerAvatarUrl: callerAvatarUrl,
              callType: callType,
              isVaultLocked: isVaultLocked,
              callerSlot: callerSlot,
            ),
          ),
        );
      }

      final guard = _ref.read(incomingCallPresentationGuardProvider);
      if (guard.tryClaim(callId)) {
        if (debugIncomingCallScreenSink != null) {
          debugIncomingCallScreenSink!(<String, dynamic>{
            'callId': callId,
            'roomId': roomId,
            'callerId': callerId,
            'callerName': callerName,
            'callType': callType,
            'isVaultLocked': isVaultLocked,
            'callerSlot': callerSlot,
          });
        } else {
          final context = AppNavigator.currentContext;
          if (context != null && context.mounted) {
            _log.i('[CALL_INVITE] Membuka IncomingCallScreen untuk callId=$callId (isVaultLocked: $isVaultLocked)');
            navigateToIncomingScreen(context);
          } else {
            _log.w(
              '[CALL_INVITE] PERINGATAN: AppNavigator.currentContext bernilai null atau unmounted! '
              'Mencoba via addPostFrameCallback...',
            );
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final retryContext = AppNavigator.currentContext;
              if (retryContext != null && retryContext.mounted) {
                _log.i(
                  '[CALL_INVITE] Membuka IncomingCallScreen (via post-frame retry) untuk callId=$callId (isVaultLocked: $isVaultLocked)',
                );
                navigateToIncomingScreen(retryContext);
              } else {
                guard.release(callId);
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
      final notificationCallerName = isMasked ? 'Mekaar' : callerName;
      final notificationAvatarUrl = isMasked ? null : callerAvatarUrl;

      try {
        await NotificationService.showIncomingCallNotification(
          callerName: notificationCallerName,
          callType: callType,
          roomId: roomId,
          callId: callId,
          callerId: isMasked ? null : callerId,
          callerAvatarUrl: notificationAvatarUrl,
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
        // Jika tidak ada panggilan yang masih aktif, bersihkan notifikasi panggilan masuk lama dari tray
        await NotificationService.cancelIncomingCallNotification();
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

          final chatRepo = _ref.read(chatRepositoryProvider);
          String callerName = 'Seseorang';
          try {
            final profile = await chatRepo.searchProfileById(callerId);
            if (profile != null) {
              callerName = ProfileNameResolver.fromMap(
                profile,
                fallback: 'Seseorang',
              );
            }
          } catch (_) {}

          final isVaultLocked = VaultIsolationHelper.isRoomCloaked(
            _ref,
            roomId: roomId,
            otherUserId: callerId,
          );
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
          final isMasked =
              isVaultLocked || policyAction == LockedNotificationAction.showGeneric;

          await NotificationService.showMissedCallNotification(
            callerName: isMasked ? 'Mekaar' : callerName,
            callType: callType,
            roomId: roomId,
            callId: callId,
            callerId: isMasked ? null : callerId,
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
  }
}

final callInvitationListenerProvider = Provider<CallInvitationListener>((ref) {
  final listener = CallInvitationListener(ref);
  ref.onDispose(listener.dispose);
  return listener;
});
