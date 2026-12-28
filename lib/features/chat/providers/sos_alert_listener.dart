import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:logger/logger.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../../core/services/locked_notification_policy.dart';
import '../../../core/utils/profile_name_resolver.dart';
import '../../../data/repositories/sos_repository.dart';
import '../../../data/services/notification_service.dart';
import '../../../data/services/notification_dedup_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../auth/providers/auto_lock_provider.dart';
import '../../settings/providers/notification_preferences_provider.dart';
import '../../guardian/widgets/guardian_sos_alert_banner.dart';
import 'chat_provider.dart';
import 'private_vault_provider.dart';

/// Menentukan apakah alert SOS masuk harus dibungkam oleh mode sesi aktif (`SG-13`).
bool shouldSuppressSosAlertForMode({
  required bool isDecoyActive,
  required bool isVaultContact,
}) {
  if (isDecoyActive && isVaultContact) return true;
  return false;
}

/// Listener Realtime untuk mendeteksi SOS baru dari user yang dijaga.
///
/// Layer redundansi kedua (selain FCM push via trigger DB).
/// Hanya menampilkan notifikasi jika FCM belum menanganinya (dedup).
///
/// Channel dikelola bersama oleh `AppRealtimeListener` (satu channel global
/// terpadu, bukan per-listener).
class SOSAlertListener {
  final Ref _ref;
  final Logger _log = Logger();
  bool _disposed = false;
  List<String>? _cachedOwnerIds;

  SOSAlertListener(this._ref);

  /// Prefetch owner IDs (user yang menjadikan kita guardian).
  /// Dipanggil oleh `AppRealtimeListener.start()`.
  void startPrefetch() {
    final userId = _ref.read(supabaseServiceProvider).currentUserId;
    if (userId == null) {
      _log.w('SOSAlertListener: user belum login, skip.');
      return;
    }
    _loadOwnerIds(userId);
  }

  Future<void> _loadOwnerIds(String guardianId) async {
    try {
      final nowUtc = DateTime.now().toUtc();
      final nowIso = nowUtc.toIso8601String();
      final response = await _ref.read(supabaseServiceProvider).client
          .from('guardians')
          .select('owner_id, status, expires_at')
          .eq('guardian_id', guardianId)
          .eq('status', 'active')
          .or('expires_at.is.null,expires_at.gt.$nowIso');

      _cachedOwnerIds = (response as List)
          .where((e) {
            final rawExpiry = e['expires_at'] as String?;
            final expiresAt =
                rawExpiry != null ? DateTime.tryParse(rawExpiry) : null;
            return isGuardianRelationActiveAt(
              status: e['status'] as String?,
              expiresAt: expiresAt,
              now: nowUtc,
            );
          })
          .map((e) => e['owner_id'] as String)
          .toList();
    } catch (e) {
      _log.w('SOSAlertListener: gagal load owner IDs: $e');
      _cachedOwnerIds = [];
    }
  }

  @visibleForTesting
  void seedOwnerIdsForTest(List<String> ownerIds) {
    _cachedOwnerIds = List<String>.from(ownerIds);
  }

  /// Dipanggil oleh `AppRealtimeListener` saat ada INSERT di tabel sos_sessions.
  Future<void> handleInsertSOS(PostgresChangePayload payload) async {
    if (_disposed) return;

    final newRow = payload.newRecord;
    final sessionId = newRow['id'] as String?;
    final userId = newRow['user_id'] as String?;
    final status = newRow['status'] as String?;

    if (sessionId == null || userId == null || status != 'active') return;

    final authState = _ref.read(authProvider);
    final cloakedIds = authState.isGuestActive
        ? _ref.read(cloakedContactUserIdsProvider)
        : const <String>{};
    final isLocked = _ref.read(autoLockControllerProvider).isLockScreenActive;
    final lockedEnabled = _ref
        .read(notificationPreferencesProvider)
        .valueOrNull
        ?.lockedNotificationsEnabled;
    final policyAction = LockedNotificationPolicy.evaluate(
      isLocked: isLocked,
      lockedNotificationsEnabled: lockedEnabled,
      kind: LockedNotificationKind.sos,
      isVaultRestricted: cloakedIds.contains(userId),
      sessionMode: authState.isGuestActive ? 'decoy' : 'master',
    );
    if (policyAction == LockedNotificationAction.suppressSilent) {
      return;
    }

    // Cek apakah user ini adalah orang yang kita jaga
    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (currentUserId == null || userId == currentUserId) return;

    if (_cachedOwnerIds == null || !_cachedOwnerIds!.contains(userId)) {
      // Fallback query untuk memastikan relasi guardian tidak terlewat karena cache dingin/stale
      await _loadOwnerIds(currentUserId);
      if (_cachedOwnerIds == null || !_cachedOwnerIds!.contains(userId)) {
        return;
      }
    }

    // Dedup: cek apakah sudah dinotifikasi dari jalur FCM
    if (NotificationDedupService.isDuplicate('sos_$sessionId')) return;
    NotificationDedupService.markNotified('sos_$sessionId');

    // Ambil nama korban
    String victimName = 'Seseorang';
    try {
      final profile =
          await _ref.read(chatRepositoryProvider).searchProfileById(userId);
      if (profile != null) {
        victimName = ProfileNameResolver.fromMap(
          profile,
          fallback: 'Seseorang',
        );
      }
    } catch (_) {
      // Fallback ke nama default.
    }

    // Trigger update banner darurat di UI Guardian
    _ref.invalidate(activeGuardedSessionsProvider);

    final isGeneric = policyAction == LockedNotificationAction.showGeneric;
    await NotificationService.showLocalSOSNotification(
      title: isGeneric ? 'Mekaar' : '🆘 DARURAT — $victimName',
      body: isGeneric
          ? 'Peringatan darurat baru'
          : 'Butuh bantuan segera! Tap untuk melihat lokasi.',
      data: {
        'role': 'guardian',
        'sessionId': sessionId,
        'userId': userId,
        if (!isGeneric) 'victimName': victimName,
      },
    );
  }

  /// Dipanggil oleh `AppRealtimeListener` saat ada UPDATE di tabel sos_sessions (`SG-07`).
  void handleUpdateSOS(PostgresChangePayload payload) async {
    if (_disposed) return;

    final newRow = payload.newRecord;
    final sessionId = newRow['id'] as String?;
    final userId = newRow['user_id'] as String?;
    final status = newRow['status'] as String?;

    const terminalStatuses = {'ended', 'resolved', 'cancelled', 'auto_ended'};
    if (userId == null || !terminalStatuses.contains(status)) return;

    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (currentUserId == null || userId == currentUserId) return;

    if (_cachedOwnerIds == null || !_cachedOwnerIds!.contains(userId)) {
      await _loadOwnerIds(currentUserId);
      if (_cachedOwnerIds == null || !_cachedOwnerIds!.contains(userId)) {
        return;
      }
    }

    await NotificationService.cancelLocalSOSNotification(sessionId: sessionId);
    _ref.invalidate(activeGuardedSessionsProvider);
  }

  /// Memeriksa apakah ada sesi SOS aktif dari orang yang kita jaga saat app di-resume.
  Future<void> checkActiveSOSOnResume() async {
    if (_disposed) return;
    final authState = _ref.read(authProvider);
    final currentUserId = _ref.read(supabaseServiceProvider).currentUserId;
    if (currentUserId == null) return;

    final cloakedIds = authState.isGuestActive
        ? _ref.read(cloakedContactUserIdsProvider)
        : const <String>{};

    try {
      await _loadOwnerIds(currentUserId);
      if (_cachedOwnerIds == null || _cachedOwnerIds!.isEmpty) return;

      final client = _ref.read(supabaseServiceProvider).client;
      final activeSessions = await client
          .from('sos_sessions')
          .select('id, user_id, status')
          .eq('status', 'active')
          .inFilter('user_id', _cachedOwnerIds!);

      for (final row in (activeSessions as List)) {
        final sessionId = row['id'] as String?;
        final userId = row['user_id'] as String?;
        if (sessionId == null || userId == null) continue;
        final isLocked = _ref.read(autoLockControllerProvider).isLockScreenActive;
        final lockedEnabled = _ref
            .read(notificationPreferencesProvider)
            .valueOrNull
            ?.lockedNotificationsEnabled;
        final policyAction = LockedNotificationPolicy.evaluate(
          isLocked: isLocked,
          lockedNotificationsEnabled: lockedEnabled,
          kind: LockedNotificationKind.sos,
          isVaultRestricted: cloakedIds.contains(userId),
          sessionMode: authState.isGuestActive ? 'decoy' : 'master',
        );
        if (policyAction == LockedNotificationAction.suppressSilent) {
          continue;
        }

        if (NotificationDedupService.isDuplicate('sos_$sessionId')) continue;
        NotificationDedupService.markNotified('sos_$sessionId');

        final isGeneric = policyAction == LockedNotificationAction.showGeneric;
        String victimName = 'Seseorang';
        if (!isGeneric) {
          try {
            final profile =
                await _ref.read(chatRepositoryProvider).searchProfileById(userId);
            if (profile != null) {
              victimName = ProfileNameResolver.fromMap(
                profile,
                fallback: 'Seseorang',
              );
            }
          } catch (_) {}
        }

        _ref.invalidate(activeGuardedSessionsProvider);

        await NotificationService.showLocalSOSNotification(
          title: isGeneric ? 'Mekaar' : '🆘 DARURAT — $victimName',
          body: isGeneric
              ? 'Peringatan darurat baru'
              : 'Butuh bantuan segera! Tap untuk melihat lokasi.',
          data: {
            'role': 'guardian',
            'sessionId': sessionId,
            'userId': userId,
            if (!isGeneric) 'victimName': victimName,
          },
        );
      }
    } catch (e) {
      _log.w('SOSAlertListener: checkActiveSOSOnResume gagal: $e');
    }
  }

  void dispose() {
    _disposed = true;
  }
}

/// Provider untuk listener SOS agar lifecycle terikat ke widget root.
final sosAlertListenerProvider = Provider<SOSAlertListener>((ref) {
  final listener = SOSAlertListener(ref);
  ref.onDispose(listener.dispose);
  return listener;
});
